#!/bin/bash
# Backup script for photography to NAS.
#
# Mirrors the listed relative folders from the source volume onto the SMB share
# with rsync (--delete-after) and reports, for every file rsync actually writes
# to the destination, its filename, size and transfer speed.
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
TAIL_PID=""
FAILED=0
TOTAL_CHECKED=0
TOTAL_DELETED=0
TOTAL_WRITTEN=0
TOTAL_WRITTEN_BYTES=0
BACKUPS_RUN=0

# Format a byte count for humans (e.g. "813.4 MB"). LC_ALL=C keeps the decimal
# point a "." regardless of the user's locale, matching the per-file table.
human_bytes() {
    LC_ALL=C awk -v b="${1:-0}" 'BEGIN {
        if (b >= 1073741824)      printf "%.1f GB", b / 1073741824
        else if (b >= 1048576)    printf "%.1f MB", b / 1048576
        else if (b >= 1024)       printf "%.1f KB", b / 1024
        else                      printf "%d B", b
    }'
}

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

    # Kill the log tailer and rsync if still running
    if [ -n "${TAIL_PID}" ] && kill -0 "${TAIL_PID}" 2>/dev/null; then
        kill "${TAIL_PID}" 2>/dev/null || true
        wait "${TAIL_PID}" 2>/dev/null || true
    fi
    TAIL_PID=""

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
        while [ "${attempt}" -lt 5 ]; do
            if diskutil unmount "${MOUNT_POINT}" >/dev/null 2>&1; then
                break
            fi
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

