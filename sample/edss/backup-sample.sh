#!/usr/bin/env bash
#
# Reusable backup script for the Postgres (`db`) and MongoDB (`mongodb_container`)
# docker containers.
#
# Reads database credentials from webapp/.env and server/.env so secrets stay
# in those files. Any variable can also be overridden by exporting it in the
# environment before running (env vars win over .env files).
#
# NOTE: the MongoDB container must have a high `nofile` ulimit (see
# server/docker-compose.yml `ulimits`). With docker's default soft 1024, a full
# mongodump exhausts mongod's file handles and crashes the server (fassert
# "Too many open files"), aborting the backup.
#
# After the DB dumps are written, this script optionally uploads them to a
# remote /EDSS folder via transporter-tui (run as the ubuntu user, which holds
# the saved session in ~/.config/transporter-tui/transporter.db). Each run gets
# a new folder name (backup_<timestamp>) so nothing on the remote is overwritten.
#
# transporter-tui auth/session:
#   - Set TRANSPORTER_PASSWORD (preferred) or TRANSPORTER_PASSWORD_FILE so the
#     CLI can renew an expired session automatically during uploads.
#   - TRANSPORTER_EMAIL and TRANSPORTER_API_URL are optional when a profile
#     already exists; they are used only for a forced login.
#   - Set TRANSPORTER_RELOGIN=always to explicitly log in again before each
#     upload (login and upload happen in one CLI run). Default is "auto", which
#     relies on the CLI's automatic token refresh/re-login.
#   - The password is passed to transporter-tui via the environment, never as a
#     command-line argument.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration (overridable via environment)
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="${BACKUP_DIR:-$SCRIPT_DIR/backups}"
RETENTION_DAYS=${RETENTION_DAYS:-7}          # keep backups newer than this many days

POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-db}"
MONGO_CONTAINER="${MONGO_CONTAINER:-mongodb_container}"

TRANSPORTER_USER="${TRANSPORTER_USER:-ubuntu}"
TRANSPORTER_BIN="${TRANSPORTER_BIN:-/home/ubuntu/.local/bin/transporter-tui}"
TRANSPORTER_DEST="${TRANSPORTER_DEST:-/EDSS}"
TRANSPORTER_API_URL="${TRANSPORTER_API_URL:-}"
TRANSPORTER_EMAIL="${TRANSPORTER_EMAIL:-}"
TRANSPORTER_PASSWORD="${TRANSPORTER_PASSWORD:-}"
TRANSPORTER_PASSWORD_FILE="${TRANSPORTER_PASSWORD_FILE:-}"
TRANSPORTER_RELOGIN="${TRANSPORTER_RELOGIN:-auto}"   # auto|always|never
STAGE_DIR="${STAGE_DIR:-/tmp}"     # must be readable by $TRANSPORTER_USER
UPLOAD_ENABLED="${UPLOAD_ENABLED:-1}"

TIME_STAMP="$(date +%Y%m%d_%H%M%S)"
LOG_FILE="${LOG_FILE:-$BACKUP_DIR/backup_$TIME_STAMP.log}"
FAILED=0

# ---------------------------------------------------------------------------
# Load secrets from the .env files (existing environment variables win)
# ---------------------------------------------------------------------------
load_env() {
  local file="$1"
  [[ -f "$file" ]] || { echo "WARN: env file not found: $file" >&2; return 0; }
  # shellcheck disable=SC1090
  source "$file"
}

load_env "$SCRIPT_DIR/webapp/.env"
load_env "$SCRIPT_DIR/server/.env"

# Allow the transporter password to live in a root-readable file for cron use.
if [[ -z "$TRANSPORTER_PASSWORD" && -n "$TRANSPORTER_PASSWORD_FILE" ]]; then
  if [[ -r "$TRANSPORTER_PASSWORD_FILE" ]]; then
    TRANSPORTER_PASSWORD="$(<"$TRANSPORTER_PASSWORD_FILE")"
    TRANSPORTER_PASSWORD="${TRANSPORTER_PASSWORD%$'\n'}"
  else
    echo "WARN: cannot read TRANSPORTER_PASSWORD_FILE: $TRANSPORTER_PASSWORD_FILE" >&2
  fi
fi

# ---------------------------------------------------------------------------
# Runtime values (env override > .env > sensible defaults)
# ---------------------------------------------------------------------------
POSTGRES_USER="${POSTGRES_USER:-${DATABASE_USER:-postgres}}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-${DATABASE_PASS:-}}"
POSTGRES_DB="${POSTGRES_DB:-${DATABASE_NAME:-postgres}}"
MONGO_DB="${MONGO_DB:-${MONGODB_NAME:-}}"
MONGO_USER="${MONGO_USER:-}"
MONGO_PASSWORD="${MONGO_PASSWORD:-}"

mkdir -p "$BACKUP_DIR"
exec > >(tee -a "$LOG_FILE")
exec 2>&1

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# ---------------------------------------------------------------------------
# Backup functions
# ---------------------------------------------------------------------------
backup_postgres() {
  local file="$BACKUP_DIR/postgres_$TIME_STAMP.sql.gz"
  log "Backing up PostgreSQL ($POSTGRES_DB) from container '$POSTGRES_CONTAINER'..."
  if ! docker exec -e PGPASSWORD="$POSTGRES_PASSWORD" "$POSTGRES_CONTAINER" \
       pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" 2>>"$LOG_FILE" \
       | gzip > "$file"; then
    log "ERROR: PostgreSQL backup FAILED"
    rm -f "$file"
    FAILED=1
  else
    log "PostgreSQL backup OK: $file ($(du -h "$file" | cut -f1))"
  fi
}

