#!/usr/bin/env bash
# =============================================================================
# laptop-backup-check.sh — freshness gate for all laptop backup triggers.
#
# Both the login timer and the resume watcher call this instead of the backup
# directly, so a wake event shortly after a completed backup doesn't produce
# a duplicate upload. Manual runs should still call laptop-backup.sh directly.
# =============================================================================
set -uo pipefail

export TZ="${TZ:-America/Denver}"

HOME_DIR="/home/arrrghhh"
WORK_DIR="/tmp/opencode/laptop-backup"
BACKUP_SCRIPT="${HOME_DIR}/Documents/Source/Scripts/Backups/laptop-backup.sh"
LAST_SUCCESS="${WORK_DIR}/.last-success"
LOG_FILE="${WORK_DIR}/backup_check.log"
MIN_INTERVAL_HOURS=12

mkdir -p "$WORK_DIR"
now="$(date +%s)"

if [ -f "$LAST_SUCCESS" ]; then
    last="$(cat "$LAST_SUCCESS" 2>/dev/null || echo 0)"
    age_hours=$(( (now - last) / 3600 ))
    if [ "$age_hours" -lt "$MIN_INTERVAL_HOURS" ]; then
        printf '%s - skip: last successful backup %sh ago (minimum %sh)\n' \
            "$(date '+%F %T')" "$age_hours" "$MIN_INTERVAL_HOURS" >>"$LOG_FILE"
        exit 0
    fi
fi

printf '%s - triggering backup\n' "$(date '+%F %T')" >>"$LOG_FILE"
exec bash "$BACKUP_SCRIPT"
