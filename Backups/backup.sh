#!/usr/bin/env bash
# =============================================================================
# backup.sh v2 — Multi-tier node backup: local HDD + GDrive GFS rotation.
#
#   Daily x7  |  Weekly x4 (Sunday)  |  Monthly x12 (1st)
#
# Run once per day (systemd timer). Weekly/monthly promotion is decided from
# the current date, so the schedule is simply "daily".
#
# IMPORTANT: the GDrive tiers live in SIBLING folders (…/daily, …/weekly,
# …/monthly), never nested. `rclone delete` recurses by default, so a daily
# prune over a parent folder that contains weekly/monthly subfolders would
# delete those tiers too (the v1 bug). All prunes also use `--max-depth 1`
# so a prune can never reach outside its own folder.
#
# See README.md in this directory for deployment.
# =============================================================================
set -uo pipefail

# ---------------------------------------------------------------------------
# Configuration (edit me)
# ---------------------------------------------------------------------------
NODE="$(hostname)"

LOCAL_TEMP="/var/tmp/backups_local"
LOG_DIR="/var/log/backup_logs"
LOCK_FILE="/var/run/backup_${NODE}.lock"
LOG_RUN_USER="arrrghhh"

# This script runs as root (backup.service: User=root). rclone rewrites its
# config in place whenever it refreshes the OAuth token, and the file is then
# owned by the calling user. Pointing root's rclone at the user's config would
# flip that file to root:600 and break the unprivileged rclone-gdrive mount.
# Keep a separate root-owned copy so the two never fight over ownership.
RCLONE_CONF="/root/.config/rclone/rclone.conf"
RCLONE_REMOTE="gdrive"

PRIMARY_BASE="/media/backup/Backups/UbuntuServer"
PRIMARY_HDD="${PRIMARY_BASE}/${NODE}"
CROSS_PATH="${PRIMARY_BASE}/cross_backups"

HA_BACKUP_DIR="/home/${LOG_RUN_USER}/.homeassistant/backups"

# Dawarich containers (summitserver only in practice; the containers section
# below is guarded by [ -d ... ] checks, so other nodes skip it). Per
# https://dawarich.app/docs/self-hosting/maintenance/backup-and-restore :
# pg_dumpall for the database (never a copy of its live files), tar of the
# storage/public/redis folders while app+redis are stopped.
CONTAINER_DIR="/home/${LOG_RUN_USER}/.dawarich"
CONTAINER_COMPOSE_DIR="/home/${LOG_RUN_USER}/Scripts/docker/SummitHouse"
CONTAINER_DB_CONTAINER="dawarich_db"
CONTAINER_STAGE_DIR="${LOCAL_TEMP}/dawarich_stage"

# Main archive compression: gzip (.tgz) | xz (.txz) | zstd (.tzst).
# xz is the default: same data as gzip but ~22 MB instead of ~37 MB.
COMPRESS="xz"

# GFS tiers — SIBLINGS under one node folder. Do not nest these.
GDRIVE_ROOT="${RCLONE_REMOTE}:Backups/ubuntu_backup/Rolling/${NODE}"
GDRIVE_DAILY="${GDRIVE_ROOT}/daily"
GDRIVE_WEEKLY="${GDRIVE_ROOT}/weekly"
GDRIVE_MONTHLY="${GDRIVE_ROOT}/monthly"
GDRIVE_HA_DAILY="${GDRIVE_ROOT}/HA/daily"
GDRIVE_HA_WEEKLY="${GDRIVE_ROOT}/HA/weekly"
GDRIVE_HA_MONTHLY="${GDRIVE_ROOT}/HA/monthly"
# Dawarich tier is intentionally daily-only (short retention: see the
# containers section below) — no weekly/monthly promotion for this data,
# and no daily subfolder.
GDRIVE_DAWARICH="${GDRIVE_ROOT}/dawarich"
# Legacy tier from the brief "containers" naming; pruned (RET_DAILY) so
# pre-rename archives age out automatically. Harmless once empty/missing.
GDRIVE_DAWARICH_LEGACY="${GDRIVE_ROOT}/containers/daily"

# Retention windows. Ages apply to the *contents* of each tier folder and map
# to Daily x7 / Weekly x4 / Monthly x12. Age-based (not count-based) pruning
# is tolerant of missed runs.
RET_DAILY="7d"
RET_WEEKLY="28d"
RET_MONTHLY="365d"
RET_LOCAL=7     # days, local HDD
RET_CROSS=14    # days, incoming cross-backups

# Failure-alert recipient. Empty = disabled.
ALERT_TO=""

# SSH aliases of the other backup nodes (defined in /root/.ssh/config).
NODES=(summitserver nas)

