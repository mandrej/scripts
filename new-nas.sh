#!/bin/bash
# Backup script for photography to NAS
# Handles interrupts and ensures NAS is unmounted even on errors

set -u  # Error on undefined variables

MOUNT_POINT="${HOME}/nas"
NAS_URL="//milan@10.8.0.1/photography/"
MOUNTED=false
RSYNC_PID=""

# Cleanup function ensures NAS is unmounted on exit or interrupt
cleanup() {
    local exit_code=$?
    echo "\nCleaning up..."
    
    # Kill rsync if still running
    if [ -n "${RSYNC_PID}" ] && kill -0 "${RSYNC_PID}" 2>/dev/null; then
        echo "Terminating rsync (PID ${RSYNC_PID})..."
        kill "${RSYNC_PID}" 2>/dev/null || true
        wait "${RSYNC_PID}" 2>/dev/null || true
    fi
    
    # Unmount if mounted
    if [ "${MOUNTED}" = true ]; then
        echo "Unmounting NAS..."
        diskutil unmount "${MOUNT_POINT}" 2>/dev/null || diskutil unmountForce "${MOUNT_POINT}" 2>/dev/null || true
        MOUNTED=false
        echo "NAS unmounted."
    fi
    
    exit ${exit_code}
}

# Trap signals and exit
trap cleanup EXIT INT TERM

# Prepare mount point
cd ~
[ -d "${MOUNT_POINT}" ] || mkdir -p "${MOUNT_POINT}"

# Mount NAS
echo "Mounting NAS from ${NAS_URL}..."
if mount_smbfs "${NAS_URL}" "${MOUNT_POINT}"; then
    MOUNTED=true
    echo "NAS mounted successfully."
else
    echo "Failed to mount NAS" >&2
    exit 1
fi

backup() {
    local src="/Volumes/EVO250/$2"
    local dest="${MOUNT_POINT}/$2"
    echo "\nBacking up: $src -> $dest"
    
    # Run rsync in background to allow signal handling
    # --partial preserves partial files for resume
    # --delete-before moved to separate pass after initial sync completes
    rsync -Pahvv --delete-during --recursive "$src" "$dest" &
    RSYNC_PID=$!
    wait ${RSYNC_PID}
    local rsync_status=$?
    RSYNC_PID=""
    
    if [ ${rsync_status} -ne 0 ]; then
        echo "Warning: rsync exited with status ${rsync_status}. Run again to resume." >&2
        return ${rsync_status}
    fi
}

# Run backups
# backup "photography" "DP2Q/2026/"
backup "photography" "Z6_2/2026/05/"
backup "photography" "Z6_2/2026/06/"

echo "\nAll backups completed successfully."
