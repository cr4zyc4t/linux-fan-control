#!/usr/bin/env bash
set -euo pipefail

SHARE="${SHARE:-//192.168.196.199/PUBLIC}"
MOUNT_POINT="${MOUNT_POINT:-/mnt/public}"
SMB_USER="${SMB_USER:-toanvq}"
CREDS_FILE="${CREDS_FILE:-$HOME/.smb-public.creds}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [mount|umount|status]

Mount or unmount the SMB share on demand.

Commands:
  mount    Mount ${SHARE} to ${MOUNT_POINT} (default)
  umount   Unmount ${MOUNT_POINT}
  status   Show current mount status

Environment overrides:
  SHARE        SMB share path (default: ${SHARE})
  MOUNT_POINT  Local mount directory (default: ${MOUNT_POINT})
  SMB_USER     SMB username (default: ${SMB_USER})
  CREDS_FILE   Optional credentials file (default: ${CREDS_FILE})
EOF
}

do_mount() {
    if ! command -v mount.cifs >/dev/null 2>&1; then
        echo "Error: mount.cifs not found. Install cifs-utils first." >&2
        exit 1
    fi

    if mountpoint -q "$MOUNT_POINT"; then
        echo "Already mounted at $MOUNT_POINT"
        exit 0
    fi

    sudo mkdir -p "$MOUNT_POINT"

    local opts="uid=$(id -u),gid=$(id -g)"
    if [[ -f "$CREDS_FILE" ]]; then
        opts="credentials=${CREDS_FILE},${opts}"
    else
        opts="username=${SMB_USER},${opts}"
    fi

    echo "Mounting ${SHARE} -> ${MOUNT_POINT}..."
    sudo mount -t cifs "$SHARE" "$MOUNT_POINT" -o "$opts"
    echo "Mounted at ${MOUNT_POINT}"
}

do_umount() {
    if ! mountpoint -q "$MOUNT_POINT"; then
        echo "Not mounted at $MOUNT_POINT"
        exit 0
    fi

    echo "Unmounting ${MOUNT_POINT}..."
    sudo umount "$MOUNT_POINT"
    echo "Unmounted ${MOUNT_POINT}"
}

do_status() {
    if mountpoint -q "$MOUNT_POINT"; then
        echo "Mounted:"
        findmnt "$MOUNT_POINT"
    else
        echo "Not mounted (${MOUNT_POINT})"
    fi
}

case "${1:-mount}" in
    mount)
        do_mount
        ;;
    umount|unmount)
        do_umount
        ;;
    status)
        do_status
        ;;
    -h|--help|help)
        usage
        ;;
    *)
        echo "Unknown command: $1" >&2
        usage >&2
        exit 1
        ;;
esac