# Directories to back up. The archive is created with `tar -C /`, so these
# are the top-level path components stored in the archive.
#
# NOTE: /root and /var/lib/samba hold secrets (root's SSH keys + rclone OAuth
# token, and the Samba passdb/secrets). The archive already contains
# /etc/shadow, SSH host keys and app .env files, so this is the same class of
# exposure — but every copy (local HDD, GDrive, cross-backups) is unencrypted.
SOURCES=(
    "/home"
    "/etc"
    "/root"
    "/usr/local/bin"
    "/var/lib/samba"
    "/var/spool/cron"
)

# Single source of truth for exclude patterns. Patterns starting with '*'
# are used verbatim by tar; all others get a leading '*/' prefix so they match
# at any depth. rsync always uses the plain pattern as-is.
EXCLUDE_PATTERNS=(
    "backups_local"                         # Stops recursive backup loop
    ".homeassistant"                        # Backed up separately via HA section
    ".dawarich"                             # Dawarich containers, backed up separately below (photon_data/watched intentionally excluded there too)
    ".medusa/Logs"                          # Medusa log history
    ".medusa/cache*"                        # Medusa cache/WAL files
    ".deluge/config/supervisord.log*"       # Deluge log rotation
    ".deluge/supervisord.log*"              # Deluge log rotation
    ".deluge/config/deluged.log*"           # Deluge daemon logs
    ".deluge/config/deluge-web.log*"        # Deluge web UI logs
    ".deluge/config/plugin_cache"           # Deluge extracted plugin cache
    ".git"                                  # Large .git objects
    "pihole-FTL.db"                         # Large Pi-hole database
    "listsCache"                            # Pi-hole blocklist cache (regeneratable)
    "gravity_backups"                       # Pi-hole gravity DB backups (regeneratable)
    ".sabnzbd/Downloads"                    # Active download data
    ".sabnzbd/logs"                         # SABnzbd log history
    ".sabnzbd/*/logs"                       # SABnzbd nested logs
    ".sonarr/logs"                          # Sonarr runtime logs
    ".sonarr/logs.db"                       # Sonarr log database
    ".sonarr/MediaCover"                    # Sonarr artwork cache (regeneratable)
    ".sonarr/Backups"                       # Sonarr's own DB snapshots (DB already backed up)
    ".radarr/logs"                          # Radarr runtime logs
    ".radarr/logs.db"                       # Radarr log database
    ".radarr/MediaCover"                    # Radarr artwork cache (regeneratable)
    ".radarr/Backups"                       # Radarr's own DB snapshots (DB already backed up)
    ".prowlarr/logs"                        # Prowlarr runtime logs
    ".prowlarr/logs.db"                     # Prowlarr log database
    ".prowlarr/Backups"                     # Prowlarr's own DB snapshots (DB already backed up)
    "Multi-Report/*.pdf"                    # Upstream docs, tracked in the project's git
    "Multi-Report/*.docx"                   # Upstream docs, tracked in the project's git
    "Multi-Report/*.pptx"                   # Upstream docs, tracked in the project's git
    "Multi-Report/*.PNG"                    # Upstream screenshot, tracked in the project's git
    "Multi-Report-fork/*.pdf"               # Upstream docs, tracked in the project's git
    "Multi-Report-fork/*.tar.gz"            # Upstream bundled binaries, tracked in its git
    "Multi_Report_User_Guide.pdf"           # Stray copy of upstream doc
    "Multi_Report_Quick_Start_Guide.pdf"    # Stray copy of upstream doc
    ".nginxproxmgr/logs"                    # Nginx Proxy Manager logs
    ".nginxproxmgr.pre-migrate-20261029"    # Stale NPM pre-migration copy
    ".cache"                                # General app caches
    ".vscode-server"                        # VS Code binaries/extensions
    "Dropbox"                               # Cloud-synced data
    ".plex"                                 # Plex metadata
    ".scrypted"                             # NVR/camera caches
    ".frigate/model_cache"                  # Frigate AI model caches
    ".frigate/logs"                         # Frigate runtime log history
    "dns_monitor.log"                       # Ad-hoc DNS monitor log
    "dns_verbose.log"                       # Ad-hoc DNS verbose log
    "gateway_monitor.log"                   # Ad-hoc gateway monitor log
    "*.db-wal"                              # SQLite WAL files
    "*.db-shm"                              # SQLite shared memory files
    "*.js.map"                              # JS source maps
)

# ---------------------------------------------------------------------------
# Derived values
# ---------------------------------------------------------------------------
START_TIME="$(date +%s)"
DATE="$(date +%Y-%m-%d)"
DOW="$(date +%u)"     # 1=Mon ... 7=Sun
DOM="$(date +%d)"     # zero-padded day of month
IS_WEEKLY=0
IS_MONTHLY=0
[ "$DOW" = "7" ]  && IS_WEEKLY=1
[ "$DOM" = "01" ] && IS_MONTHLY=1

