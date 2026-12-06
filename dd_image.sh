#!/bin/bash
# Usage: dd_image.sh                      weekly disk image + image retention
#        dd_image.sh --retention-dry-run  mount, list what retention would delete, unmount

RETENTION_DRY_RUN=false
case "${1:-}" in
    "") ;;
    --retention-dry-run) RETENTION_DRY_RUN=true ;;
    *) echo "Unknown option: $1"; exit 2 ;;
esac

# Lock file for preventing parallel execution
exec 200>/var/lock/dd_image.lock
flock -n 200 || { echo "Backup already running"; exit 1; }

# Load configuration file
CONFIG_FILE="/etc/dd_image/config.sh"
[ ! -f "$CONFIG_FILE" ] && { echo "Config file not found: $CONFIG_FILE"; exit 1; }
source "$CONFIG_FILE"

# Generate backup filename
CURRENT_DATE=$(date +"%Y-%m-%d-%H-%M")
BACKUP_FILENAME="image-$CURRENT_DATE.img.zst"  # Generate backup filename
LOGFILE="$LOG_DIR/image-$CURRENT_DATE.log"    # Generate log filename
[ "$RETENTION_DRY_RUN" = true ] && LOGFILE="$LOG_DIR/retention-dry-run-$CURRENT_DATE.log"

# Create log directory and remove old logs
mkdir -p "$LOG_DIR"
find "$LOG_DIR" -name "image-*.log" -mtime +$RETENTION_DAYS -delete 2>/dev/null || true
exec > >(tee "$LOGFILE") 2>&1

# Check if script is running as root
[[ $EUID -ne 0 ]] && { echo "Run as root"; exit 1; }

# Email notification function
email() {
    local subject="$1"  # Subject of the email with SUCCESS OR FAILED
    local status="$2"   # SUCCESS or ERROR

    if [ "$EMAIL_NOTIFICATIONS" = "true" ] && [ -n "$EMAIL_RECIPIENT" ]; then
        echo "Sending email notification to $EMAIL_RECIPIENT..."
        {
            echo "$subject"
            echo "============================="
            echo ""
            echo "Status: $status"
            echo "Time: $(date)"
            echo "Host: $(hostname)"
            echo ""
            echo "Backup file: $BACKUP_FILENAME"
            echo ""
            echo "Details:"
            echo "- Device: $DISK_DEVICE"
            if [ -f "$MOUNT_DIR/$BACKUP_FILENAME" ]; then
                BACKUP_SIZE=$(ls -lh "$MOUNT_DIR/$BACKUP_FILENAME" 2>/dev/null | awk '{print $5}')
                echo "- Backup size: ${BACKUP_SIZE:-unknown}"
            else
                echo "- Backup size: file not found"
            fi
            echo "- Remote location: $REMOTE_USER@$REMOTE_HOST:$REMOTE_PATH/"
            echo ""
            echo "Log file: $LOGFILE"
        } | mail -r "$EMAIL_FROM" -s "$subject" "$EMAIL_RECIPIENT" 2>/dev/null || \
            echo "Warning: Failed to send email notification"
    fi
}

# Reason for a failure, shown in the log and the mail subject
FAIL_REASON=""

# Cleanup function: runs once, on EXIT; the exit status decides SUCCESS/FAILED
cleanup() {
    local rc=$?
    trap - EXIT
    if [ "$RETENTION_DRY_RUN" = true ]; then
        fusermount -u "$MOUNT_DIR" 2>/dev/null || true
        exit "$rc"
    fi
    if [ "$rc" -ne 0 ]; then
        echo "Error: $BACKUP_FILENAME (exit $rc${FAIL_REASON:+, $FAIL_REASON})"

        # Remove a partial image only from the mounted Storage Box
        if mountpoint -q "$MOUNT_DIR"; then
            rm -f "$MOUNT_DIR/$BACKUP_FILENAME" 2>/dev/null
        fi
        email "DD Image Backup FAILED${FAIL_REASON:+ ($FAIL_REASON)}" "ERROR (exit $rc)"
    else
        echo "Success: $BACKUP_FILENAME"

        email "DD Image Backup SUCCESS" "SUCCESS"
    fi
    fusermount -u "$MOUNT_DIR" 2>/dev/null || true
    exit "$rc"
}

# Image retention: keep every image of the last KEEP_RECENT_DAYS days (default 92);
# of older images keep only the first image of each calendar month. The date is
# taken from the file name image-YYYY-MM-DD-HH-MM.img.zst; other files are ignored.
# Prints one line per image: KEEP|DELETE <name> <date> <bytes> <reason>
retention_plan() {
    local cutoff last_month="" name size d m
    cutoff=$(date -d "-${KEEP_RECENT_DAYS:-92} days" +%F) || return 1
    find "$MOUNT_DIR" -maxdepth 1 -type f -name 'image-*.img.zst' -printf '%f %s\n' | sort |
    while read -r name size; do
        [[ "$name" =~ ^image-([0-9]{4})-([0-9]{2})-([0-9]{2})-[0-9]{2}-[0-9]{2}\.img\.zst$ ]] || continue
        d="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}"
        m="${d:0:7}"
        if [ "$m" != "$last_month" ]; then
            last_month="$m"
            echo "KEEP $name $d $size first-of-month"
        elif [ "$name" = "$BACKUP_FILENAME" ] || [[ ! "$d" < "$cutoff" ]]; then
            echo "KEEP $name $d $size recent"
        else
            echo "DELETE $name $d $size"
        fi
    done
}

