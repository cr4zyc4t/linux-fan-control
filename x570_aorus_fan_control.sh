#!/bin/bash

set -u

usage() {
    echo "Usage: $0 [-n|--dry-run] [-h|--help]"
    echo "  -n, --dry-run  Calculate and log the fan curve only;"
    echo "                 do NOT touch pwm*/enable (BIOS keeps control)."
    echo "  -h, --help     Show this help message and exit."
}

# ---------------------------------------------------------------------------
# Fan curve & hysteresis configuration
#
# All control math happens in PERCENT (0-100); conversion to the 255-base
# sysfs register happens only at write time, inside pct_to_pwm().
# ---------------------------------------------------------------------------

# GPU temperature -> duty curve: linear from GPU_MIN_PERCENT..GPU_MAX_PERCENT
# across GPU_MIN_TEMP..GPU_MAX_TEMP °C (clamped outside the range).
# Loudness is limited via the per-fan *_MAX_PWM caps below (the register value
# that means 100%), not by clipping the duty curve here.
GPU_MIN_PERCENT=30
GPU_MAX_PERCENT=100
GPU_MIN_TEMP=40
GPU_MAX_TEMP=80

# Shared start/stop hysteresis (in PERCENT) for all 3 controlled fans
# (SYS_FAN1 rear, SYS_FAN2 GPU intake, SYS_FAN4 GPU support).
# A stopped fan starts once its target duty >= FAN_START_PERCENT and stays
# running until <= FAN_STOP_PERCENT, at which point it is set to 0%.
# (SYS_FAN4 also has a fan-stop dead zone ~20-40%; 0%(0rpm) in the log is
# intentional, not a failed PWM write.)
FAN_START_PERCENT=52
FAN_STOP_PERCENT=44

# Rear fan target = max(CPU % - REAR_CPU_OFFSET, calculated GPU %).
# Uses the calculated GPU curve % above (not the hysteresis-gated GPU fan
# duty, which can be 0% when stopped, and not the GPU's onboard fan speed).
REAR_CPU_OFFSET=4

INTERVAL=3

# ---------------------------------------------------------------------------
# Per-fan hardware limits
#
#   <FAN>_MAX_PWM : the 255-base register value that means 100% for this fan.
#                   All control math is done in percent; 100% duty is simply
#                   written as this value. Lower it to cap the fan's top
#                   speed (e.g. 200 out of 255 ~= 78% absolute maximum).
# ---------------------------------------------------------------------------

# CPU_FAN (fan1, BIOS-driven tachometer only). Cannot be capped from here
# (the EC drives it); FULL_RPM is only used to estimate its duty %.
# 2040 rpm measured 2026-11-28 on the current cooler: pwm1_enable=1,
# pwm1=255, RPM read at plateau (old Z490 cooler was 2343).
CPU_FAN_FULL_RPM=2040

# SYS_FAN2 / GPU intake fan (IT8688E: pwm3, tach fan3)
INTAKE_MAX_PWM=255

# SYS_FAN1 / rear case fan (IT8688E: pwm2, tach fan2)
REAR_MAX_PWM=200

# SYS_FAN4 / second GPU support fan (IT8792E: pwm3, tach fan3)
SUPPORT_MAX_PWM=255