case "$COMPRESS" in
    gzip) ARCHIVE_EXT="tgz"  ; TAR_COMPRESS=(-z) ;;
    xz)   ARCHIVE_EXT="txz"  ; TAR_COMPRESS=(--use-compress-program="xz -6 -T0") ;;
    zstd) ARCHIVE_EXT="tzst" ; TAR_COMPRESS=(--use-compress-program="zstd -19 -T0") ;;
    *) echo "FATAL: unknown COMPRESS=${COMPRESS} (expected gzip, xz or zstd)" >&2; exit 1 ;;
esac

case "$COMPRESS" in
    gzip) COMPRESS_BIN=gzip ;;
    xz)   COMPRESS_BIN=xz ;;
    zstd) COMPRESS_BIN=zstd ;;
esac
command -v "$COMPRESS_BIN" >/dev/null 2>&1 || {
    echo "FATAL: COMPRESS=${COMPRESS} requires '${COMPRESS_BIN}' (not found)" >&2
    exit 1
}

# Prune every format we have ever written, so switching COMPRESS can never
# strand old archives in a tier (or in a cross-backup folder).
ARCHIVE_PATTERNS=(
    "${NODE}-backup-*.tgz" "${NODE}-backup-*.txz" "${NODE}-backup-*.tzst"
)
CROSS_PATTERNS=("*.tgz" "*.txz" "*.tzst")

ARCHIVE="${NODE}-backup-${DATE}.${ARCHIVE_EXT}"
ARCHIVE_FILE="${LOCAL_TEMP}/${ARCHIVE}"
ARCHIVE_SRC="${ARCHIVE_FILE}"

# Containers archive (Dawarich). Distinct pattern from ARCHIVE_PATTERNS so
# main-archive pruning can never match it (and vice versa), across all
# compression formats as above.
CONTAINER_ARCHIVE_PATTERNS=(
    "${NODE}-dawarich-backup-*.tgz" "${NODE}-dawarich-backup-*.txz" "${NODE}-dawarich-backup-*.tzst"
    "${NODE}-containers-backup-*.tgz" "${NODE}-containers-backup-*.txz" "${NODE}-containers-backup-*.tzst"  # legacy name, prunes out old HDD copies
)
CONTAINER_ARCHIVE="${NODE}-dawarich-backup-${DATE}.${ARCHIVE_EXT}"
CONTAINER_ARCHIVE_FILE="${LOCAL_TEMP}/${CONTAINER_ARCHIVE}"
CONTAINER_ARCHIVE_SRC="${CONTAINER_ARCHIVE_FILE}"
DAWARICH_STOPPED=0

# The active log has a stable name; each run rotates the previous log to a
# dated filename before appending to it, so history survives for the monthly
# log archive.
LOG_FILE="${LOG_DIR}/backup_${NODE}.log"
FAILED=0

mkdir -p "$LOCAL_TEMP" "$LOG_DIR" /tmp/fake

# ---------------------------------------------------------------------------
# Lock (flock auto-releases on process death — no stale-lock problem)
# ---------------------------------------------------------------------------
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "$(date +'%Y-%m-%d %H:%M:%S') - ERROR: another backup is running (${LOCK_FILE})." | tee -a "$LOG_FILE"
    exit 1
fi

# --- Rotate the previous current log ----------------------------------------
# Uses the log's own mtime, so a run that spans midnight still files the log
# under the day it was written. Multiple runs in one day append to the same
# dated file rather than overwriting it.
if [ -s "$LOG_FILE" ]; then
    LOG_DAY="$(date -d "@$(stat -c %Y "$LOG_FILE")" +%Y-%m-%d)"
    DATED_LOG="${LOG_DIR}/backup_${NODE}_${LOG_DAY}.log"
    if [ -e "$DATED_LOG" ]; then
        printf '\n' >>"$DATED_LOG"
        cat "$LOG_FILE" >>"$DATED_LOG"
        rm -f "$LOG_FILE"
    else
        mv "$LOG_FILE" "$DATED_LOG"
    fi
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log_msg() { echo "$(date +'%Y-%m-%d %H:%M:%S') - $1" | tee -a "$LOG_FILE"; }

record_failure() { FAILED=1; log_msg "  [FAIL] $1"; }

send_alert() {
    local subject="$1" body="$2"
    local ep
    case "$(hostname -s)" in
        usrv) ep="usrv" ;;
        nas) ep="Lakewood" ;;
        summitserver) ep="SummitHouse" ;;
        *) ep="$(hostname -s)" ;;
    esac
    [ -n "${ALERT_TO:-}" ] && {
        if command -v mail >/dev/null 2>&1; then
            printf '%s\n' "$body" | mail -s "$subject" "$ALERT_TO" 2>/dev/null \
                || log_msg "  [WARN] could not send alert via mail"
        elif command -v sendmail >/dev/null 2>&1; then
            { printf 'To: %s\nSubject: %s\n\n%s\n' "$ALERT_TO" "$subject" "$body"; } | sendmail -t 2>/dev/null \
                || log_msg "  [WARN] could not send alert via sendmail"
        else
            log_msg "  [WARN] no mail/sendmail available to send alert '$subject'"
        fi
    }
    /bin/bash "/home/arrrghhh/Scripts/docker/notify.sh" "$ep" "$subject" "$body" || true
}

