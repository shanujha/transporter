# Database Backup Script

Technical documentation for the reusable Bash backup process covering
PostgreSQL, MongoDB, optional remote upload through `transporter-tui`,
retention cleanup, logging and failure handling.

Operational reference

## Purpose and execution flow

The script creates timestamped compressed backups of the PostgreSQL and
MongoDB Docker containers. It reads credentials from the application's
environment files, optionally stages and uploads backup artifacts to a
remote `/EDSS` destination, and removes old local backup artifacts
according to a retention period.

**1. Load configuration**Environment variables and .env files

**2. Validate containers**Check both Docker containers are running

**3. Create backups**pg_dump and mongodump, compressed

**4. Upload (optional)**Stage artifacts and run transporter-tui

**5. Apply retention**Delete artifacts older than configured age

**6. Report result**Exit 0 on success; exit 1 on errors

## Contents

1.  [Script header and shell safety](#header)
2.  [Configuration defaults](#config)
3.  [Environment and secrets](#env)
4.  [Resolved database settings](#runtime)
5.  [Logging](#logging)
6.  [PostgreSQL backup](#postgres)
7.  [MongoDB backup](#mongo)
8.  [Remote upload](#upload)
9.  [Retention cleanup](#retention)
10. [Main execution flow](#main)
11. [Operational notes](#operations)

## 1. Script header and shell safety

The shebang selects Bash. Strict mode makes the script stop on many
common shell errors and treats unset variables as errors. `pipefail` is
especially important for the PostgreSQL pipeline: a failed `pg_dump`
should not be hidden by a successful `gzip`.

    #!/usr/bin/env bash
    set -euo pipefail

The comments at the top document the expected containers, credential
sources, upload behaviour and MongoDB file-descriptor requirement. They
are operational guidance rather than executable commands.

**MongoDB ulimit requirement:** the MongoDB container must have a
sufficiently high `nofile` ulimit. The script comments warn that
Docker's default soft limit of 1024 can cause a full `mongodump` to
exhaust file handles and crash `mongod`. Configure this in the MongoDB
service in `server/docker-compose.yml`.

## 2. Configuration defaults

This section determines paths, container names, upload settings and
transporter options. The `${NAME:-default}` syntax uses the existing
value when it is set and non-empty; otherwise it uses the default.

    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    BACKUP_DIR="${BACKUP_DIR:-$SCRIPT_DIR/backups}"
    RETENTION_DAYS=${RETENTION_DAYS:-7}

    POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-db}"
    MONGO_CONTAINER="${MONGO_CONTAINER:-mongodb_container}"

    TRANSPORTER_USER="${TRANSPORTER_USER:-ubuntu}"
    TRANSPORTER_BIN="${TRANSPORTER_BIN:-/home/ubuntu/.local/bin/transporter-tui}"
    TRANSPORTER_DEST="${TRANSPORTER_DEST:-/EDSS}"
    TRANSPORTER_API_URL="${TRANSPORTER_API_URL:-}"
    TRANSPORTER_EMAIL="${TRANSPORTER_EMAIL:-}"
    TRANSPORTER_PASSWORD="${TRANSPORTER_PASSWORD:-}"
    TRANSPORTER_PASSWORD_FILE="${TRANSPORTER_PASSWORD_FILE:-}"
    TRANSPORTER_RELOGIN="${TRANSPORTER_RELOGIN:-auto}"
    STAGE_DIR="${STAGE_DIR:-/tmp}"
    UPLOAD_ENABLED="${UPLOAD_ENABLED:-1}"

    TIME_STAMP="$(date +%Y%m%d_%H%M%S)"
    LOG_FILE="${LOG_FILE:-$BACKUP_DIR/backup_$TIME_STAMP.log}"
    FAILED=0

| Variable              | Default                                   | Purpose                                                      |
|-----------------------|-------------------------------------------|--------------------------------------------------------------|
| `BACKUP_DIR`          | Script directory + `/backups`             | Where local dumps and logs are stored.                       |
| `RETENTION_DAYS`      | `7`                                       | Age threshold used by cleanup.                               |
| `POSTGRES_CONTAINER`  | `db`                                      | PostgreSQL Docker container name.                            |
| `MONGO_CONTAINER`     | `mongodb_container`                       | MongoDB Docker container name.                               |
| `TRANSPORTER_USER`    | `ubuntu`                                  | OS user that runs the upload CLI and owns its saved session. |
| `TRANSPORTER_BIN`     | `/home/ubuntu/.local/bin/transporter-tui` | Path to the transporter executable.                          |
| `TRANSPORTER_DEST`    | `/EDSS`                                   | Remote destination directory.                                |
| `TRANSPORTER_RELOGIN` | `auto`                                    | Whether to force a login before upload.                      |
| `STAGE_DIR`           | `/tmp`                                    | Temporary parent directory readable by the transporter user. |
| `UPLOAD_ENABLED`      | `1`                                       | Enables upload for `1`, `true` or `yes`.                     |
| `TIME_STAMP`          | Current date/time                         | Unique suffix shared by this run's artifacts.                |

## 3. Environment and secrets

The script loads two environment files relative to its own location.
Existing exported variables are intended to take precedence over values
in those files. Missing files produce a warning and do not immediately
stop execution.

    load_env() {
      local file="$1"
      [[ -f "$file" ]] || { echo "WARN: env file not found: $file" >&2; return 0; }
      # shellcheck disable=SC1090
      source "$file"
    }

    load_env "$SCRIPT_DIR/webapp/.env"
    load_env "$SCRIPT_DIR/server/.env"

The transporter password can alternatively be read from a file. This is
useful for scheduled jobs where the password is stored in a restricted
file rather than directly in the script or crontab.

    if [[ -z "$TRANSPORTER_PASSWORD" && -n "$TRANSPORTER_PASSWORD_FILE" ]]; then
      if [[ -r "$TRANSPORTER_PASSWORD_FILE" ]]; then
        TRANSPORTER_PASSWORD="$(<"$TRANSPORTER_PASSWORD_FILE")"
        TRANSPORTER_PASSWORD="${TRANSPORTER_PASSWORD%$'\n'}"
      else
        echo "WARN: cannot read TRANSPORTER_PASSWORD_FILE: $TRANSPORTER_PASSWORD_FILE" >&2
      fi
    fi

**Important precedence detail:** Bash `source` executes assignments in
the current shell. As written, ordinary assignments inside a sourced
.env file can overwrite variables exported before the script starts. The
header comment says environment variables win, but this is only
guaranteed for variables that the .env files do not reassign (or if the
.env files use compatible default-only assignments). Review this if
strict environment-over-.env precedence is required.

## 4. Resolved database settings

These assignments map the application's environment variable names to
the names used by the backup functions. The fallback chain allows the
script to work with either the explicit backup variable or the
application's existing variable.

    POSTGRES_USER="${POSTGRES_USER:-${DATABASE_USER:-postgres}}"
    POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-${DATABASE_PASS:-}}"
    POSTGRES_DB="${POSTGRES_DB:-${DATABASE_NAME:-postgres}}"
    MONGO_DB="${MONGO_DB:-${MONGODB_NAME:-}}"
    MONGO_USER="${MONGO_USER:-}"
    MONGO_PASSWORD="${MONGO_PASSWORD:-}"

PostgreSQL defaults to user/database `postgres`. MongoDB database
selection is optional: when no database name is configured, the dump
command backs up all databases. MongoDB authentication is only added
when the corresponding username/password values are non-empty.

## 5. Logging and output capture

The backup directory is created before output redirection. Standard
output is appended to the timestamped log through `tee`; standard error
is redirected to the same stream. The `log` helper prefixes messages
with a readable timestamp.

    mkdir -p "$BACKUP_DIR"
    exec > >(tee -a "$LOG_FILE")
    exec 2>&1

    log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

Because the log file is created before the main run begins, it can also
be included in the upload staging directory.

## 6. PostgreSQL backup

The function runs `pg_dump` inside the configured PostgreSQL container.
It passes the password to the process through `PGPASSWORD`, streams the
SQL output through gzip, and writes a timestamped compressed file on the
host.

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

On success, the function logs the output path and compressed file size.
On failure, it removes the potentially incomplete file and sets the
shared `FAILED` flag. The script can then continue to report other
failures rather than treating the first dump failure as the only result.

## 7. MongoDB backup

The function builds an argument array so optional command-line arguments
remain correctly quoted. It invokes `mongodump` inside the MongoDB
container and writes a compressed archive to the host.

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

`--archive --gzip` produces a single compressed archive suitable for
restoration with `mongorestore`. If `MONGO_DB` is empty, no database
filter is passed, so all databases are included.

**Authentication note:** the current command passes `-u` and `-p` only
when configured, but does not specify `--authenticationDatabase`. If the
MongoDB user is created in an authentication database other than the
default used by the client, add the appropriate option.

## 8. Remote upload through transporter-tui

Upload is optional. The function first checks the enable flag and
confirms that the transporter binary exists. If either condition
prevents upload, it logs a message and returns without failing the
database backup.

### 8.1 Enablement and staging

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

A unique staging directory is created for each run. The script attempts
to copy both dump files and the log. Copy errors are suppressed, so a
partial set of artifacts may still be uploaded if at least one file was
copied.

    if ! find "$stage" -maxdepth 1 -type f | grep -q .; then
      rm -rf "$stage"
      log "WARN: no backup artifacts to upload; skipping upload."
      return 0
    fi

### 8.2 Login behaviour

`TRANSPORTER_RELOGIN` controls whether the CLI is asked to log in before
uploading.

| Value                        | Behaviour                                                                 |
|------------------------------|---------------------------------------------------------------------------|
| `auto` (default)             | Use the saved session and the CLI's automatic refresh/re-login behaviour. |
| `always`, `1`, `true`, `yes` | Force a fresh login before upload, if a password is available.            |
| `never`, `0`, `false`, `no`  | Do not explicitly request a fresh login; use the saved session.           |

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

### 8.3 Constructing and running the upload command

The command is assembled as a Bash array. It runs the transporter
executable as `TRANSPORTER_USER` using `sudo -u`. When a password
exists, it is exported and explicitly preserved into the target user's
process environment. The password is not placed in the command-line
arguments.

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

The `-r` option is passed to the CLI along with the source staging
directory and remote destination. A successful upload removes the
staging directory. A failed upload preserves it for investigation or
retry and marks the overall run as failed.

**Remote layout:** the script documents that each run is uploaded into a
new timestamped folder such as `backup_20261128_114900` under `/EDSS`,
avoiding overwriting previous remote backup folders. This
folder-creation behaviour depends on the semantics of `transporter-tui`.

## 9. Local retention cleanup

The cleanup function targets only the expected backup artifact patterns
and directories at the top level of `BACKUP_DIR`. It deletes matching
items whose modification time is older than the configured number of
days.

    purge_old_backups() {
      log "Purging backups older than $RETENTION_DAYS days..."
      find "$BACKUP_DIR" -maxdepth 1 \( \
             -type f \( -name 'postgres_*.sql.gz' -o -name 'mongo_*.archive.gz' -o -name 'backup_*.log' \) \
             -o -type d -name 'backup_*' \) \
           -mtime +"$RETENTION_DAYS" -delete
    }

This removes old PostgreSQL dumps, MongoDB archives, backup logs and
matching staging-like directories located inside the backup directory.
It does not remove arbitrary files in that directory.

**Retention semantics:** `find -mtime +N` uses whole 24-hour periods and
the `+` comparison is not an exact “at N days” cutoff. Validate the
behaviour against the retention policy you intend to enforce.

## 10. Main execution flow

The main block logs the start, checks that both containers are running,
and only proceeds with backup work if both checks pass. It then runs the
two dumps, upload, and retention cleanup in sequence.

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

`container_running` compares the exact container name against the names
reported by `docker ps`. If either container is stopped, backup
functions are skipped. The final exit status is non-zero if a dump or
upload function set `FAILED=1`.

## 11. Operational notes and checks

### Expected output files

| Artifact        | Example filename                     | Contents                                                                          |
|-----------------|--------------------------------------|-----------------------------------------------------------------------------------|
| PostgreSQL dump | `postgres_YYYYMMDD_HHMMSS.sql.gz`    | Compressed SQL dump produced by `pg_dump`.                                        |
| MongoDB dump    | `mongo_YYYYMMDD_HHMMSS.archive.gz`   | Compressed archive produced by `mongodump`.                                       |
| Run log         | `backup_YYYYMMDD_HHMMSS.log`         | Messages and command output captured for the run.                                 |
| Upload staging  | `$STAGE_DIR/backup_YYYYMMDD_HHMMSS/` | Temporary copies of available dumps and the log; removed after successful upload. |

### Example execution

    chmod +x backup.sh
    ./backup.sh

To override selected settings for one run, export them before execution:

    UPLOAD_ENABLED=0 RETENTION_DAYS=14 ./backup.sh

    # Example: use a different backup location
    BACKUP_DIR=/var/backups/application ./backup.sh

### Pre-production checklist

- Confirm the script is located alongside the expected `webapp/` and
  `server/` directories.
- Confirm PostgreSQL and MongoDB container names match the configured
  values.
- Verify database credentials and MongoDB authentication settings.
- Set and verify the MongoDB container's `nofile` ulimit.
- Confirm the transporter binary is executable and available to the
  configured OS user.
- Confirm `STAGE_DIR` is accessible to that user and `sudo` permits the
  command.
- Test a restore from both backup formats; a successful dump alone does
  not prove restorability.
- Check disk space, file permissions, log access and retention
  behaviour.
- Test upload failure and retry behaviour before relying on scheduled
  backups.

### Important implementation observations

- The script only performs upload when both database containers are
  running and both backup functions have been reached; upload is still
  attempted if one dump fails because the functions record failure
  rather than exiting.
- The staging copy command uses `|| true`, so copy failures do not
  themselves set the failure flag. Consider validating that both
  expected dump files exist before uploading if complete backups are
  mandatory.
- If transporter is missing or upload is disabled, the function skips
  upload without marking the run failed. This means a local-only run can
  finish successfully.
- Cleanup runs only after the backup/upload sequence is entered. If a
  container is down, retention cleanup is skipped too.
- The log is created in `BACKUP_DIR`. Ensure the filesystem has
  sufficient space and suitable access controls, since logs may contain
  operational details.

Documentation generated from the supplied Bash script. Command behaviour
and environment-specific details should be verified against the
installed versions of Docker, PostgreSQL, MongoDB Database Tools and
transporter-tui.