backup_mongo() {
  local file="$BACKUP_DIR/mongo_$TIME_STAMP.archive.gz"
  local args=()
  [[ -z "$MONGO_DB" ]] && { log "WARN: no MONGODB_NAME in server/.env; backing up all databases"; }
  if [[ -n "$MONGO_DB" ]]; then args+=("--db" "$MONGO_DB"); fi
  if [[ -n "$MONGO_USER" ]]; then args+=("-u" "$MONGO_USER"); fi
  if [[ -n "$MONGO_PASSWORD" ]]; then args+=("-p" "$MONGO_PASSWORD"); fi

  log "Backing up MongoDB (${MONGO_DB:-all}) from container '$MONGO_CONTAINER'..."
  if ! docker exec "$MONGO_CONTAINER" mongodump "${args[@]}" --archive --gzip \
       2>>"$LOG_FILE" > "$file"; then
    log "ERROR: MongoDB backup FAILED"
    rm -f "$file"
    FAILED=1
  else
    log "MongoDB backup OK: $file ($(du -h "$file" | cut -f1))"
  fi
}

upload_backups() {
  case "$UPLOAD_ENABLED" in
    1|true|yes) : ;;
    *) log "Upload disabled (UPLOAD_ENABLED=$UPLOAD_ENABLED). Skipping."; return 0 ;;
  esac
  [[ -x "$TRANSPORTER_BIN" ]] || { log "WARN: transporter binary not found ($TRANSPORTER_BIN); skipping upload."; return 0; }

  local stage="$STAGE_DIR/backup_$TIME_STAMP"
  rm -rf "$stage"
  mkdir -p "$stage"
  cp -f "$BACKUP_DIR"/postgres_"$TIME_STAMP".sql.gz \
        "$BACKUP_DIR"/mongo_"$TIME_STAMP".archive.gz \
        "$LOG_FILE" "$stage/" 2>/dev/null || true

  if ! find "$stage" -maxdepth 1 -type f | grep -q .; then
    rm -rf "$stage"
    log "WARN: no backup artifacts to upload; skipping upload."
    return 0
  fi

  local force_login=0
  case "$TRANSPORTER_RELOGIN" in
    1|true|yes|always) force_login=1 ;;
    0|false|no|never|auto|"") : ;;
    *) log "WARN: unknown TRANSPORTER_RELOGIN='$TRANSPORTER_RELOGIN'; using auto." ;;
  esac

  if [[ -n "$TRANSPORTER_PASSWORD" ]]; then
    log "Transporter session: automatic renewal enabled."
  else
    log "Transporter session: using saved session (set TRANSPORTER_PASSWORD to enable automatic re-login)."
  fi

  if [[ "$force_login" -eq 1 && -z "$TRANSPORTER_PASSWORD" ]]; then
    log "WARN: TRANSPORTER_RELOGIN=always but no TRANSPORTER_PASSWORD is set; using saved session."
    force_login=0
  elif [[ "$force_login" -eq 1 ]]; then
    log "Transporter session: forcing a fresh login before upload."
  fi

  local cmd=(sudo -u "$TRANSPORTER_USER")
  if [[ -n "$TRANSPORTER_PASSWORD" ]]; then
    export TRANSPORTER_PASSWORD
    cmd+=(--preserve-env=TRANSPORTER_PASSWORD)
  fi
  cmd+=("$TRANSPORTER_BIN")
  if [[ "$force_login" -eq 1 ]]; then
    cmd+=(--login)
    if [[ -n "$TRANSPORTER_API_URL" ]]; then
      cmd+=(--api-url="$TRANSPORTER_API_URL")
    fi
    if [[ -n "$TRANSPORTER_EMAIL" ]]; then
      cmd+=(--email="$TRANSPORTER_EMAIL")
    fi
  fi
  cmd+=(-r --src="$stage" --dest="$TRANSPORTER_DEST")

  log "Uploading backup_$TIME_STAMP to $TRANSPORTER_DEST via transporter-tui..."
  if ! "${cmd[@]}" >>"$LOG_FILE" 2>&1; then
    log "ERROR: transporter-tui upload FAILED (staging files kept in $stage)"
    FAILED=1
  else
    log "Upload OK: backup_$TIME_STAMP -> $TRANSPORTER_DEST"
    rm -rf "$stage"
  fi
}

purge_old_backups() {
  log "Purging backups older than $RETENTION_DAYS days..."
  find "$BACKUP_DIR" -maxdepth 1 \( \
         -type f \( -name 'postgres_*.sql.gz' -o -name 'mongo_*.archive.gz' -o -name 'backup_*.log' \) \
         -o -type d -name 'backup_*' \) \
       -mtime +"$RETENTION_DAYS" -delete
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
log "Starting backup run ($TIME_STAMP)"
log "Backup directory: $BACKUP_DIR"

container_running() {
  docker ps --format '{{.Names}}' | grep -qx "$1"
}

container_running "$POSTGRES_CONTAINER" \
  || { log "ERROR: container '$POSTGRES_CONTAINER' not running"; FAILED=1; }
container_running "$MONGO_CONTAINER" \
  || { log "ERROR: container '$MONGO_CONTAINER' not running"; FAILED=1; }

if [[ "$FAILED" -eq 0 ]]; then
  backup_postgres
  backup_mongo
  upload_backups
  purge_old_backups
fi

if [[ "$FAILED" -ne 0 ]]; then
  log "Backup run COMPLETED WITH ERRORS. Check $LOG_FILE"
  exit 1
fi
log "Backup run completed successfully."