die() {
    local msg="$1"
    log_msg "FATAL: $msg"
    send_alert "BACKUP FAILED: ${NODE}" "Backup on ${NODE} failed at $(date '+%Y-%m-%d %H:%M:%S').
$msg

Log: ${LOG_FILE}"
    exit 1
}

# Restart Dawarich app+redis after the containers backup stopped them.
# Leaves DAWARICH_STOPPED=1 on failure so the EXIT trap retries it.
restart_dawarich() {
    [ "$DAWARICH_STOPPED" = "1" ] || return 0
    log_msg "Restarting Dawarich containers (dawarich_redis, dawarich_app)..."
    if (cd "$CONTAINER_COMPOSE_DIR" && docker compose start dawarich_redis dawarich_app >>"$LOG_FILE" 2>&1); then
        DAWARICH_STOPPED=0
        log_msg "  -> Dawarich restart OK"
        return 0
    fi
    log_msg "  [FAIL] Dawarich restart failed — start manually: (cd ${CONTAINER_COMPOSE_DIR} && docker compose start dawarich_redis dawarich_app)"
    return 1
}

cleanup() {
    rm -f "$ARCHIVE_FILE" "$CONTAINER_ARCHIVE_FILE" "${CONTAINER_STAGE_DIR}/dump.sql.gz"
    restart_dawarich || true
}
trap cleanup EXIT

rclone_copy() {
    local src="$1" dst="$2"
    shift 2
    local retry_count=0
    local max_retries=3
    local backoff=5
    
    while true; do
        local error_output
        if error_output=$(rclone --config "$RCLONE_CONF" copy "$src" "$dst" --log-level ERROR --tpslimit 5 "$@" 2>&1); then
            log_msg "  -> OK: ${dst}"
            break
        else
            log_msg "  [rclone] copy attempt failed: ${dst}"
            
            # Check if this is a quota error
            if echo "$error_output" | grep -q "Quota exceeded"; then
                ((retry_count++))
                if [ $retry_count -ge $max_retries ]; then
                    record_failure "rclone copy failed after $max_retries retries due to quota exceeded"
                    break
                fi
                log_msg "  [rclone] Quota exceeded - waiting $backoff seconds before retry $retry_count/$max_retries"
                sleep $backoff
                # Exponential backoff with jitter
                backoff=$((backoff * 2 + RANDOM % 3))
            else
                record_failure "rclone copy failed: ${dst}"
                break
            fi
        fi
    done
}

# Prune a local directory: log then delete files matching pattern older than N days.
prune_local() {
    local dir="$1" pattern="$2" days="$3"
    local found=false f
    [ -d "$dir" ] || return 0
    while IFS= read -r f; do
        log_msg "  [prune] ${f}"
        found=true
    done < <(find "$dir" -type f -name "$pattern" -mtime +"$days" -delete -print 2>/dev/null)
    $found || log_msg "  (nothing to prune)"
}

# Prune a GDrive tier. `--max-depth 1` confines the delete to the tier's own
# files, and `--include` limits it to our own archive pattern — defense in
# depth against ever touching sibling/nested folders.
prune_rclone() {
    local remote="$1" pattern="$2" age="$3"
    local found=false f listing retry_count=0 max_retries=2 backoff=5
    # Skip tiers that don't exist yet (e.g. weekly/monthly outside their
    # promotion day, or an empty HA tier) — rclone delete would error out.
    if ! listing="$(rclone --config "$RCLONE_CONF" lsf "$remote" --files-only --max-depth 1 \
                --include "$pattern" --min-age "$age" --tpslimit 5 2>/dev/null)"; then
        log_msg "  (tier not found — skipping ${remote})"
        return 0
    fi
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        log_msg "  [prune] ${remote}/${f}"
        found=true
    done <<<"$listing"
    while true; do
        local error_output
        if error_output=$(rclone --config "$RCLONE_CONF" delete "$remote" --max-depth 1 \
                --include "$pattern" --min-age "$age" --tpslimit 5 2>&1); then
            $found || log_msg "  (nothing to prune)"
            break
        else
            log_msg "  [rclone] prune attempt failed: ${remote}"
            if echo "$error_output" | grep -q "Quota exceeded"; then
                ((retry_count++))
                if [ $retry_count -ge $max_retries ]; then
                    record_failure "prune failed after $max_retries retries due to quota exceeded"
                    break
                fi
                log_msg "  [rclone] Quota exceeded - waiting $backoff seconds before prune retry $retry_count/$max_retries"
                sleep $backoff
                backoff=$((backoff * 2 + RANDOM % 3))
            else
                record_failure "prune failed: ${remote}"
                break
            fi
        fi
    done
}