# ---------------------------------------------------------------------------
# Hardware notes & driver provenance
#
# Gigabyte X570 AORUS ULTRA (SIV 0x4008090B), frankcrawford it87 fork.
# Mapping verified against "Sensors configs/Gigabyte/configs/
# gigabyte-it87-amd.conf" SIV 0x4008090B stanza (boards: X570 AORUS PRO /
# PRO WIFI / ULTRA), physical wiring confirmed by the user 2026-11-28:
#   rear fan -> SYS_FAN1, GPU intake -> SYS_FAN2, GPU support -> SYS_FAN4.
#
# Driver provenance (for OS reinstalls) - frankcrawford it87 fork (master HEAD):
#
#   repo    : https://github.com/frankcrawford/it87.git
#   install : git clone https://github.com/frankcrawford/it87.git
#             cd it87 && sudo ./dkms-install.sh  # needs dkms + kernel headers
#   runtime : /etc/modprobe.d/it87.conf          -> "options it87 mmio=1"
#             /etc/modules-load.d/it87.conf      -> "it87" (load at boot)
#   verify  : dkms status | grep it87
#             sensors should show "it8688_4008090b" once mmio works
#
# Without mmio=1 the chip is not found and this script aborts. Do NOT
# use the in-tree kernel it87 - it lacks the Gigabyte SIV/H2RAM support.
#
#   IT8688E (this script), X570 AORUS ULTRA header layout:
#     fan1/pwm1 = CPU_FAN    -> left to BIOS. Same as on the Z490, the EC
#                              runs the SmartFan curve but the duty register
#                              is NOT updated in auto mode, so CPU duty is
#                              estimated from the tachometer instead.
#     fan2/pwm2 = SYS_FAN1   -> rear case fan (max(CPU % - 4, GPU %))
#     fan3/pwm3 = SYS_FAN2   -> GPU intake fan (follows GPU temp)
#     fan4/pwm4 = PCH_FAN    -> left to BIOS (X570 chipset fan header,
#                              combo with SYS_FAN3; nothing of ours there)
#     fan5/pwm5 = CPU_OPT    -> left to BIOS (follows CPU cooler)
#   IT8792E (second chip, also driven here):
#     fan1/pwm1 = SYS_FAN5_PUMP -> empty header
#     fan2/pwm2 = SYS_FAN6_PUMP -> empty header
#     fan3/pwm3 = SYS_FAN4      -> GPU support fan (follows GPU temp)
#   The it8792 is the chip that announced "H2RAM
#     SmartFan ... channels=3" in dmesg; the it8688 rev 1 never does, which
#     is exactly why its pwmN sysfs reads stay stale. Trust fanN_input, not
#     pwmN, when checking what the system is really doing.
#
# enable semantics (it87 fork): 1 = manual (ours), 2 = BIOS SmartFan.
# The chip registers as e.g. "it8688_4008090b" (SIV hash in the name),
# so match by prefix, not exact string.
# ---------------------------------------------------------------------------

DRY_RUN=0

HWMON_DIR=""
HWMON_DIR_8792=""
CPU_FAN_RPM_PATH=""
REAR_PWM_PATH=""
REAR_PWM_ENABLE_PATH=""
REAR_RPM_PATH=""
INTAKE_PWM_PATH=""
INTAKE_PWM_ENABLE_PATH=""
INTAKE_RPM_PATH=""
SUPPORT_PWM_PATH=""
SUPPORT_PWM_ENABLE_PATH=""
SUPPORT_RPM_PATH=""

# Hysteresis active state for each controlled fan (0 = stopped, 1 = running).
intake_active=0
rear_active=0
support_active=0

# Tracks pwm*_enable paths we actually switched to manual mode (for restore_bios).
MANUAL_ENABLE_PATHS=()

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -n|--dry-run) DRY_RUN=1 ;;
            -h|--help)    usage; exit 0 ;;
            *)            echo "ERROR: unknown argument '$1'" >&2; usage >&2; exit 1 ;;
        esac
        shift
    done
}

find_hwmon() {
    local prefix="$1" dir chip_name
    for dir in /sys/class/hwmon/hwmon*; do
        if [ -f "$dir/name" ]; then
            chip_name=$(cat "$dir/name")
            if [[ "$chip_name" == "$prefix"* ]]; then
                echo "$dir"
                return 0
            fi
        fi
    done
    return 1
}

