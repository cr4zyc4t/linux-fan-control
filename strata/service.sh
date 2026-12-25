#!/bin/sh
# Usage: service.sh [systemctl command] [qfn|muse|comfy]
# The second argument picks which service to control:
#   qfn   toanvq-strata-q4kxl.service, Qwen3.8-Flash-Next, needs both GPUs (the default)
#   muse  toanvq-llama-muse.service, GPU 0 only
#   comfy toanvq-comfyui.service, GPU 1 only
# GPU conflicts: qfn cannot run alongside anything else. muse on GPU 0 and
# comfy on GPU 1 do not conflict, so they may run together.
# start and restart stop the conflicting services first.
# With no second argument, `stop` stops all three and `restart` restarts
# whichever ones are running.
QFN_SERVICE=toanvq-strata-q4kxl.service
MUSE_SERVICE=toanvq-llama-muse.service
COMFY_SERVICE=toanvq-comfyui.service
ALL_SERVICES="$QFN_SERVICE $MUSE_SERVICE $COMFY_SERVICE"

if [ -n "${2:-}" ]; then
    case "$2" in
        qfn)
            SERVICE=$QFN_SERVICE
            # Needs both GPUs, so it clashes with the other two services.
            CONFLICTS="$MUSE_SERVICE $COMFY_SERVICE"
            ;;
        muse)
            SERVICE=$MUSE_SERVICE
            # GPU 0 only, so comfy on GPU 1 may keep running.
            CONFLICTS="$QFN_SERVICE"
            ;;
        comfy)
            SERVICE=$COMFY_SERVICE
            # GPU 1 only, so muse on GPU 0 may keep running.
            CONFLICTS="$QFN_SERVICE"
            ;;
        *)
            echo "Unknown service '$2'. Use 'qfn', 'muse' or 'comfy'." >&2
            exit 2
            ;;
    esac
elif [ "${1:-}" != "restart" ] && [ "${1:-}" != "stop" ]; then
    # No service named: start and pass-through commands default to qfn.
    SERVICE=$QFN_SERVICE
    CONFLICTS="$MUSE_SERVICE $COMFY_SERVICE"
fi

stop_conflicts() {
    for unit in $CONFLICTS; do
        if systemctl is-active --quiet "$unit"; then
            sudo systemctl stop "$unit"
        fi
    done
}

follow_logs() {
    journal_args=""
    for unit in "$@"; do
        journal_args="$journal_args -u $unit"
    done
    # shellcheck disable=SC2086
    journalctl $journal_args -f
}

case "${1:-}" in
    ""|start)
        # Free the GPUs the model needs before starting it, then follow its logs.
        stop_conflicts
        sudo systemctl start "$SERVICE" && follow_logs "$SERVICE"
        ;;
    restart)
        if [ -n "${2:-}" ]; then
            # A restart needs the GPUs too, so clear the conflicts first.
            stop_conflicts
            sudo systemctl restart "$SERVICE" && follow_logs "$SERVICE"
        else
            # No service named: restart whichever ones are currently running.
            running=""
            for unit in $ALL_SERVICES; do
                if systemctl is-active --quiet "$unit"; then
                    running="$running $unit"
                fi
            done
            if [ -z "$running" ]; then
                echo "No service is running."
                exit 0
            fi
            case " $running " in
                *" $QFN_SERVICE "*)
                    # qfn owns both GPUs, so stop anything else that is running first.
                    for unit in $MUSE_SERVICE $COMFY_SERVICE; do
                        if systemctl is-active --quiet "$unit"; then
                            sudo systemctl stop "$unit"
                        fi
                    done
                    sudo systemctl restart "$QFN_SERVICE" && follow_logs "$QFN_SERVICE"
                    ;;
                *)
                    # muse and comfy use different GPUs, so they can restart together.
                    # shellcheck disable=SC2086
                    sudo systemctl restart $running && follow_logs $running
                    ;;
            esac
        fi
        ;;
    stop)
        if [ -n "${2:-}" ]; then
            sudo systemctl stop "$SERVICE"
        else
            # Stopping an inactive unit is not an error, so all three are safe to stop.
            sudo systemctl stop "$QFN_SERVICE" "$MUSE_SERVICE" "$COMFY_SERVICE"
        fi
        ;;
    *)
        # Pass the command straight through: service.sh status -> systemctl status <service>
        exec sudo systemctl "$1" "$SERVICE"
        ;;
esac