# ---------------------------------------------------------------------------
log_msg "========================================================"
log_msg "Backup start: ${NODE} ($(date '+%Y-%m-%d %H:%M:%S'))"
log_msg "Tiers today: daily + weekly(x${IS_WEEKLY}) + monthly(x${IS_MONTHLY})"
log_msg "========================================================"

# --- Source inventory (post-exclusion sizes) -------------------------------
EXCLUDES=()
RSYNC_EXCLUDES=()
for pattern in "${EXCLUDE_PATTERNS[@]}"; do
    if [[ "$pattern" == \** ]]; then
        EXCLUDES+=( --exclude="$pattern" )
    else
        EXCLUDES+=( --exclude="*/${pattern}" )
    fi
    RSYNC_EXCLUDES+=( --exclude="$pattern" )
done

TOTAL_SOURCE_SIZE_BYTES=0
BACKUP_DIRS=()
log_msg "Source inventory (post-exclusion):"
for dir in "${SOURCES[@]}"; do
    if [ -d "$dir" ]; then
        size_bytes="$(rsync --dry-run --recursive --stats \
                        "${RSYNC_EXCLUDES[@]}" "${dir%/}/" /tmp/fake/ 2>/dev/null \
                      | awk '/Total file size/ {gsub(/[^0-9]/, "", $0); print $0}')"
        size_bytes="${size_bytes:-0}"
        TOTAL_SOURCE_SIZE_BYTES=$(( TOTAL_SOURCE_SIZE_BYTES + size_bytes ))
        log_msg "  [+] ${dir} ($(numfmt --to=iec --suffix=B --format='%.1f' "$size_bytes"))"
        BACKUP_DIRS+=( "${dir#/}" )
    else
        log_msg "  [!] skipping ${dir} (not found)"
    fi
done

# --- Create archive ---------------------------------------------------------
log_msg "Creating archive: ${ARCHIVE_FILE}"
tar --warning=no-file-changed --ignore-failed-read \
    "${EXCLUDES[@]}" \
    "${TAR_COMPRESS[@]}" \
    --checkpoint=5000 \
    --checkpoint-action='echo=  ... compressed %u blocks' \
    -cf "$ARCHIVE_FILE" -C / "${BACKUP_DIRS[@]}" >>"$LOG_FILE" 2>&1
TAR_EXIT=$?
if [ "$TAR_EXIT" -gt 1 ]; then
    die "tar exited with code ${TAR_EXIT}"
fi

log_msg "Verifying archive integrity..."
if ! tar "${TAR_COMPRESS[@]}" -tf "$ARCHIVE_FILE" >/dev/null 2>&1; then
    die "integrity check failed for ${ARCHIVE}"
fi
log_msg "Integrity check passed."

# --- Distribute -------------------------------------------------------------
if [ -d "$PRIMARY_BASE" ]; then
    log_msg "Moving archive to HDD..."
    mkdir -p "$PRIMARY_HDD"
    if rsync -ah --remove-source-files "$ARCHIVE_FILE" "${PRIMARY_HDD}/" >>"$LOG_FILE" 2>&1; then
        ARCHIVE_SRC="${PRIMARY_HDD}/${ARCHIVE}"
    else
        record_failure "could not move archive to HDD — continuing from temp"
    fi
else
    log_msg "WARNING: primary HDD not available — uploading straight from temp."
fi

log_msg "Uploading to GDrive daily (${GDRIVE_DAILY})..."
rclone_copy "$ARCHIVE_SRC" "$GDRIVE_DAILY"
log_msg "  [pausing 3s to avoid quota burst]"
sleep 3

if [ "$IS_WEEKLY" = "1" ]; then
    log_msg "Sunday — promoting to GDrive weekly (${GDRIVE_WEEKLY})..."
    rclone_copy "$ARCHIVE_SRC" "$GDRIVE_WEEKLY"
    log_msg "  [pausing 3s to avoid quota burst]"
    sleep 3
fi

if [ "$IS_MONTHLY" = "1" ]; then
    log_msg "1st of month — promoting to GDrive monthly (${GDRIVE_MONTHLY})..."
    rclone_copy "$ARCHIVE_SRC" "$GDRIVE_MONTHLY"
    log_msg "  [pausing 3s to avoid quota burst]"
    sleep 3
fi

log_msg "Pruning GDrive tiers..."
for pattern in "${ARCHIVE_PATTERNS[@]}"; do
    prune_rclone "$GDRIVE_DAILY" "$pattern" "$RET_DAILY"