# apply_retention dry-run|delete
apply_retention() {
    local mode="$1" plan action name d size reason n=0 total=0
    mountpoint -q "$MOUNT_DIR" || { echo "Retention skipped: Storage Box not mounted"; return 1; }
    plan=$(retention_plan) || { echo "Retention skipped: could not build the list"; return 1; }
    echo "Retention ($mode): keep all images since $(date -d "-${KEEP_RECENT_DAYS:-92} days" +%F), older ones: first image of each month"
    while read -r action name d size reason; do
        [ -n "$name" ] || continue
        if [ "$action" = KEEP ]; then
            [ "$mode" = dry-run ] && printf 'Keep:   %s  %s  %7.1f GB  (%s)\n' "$name" "$d" "$(awk "BEGIN{print $size/1e9}")" "$reason"
            continue
        fi
        n=$((n + 1)); total=$((total + size))
        if [ "$mode" = delete ]; then
            if rm -f -- "$MOUNT_DIR/$name"; then
                echo "Deleted: $name"
            else
                echo "Warning: could not delete $name"
            fi
        else
            printf 'Delete: %s  %s  %7.1f GB\n' "$name" "$d" "$(awk "BEGIN{print $size/1e9}")"
        fi
    done <<< "$plan"
    printf 'Retention (%s): %d images, %.2f TB\n' "$mode" "$n" "$(awk "BEGIN{print $total/1e12}")"
}

# Check if disk device exists
[ ! -b "$DISK_DEVICE" ] && { echo "Device not found: $DISK_DEVICE"; exit 1; }

# Mount remote directory
mkdir -p "$MOUNT_DIR"
sshfs "$REMOTE_USER@$REMOTE_HOST:$REMOTE_PATH" "$MOUNT_DIR" -o cache=yes,cache_timeout=1,reconnect,ServerAliveInterval=15

# Cleanup on exit; signals exit with their conventional status so EXIT runs once
trap 'cleanup' EXIT
trap 'FAIL_REASON="interrupted"; exit 130' INT
trap 'FAIL_REASON="terminated"; exit 143' TERM

# The image must go to the Storage Box, never to the local disk
if ! mountpoint -q "$MOUNT_DIR" || [ "$(findmnt -n -o FSTYPE --target "$MOUNT_DIR")" != "fuse.sshfs" ]; then
    FAIL_REASON="Storage Box not mounted at $MOUNT_DIR"
    echo "Error: $FAIL_REASON"
    exit 1
fi

# Dry run: list what retention would delete, then stop (no zero-fill, no dd, no mail)
if [ "$RETENTION_DRY_RUN" = true ]; then
    apply_retention dry-run
    exit $?
fi

# Zero free space with dd if within first SCRIPT_INTERVAL_DAYS of the month
if [ "${ZERO_FILL}" = "true" ]; then
    day_of_month=$(date +%d | sed 's/^0*//')
    if [ "$day_of_month" -le "$SCRIPT_INTERVAL_DAYS" ]; then
        echo "Zeroing free space (monthly, within first $SCRIPT_INTERVAL_DAYS days)..."
        FILLFILE="/zero.fill"
        RESERVE_GB="${ZERO_FILL_RESERVE_GB:-20}"
        # Free space for non-root users, in MiB; leave RESERVE_GB untouched
        avail_mb=$(df --output=avail -BM / | tail -1 | tr -dc 0-9)
        fill_mb=$(( avail_mb - RESERVE_GB * 1024 ))
        if [ "$fill_mb" -gt 0 ]; then
            # On abort: remove the fill file, then run the normal cleanup with the original exit code
            trap 'rc=$?; rm -f "$FILLFILE"; (exit $rc); cleanup' EXIT
            dd if=/dev/zero of="$FILLFILE" bs=1M count="$fill_mb" status=progress || true
            sync
            rm -f "$FILLFILE"
            trap 'cleanup' EXIT
            echo "Zeroing complete: ${fill_mb} MiB written, ${RESERVE_GB} GiB left free."
        else
            echo "Zeroing skipped: only ${avail_mb} MiB free (reserve ${RESERVE_GB} GiB)."
        fi
    fi
fi

# Sync filesystem to ensure data consistency
sync

# Start backup process
start_time=$(date +%s)
set -o pipefail
dd if="$DISK_DEVICE" bs=128M status=progress | mbuffer -m 1G -q | zstd -T3 -3 > "$MOUNT_DIR/$BACKUP_FILENAME"
pipe_status=("${PIPESTATUS[@]}")
set +o pipefail
duration=$(($(date +%s) - start_time))
size=$(ls -lh "$MOUNT_DIR/$BACKUP_FILENAME" 2>/dev/null | awk '{print $5}')
echo "zstd: ${size:-0} in ${duration}s"

# Success only if every part of the pipeline exited 0
if [ "${pipe_status[0]}" -ne 0 ] || [ "${pipe_status[1]}" -ne 0 ] || [ "${pipe_status[2]}" -ne 0 ]; then
    FAIL_REASON="dd=${pipe_status[0]} mbuffer=${pipe_status[1]} zstd=${pipe_status[2]}"
    echo "Error: pipeline failed: $FAIL_REASON"
    exit 1
fi

# Retention only after a successful image; its errors never fail the backup
apply_retention delete || echo "Warning: retention did not run"
exit 0