init_hwmon() {
    if ! HWMON_DIR=$(find_hwmon "it8688"); then
        echo "ERROR: it8688 hwmon device not found (is the it87 fork loaded with mmio=1?)" >&2
        exit 1
    fi

    if ! HWMON_DIR_8792=$(find_hwmon "it8792"); then
        echo "ERROR: it8792 hwmon device not found (SYS_FAN4 lives on this chip)" >&2
        exit 1
    fi

    # fan1 = CPU_FAN tachometer (BIOS keeps driving CPU_FAN).
    CPU_FAN_RPM_PATH="$HWMON_DIR/fan1_input"

    # pwm2 = SYS_FAN1 rear case fan, follows max(CPU % - REAR_CPU_OFFSET, GPU %).
    REAR_PWM_PATH="$HWMON_DIR/pwm2"
    REAR_PWM_ENABLE_PATH="$HWMON_DIR/pwm2_enable"
    REAR_RPM_PATH="$HWMON_DIR/fan2_input"

    # pwm3 = SYS_FAN2 GPU intake fan, follows GPU temp.
    INTAKE_PWM_PATH="$HWMON_DIR/pwm3"
    INTAKE_PWM_ENABLE_PATH="$HWMON_DIR/pwm3_enable"
    INTAKE_RPM_PATH="$HWMON_DIR/fan3_input"

    # IT8792E pwm3 = SYS_FAN4 GPU support fan, follows GPU temp.
    SUPPORT_PWM_PATH="$HWMON_DIR_8792/pwm3"
    SUPPORT_PWM_ENABLE_PATH="$HWMON_DIR_8792/pwm3_enable"
    SUPPORT_RPM_PATH="$HWMON_DIR_8792/fan3_input"

    if [ ! -e "$REAR_PWM_PATH" ] || [ ! -e "$REAR_PWM_ENABLE_PATH" ] \
       || [ ! -e "$INTAKE_PWM_PATH" ] || [ ! -e "$INTAKE_PWM_ENABLE_PATH" ] \
       || [ ! -e "$CPU_FAN_RPM_PATH" ]; then
        echo "ERROR: pwm2/pwm3/fan1 not found on $HWMON_DIR" >&2
        exit 1
    fi

    if [ ! -e "$SUPPORT_PWM_PATH" ] || [ ! -e "$SUPPORT_PWM_ENABLE_PATH" ]; then
        echo "ERROR: pwm3 not found on $HWMON_DIR_8792" >&2
        exit 1
    fi
}