done
log_msg "  [pausing 3s to avoid quota burst]"
sleep 3
for pattern in "${ARCHIVE_PATTERNS[@]}"; do
    prune_rclone "$GDRIVE_WEEKLY" "$pattern" "$RET_WEEKLY"
done
log_msg "  [pausing 3s to avoid quota burst]"
sleep 3
for pattern in "${ARCHIVE_PATTERNS[@]}"; do
    prune_rclone "$GDRIVE_MONTHLY" "$pattern" "$RET_MONTHLY"
done

log_msg "Pruning local HDD backups (>${RET_LOCAL}d)..."
for pattern in "${ARCHIVE_PATTERNS[@]}"; do
    prune_local "$PRIMARY_HDD" "$pattern" "$RET_LOCAL"
done

# --- Cross-node push ---------------------------------------------------------
for TARGET in "${NODES[@]}"; do
    [ "$TARGET" = "$NODE" ] && continue
    log_msg "Pushing cross-backup to ${TARGET}..."
    if rsync -ahq --mkpath --info=stats1 \
            "$ARCHIVE_SRC" "root@${TARGET}:${CROSS_PATH}/${NODE}/" >>"$LOG_FILE" 2>&1; then
        log_msg "  -> OK"
    else
        log_msg "  [WARN] cross-backup to ${TARGET} failed (non-fatal)."
    fi
done

# --- Incoming cross-backup pruning ------------------------------------------
if [ -d "$CROSS_PATH" ]; then
    log_msg "Pruning incoming cross-backups (>${RET_CROSS}d)..."
    for pattern in "${CROSS_PATTERNS[@]}"; do
        prune_local "$CROSS_PATH" "$pattern" "$RET_CROSS"
    done
fi

