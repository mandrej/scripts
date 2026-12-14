#!/bin/bash
# Backup script for photography to NAS.
#
# Mirrors the listed relative folders from the source volume onto the SMB share
# with rsync. rsync's own verbose output is the report: every file it writes and
# every deletion it makes is printed as it happens, followed by its byte summary.
# Handles interrupts and guarantees the NAS is unmounted even on errors.
#
# Optional environment overrides (testing, or copying to a local disk instead):
#   NAS_DEST_DIR    use this directory as the destination; skips mount/unmount
#   NAS_SOURCE_DIR  source tree root           (default: /Volumes/EVO250)
#   NAS_URL         SMB URL to mount           (default: //milan@10.8.0.1/photography/)

set -u  # Error on undefined variables

MOUNT_POINT="${HOME}/nas"
NAS_URL="${NAS_URL:-//milan@10.8.0.1/photography/}"
SOURCE_VOLUME="${NAS_SOURCE_DIR:-/Volumes/EVO250}"
# When a destination is supplied, it is already mounted: never unmount it.
if [ -n "${NAS_DEST_DIR:-}" ]; then
    MOUNT_POINT="${NAS_DEST_DIR}"
    SKIP_MOUNT=true
else
    SKIP_MOUNT=false
fi

MOUNTED=false
RSYNC_PID=""
FAILED=0

# Signal a process and everything it spawned, children first.
#
# macOS has no setsid(1), so rsync cannot be put in its own process group and
# killed with a single negative-PID signal. Killing only the rsync PID would
# orphan the helper processes it forks (over SMB it keeps one for the transfer),
# leaving them writing to the NAS while cleanup() unmounts it. Walk the tree
# with pgrep -P and signal deepest-first instead.
kill_tree() {
    local pid="$1" sig="${2:-TERM}" child
    for child in $(pgrep -P "${pid}" 2>/dev/null); do
        kill_tree "${child}" "${sig}"
    done
    kill "-${sig}" "${pid}" 2>/dev/null || true
}

# Cleanup function ensures NAS is unmounted on exit or interrupt
cleanup() {
    local exit_code=$?          # capture first: everything below overwrites $?
    trap - EXIT INT TERM        # run once, even when a signal triggered us
    printf '\nCleaning up...\n'

    # Stop rsync if still running
    if [ -n "${RSYNC_PID}" ] && kill -0 "${RSYNC_PID}" 2>/dev/null; then
        echo "Terminating rsync (PID ${RSYNC_PID})..."
        kill_tree "${RSYNC_PID}" TERM
        local waited=0
        while kill -0 "${RSYNC_PID}" 2>/dev/null && [ "${waited}" -lt 10 ]; do
            sleep 1
            waited=$((waited + 1))
        done
        if kill -0 "${RSYNC_PID}" 2>/dev/null; then
            echo "rsync did not stop; killing forcefully." >&2
            kill_tree "${RSYNC_PID}" KILL
        fi
        wait "${RSYNC_PID}" 2>/dev/null || true
    fi
    RSYNC_PID=""

    # Unmount if mounted; force only as a last resort
    if [ "${MOUNTED}" = true ]; then
        echo "Unmounting NAS..."
        local attempt=0
        while [ "${attempt}" -lt 5 ] && ! diskutil unmount "${MOUNT_POINT}" >/dev/null 2>&1; do
            attempt=$((attempt + 1))
            sleep 2
        done
        if mount | grep -qF " on ${MOUNT_POINT} "; then
            echo "Warning: ${MOUNT_POINT} still busy; force unmounting." >&2
            diskutil unmountForce "${MOUNT_POINT}" >/dev/null 2>&1 || true
        fi
        MOUNTED=false
        echo "NAS unmounted."
    fi

    exit "${exit_code}"
}

# Traps: cleanup runs from EXIT only; signals exit with their conventional code
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Source volume must be present before we mount anything or delete anything
if [ ! -d "${SOURCE_VOLUME}" ]; then
    echo "Source volume ${SOURCE_VOLUME} is not mounted." >&2
    exit 1
fi

# Prepare mount point
mkdir -p "${MOUNT_POINT}" || { echo "Cannot create ${MOUNT_POINT}" >&2; exit 1; }

if [ "${SKIP_MOUNT}" = true ]; then
    echo "Using destination ${MOUNT_POINT} as given (no mount)."
elif mount | grep -qF " on ${MOUNT_POINT} "; then
    # Reuse a mount left behind by a previous interrupted run
    echo "NAS already mounted at ${MOUNT_POINT}."
    MOUNTED=true
else
    echo "Mounting NAS from ${NAS_URL}..."
    if mount_smbfs "${NAS_URL}" "${MOUNT_POINT}"; then
        MOUNTED=true
        echo "NAS mounted successfully."
    else
        echo "Failed to mount NAS" >&2
        exit 1
    fi
fi

backup() {
    local rel="${1%/}"                          # e.g. Z6_2/2026/12
    local src="${SOURCE_VOLUME}/${rel}"
    local dest="${MOUNT_POINT}/${rel}"
    local status

    if [ ! -d "${src}" ]; then
        echo "Skipping ${rel}: source ${src} does not exist." >&2
        return 1
    fi
    # An empty source would let --delete-after wipe the destination: refuse.
    if [ -z "$(find "${src}" -type f -print -quit 2>/dev/null)" ]; then
        echo "Skipping ${rel}: source ${src} contains no files." >&2
        return 1
    fi

    printf '\nBacking up: %s -> %s\n\n' "${src}" "${dest}"

    # -v: rsync prints every file it writes and every deletion it makes, plus a
    #   final byte summary; that output is the whole report.
    # --delete-after: deletions happen only after a successful transfer, so an
    #   interrupted run cannot remove NAS files whose replacements never arrived.
    # --partial: keeps partial files; note /usr/bin/rsync here is openrsync, which
    #   has no delta algorithm, so a retry re-sends whole files instead of resuming.
    # Runs in the background so cleanup() can stop it on interrupt.
    LC_ALL=C rsync -avh --partial --delete-after --timeout=300 \
          --no-owner --no-group --no-perms \
          --exclude '.DS_Store' --exclude '.Spotlight-V100' \
          "${src}/" "${dest}/" &
    RSYNC_PID=$!
    wait "${RSYNC_PID}"
    status=$?
    RSYNC_PID=""

    if [ "${status}" -ne 0 ]; then
        echo "Warning: rsync exited with status ${status} for ${rel}. Run again to resume." >&2
    fi
    return "${status}"
}

# Run backups (dest paths are relative to the photography share root)
# backup "Contax/2026/" || FAILED=1
# backup "DP2Q/2026/" || FAILED=1

# backup "Z6_2/2026/11/" || FAILED=1
backup "Z6_2/2026/12/" || FAILED=1

if [ "${FAILED}" -ne 0 ]; then
    printf '\nOne or more backups FAILED.\n' >&2
    exit 1
fi

printf '\nAll backups completed successfully.\n'