# On exit (Ctrl-C, kill, crash) hand all channels we took over back to the BIOS
# SmartFan engine; otherwise the fans stay frozen at the last duty we wrote
# forever, because enable=1 blocks the EC from controlling them.
restore_bios() {
    if (( ${#MANUAL_ENABLE_PATHS[@]} == 0 )); then
        return 0
    fi
    local path failed=0
    for path in "${MANUAL_ENABLE_PATHS[@]}"; do
        if ! { echo 2 > "$path"; } 2>/dev/null; then
            failed=1
        fi
    done
    if (( failed )); then
        echo "$(date '+%Y-%m-%d %H:%M:%S') WARNING: failed to restore one or more channels to BIOS (enable=2)" >&2
    elif (( ${#MANUAL_ENABLE_PATHS[@]} == 3 )); then
        echo "$(date '+%Y-%m-%d %H:%M:%S') restored SYS_FAN1/SYS_FAN2/SYS_FAN4 to BIOS (enable=2)"
    else
        echo "$(date '+%Y-%m-%d %H:%M:%S') restored ${#MANUAL_ENABLE_PATHS[@]} channel(s) to BIOS (enable=2)"
    fi
}

enable_manual_mode() {
    local path
    for path in "$INTAKE_PWM_ENABLE_PATH" "$REAR_PWM_ENABLE_PATH" "$SUPPORT_PWM_ENABLE_PATH"; do
        if ! echo 1 > "$path"; then
            echo "ERROR: failed to enable manual mode on $path" >&2
            exit 1
        fi
        MANUAL_ENABLE_PATHS+=("$path")
    done
}

# Write a duty value; if the channel no longer accepts writes (EBUSY =
# BIOS/SmartFan owns it again, e.g. a second controller or a stale
# enable=2), give up so systemd Restart= re-initializes us from scratch.
# In dry-run mode nothing is written at all.
write_pwm() {
    if [ "$DRY_RUN" -eq 1 ]; then
        return 0
    fi
    if ! { echo "$1" > "$2"; } 2>/dev/null; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') ERROR: lost control of $2 -> exiting" >&2
        exit 1
    fi
}

# Convert a duty PERCENT (0-100) into the 255-base sysfs value, where
# <max_pwm> is the register value that represents 100% for this fan.
#
#   pwm = percent * max_pwm / 100
pct_to_pwm() {
    local percent="$1" max_pwm="$2"
    (( percent > 100 )) && percent=100
    (( percent < 0 )) && percent=0
    echo $(( percent * max_pwm / 100 ))
}

# Convert a tachometer RPM into duty PERCENT for the BIOS-driven CPU fan.
rpm_to_pct() {
    local rpm="$1" full_rpm="$2"
    local pct=$(( 10#$rpm * 100 / 10#$full_rpm ))
    (( pct > 100 )) && pct=100
    echo "$pct"
}

# Linearly map GPU temperature [GPU_MIN_TEMP, GPU_MAX_TEMP] °C
# to [GPU_MIN_PERCENT, GPU_MAX_PERCENT] %, clamped at the bounds.
calc_gpu_pct() {
    local temp="$1"
    if (( temp <= GPU_MIN_TEMP )); then
        echo "$GPU_MIN_PERCENT"
    elif (( temp >= GPU_MAX_TEMP )); then
        echo "$GPU_MAX_PERCENT"
    else
        echo $(( GPU_MIN_PERCENT +
            (temp - GPU_MIN_TEMP) *
            (GPU_MAX_PERCENT - GPU_MIN_PERCENT) /
            (GPU_MAX_TEMP - GPU_MIN_TEMP)
        ))
    fi
}

# Rear fan target duty = max(CPU % - REAR_CPU_OFFSET, calculated GPU %).
calc_rear_pct() {
    local cpu_pct="$1" gpu_pct="$2"
    local cpu_adj=$(( cpu_pct - REAR_CPU_OFFSET ))
    (( cpu_adj < 0 )) && cpu_adj=0
    if (( cpu_adj > gpu_pct )); then
        echo "$cpu_adj"
    else
        echo "$gpu_pct"
    fi
}

# Apply shared start/stop hysteresis to a fan's target duty PERCENT,
# updating <active_var> (0 or 1) and <out_pct_var> in place:
#   - stopped -> starts when pct >= FAN_START_PERCENT
#   - running -> stops  when pct <= FAN_STOP_PERCENT (forced to 0%)
apply_hysteresis() {
    local _ah_pct="$1"
    local -n _ah_active="$2" _ah_out_pct="$3"
    if (( _ah_active == 0 )); then
        if (( _ah_pct >= FAN_START_PERCENT )); then
            _ah_active=1
        fi
    else
        if (( _ah_pct <= FAN_STOP_PERCENT )); then
            _ah_active=0
        fi
    fi
    if (( _ah_active == 1 )); then
        _ah_out_pct="$_ah_pct"
    else
        _ah_out_pct=0
    fi
}

# Apply hysteresis and write the resulting PWM value for one fan.
update_fan() {
    local _uf_target_pct="$1" _uf_max_pwm="$2" _uf_pwm_path="$3"
    local _uf_active_var="$4" _uf_duty_var="$5"
    apply_hysteresis "$_uf_target_pct" "$_uf_active_var" "$_uf_duty_var"
    write_pwm "$(pct_to_pwm "${!_uf_duty_var}" "$_uf_max_pwm")" "$_uf_pwm_path"
}

# Fail safe: spin all 3 fans to 100% (capped by each fan's *_MAX_PWM) and
# mark them running so hysteresis drops smoothly once valid readings return.
failsafe_all_fans() {
    local reason="$1"
    intake_active=1
    rear_active=1
    support_active=1
    write_pwm "$(pct_to_pwm 100 "$INTAKE_MAX_PWM")" "$INTAKE_PWM_PATH"
    write_pwm "$(pct_to_pwm 100 "$REAR_MAX_PWM")" "$REAR_PWM_PATH"
    write_pwm "$(pct_to_pwm 100 "$SUPPORT_MAX_PWM")" "$SUPPORT_PWM_PATH"
    echo "$(date '+%Y-%m-%d %H:%M:%S') ${reason} -> 100%"
}

read_rpm() {
    local rpm
    rpm=$(cat "$1" 2>/dev/null)
    if [[ "$rpm" =~ ^[0-9]+$ ]]; then
        echo "$rpm"
    else
        echo 0
    fi
}

# Query all NVIDIA GPUs and print the hottest temperature rounded to whole °C.
# Exit codes: 0 = ok, 1 = nvidia-smi failed or returned nothing, 2 = invalid temp.
read_max_gpu_temp() {
    local temps temp temp_int max_temp=0
    if ! temps=$(nvidia-smi --query-gpu=temperature.gpu \
                            --format=csv,noheader,nounits 2>/dev/null) \
       || [ -z "$temps" ]; then
        return 1
    fi

    while read -r temp; do
        [ -z "$temp" ] && continue
        # Newer nvidia-smi versions report fractional temps (e.g. 35.12).
        # Accept integers and decimals, rounded to whole °C for the integer
        # curve math below. Fail safe if any GPU reports a non-numeric error
        # (e.g. [N/A] or [Unknown Error]) rather than silently skipping it.
        if [[ "$temp" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            LC_ALL=C printf -v temp_int '%.0f' "$temp"
            if (( temp_int > max_temp )); then
                max_temp="$temp_int"
            fi
        else
            return 2
        fi
    done <<< "$temps"

    if (( max_temp == 0 )); then
        return 2
    fi
    echo "$max_temp"
}

main() {
    parse_args "$@"
    init_hwmon

    # Bash gotcha: a trapped signal does NOT kill the script by itself -
    # the trap handler runs and the script continues. So INT/TERM must
    # exit explicitly; the EXIT trap then does the single restore.
    if [ "$DRY_RUN" -eq 0 ]; then
        trap 'exit 0' INT TERM
        trap restore_bios EXIT
    fi

    echo "Using $HWMON_DIR ($(cat "$HWMON_DIR/name"))"
    echo "Using $HWMON_DIR_8792 ($(cat "$HWMON_DIR_8792/name"))"
    echo "PWM: $INTAKE_PWM_PATH (SYS_FAN2/GPU intake) + $REAR_PWM_PATH (SYS_FAN1/rear fan) + $SUPPORT_PWM_PATH (SYS_FAN4/GPU support fan)"
    echo "GPU curve: ${GPU_MIN_PERCENT}-${GPU_MAX_PERCENT}% over ${GPU_MIN_TEMP}-${GPU_MAX_TEMP}°C (rear=max(CPU-${REAR_CPU_OFFSET}%, GPU%))"
    echo "Max PWM (100%): intake=$INTAKE_MAX_PWM rear=$REAR_MAX_PWM support=$SUPPORT_MAX_PWM (of 255)"
    echo "Hysteresis (start/stop %, all fans): ${FAN_START_PERCENT}%/${FAN_STOP_PERCENT}% (stopped -> 0%)"
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "DRY RUN: curve is calculated and logged only, fans stay under BIOS control"
    else
        echo "Ctrl-C hands control back to the BIOS (pwm*_enable=2)"
        enable_manual_mode
    fi

    local max_temp rc cpu_rpm cpu_pct gpu_pct rear_pct
    local intake_duty_pct=0 rear_duty_pct=0 support_duty_pct=0
    local intake_rpm rear_rpm support_rpm

    while true; do
        max_temp=$(read_max_gpu_temp)
        rc=$?
        if (( rc == 1 )); then
            failsafe_all_fans "NVIDIA ERROR"
            sleep "$INTERVAL"
            continue
        elif (( rc != 0 )); then
            failsafe_all_fans "INVALID TEMP"
            sleep "$INTERVAL"
            continue
        fi

        # Estimate current CPU fan duty % from the BIOS-driven CPU_FAN tachometer.
        cpu_rpm=$(read_rpm "$CPU_FAN_RPM_PATH")
        cpu_pct=$(rpm_to_pct "$cpu_rpm" "$CPU_FAN_FULL_RPM")

        gpu_pct=$(calc_gpu_pct "$max_temp")
        rear_pct=$(calc_rear_pct "$cpu_pct" "$gpu_pct")

        update_fan "$gpu_pct"  "$INTAKE_MAX_PWM"  "$INTAKE_PWM_PATH"  intake_active  intake_duty_pct
        update_fan "$gpu_pct"  "$SUPPORT_MAX_PWM" "$SUPPORT_PWM_PATH" support_active support_duty_pct
        update_fan "$rear_pct" "$REAR_MAX_PWM"    "$REAR_PWM_PATH"    rear_active    rear_duty_pct

        # Log with tachometers: pwmN sysfs is stale on this chip, so fan
        # RPM is the only proof the writes above actually reached the fan.
        intake_rpm=$(read_rpm "$INTAKE_RPM_PATH")
        rear_rpm=$(read_rpm "$REAR_RPM_PATH")
        support_rpm=$(read_rpm "$SUPPORT_RPM_PATH")
        echo "$(date '+%Y-%m-%d %H:%M:%S') GPU=${max_temp}°C/${gpu_pct}% INTAKE=${intake_duty_pct}%(${intake_rpm}rpm) CPU=${cpu_rpm}rpm/${cpu_pct}% REAR=${rear_duty_pct}%(${rear_rpm}rpm) SUPPORT=${support_duty_pct}%(${support_rpm}rpm)"

        sleep "$INTERVAL"
    done
}

if [[ "${BASH_SOURCE[0]:-}" == "$0" ]]; then
    main "$@"
fi