# --- Dawarich containers backup ---------------------------------------------
# Official method (dawarich.app/docs/self-hosting/maintenance/backup-and-restore):
# stop app (60s, Sidekiq returns jobs to queue) + redis, pg_dumpall with the DB
# left running, tar storage/public/shared while stopped, restart. db_data is
# NOT tarred (dump replaces it); photon_data (92G, re-importable) and watched
# (optional per docs) are intentionally not backed up. The tar must NOT use
# "${EXCLUDES[@]}" — the */.dawarich pattern in it excludes even an explicit
# .dawarich source. Short retention by design: GDrive daily only (RET_DAILY),
# HDD RET_LOCAL, cross-backups RET_CROSS on the receiver. No weekly/monthly.
if [ -d "${CONTAINER_DIR}/storage" ] && [ -d "${CONTAINER_DIR}/public" ] && [ -d "${CONTAINER_DIR}/shared" ]; then
    log_msg "Dawarich containers backup (storage/public/shared + pg_dumpall)..."
    CONTAINER_OK=1
    CONTAINER_SOURCE_BYTES="$(du -sb "${CONTAINER_DIR}/storage" "${CONTAINER_DIR}/public" "${CONTAINER_DIR}/shared" 2>/dev/null | awk '{s+=$1} END {print s+0}')"

    if (cd "$CONTAINER_COMPOSE_DIR" && docker compose stop --timeout 60 dawarich_app >>"$LOG_FILE" 2>&1); then
        DAWARICH_STOPPED=1    # EXIT trap restarts from here on, whatever happens
    else
        record_failure "could not stop dawarich_app — skipping containers backup"
        CONTAINER_OK=0
    fi
    if [ "$CONTAINER_OK" = "1" ] && ! (cd "$CONTAINER_COMPOSE_DIR" && docker compose stop dawarich_redis >>"$LOG_FILE" 2>&1); then
        record_failure "could not stop dawarich_redis — skipping containers backup"
        CONTAINER_OK=0
    fi

    CONTAINER_DUMP_BYTES=0
    if [ "$CONTAINER_OK" = "1" ]; then
        mkdir -p "$CONTAINER_STAGE_DIR"
        rm -f "${CONTAINER_STAGE_DIR}/dump.sql.gz"
        log_msg "Dumping Dawarich database (pg_dumpall)..."
        if docker exec "$CONTAINER_DB_CONTAINER" pg_dumpall --clean --if-exists --username=postgres 2>>"$LOG_FILE" | gzip >"${CONTAINER_STAGE_DIR}/dump.sql.gz"; then
            CONTAINER_DUMP_BYTES="$(stat -c %s "${CONTAINER_STAGE_DIR}/dump.sql.gz" 2>/dev/null || echo 0)"
        else
            record_failure "pg_dumpall failed — skipping containers backup"
            CONTAINER_OK=0
            rm -f "${CONTAINER_STAGE_DIR}/dump.sql.gz"
        fi
    fi

    if [ "$CONTAINER_OK" = "1" ]; then
        log_msg "Creating containers archive: ${CONTAINER_ARCHIVE_FILE}"
        tar --warning=no-file-changed --ignore-failed-read \
            "${TAR_COMPRESS[@]}" \
            --checkpoint=5000 \
            --checkpoint-action='echo=  ... compressed %u blocks' \
            -cf "$CONTAINER_ARCHIVE_FILE" \
            -C / "${CONTAINER_DIR#/}/storage" "${CONTAINER_DIR#/}/public" "${CONTAINER_DIR#/}/shared" \
            -C "$CONTAINER_STAGE_DIR" dump.sql.gz >>"$LOG_FILE" 2>&1
        TAR_EXIT=$?
        if [ "$TAR_EXIT" -gt 1 ]; then
            record_failure "containers tar exited with code ${TAR_EXIT} — skipping containers backup"
            CONTAINER_OK=0
            rm -f "$CONTAINER_ARCHIVE_FILE"
        fi
    fi

    # Restart before any further work (incl. integrity check) to minimise downtime.
    restart_dawarich || record_failure "Dawarich restart failed after containers backup"

    if [ "$CONTAINER_OK" = "1" ]; then
        if tar "${TAR_COMPRESS[@]}" -tf "$CONTAINER_ARCHIVE_FILE" >/dev/null 2>&1; then
            log_msg "Containers integrity check passed."
        else
            record_failure "integrity check failed for ${CONTAINER_ARCHIVE} — not distributing"
            CONTAINER_OK=0
            rm -f "$CONTAINER_ARCHIVE_FILE"
        fi
    fi

    if [ "$CONTAINER_OK" = "1" ]; then
        if [ -d "$PRIMARY_BASE" ]; then
            log_msg "Moving containers archive to HDD..."
            mkdir -p "$PRIMARY_HDD"
            if rsync -ah --remove-source-files "$CONTAINER_ARCHIVE_FILE" "${PRIMARY_HDD}/" >>"$LOG_FILE" 2>&1; then
                CONTAINER_ARCHIVE_SRC="${PRIMARY_HDD}/${CONTAINER_ARCHIVE}"
            else
                record_failure "could not move containers archive to HDD — continuing from temp"
            fi
        else
            log_msg "WARNING: primary HDD not available — uploading containers archive straight from temp."
        fi

        log_msg "Uploading Dawarich archive to GDrive (${GDRIVE_DAWARICH})..."
        rclone_copy "$CONTAINER_ARCHIVE_SRC" "$GDRIVE_DAWARICH"
        log_msg "  [pausing 3s to avoid quota burst]"
        sleep 3

        log_msg "Pruning GDrive Dawarich tier (>${RET_DAILY})..."
        for pattern in "${CONTAINER_ARCHIVE_PATTERNS[@]}"; do
            prune_rclone "$GDRIVE_DAWARICH" "$pattern" "$RET_DAILY"
        done
        log_msg "Pruning legacy GDrive containers tier (>${RET_DAILY})..."
        for pattern in "${CONTAINER_ARCHIVE_PATTERNS[@]}"; do
            prune_rclone "$GDRIVE_DAWARICH_LEGACY" "$pattern" "$RET_DAILY"
        done

        log_msg "Pruning local HDD containers archives (>${RET_LOCAL}d)..."
        for pattern in "${CONTAINER_ARCHIVE_PATTERNS[@]}"; do
            prune_local "$PRIMARY_HDD" "$pattern" "$RET_LOCAL"
        done

        for TARGET in "${NODES[@]}"; do
            [ "$TARGET" = "$NODE" ] && continue
            log_msg "Pushing containers cross-backup to ${TARGET}..."
            if rsync -ahq --mkpath --info=stats1 \
                    "$CONTAINER_ARCHIVE_SRC" "root@${TARGET}:${CROSS_PATH}/${NODE}/" >>"$LOG_FILE" 2>&1; then
                log_msg "  -> OK"
            else
                log_msg "  [WARN] containers cross-backup to ${TARGET} failed (non-fatal)."
            fi
        done

        final_size_bytes="$(stat -c %s "$CONTAINER_ARCHIVE_SRC" 2>/dev/null || echo 0)"
        log_msg "Containers stats | Folders: $(numfmt --to=iec --suffix=B --format='%.1f' "$CONTAINER_SOURCE_BYTES") | Dump: $(numfmt --to=iec --suffix=B --format='%.1f' "$CONTAINER_DUMP_BYTES") | Archive: $(numfmt --to=iec --suffix=B --format='%.1f' "$final_size_bytes")"
    fi
    rm -f "${CONTAINER_STAGE_DIR}/dump.sql.gz"
elif [ -d "$CONTAINER_DIR" ]; then
    log_msg "Dawarich containers backup skipped: incomplete folders under ${CONTAINER_DIR} (need storage/public/shared)"
