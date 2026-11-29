#!/usr/bin/env bash
# =============================================================================
# laptop-backup-resume.sh — run the backup check when the system wakes.
#
# logind emits PrepareForSleep(true) before suspend and PrepareForSleep(false)
# on resume. `gdbus monitor` sees that signal on the system bus without root,
# so this can run as a plain user systemd service.
# =============================================================================
set -uo pipefail

export TZ="${TZ:-America/Denver}"

HOME_DIR="/home/arrrghhh"
WORK_DIR="/tmp/opencode/laptop-backup"
CHECK_SCRIPT="${HOME_DIR}/Documents/Source/Scripts/Backups/laptop-backup-check.sh"
LOG_FILE="${WORK_DIR}/resume.log"

mkdir -p "$WORK_DIR"

gdbus monitor --system --dest org.freedesktop.login1 \
    --object-path /org/freedesktop/login1 2>>"$LOG_FILE" |
while IFS= read -r line; do
    case "$line" in
        *org.freedesktop.login1.Manager.PrepareForSleep*false*)
            printf '%s - resume detected\n' "$(date '+%F %T')" >>"$LOG_FILE"
            # Give networking a moment to come back before uploading.
            sleep 15
            bash "$CHECK_SCRIPT" >>"$LOG_FILE" 2>&1
            ;;
    esac
done