# Report the files rsync wrote to the destination, with size and speed.
#
# openrsync prints itemized records ("%i|%l|%n") and, with --progress, one
# progress line per chunk plus a final line carrying "(xfer#N, ...)" and the
# rate. Every written regular file gets exactly one ">f" record and one
# "(xfer#N)" line, so the Nth ">f" record is xfer#N; the two are joined on N
# (their relative order in the log is not guaranteed, so they are indexed
# rather than read sequentially). A file whose first seven change flags are
# all "+" did not exist on the destination before this run.
#
# Prints a table to stdout and "<count> <bytes> <seconds>" to sumfile.
report_written() {
    local log="$1" sumfile="$2"
    # Progress updates are carriage-return separated; give each its own line.
    LC_ALL=C tr '\r' '\n' < "${log}" | LC_ALL=C awk -v sumfile="${sumfile}" '
    function human(b,   u) {
        if (b >= 1073741824)   { u = "GB"; b /= 1073741824 }
        else if (b >= 1048576) { u = "MB"; b /= 1048576 }
        else if (b >= 1024)    { u = "KB"; b /= 1024 }
        else                   { return sprintf("%d B", b) }
        return sprintf("%.1f %s", b, u)
    }
    function to_secs(t,   p) {
        p = split(t, a, ":")
        if (p == 3) return a[1] * 3600 + a[2] * 60 + a[3]
        if (p == 2) return a[1] * 60 + a[2]
        return 0
    }
    # Left-justify with padding spaces (printf "%-10s" would read a leading "-"
    # in the value as a flag, which matters for the "-" speed placeholder).
    function pad(s, w,   r) {
        r = s
        while (length(r) < w) r = r " "
        return r
    }
    BEGIN { n = 0; total = 0; secs = 0 }
    {
        # ">f" + 9 flag chars + "|" + size + "|" + path (path last: it may contain "|")
        if ($0 ~ /^>f/) {
            n++
            rest = $0; sub(/^[^|]*\|/, "", rest)
            bar  = index(rest, "|")
            size[n] = substr(rest, 1, bar - 1)
            path[n] = substr(rest, bar + 1)
            # "+++++++" = absent on the destination before this run
            isnew[n] = ($0 ~ /^>f\+{7}\|/) ? 1 : 0
            next
        }
        if ($0 ~ /\(xfer#[0-9]+,/) {
            k = $0; sub(/.*\(xfer#/, "", k); sub(/,.*/, "", k)
            rate[k] = ""
            if (match($0, /[0-9.]+[KMG]?B\/s/))
                rate[k] = substr($0, RSTART, RLENGTH)
            elapsed[k] = ""
            if (match($0, /[0-9][0-9]:[0-9][0-9]:[0-9][0-9]/))
                elapsed[k] = substr($0, RSTART, RLENGTH)
        }
    }
    END {
        if (n > 0) {
            printf "  %s%s%s%s\n", pad("SIZE", 10), pad("SPEED", 12), pad("", 5), "FILE"
            for (i = 1; i <= n; i++) {
                total += size[i] + 0
                if (elapsed[i] != "") secs += to_secs(elapsed[i])
                printf "  %s%s%s%s\n", pad(human(size[i] + 0), 10),
                       pad(rate[i] == "" ? "-" : rate[i], 12),
                       pad(isnew[i] ? "new" : "upd", 5), path[i]
            }
        } else {
            printf "  (nothing to transfer; destination already up to date)\n"
        }
        if (secs > 0 && total > 0)
            printf "  %d file(s), %s total, average %s/s\n", n, human(total),
                   human(total / secs)
        else
            printf "  %d file(s), %s total\n", n, human(total)
        printf "%d %d %d\n", n, total, secs > sumfile
        close(sumfile)
    }'
}

backup() {
    local rel="${1%/}"                          # e.g. Z6_2/2026/12
    local src="${SOURCE_VOLUME}/${rel}"
    local dest="${MOUNT_POINT}/${rel}"
    local file_count log sum written bytes secs rsync_status deleted=0 path

    if [ ! -d "${src}" ]; then
        echo "Skipping ${rel}: source ${src} does not exist." >&2
        return 1
    fi

    file_count=$(find "${src}" -type f 2>/dev/null | wc -l | tr -d ' ')
    if [ "${file_count}" -eq 0 ]; then
        echo "Skipping ${rel}: source ${src} contains no files." >&2
        return 1
    fi

    printf '\nBacking up: %s -> %s (%s files)\n' "${src}" "${dest}" "${file_count}"

    log=$(mktemp "${TMPDIR:-/tmp}/nas-rsync.XXXXXX") || {
        echo "Cannot create temp file for rsync log." >&2
        return 1
    }

    # --delete-after: deletions happen only after a successful transfer, so an
    #   interrupted run cannot remove NAS files whose replacements never arrived.
    # --partial: keeps partial files; note /usr/bin/rsync here is openrsync, which
    #   has no delta algorithm, so a retry re-sends whole files instead of resuming.
    # --out-format: itemize every change; %l is the file size (not affected by -h),
    #   %n the path, kept last so paths containing "|" survive parsing.
    # --progress: needed for the per-file rate. LC_ALL=C keeps "2.11MB/s" dot-decimal.
    # stdout+stderr go to the log (openrsync writes progress to stdout, not stderr);
    # with a terminal attached the log is tailed so progress is still visible.
    LC_ALL=C rsync -ah --partial --progress --delete-after \
          --no-owner --no-group --no-perms --timeout=300 \
          --exclude '.DS_Store' --exclude '.Spotlight-V100' \
          --out-format='%i|%l|%n' \
          "${src}/" "${dest}/" > "${log}" 2>&1 &
    RSYNC_PID=$!
    if [ -t 1 ]; then
        tail -n +1 -f "${log}" &
        TAIL_PID=$!
    fi
    wait "${RSYNC_PID}"
    rsync_status=$?
    RSYNC_PID=""
    if [ -n "${TAIL_PID}" ]; then
        kill "${TAIL_PID}" 2>/dev/null || true
        wait "${TAIL_PID}" 2>/dev/null || true
        TAIL_PID=""
    fi

    # Report every path the mirror removed from the NAS, then a count
    while IFS= read -r path; do
        printf 'Deleted: %s/%s\n' "${dest}" "${path}"
        deleted=$((deleted + 1))
    done < <(LC_ALL=C tr '\r' '\n' < "${log}" | sed -n 's/^\*deleting //p')

    # Report every file written to the destination: name, size, speed
    sum=$(mktemp "${TMPDIR:-/tmp}/nas-summary.XXXXXX") || {
        echo "Cannot create temp file for transfer summary." >&2
        rm -f "${log}"
        return 1
    }
    printf '\nFiles written to %s:\n' "${dest}"
    report_written "${log}" "${sum}"
    read -r written bytes secs < "${sum}"
    rm -f "${sum}" "${log}"

    TOTAL_CHECKED=$((TOTAL_CHECKED + file_count))
    TOTAL_DELETED=$((TOTAL_DELETED + deleted))
    TOTAL_WRITTEN=$((TOTAL_WRITTEN + written))
    TOTAL_WRITTEN_BYTES=$((TOTAL_WRITTEN_BYTES + bytes))
    BACKUPS_RUN=$((BACKUPS_RUN + 1))
    printf 'Checked %s file(s), wrote %s file(s), deleted %d file(s).\n' \
        "${file_count}" "${written}" "${deleted}"

    if [ "${rsync_status}" -ne 0 ]; then
        echo "Warning: rsync exited with status ${rsync_status} for ${rel}. Run again to resume." >&2
        return "${rsync_status}"
    fi
    return 0
}

# Run backups (dest paths are relative to the photography share root)
# backup "Contax/2026/" || FAILED=1
# backup "DP2Q/2026/" || FAILED=1

# backup "Z6_2/2026/11/" || FAILED=1
backup "Z6_2/2026/12/" || FAILED=1

if [ "${BACKUPS_RUN}" -gt 1 ]; then
    printf '\nChecked %d file(s), wrote %d file(s) (%s), deleted %d file(s) in total across %d backups.\n' \
        "${TOTAL_CHECKED}" "${TOTAL_WRITTEN}" \
        "$(human_bytes "${TOTAL_WRITTEN_BYTES}")" \
        "${TOTAL_DELETED}" "${BACKUPS_RUN}"
fi
if [ "${FAILED}" -ne 0 ]; then
    printf '\nOne or more backups FAILED.\n' >&2
    exit 1
fi

printf '\nAll backups completed successfully.\n'