fi

# --- Home Assistant backups ---------------------------------------------------
if [ -d "$HA_BACKUP_DIR" ]; then
    log_msg "Syncing Home Assistant backups to GDrive..."
    rclone_copy "$HA_BACKUP_DIR" "$GDRIVE_HA_DAILY" --max-age 24h
    log_msg "  [pausing 3s to avoid quota burst]"
    sleep 3

    if [ "$IS_WEEKLY" = "1" ]; then
        log_msg "Sunday — HA backup to weekly (${GDRIVE_HA_WEEKLY})..."
        rclone_copy "$HA_BACKUP_DIR" "$GDRIVE_HA_WEEKLY" --max-age 24h
        log_msg "  [pausing 3s to avoid quota burst]"
        sleep 3
    fi

    if [ "$IS_MONTHLY" = "1" ]; then
        log_msg "1st of month — HA backup to monthly (${GDRIVE_HA_MONTHLY})..."
        rclone_copy "$HA_BACKUP_DIR" "$GDRIVE_HA_MONTHLY" --max-age 24h
        log_msg "  [pausing 3s to avoid quota burst]"
        sleep 3
    fi

    log_msg "Pruning GDrive HA tiers..."
    prune_rclone "$GDRIVE_HA_DAILY"   "*.tar" "$RET_DAILY"
    prune_rclone "$GDRIVE_HA_WEEKLY"  "*.tar" "$RET_WEEKLY"
    prune_rclone "$GDRIVE_HA_MONTHLY" "*.tar" "$RET_MONTHLY"
fi

# --- Stats -------------------------------------------------------------------
if [ -f "$ARCHIVE_SRC" ]; then
    final_size_bytes="$(stat -c %s "$ARCHIVE_SRC" 2>/dev/null || echo 0)"
    pretty_source="$(numfmt --to=iec --suffix=B --format='%.1f' "$TOTAL_SOURCE_SIZE_BYTES")"
    pretty_final="$(numfmt --to=iec --suffix=B --format='%.1f' "$final_size_bytes")"
    if [ "$TOTAL_SOURCE_SIZE_BYTES" -gt 0 ] && [ "$final_size_bytes" -gt 0 ]; then
        ratio="$(awk -v a="$final_size_bytes" -v b="$TOTAL_SOURCE_SIZE_BYTES" \
                 'BEGIN { printf "%.1f", (a / b) * 100 }')"
        log_msg "Stats | Source: ${pretty_source} | Archive: ${pretty_final} | Ratio: ${ratio}%"
    else
        log_msg "Stats | Source: ${pretty_source} | Archive: ${pretty_final}"
    fi
fi

# --- Finish -------------------------------------------------------------------
END_TIME="$(date +%s)"
DIFF=$(( END_TIME - START_TIME ))
chown -R "$LOG_RUN_USER" "$LOG_DIR" 2>/dev/null || true

if [ "$FAILED" = "1" ]; then
    send_alert "BACKUP ISSUES: ${NODE}" "Backup on ${NODE} finished with errors at $(date '+%Y-%m-%d %H:%M:%S').
Review the log: ${LOG_FILE}"
    log_msg "Backup finished WITH ERRORS in $((DIFF / 60))m $((DIFF % 60))s."
else
    log_msg "Backup completed successfully in $((DIFF / 60))m $((DIFF % 60))s."
fi

# --- Monthly log archiving (1st of month) -------------------------------------
if [ "$IS_MONTHLY" = "1" ]; then
    LAST_MONTH="$(date -d 'last month' +%Y-%m)"
    ARCHIVE_DIR="${LOG_DIR}/archives"
    mkdir -p "$ARCHIVE_DIR"
    shopt -s nullglob
    log_files=( "$LOG_DIR"/*"${LAST_MONTH}"* )
    shopt -u nullglob
    if [ "${#log_files[@]}" -gt 0 ]; then
        tar -czf "${ARCHIVE_DIR}/backup_logs_${LAST_MONTH}.tgz" \
            -C "$LOG_DIR" "${log_files[@]##*/}" >>"$LOG_FILE" 2>&1
        find "$LOG_DIR" -maxdepth 1 -name "*${LAST_MONTH}*" -delete
        log_msg "Log archive created: backup_logs_${LAST_MONTH}.tgz"
    else
        log_msg "No logs found for ${LAST_MONTH}; skipping log archive."
    fi
    find "$ARCHIVE_DIR" -name '*.tgz' -mtime +365 -delete
fi

# --- Exit status --------------------------------------------------------------
# Failures above are recorded in FAILED but never propagated, so systemd used to
# report a unit success (status 0) while rclone uploads had silently failed.
# Propagate them so backup.service shows up in `systemctl --failed`.
if [ "$FAILED" = "1" ]; then
    exit 1
fi
exit 0
