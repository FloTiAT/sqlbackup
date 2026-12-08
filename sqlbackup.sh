#!/usr/bin/env bash
# ==============================================================================
# sqlbackup.sh - backup, restore, clone and expire MySQL, MariaDB and PostgreSQL
# databases: per-database archives, multi-database bundles (MULTI) and full
# disaster-recovery dumps, with users & grants, retention and restore safety.
#
# Usage: ./sqlbackup.sh [OPTIONS]   (./sqlbackup.sh --help, documentation: sqlbackup.md)
# SPDX-License-Identifier: MIT-0
# ==============================================================================
set -euo pipefail

BACKUP_DIR="/var/backup/sql"
MYSQL_DEFAULTS_FILE="${HOME}/.my.cnf"
RETENTION_DAYS_DB=2     # Retention (in days) for per-database & grants/globals backups
RETENTION_DAYS_FULL=1   # Retention (in days) for single-file --full DR/migration dumps
BACKUP_DATE=$(date +"%Y-%m-%d_%H%M") # ISO-8601 format sorts chronologically
# '_' separates the fields of an archive name, so it is not allowed in the host tag
HOST_TAG=$(hostname -s | tr '_' '-' | tr -cd 'a-zA-Z0-9.-')
HOST_TAG="${HOST_TAG:-localhost}"

# Compression with a limited number of threads; dumps and compression run at low CPU/IO priority
COMP_THREADS=2
# --defaults-file does not read /etc/my.cnf, so max_allowed_packet is set here for mysqldump
# and for the mysql client during restores (a client-side limit; the server needs a large
# enough value of its own).
MYSQL_MAX_PACKET="1G"

# Host-level engine configuration (which engines are installed/managed on this server).
# Each can be overridden from the environment, e.g. SQLBACKUP_ENABLE_POSTGRES=true ./sqlbackup.sh
ENABLE_MYSQL="${SQLBACKUP_ENABLE_MYSQL:-true}"
ENABLE_POSTGRES="${SQLBACKUP_ENABLE_POSTGRES:-false}"

# Never lose the current database when a per-DB or MULTI restore fails.
#   PostgreSQL: the current database is renamed aside (instant) and dropped only after success.
#   MySQL/MariaDB: a compressed safety dump of the current database is taken first (needs time
#   and space in PRERESTORE_DIR) and restored automatically if the restore fails.
# --full restores replace the whole server and are not covered.
PRERESTORE_SAFETY="${SQLBACKUP_PRERESTORE_SAFETY:-true}"
PRERESTORE_SAFETY_SRC="SQLBACKUP_PRERESTORE_SAFETY=false"   # what turned it off (for messages)
PRERESTORE_DIR="${SQLBACKUP_PRERESTORE_DIR:-${TMPDIR:-/tmp}}"

# Only "true" / "false": the script compares with "true", so "yes" or "1" would silently
# disable an engine.
for _sw in ENABLE_MYSQL ENABLE_POSTGRES PRERESTORE_SAFETY; do
  if [[ "${!_sw}" != "true" && "${!_sw}" != "false" ]]; then
    echo "Error: ${_sw} (env SQLBACKUP_${_sw}) must be 'true' or 'false' (got '${!_sw}')." >&2
    exit 2
  fi
done

# Modes & runtime flags
MODE="backup" # backup | restore | clone | list | list-dbs | list-grants | expire
EXPIRE_DAYS=""
INCLUDE_LATEST=false   # --expire may also delete the newest archive of a series
FULL_MODE=false
ONEFILE_MODE=false
GRANTS_MODE=false
SILENT_OK=false
DRY_RUN=false
TARGET_DBS=()
TARGET_ENGINE="mysql" # all | mysql | postgres
TARGET_TS=""
FORCE_ACTION=false
TO_DB=""               # --to-db: new names for the --db databases (same order, comma-separated)
TO_DBS=()
FROM_HOST="${SQLBACKUP_FROM_HOST:-}"   # Host whose archives restore/expire/list use

# Detected client binaries & server flavor (populated during preflight)
MYSQL_BIN="mysql"
MYSQLDUMP_BIN="mysqldump"
MYSQLDUMP_FLAVOR=""   # mysql | mariadb - flavor of the selected dump tool
IS_MARIADB=false
MYSQL_SERVER_VERSION=""

# Detected runtime privilege flags (populated during preflight)
MYSQL_GRANTS_RAW=""
MYSQL_CAN_READ_GRANTS=false
MYSQL_CAN_WRITE_GRANTS=false
MYSQL_CAN_DROP_DB=false
MYSQL_CAN_CREATE_DB=false
MYSQL_CAN_PROCESS=false
MYSQL_CAN_EVENTS=false
MYSQL_CAN_LOCK_TABLES=false
PG_CAN_SUPERUSER=false
PG_CAN_CREATEDB=false
PG_CAN_CREATEROLE=false
MYSQL_CURRENT_ACCOUNT=""   # user@host of the connected MySQL/MariaDB account (never altered by a grants restore)
MYSQL_CAN_GRANT_PROXY=false  # current account holds PROXY ... WITH GRANT OPTION (needed to replay GRANT PROXY)
PG_CURRENT_USER=""         # role psql runs as (its DROP ROLE / CREATE ROLE are neutralised on restore)

# Built-in help (-h / --help)
usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

Modes:
  (default)                   Create database backups in ${BACKUP_DIR}
  -l, --list                  List available dump files (honors --engine, --full, --grants, --db with wildcards)
  -ld, --list-dbs             List live databases on DB server(s) (honors --engine, --db with wildcards)
  -lg, --list-grants          List live users/roles & grants on DB server(s) (honors --engine, --db with wildcards)
  -e, --expire <days>         Delete dump files older than <days> (honors --engine, --full, --db;
                              for --db, deletes MULTI dumps only if ALL DBs in the file match)
  -r, --restore               Restore a backup set (defaults to latest; use -t to pick an older one)
  -rfast, --restore-fast      Like --restore, but per-DB and MULTI restores skip the pre-restore
                              safety step for this run (PRERESTORE_SAFETY=false): the current
                              database is dropped first, with no rollback if the restore fails
  -c, --clone                 Copy database(s) under new names in one step: backup --db <src,...>
                              (with --onefile: one MULTI archive), then restore it with
                              --to-db <new,...> (requires --db and --to-db)
  -cfast, --clone-fast        Like --clone, but the restore skips the pre-restore safety step for
                              this run (PRERESTORE_SAFETY=false): an existing target is dropped
                              first, with no rollback if the restore fails

General Filter & Path Options:
  -d, --backup-dir <path>     Directory for dump files (default: ${BACKUP_DIR})
  --credentials <path>        MySQL/MariaDB client defaults file (default: ${MYSQL_DEFAULTS_FILE})
  -f, --full                  Target/create single-file full dumps per engine (users/grants + all DBs)
  -1, --onefile               Dump/restore selected DBs into a single archive file per engine
                              (<engineVer>_MULTI_<db1-db2-...>_<host>_<timestamp>.sql.<ext>)
  -g, --grants                With --list: list only user/grant/global dump files
                              With --restore:
                                - Without --db: restore ONLY users/grants (no databases)
                                - With --db: restore selected DB(s) + filtered users/grants for those DBs
  --engine <mysql|postgres|all>
                              Target engine(s) for this run (default: ${TARGET_ENGINE})
  --db <name[,name2,...]>     Filter/target specific database(s); comma-separated or repeated
                              (supports * and ? wildcards for -l/--list, -ld/--list-dbs, and -lg/--list-grants)
  --from-host <host>          Use the archives of <host> (the host tag in the file names) for
                              --restore, --expire and --list. Default for --restore/--expire:
                              this host (${HOST_TAG}), else the only host found (env: SQLBACKUP_FROM_HOST)
  -n, --dry-run               Print the commands that would be executed without modifying files or databases

Backup Options:
  -q, --silent-ok             Suppress normal output; print trace + errors only on failure (for cron)

Restore / Expire Options:
  -t, --timestamp <YYYY-MM-DD_HHMM>
                              Restore a specific backup timestamp instead of the latest one
  -y, --yes                   Skip interactive confirmation prompt
  --to-db <name[,name2,...]>  --restore --db / --clone: restore the --db databases under these
                              names, matched by position (--db a,b --to-db a_dev,b_dev). Targets
                              are created or replaced; the sources are not touched. With --grants,
                              accounts with rights on a source are created if missing and get the
                              same rights on its target.
  --include-latest            --expire: also delete the newest archive of each database /
                              FULL / MULTI / grants series (kept by default, so even
                              "--expire 0" never removes the last backup of anything)

  -h, --help                  Show this help message
EOF
}

# "--opt value" with the value missing (option given last, or directly followed by
# another option) is a usage error. Before, the last-position case died silently on "shift 2"
# under set -e, and "--db --restore" took "--restore" as the database name.
opt_value_required() {
  if [[ $# -lt 2 || -z "$2" || "$2" == -* ]]; then
    echo "Error: option $1 requires a value (a value starting with '-' needs the --option=<value> form; see --help)." >&2
    exit 2
  fi
}

# Mode options (-l, -ld, -lg, -e, -r, -rfast, -c, -cfast) select what the run does; two
# different modes in one call are a usage error (before, the last one silently won, so
# "--restore ... --expire 7" ran an expire).
MODE_OPT=""
set_mode() {   # <mode> <option as given>
  if [[ -n "$MODE_OPT" && "$MODE" != "$1" ]]; then
    echo "Error: $MODE_OPT and $2 select different modes; use one of them." >&2
    exit 2
  fi
  MODE="$1"
  MODE_OPT="$2"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -q|--silent-ok)
      SILENT_OK=true
      shift
      ;;
    -n|--dry-run)
      DRY_RUN=true
      shift
      ;;
    -d|--backup-dir|--backup-dir=*)
      if [[ "$1" == --backup-dir=* ]]; then
        BACKUP_DIR="${1#*=}"
        shift
      else
        opt_value_required "$@"
        BACKUP_DIR="$2"
        shift 2
      fi
      if [[ -z "$BACKUP_DIR" ]]; then
        echo "Error: --backup-dir requires a directory path." >&2
        exit 2
      fi
      ;;
    --credentials|--credentials=*)
      if [[ "$1" == --credentials=* ]]; then
        MYSQL_DEFAULTS_FILE="${1#*=}"
        shift
      else
        opt_value_required "$@"
        MYSQL_DEFAULTS_FILE="$2"
        shift 2
      fi
      if [[ -z "$MYSQL_DEFAULTS_FILE" ]]; then
        echo "Error: --credentials requires a file path." >&2
        exit 2
      fi
      ;;
    -l|--list)
      set_mode list "$1"
      shift
      ;;
    -ld|--list-dbs)
      set_mode list-dbs "$1"
      shift
      ;;
    -lg|--list-grants)
      set_mode list-grants "$1"
      shift
      ;;
    -e|--expire|--expire=*)
      set_mode expire "$1"
      if [[ "$1" == --expire=* ]]; then
        EXPIRE_DAYS="${1#*=}"
        shift
      else
        opt_value_required "$@"
        EXPIRE_DAYS="$2"
        shift 2
      fi
      if [[ -z "$EXPIRE_DAYS" || ! "$EXPIRE_DAYS" =~ ^[0-9]+$ ]]; then
        echo "Error: --expire requires a non-negative integer number of days (e.g., --expire 7)." >&2
        exit 2
      fi
      ;;
    -f|--full)
      FULL_MODE=true
      ONEFILE_MODE=true
      shift
      ;;
    -1|--onefile)
      ONEFILE_MODE=true
      _ONEFILE_OPT=true
      shift
      ;;
    -g|--grants)
      GRANTS_MODE=true
      shift
      ;;
    -r|--restore)
      set_mode restore "$1"
      shift
      ;;
    -rfast|--restore-fast)
      set_mode restore "$1"
      PRERESTORE_SAFETY=false
      PRERESTORE_SAFETY_SRC="--restore-fast"
      shift
      ;;
    -c|--clone)
      set_mode clone "$1"
      shift
      ;;
    -cfast|--clone-fast)
      set_mode clone "$1"
      PRERESTORE_SAFETY=false
      PRERESTORE_SAFETY_SRC="--clone-fast"
      shift
      ;;
    --to-db|--to-db=*)
      if [[ "$1" == --to-db=* ]]; then
        TO_DB="${1#*=}"
        shift
      else
        opt_value_required "$@"
        TO_DB="$2"
        shift 2
      fi
      if [[ -z "$TO_DB" ]]; then
        echo "Error: --to-db requires a database name." >&2
        exit 2
      fi
      ;;
    -t|--timestamp|--timestamp=*)
      if [[ "$1" == --timestamp=* ]]; then
        TARGET_TS="${1#*=}"
        shift
      else
        opt_value_required "$@"
        TARGET_TS="$2"
        shift 2
      fi
      if [[ -z "$TARGET_TS" || ! "$TARGET_TS" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}$ ]]; then
        echo "Error: --timestamp requires format YYYY-MM-DD_HHMM (e.g., 2026-12-04_2107)." >&2
        exit 2
      fi
      ;;
    --engine|--engine=*)
      if [[ "$1" == --engine=* ]]; then
        TARGET_ENGINE="${1#*=}"
        shift
      else
        opt_value_required "$@"
        TARGET_ENGINE="$2"
        shift 2
      fi
      if [[ "$TARGET_ENGINE" != "mysql" && "$TARGET_ENGINE" != "postgres" && "$TARGET_ENGINE" != "all" ]]; then
        echo "Invalid --engine value: '$TARGET_ENGINE' (expected: mysql, postgres, or all)" >&2
        exit 2
      fi
      ;;
    --db|--db=*)
      if [[ "$1" == --db=* ]]; then
        _RAW_DBS="${1#*=}"
        shift
      else
        opt_value_required "$@"
        _RAW_DBS="$2"
        shift 2
      fi
      if [[ -z "$_RAW_DBS" ]]; then
        echo "Error: --db requires at least one database name." >&2
        exit 2
      fi
      IFS=',' read -ra _SPLIT_DBS <<< "$_RAW_DBS"
      for _d in "${_SPLIT_DBS[@]}"; do
        [[ -n "$_d" ]] && TARGET_DBS+=("$_d")
      done
      ;;
    --from-host|--from-host=*)
      _FROM_HOST_OPT=true
      if [[ "$1" == --from-host=* ]]; then
        FROM_HOST="${1#*=}"
        shift
      else
        opt_value_required "$@"
        FROM_HOST="$2"
        shift 2
      fi
      ;;
    --include-latest)
      INCLUDE_LATEST=true
      shift
      ;;
    -y|--yes)
      FORCE_ACTION=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "$DRY_RUN" == "true" ]]; then
  SILENT_OK=false
fi

# Deduplicate TARGET_DBS while preserving order
if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
  _UNIQUE_DBS=()
  for _d in "${TARGET_DBS[@]}"; do
    _seen=false
    for _u in "${_UNIQUE_DBS[@]+"${_UNIQUE_DBS[@]}"}"; do
      [[ "$_u" == "$_d" ]] && _seen=true && break
    done
    [[ "$_seen" == "false" ]] && _UNIQUE_DBS+=("$_d")
  done
  TARGET_DBS=("${_UNIQUE_DBS[@]}")
fi

# Validate flag combinations and engine enablement
if [[ "$FULL_MODE" == "true" && ${#TARGET_DBS[@]} -gt 0 ]]; then
  echo "Error: --full and --db cannot be used together." >&2
  exit 2
fi

if [[ "$GRANTS_MODE" == "true" && "$MODE" != "restore" && "$MODE" != "list" && "$MODE" != "clone" ]]; then
  echo "Error: --grants is only valid with --restore, --clone or --list." >&2
  exit 2
fi

if [[ "$GRANTS_MODE" == "true" && "$MODE" == "list" && ${#TARGET_DBS[@]} -gt 0 ]]; then
  echo "Error: --grants and --db cannot be used together with --list (grants files are stored per engine)." >&2
  exit 2
fi

if [[ "$GRANTS_MODE" == "true" && "$FULL_MODE" == "true" ]]; then
  echo "Error: --grants and --full cannot be used together (--full already includes all users/grants)." >&2
  exit 2
fi

if [[ -n "$FROM_HOST" ]]; then
  if [[ ! "$FROM_HOST" =~ ^[A-Za-z0-9.-]+$ ]]; then
    echo "Error: --from-host expects a host tag as used in archive names ([A-Za-z0-9.-]), got '${FROM_HOST}'." >&2
    exit 2
  fi
  if [[ "${_FROM_HOST_OPT:-false}" == "true" && "$MODE" != "restore" && "$MODE" != "expire" && "$MODE" != "list" ]]; then
    echo "Error: --from-host is only valid with --restore, --expire or --list." >&2
    exit 2
  fi
fi

if [[ "$MODE" == "clone" || -n "$TO_DB" ]]; then
  _cl_opt="--to-db"; [[ "$MODE" == "clone" ]] && _cl_opt="--clone"
  if [[ "$MODE" == "clone" && -z "$TO_DB" ]]; then
    echo "Error: --clone requires --to-db <new name[,...]>." >&2
    exit 2
  fi
  if [[ "$MODE" != "clone" && "$MODE" != "restore" ]]; then
    echo "Error: --to-db is only valid with --restore or --clone." >&2
    exit 2
  fi
  IFS=',' read -ra TO_DBS <<< "$TO_DB"
  for _d in "${TO_DBS[@]+"${TO_DBS[@]}"}"; do
    if [[ -z "$_d" ]]; then
      echo "Error: --to-db contains an empty name ('${TO_DB}')." >&2
      exit 2
    fi
  done
  if [[ ${#TARGET_DBS[@]} -eq 0 ]]; then
    echo "Error: ${_cl_opt} requires --db <source database[,...]>." >&2
    exit 2
  fi
  if [[ ${#TO_DBS[@]} -ne ${#TARGET_DBS[@]} ]]; then
    echo "Error: --db names ${#TARGET_DBS[@]} database(s) but --to-db ${#TO_DBS[@]}; they are matched by position, so both lists need the same length." >&2
    exit 2
  fi
  for _d in "${TARGET_DBS[@]}"; do
    if [[ "$_d" == *[*?]* ]]; then
      echo "Error: ${_cl_opt} needs exact --db names (no wildcards): '${_d}'." >&2
      exit 2
    fi
  done
  # all source and target names must be different from each other
  _dup=$(printf '%s\n' "${TARGET_DBS[@]}" "${TO_DBS[@]}" | LC_ALL=C sort | uniq -d | head -n 1)
  if [[ -n "$_dup" ]]; then
    echo "Error: '${_dup}' appears more than once in --db / --to-db; every source and target name must be different." >&2
    exit 2
  fi
  if [[ "$FULL_MODE" == "true" ]]; then
    echo "Error: ${_cl_opt} cannot be combined with --full." >&2
    exit 2
  fi
  if [[ "$ENABLE_POSTGRES" == "true" && "$TARGET_ENGINE" != "mysql" ]] && grep -qx postgres < <(printf '%s\n' "${TO_DBS[@]}"); then
    echo "Error: the PostgreSQL maintenance database 'postgres' cannot be a --to-db target." >&2
    exit 2
  fi
  if [[ "$MODE" == "clone" && ( -n "$TARGET_TS" || "${_FROM_HOST_OPT:-false}" == "true" ) ]]; then
    echo "Error: --clone always uses the backup it has just made (no -t / --from-host)." >&2
    exit 2
  fi
fi

if [[ "$INCLUDE_LATEST" == "true" && "$MODE" != "expire" ]]; then
  echo "Error: --include-latest is only valid with --expire." >&2
  exit 2
fi

if [[ "${_ONEFILE_OPT:-false}" == "true" && "$MODE" != "backup" && "$MODE" != "restore" && "$MODE" != "clone" ]]; then
  echo "Error: --onefile is only valid for a backup, --restore or --clone (-l and --expire always include MULTI archives)." >&2
  exit 2
fi

if [[ -n "$TARGET_TS" && "$MODE" != "restore" ]]; then
  echo "Error: -t / --timestamp is only valid with --restore." >&2
  exit 2
fi

if [[ "$MODE" != "list" && "$MODE" != "expire" ]]; then
  if [[ "$TARGET_ENGINE" == "mysql" && "$ENABLE_MYSQL" != "true" ]]; then
    echo "Error: --engine mysql requested, but ENABLE_MYSQL is not true." >&2
    exit 2
  fi

  if [[ "$TARGET_ENGINE" == "postgres" && "$ENABLE_POSTGRES" != "true" ]]; then
    echo "Error: --engine postgres requested, but ENABLE_POSTGRES is not true." >&2
    exit 2
  fi

  if [[ "$ENABLE_MYSQL" != "true" && "$ENABLE_POSTGRES" != "true" ]]; then
    echo "Error: Both ENABLE_MYSQL and ENABLE_POSTGRES are disabled. Nothing to do." >&2
    exit 2
  fi
fi

# Prefer mariadb / mariadb-dump client binaries if available, otherwise fallback to mysql / mysqldump
if command -v mariadb >/dev/null 2>&1; then
  MYSQL_BIN="mariadb"
else
  MYSQL_BIN="mysql"
fi

if command -v mariadb-dump >/dev/null 2>&1; then
  MYSQLDUMP_BIN="mariadb-dump"
else
  MYSQLDUMP_BIN="mysqldump"
fi

# Compression: Use parallel pigz/pbzip2 if installed, fallback to gzip
# Low priority, so the database server keeps precedence during the backup
NICE_CMD="nice -n 10"
if command -v ionice >/dev/null 2>&1; then
  NICE_CMD="${NICE_CMD} ionice -c2 -n7"
fi
# The dump tools run at the same low priority (before, only the compressor did, so
# mysqldump/pg_dump - which do most of the I/O - competed with the server at full priority).
# The server process itself is not affected: niceness only applies to the client side.
read -ra NICE_ARGS <<< "$NICE_CMD"

if command -v pigz >/dev/null 2>&1; then
  COMP_CMD="${NICE_CMD} pigz -p ${COMP_THREADS} -c"
  COMP_EXT="sql.gz"
elif command -v pbzip2 >/dev/null 2>&1; then
  COMP_CMD="${NICE_CMD} pbzip2 -p${COMP_THREADS} -c"
  COMP_EXT="sql.bz2"
else
  COMP_CMD="${NICE_CMD} gzip -c"
  COMP_EXT="sql.gz"
fi

# --- LOGGING & ERROR HANDLING ---
LOG_BUFFER=""
CURRENT_STEP="Initialization"

# Log line timestamp
timestamp() {
  date +"%Y-%m-%d %H:%M:%S"
}

# [INFO] line to stdout (buffered with --silent-ok, shown only if the run fails)
log() {
  local line
  line="[$(timestamp)] [INFO] $*"
  if [[ "$SILENT_OK" == "true" ]]; then
    LOG_BUFFER+="${line}"$'\n'
  else
    echo "$line"
  fi
}

# [DRY-RUN] line: a command that would run without --dry-run
log_dry() {
  echo "[$(timestamp)] [DRY-RUN] $*"
}

# [ERROR] line to stderr (never buffered)
log_err() {
  echo "[$(timestamp)] [ERROR] $*" >&2
}

# Print the buffered --silent-ok trace exactly once (main shell only)
flush_log_buffer() {
  if [[ "$SILENT_OK" == "true" && -n "$LOG_BUFFER" ]]; then
    printf "%s" "$LOG_BUFFER" >&2
  fi
  LOG_BUFFER=""
}

# The ERR trap only RECORDS the first failure. With errtrace (set -E) it also runs
# inside functions, command substitutions and subshells; printing there would duplicate the
# trace (each subshell has its own copy of LOG_BUFFER). Reporting happens in on_exit.
# Before, without set -E, the trap never fired inside functions - where all the work happens -
# so a failing step under --silent-ok exited without its trace.
FAIL_LINE=""
FAIL_CMD=""
FAIL_STEP=""
# ERR trap: remember the first failing command, step and line; on_exit reports it once
on_error() {
  local exit_code=$? line_no=$1 cmd=$2
  if [[ -z "$FAIL_LINE" ]]; then
    FAIL_LINE="$line_no"
    FAIL_CMD="$cmd"
    FAIL_STEP="${CURRENT_STEP} (exit code: ${exit_code})"
  fi
  return 0
}

# Only delete the .tmp files of THIS run, never those of a backup running in parallel.
OWN_TMP_FILES=()
# Remember a .tmp file of this run so cleanup removes it on exit
register_tmp() {
  OWN_TMP_FILES+=("$1")
}

# Remove the .tmp files registered by this run (called from the EXIT trap)
cleanup() {
  local t
  for t in "${OWN_TMP_FILES[@]+"${OWN_TMP_FILES[@]}"}"; do
    rm -f "$t" 2>/dev/null || true
  done
}

# Backup, restore and expire never run at the same time.
# Lock file in /run/lock, so a restore from a read-only directory (e.g. a mounted snapshot)
# works too; otherwise in the backup directory. --dry-run takes no lock.
LOCK_HELD=false
# Take the run lock (see above); exits if another backup/restore/expire/clone holds it
acquire_lock() {
  [[ "$DRY_RUN" == "true" || "$LOCK_HELD" == "true" ]] && return 0   # --clone: backup + restore
  if ! command -v flock >/dev/null 2>&1; then
    log "WARN:  'flock' not installed (package util-linux); continuing without lock."
    return 0
  fi
  local candidates=() lock_file="" lf
  # /run/lock (shared by all users) if the lock can be created there or already exists
  [[ -d /run/lock && ( -w /run/lock || -e /run/lock/sqlbackup.lock ) ]] && candidates+=("/run/lock/sqlbackup.lock")
  [[ -d "$BACKUP_DIR" && -w "$BACKUP_DIR" ]] && candidates+=("${BACKUP_DIR}/.sqlbackup.lock")
  for lf in "${candidates[@]+"${candidates[@]}"}"; do
    if open_lock_fd "$lf"; then
      lock_file="$lf"
      break
    fi
    log_warn "Lock file ${lf} cannot be opened by user '$(id -un)' (created 0600 by root with an older sqlbackup.sh? the next root run fixes it); trying the next location."
  done
  if [[ -z "$lock_file" ]]; then
    log "WARN:  No usable location for lock file; continuing without lock."
    return 0
  fi
  if ! flock -n 9; then
    log_err "Another sqlbackup run (backup/restore/expire) is active (lock: ${lock_file}). Aborting."
    exit 1
  fi
  LOCK_HELD=true
}

# Open the shared lock file on fd 9. The lock file is shared by all users: it is
# created/repaired world-readable (0644), and opened read-only when it is not writable -
# flock(1) locks a read-only descriptor just the same. Before, root created it 0600 (backup runs
# use umask 0077) and every later run by another OS user died on "exec 9>>": Permission denied.
open_lock_fd() {
  local lf="$1"
  if [[ ! -e "$lf" ]]; then
    ( umask 022; : >> "$lf" ) 2>/dev/null || return 1
  fi
  if [[ "$EUID" -eq 0 ]]; then
    chmod 0644 "$lf" 2>/dev/null || true
  fi
  if [[ -w "$lf" ]] && { exec 9>>"$lf"; } 2>/dev/null; then
    return 0
  fi
  if [[ -r "$lf" ]] && { exec 9<"$lf"; } 2>/dev/null; then
    return 0
  fi
  return 1
}

# Run a step and report its failure, but do NOT end the whole script.
# (Inside "if", set -e and the ERR trap are suspended for the function, so the dump functions
#  return their failure themselves with "|| return 1".)
FAILED_ITEMS=()
# --silent-ok: a step's stderr (e.g. harmless warnings of a dump tool) is captured and added
# to the buffered trace, so it appears only if the run fails - a successful run stays silent.
STEP_ERR_FILE=""
# Start capturing the stderr of the current step (--silent-ok only)
step_capture_begin() {
  STEP_ERR_FILE=""
  [[ "$SILENT_OK" == "true" ]] || return 0
  STEP_ERR_FILE=$(mktemp "${TMPDIR:-/tmp}/sqlbackup-step.XXXXXX" 2>/dev/null) || { STEP_ERR_FILE=""; return 0; }
  register_tmp "$STEP_ERR_FILE"
}
# Append the captured stderr of the step to the buffered trace and remove the capture file
step_capture_end() {
  [[ -n "$STEP_ERR_FILE" ]] || return 0
  if [[ -s "$STEP_ERR_FILE" ]]; then
    LOG_BUFFER+="$(cat "$STEP_ERR_FILE")"$'\n'
  fi
  rm -f "$STEP_ERR_FILE"
  STEP_ERR_FILE=""
}
# Run a command with its stderr captured by step_capture_begin (if active)
run_with_capture() {
  if [[ -n "$STEP_ERR_FILE" ]]; then
    "$@" 2>>"$STEP_ERR_FILE"
  else
    "$@"
  fi
}

# try_step <description> <command...>: run a step; a failure is logged and recorded in
# FAILED_ITEMS, and the run continues (used for one database / the grants file at a time)
try_step() {
  local desc="$1"
  shift
  CURRENT_STEP="$desc"
  log "START: ${desc}"
  step_capture_begin
  if run_with_capture "$@"; then
    step_capture_end
    log "OK:    ${desc}"
    return 0
  fi
  step_capture_end
  log_err "FAILED: ${desc} (continuing with next item)"
  FAILED_ITEMS+=("$desc")
  return 1
}

# Report failures from the EXIT trap, which runs once in the main shell for every way
# out (set -e abort, explicit "exit 1", Ctrl-C); subshells do not inherit it.
on_exit() {
  local rc=$?
  if [[ "$rc" -ne 0 ]]; then
    # Written to the ORIGINAL stderr (fd 7): if set -e aborted inside a step whose stderr is
    # being captured (--silent-ok), the trap still runs with that redirection in effect.
    {
      flush_log_buffer
      if [[ -n "$STEP_ERR_FILE" && -s "$STEP_ERR_FILE" ]]; then
        cat "$STEP_ERR_FILE"     # stderr of the step that aborted the run
      fi
      if [[ -n "$FAIL_LINE" ]]; then
        log_err "Step '${FAIL_STEP}' failed at line ${FAIL_LINE}: ${FAIL_CMD}"
      fi
    } 2>&7 1>&7
  fi
  cleanup
  exit "$rc"
}

exec 7>&2     # original stderr, used by on_exit
set -o errtrace
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
trap on_exit EXIT

# run_step <description> <command...>: run a step that must succeed; a failure ends the run
run_step() {
  local desc="$1"
  shift
  CURRENT_STEP="$desc"
  log "START: ${desc}"
  step_capture_begin
  run_with_capture "$@"     # on failure, on_exit prints the captured stderr
  step_capture_end
  log "OK:    ${desc}"
}

# Decompression command for an archive, as text for --dry-run output
get_decompress_cmd() {
  local file="$1"
  case "$file" in
    *.gz)  printf 'gzip -dc %q' "$file" ;;
    *.bz2) printf 'bzip2 -dc %q' "$file" ;;
    *)     log_err "Unsupported archive extension: $file"; return 1 ;;
  esac
}

# Write the decompressed SQL of an archive (.gz / .bz2) to stdout
decompress_stream() {
  local file="$1"
  case "$file" in
    *.gz)  gzip -dc "$file" ;;
    *.bz2) bzip2 -dc "$file" ;;
    *)     log_err "Unsupported archive extension: $file"; return 1 ;;
  esac
}

# Does the archive contain a line matching <ERE> (case-insensitive)?
# grep -q exits on the first match, so the decompressor gets SIGPIPE; with pipefail that
# turned a hit into "no hit" and silently skipped the DROP privilege guards. pipefail is
# therefore switched off inside this subshell: the result is grep's status alone.
# (Integrity of the archive is checked separately by verify_archive.)
archive_has_line() {
  local file="$1" ere="$2"
  # shellcheck disable=SC2337  # pipefail is off in this subshell on purpose
  ( set +o pipefail; decompress_stream "$file" | grep -qiE "$ere" )
}

# Only finished dump archives (*.sql.gz / *.sql.bz2) are ever selected - never in-progress
# or leftover "*.sql.<ext>.tmp" files of a killed run (see list_archives / archives_where).

# Integrity test of an archive (gzip -t / bzip2 -t) before anything is restored
verify_archive() {
  local file="$1"
  case "$file" in
    *.gz)  gzip -t "$file" ;;
    *.bz2) bzip2 -t "$file" ;;
    *)     log_err "Unsupported archive extension: $file"; return 1 ;;
  esac
}

# Wrapper for executing PostgreSQL commands as either current postgres user or via su (when root)
run_pg_cmd() {
  local cmd_str="$1"
  if [[ "$(id -un)" == "postgres" ]]; then
    bash -c "$cmd_str"
  elif [[ "$EUID" -eq 0 ]]; then
    su -l postgres -c "$cmd_str"
  else
    log_err "PostgreSQL operations require running as 'root' or 'postgres' (current user: $(id -un))."
    return 1
  fi
}

# A PostgreSQL command as it is run (directly as postgres, or via "su -l postgres -c"), for --dry-run
format_pg_cmd_for_display() {
  local cmd_str="$1"
  if [[ "$(id -un)" == "postgres" ]]; then
    printf '%s' "$cmd_str"
  else
    printf 'su -l postgres -c %q' "$cmd_str"
  fi
}

# --dry-run description of the users & grants export (emit_mysql_grants_sql)
format_mysql_grants_cmd_for_display() {
  local cnf_q
  cnf_q=$(printf '%q' "$MYSQL_DEFAULTS_FILE")
  if [[ "$IS_MARIADB" == "true" ]]; then
    printf '%s --defaults-file=%s -N -B -e "SELECT User FROM mysql.user WHERE is_role = '\''Y'\'' ..." | xargs -I{} %s --defaults-file=%s -N -B -e "SHOW CREATE ROLE '\''{}'\''; SHOW GRANTS FOR '\''{}'\'';" && %s --defaults-file=%s -N -B -e "SELECT CONCAT('\'''\'''\'', User, '\'''\''@'\'''\'', Host, '\'''\'''\'') FROM mysql.user WHERE COALESCE(is_role,'\''N'\'')='\''N'\'' ..." | xargs -I{} %s --defaults-file=%s -N -B -e "SHOW CREATE USER {}; SHOW GRANTS FOR {};"' \
      "$MYSQL_BIN" "$cnf_q" "$MYSQL_BIN" "$cnf_q" "$MYSQL_BIN" "$cnf_q" "$MYSQL_BIN" "$cnf_q"
  else
    local hex_set="SET SESSION print_identified_with_as_hex = ON; "
    mysql_hex_ids_supported || hex_set=""
    printf '%s --defaults-file=%s -N -B -r -e "SELECT CONCAT('\'''\'''\'', user, '\'''\''@'\'''\'', host, '\'''\'''\'') FROM mysql.user WHERE user NOT IN ('\''mysql.sys'\'','\''mysql.session'\'','\''mysql.infoschema'\'')" | xargs -I{} %s --defaults-file=%s -N -B -r -e "%sSHOW CREATE USER {}; SHOW GRANTS FOR {};"' \
      "$MYSQL_BIN" "$cnf_q" "$MYSQL_BIN" "$cnf_q" "$hex_set"
  fi
}

# ==============================================================================
# PRE-FLIGHT FILESYSTEM & DATABASE PRIVILEGE VERIFICATION
# ==============================================================================
# Flavor of an installed client tool (mysql | mariadb), from its --version output.
# On MariaDB installations mysql/mysqldump are usually links to the MariaDB tools.
mysql_tool_flavor() {
  local v
  v=$("$1" --version 2>/dev/null) || return 1
  if [[ "${v,,}" == *mariadb* ]]; then echo mariadb; else echo mysql; fi
}

# Pick the client and dump tool of the SERVER's flavor when installed. Before, the MariaDB
# tools were preferred whenever installed, so a MySQL server was dumped by mariadb-dump with the
# MySQL-only --set-gtid-purged=OFF (every dump failed), and a MySQL mysqldump against MariaDB
# failed on information_schema.COLUMN_STATISTICS. If only the other flavor is installed it is
# used with compatible options (see build_mysql_dump_flags) and a warning.
select_mysql_tools() {
  local want=mysql cand f
  [[ "$IS_MARIADB" == "true" ]] && want=mariadb

  local dump_any="" dump_any_flavor="" dump_match=""
  for cand in mariadb-dump mysqldump; do
    command -v "$cand" >/dev/null 2>&1 || continue
    f=$(mysql_tool_flavor "$cand") || continue
    if [[ "$f" == "$want" && -z "$dump_match" ]]; then dump_match="$cand"; fi
    if [[ -z "$dump_any" ]]; then dump_any="$cand"; dump_any_flavor="$f"; fi
  done
  if [[ -n "$dump_match" ]]; then
    MYSQLDUMP_BIN="$dump_match"; MYSQLDUMP_FLAVOR="$want"
  elif [[ -n "$dump_any" ]]; then
    MYSQLDUMP_BIN="$dump_any"; MYSQLDUMP_FLAVOR="$dump_any_flavor"
    log_warn "No ${want} dump tool installed; using ${dump_any} (${dump_any_flavor}) against a ${want} server with compatibility options. Install the ${want} client tools for reliable dumps."
  else
    MYSQLDUMP_FLAVOR=""
  fi

  # Client: keep the one that connected unless a client of the server's flavor is installed
  if [[ "$(mysql_tool_flavor "$MYSQL_BIN")" != "$want" ]]; then
    for cand in mariadb mysql; do
      command -v "$cand" >/dev/null 2>&1 || continue
      [[ "$(mysql_tool_flavor "$cand")" == "$want" ]] || continue
      if "$cand" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -e "SELECT 1;" >/dev/null 2>&1; then
        MYSQL_BIN="$cand"
        break
      fi
    done
  fi
  return 0
}

# Connect to MySQL/MariaDB, detect server flavor/version and client tools, and set the
# MYSQL_CAN_* flags from the privileges of the current session (see mysql_parse_grants)
inspect_mysql_privileges() {
  if [[ ! -f "$MYSQL_DEFAULTS_FILE" || ! -r "$MYSQL_DEFAULTS_FILE" ]]; then
    log_err "MySQL/MariaDB credentials file '${MYSQL_DEFAULTS_FILE}' does not exist or is not readable by $(id -un)."
    exit 1
  fi

  local ver_str
  # Try every installed client for the first connection (a client of the other flavor
  # may fail, e.g. MariaDB 11.4+ verifies server certificates that MySQL generates self-signed).
  local cli connected=false
  for cli in "$MYSQL_BIN" mariadb mysql; do
    command -v "$cli" >/dev/null 2>&1 || continue
    if ver_str=$("$cli" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -e "SELECT VERSION();" 2>/dev/null); then
      MYSQL_BIN="$cli"
      connected=true
      break
    fi
  done
  if [[ "$connected" != "true" ]]; then
    log_err "Cannot connect to MySQL/MariaDB using '${MYSQL_DEFAULTS_FILE}' (tried: mariadb, mysql)."
    exit 1
  fi

  MYSQL_SERVER_VERSION="$ver_str"
  if [[ "${ver_str,,}" == *mariadb* ]]; then
    IS_MARIADB=true
  fi
  select_mysql_tools
  if [[ "$IS_MARIADB" == "true" ]]; then
    log "INFO:  Detected MariaDB server (${ver_str}; clients=${MYSQL_BIN}/${MYSQLDUMP_BIN})"
  else
    log "INFO:  Detected MySQL server (${ver_str}; clients=${MYSQL_BIN}/${MYSQLDUMP_BIN})"
  fi

  if ! MYSQL_CURRENT_ACCOUNT=$("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -e "SELECT CURRENT_USER();" 2>/dev/null); then
    log_err "Cannot determine current account using '${MYSQL_DEFAULTS_FILE}'."
    exit 1
  fi

  # Plain SHOW GRANTS lists the privileges of the active (default) roles too - MySQL 8
  # merges them into the user's lines, MariaDB adds the role chain - whereas SHOW GRANTS FOR
  # CURRENT_USER() omits them on MariaDB. -r keeps escaped names (`app\_%`) intact.
  if ! MYSQL_GRANTS_RAW=$("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -r -e "SHOW GRANTS;" 2>/dev/null); then
    log_err "Cannot query grants for current user using '${MYSQL_DEFAULTS_FILE}'."
    exit 1
  fi
  MYSQL_PRIVS=$(mysql_parse_grants <<< "$MYSQL_GRANTS_RAW")

  # GRANT PROXY can only be replayed by an account that holds PROXY ... WITH GRANT OPTION itself
  # (MySQL's root@localhost does, the root@'%' of the official images does not).
  if grep -Eq '^GRANT PROXY ON .* WITH GRANT OPTION' <<< "$MYSQL_GRANTS_RAW"; then
    MYSQL_CAN_GRANT_PROXY=true
  fi

  # Evaluate exact privilege names per scope instead of substring regexes
  # (before: "CREATE ROUTINE" counted as CREATE, "DROP ROLE ON *.*" as global DROP, and a
  # column-level "SELECT (`User`) ON mysql.user" as SELECT on mysql.user).
  local grants_table="user"
  [[ "$IS_MARIADB" == "true" ]] && grants_table="global_priv"
  if mysql_has_priv_on_table mysql "$grants_table" SELECT; then
    MYSQL_CAN_READ_GRANTS=true
  fi
  if mysql_has_global_priv "CREATE USER" && mysql_has_global_priv "GRANT OPTION"; then
    MYSQL_CAN_WRITE_GRANTS=true
  fi
  mysql_has_global_priv DROP && MYSQL_CAN_DROP_DB=true
  mysql_has_any_priv CREATE && MYSQL_CAN_CREATE_DB=true
  mysql_has_global_priv PROCESS && MYSQL_CAN_PROCESS=true
  mysql_has_any_priv EVENT && MYSQL_CAN_EVENTS=true
  mysql_has_any_priv "LOCK TABLES" && MYSQL_CAN_LOCK_TABLES=true

  # Double-check underlying privilege table access (covers role-based grants).
  # Probing 'authentication_string' on MySQL 8 ensures full table SELECT (not just column-level SELECT on User/Host).
  # On MariaDB 10.4+, mysql.user is a self-filtered DEFINER view, so probe mysql.global_priv instead.
  if [[ "$MYSQL_CAN_READ_GRANTS" != "true" ]]; then
    if [[ "$IS_MARIADB" == "true" ]]; then
      if "$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -e "SELECT 1 FROM mysql.global_priv LIMIT 1;" >/dev/null 2>&1; then
        MYSQL_CAN_READ_GRANTS=true
      fi
    else
      if "$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -e "SELECT User, Host, authentication_string FROM mysql.user LIMIT 1;" >/dev/null 2>&1; then
        MYSQL_CAN_READ_GRANTS=true
      fi
    fi
  fi
}

# ------------------------------------------------------------------------------
# SHOW GRANTS parser. One line per privilege (tab-separated):
#   G<TAB>PRIV                  global (*.*)
#   D<TAB>db-pattern<TAB>PRIV   database level (pattern may contain the wildcards _ and %)
#   T<TAB>db<TAB>table<TAB>PRIV table level
# Column-level privileges, routine grants, PROXY and role grants are not listed.
# "WITH GRANT OPTION" adds the pseudo-privilege GRANT OPTION to that scope.
# ------------------------------------------------------------------------------
MYSQL_PRIVS=""

# SHOW GRANTS output (stdin) -> MYSQL_PRIVS lines "<scope>\t<pattern>\t<privilege>"
mysql_parse_grants() {
  awk '
    /^GRANT / {
      on = index($0, " ON ")
      if (on == 0) next                                   # GRANT role TO ...
      privs = substr($0, 7, on - 7)
      rest = substr($0, on + 4)
      to = index(rest, " TO ")
      if (to == 0) next
      obj = substr(rest, 1, to - 1)
      if (privs == "PROXY" || obj ~ /^(PROCEDURE|FUNCTION|PACKAGE)/) next
      if (obj == "*.*") {
        scope = "G"
      } else if (obj ~ /^`([^`]|``)*`\.\*$/) {
        d = substr(obj, 2, length(obj) - 4); gsub(/``/, "`", d)
        scope = "D\t" d
      } else if (obj ~ /^`([^`]|``)*`\.`([^`]|``)*`$/) {
        sep = index(obj, "`.`")
        d = substr(obj, 2, sep - 2); t = substr(obj, sep + 3, length(obj) - sep - 3)
        gsub(/``/, "`", d); gsub(/``/, "`", t)
        scope = "T\t" d "\t" t
      } else {
        next
      }
      # split the privilege list at commas outside "(column, ...)" lists
      n = 0; depth = 0; cur = ""
      for (i = 1; i <= length(privs); i++) {
        c = substr(privs, i, 1)
        if (c == "(") depth++
        if (c == ")") depth--
        if (c == "," && depth == 0) { list[++n] = cur; cur = "" } else { cur = cur c }
      }
      list[++n] = cur
      for (i = 1; i <= n; i++) {
        p = list[i]; gsub(/^ +| +$/, "", p)
        if (p == "" || p ~ /\(/) continue                  # column-level privilege
        print scope "\t" toupper(p)
      }
      if (index(rest, " WITH GRANT OPTION") > 0) print scope "\tGRANT OPTION"
    }
  '
}

# Does a database name match a GRANT database pattern? (_ and % are wildcards, \_ \% literal)
mysql_db_pattern_matches() {
  local pat="$1" db="$2" glob="" c i=0
  while [[ $i -lt ${#pat} ]]; do
    c="${pat:i:1}"
    if [[ "$c" == "\\" && $((i + 1)) -lt ${#pat} ]]; then
      i=$((i + 1)); c="${pat:i:1}"; glob+="\\${c}"
    elif [[ "$c" == "%" ]]; then glob+="*"
    elif [[ "$c" == "_" ]]; then glob+="?"
    elif [[ "$c" == [*?\[\]] ]]; then glob+="\\${c}"
    else glob+="$c"
    fi
    i=$((i + 1))
  done
  # shellcheck disable=SC2053
  [[ "$db" == $glob ]]
}

# PRIV is held on *.* (ALL PRIVILEGES implies everything except GRANT OPTION)
mysql_has_global_priv() {
  local priv="$1"
  grep -qxF "G	${priv}" <<< "$MYSQL_PRIVS" && return 0
  [[ "$priv" != "GRANT OPTION" ]] && grep -qxF "G	ALL PRIVILEGES" <<< "$MYSQL_PRIVS"
}

# PRIV is held on *.* or on database DB (wildcard database grants included)
mysql_has_priv_on_db() {
  local db="$1" priv="$2" scope pat p
  mysql_has_global_priv "$priv" && return 0
  while IFS=$'\t' read -r scope pat p; do
    [[ "$scope" == "D" ]] || continue
    [[ "$p" == "$priv" || ( "$p" == "ALL PRIVILEGES" && "$priv" != "GRANT OPTION" ) ]] || continue
    mysql_db_pattern_matches "$pat" "$db" && return 0
  done <<< "$MYSQL_PRIVS"
  return 1
}

# PRIV is held on *.*, on DB, or on table DB.TABLE
mysql_has_priv_on_table() {
  local db="$1" tbl="$2" priv="$3"
  mysql_has_priv_on_db "$db" "$priv" && return 0
  grep -qxF "T	${db}	${tbl}	${priv}" <<< "$MYSQL_PRIVS" && return 0
  grep -qxF "T	${db}	${tbl}	ALL PRIVILEGES" <<< "$MYSQL_PRIVS"
}

# PRIV is held globally or on any database
mysql_has_any_priv() {
  local priv="$1"
  mysql_has_global_priv "$priv" && return 0
  grep -qE "^D	.*	(${priv}|ALL PRIVILEGES)$" <<< "$MYSQL_PRIVS"
}

# Check whether current MySQL/MariaDB user holds DROP privilege on a specific database (for DROP TABLE IF EXISTS)
mysql_user_can_drop_tables_in_db() {
  mysql_has_priv_on_db "$1" DROP
}

# Check that PostgreSQL commands can run (as root or postgres) and set the PG_CAN_* flags
# from the attributes of the role psql connects as
inspect_pg_privileges() {
  if [[ "$(id -un)" != "postgres" && "$EUID" -ne 0 ]]; then
    log_err "PostgreSQL operations require running as 'root' or 'postgres' (current user: $(id -un))."
    exit 1
  fi

  local role_flags
  if ! role_flags=$(run_pg_cmd "psql -At -F '|' -c \"SELECT rolsuper, rolcreatedb, rolcreaterole, current_user FROM pg_roles WHERE rolname = current_user;\"" 2>/dev/null); then
    log_err "Cannot connect to PostgreSQL server."
    exit 1
  fi

  local rsuper rcreatedb rcreaterole
  IFS='|' read -r rsuper rcreatedb rcreaterole PG_CURRENT_USER <<< "$role_flags"
  [[ "$rsuper" == "t" ]] && PG_CAN_SUPERUSER=true
  [[ "$rcreatedb" == "t" || "$rsuper" == "t" ]] && PG_CAN_CREATEDB=true
  [[ "$rcreaterole" == "t" || "$rsuper" == "t" ]] && PG_CAN_CREATEROLE=true
}

# Pre-flight checks per mode before anything is changed: backup directory access, server
# connection and the privileges the requested operation needs (refuses early with a reason)
preflight_check() {
  CURRENT_STEP="Pre-flight access & privilege check"

  # 1. Filesystem checks for BACKUP_DIR
  case "$MODE" in
    backup|clone)
      if [[ -e "$BACKUP_DIR" ]]; then
        if [[ ! -d "$BACKUP_DIR" || ! -w "$BACKUP_DIR" || ! -x "$BACKUP_DIR" ]]; then
          log_err "Backup directory '${BACKUP_DIR}' is not writable/accessible by user '$(id -un)'."
          exit 1
        fi
      else
        local parent_dir
        parent_dir=$(dirname "$BACKUP_DIR")
        while [[ ! -e "$parent_dir" && "$parent_dir" != "/" ]]; do
          parent_dir=$(dirname "$parent_dir")
        done
        if [[ ! -w "$parent_dir" || ! -x "$parent_dir" ]]; then
          log_err "Cannot create '${BACKUP_DIR}': parent directory '${parent_dir}' is not writable by user '$(id -un)'."
          exit 1
        fi
      fi
      ;;
    expire)
      if [[ ! -d "$BACKUP_DIR" || ! -w "$BACKUP_DIR" || ! -x "$BACKUP_DIR" ]]; then
        log_err "Cannot expire backups in '${BACKUP_DIR}': directory does not exist or is not writable by user '$(id -un)'."
        exit 1
      fi
      ;;
    list|restore)
      if [[ ! -d "$BACKUP_DIR" || ! -r "$BACKUP_DIR" || ! -x "$BACKUP_DIR" ]]; then
        log_err "Cannot read backups from '${BACKUP_DIR}': directory does not exist or is not readable by user '$(id -un)'."
        exit 1
      fi
      ;;
  esac

  # 2. Engine privilege checks (skip for filesystem-only modes: list, expire)
  if [[ "$MODE" == "list" || "$MODE" == "expire" ]]; then
    return 0
  fi

  local need_mysql=false
  local need_pg=false
  [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) ]] && need_mysql=true
  [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) ]] && need_pg=true

  if [[ "$need_mysql" == "true" ]]; then
    inspect_mysql_privileges

    case "$MODE" in
      list-grants)
        if [[ "$MYSQL_CAN_READ_GRANTS" != "true" ]]; then
          log_err "Current MySQL/MariaDB user lacks privileges to read 'mysql.user' / SHOW GRANTS for other accounts."
          exit 1
        fi
        ;;
      backup)
        if [[ "$FULL_MODE" == "true" && "$MYSQL_CAN_READ_GRANTS" != "true" ]]; then
          log_err "Refusing --full MySQL/MariaDB backup: current user cannot read 'mysql.user' to export users & grants."
          exit 1
        fi
        if [[ "$MYSQL_CAN_DROP_DB" != "true" ]]; then
          log "WARN:  Current MySQL/MariaDB user lacks global DROP privilege; omitting DROP DATABASE / CREATE DATABASE statements from dumps."
        fi
        ;;
      restore|clone)
        if [[ "$FULL_MODE" == "true" || "$GRANTS_MODE" == "true" || ${#TARGET_DBS[@]} -eq 0 ]]; then
          if [[ "$MYSQL_CAN_WRITE_GRANTS" != "true" ]]; then
            log_err "Refusing MySQL/MariaDB restore: restoring users/grants requires CREATE USER and WITH GRANT OPTION privileges (use --db <name> without --grants to restore database data only)."
            exit 1
          fi
        fi
        if [[ "$FULL_MODE" == "true" && "$MYSQL_CAN_DROP_DB" != "true" ]]; then
          log_err "Refusing MySQL/MariaDB --full restore: current user lacks DROP privilege required by full disaster-recovery dumps."
          exit 1
        fi
        if [[ "$MYSQL_CAN_CREATE_DB" != "true" ]]; then
          log_err "Refusing MySQL/MariaDB restore: current user lacks CREATE privilege."
          exit 1
        fi
        ;;
    esac
  fi

  if [[ "$need_pg" == "true" ]]; then
    inspect_pg_privileges

    case "$MODE" in
      backup)
        if [[ "$FULL_MODE" == "true" && "$PG_CAN_SUPERUSER" != "true" ]]; then
          log_err "Refusing PostgreSQL --full backup: pg_dumpall requires SUPERUSER privileges."
          exit 1
        fi
        ;;
      restore|clone)
        if [[ "$FULL_MODE" == "true" && "$PG_CAN_SUPERUSER" != "true" ]]; then
          log_err "Refusing PostgreSQL --full restore: full cluster restore requires SUPERUSER privileges."
          exit 1
        fi
        if [[ ( "$GRANTS_MODE" == "true" || ${#TARGET_DBS[@]} -eq 0 ) && "$PG_CAN_CREATEROLE" != "true" ]]; then
          log_err "Refusing PostgreSQL restore: restoring roles requires CREATEROLE or SUPERUSER privileges (use --db <name> without --grants to restore database data only)."
          exit 1
        fi
        if [[ ${#TARGET_DBS[@]} -gt 0 && "$PG_CAN_CREATEDB" != "true" ]]; then
          log_err "Refusing PostgreSQL restore: dropping/recreating target database(s) requires CREATEDB or SUPERUSER privileges."
          exit 1
        fi
        ;;
    esac
  fi
}

# Detect engine version tags (e.g., mysql8.4, mariadb11.4, pg16.4)
get_mysql_tag() {
  local raw_ver ver prefix="mysql"
  raw_ver=$("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -e "SELECT VERSION();" || echo "unknown")
  ver=$(printf '%s' "$raw_ver" | grep -oE '^[0-9]+\.[0-9]+' || echo "unknown")
  if [[ "$IS_MARIADB" == "true" || "${raw_ver,,}" == *mariadb* ]]; then
    prefix="mariadb"
  fi
  echo "${prefix}${ver}"
}

# PostgreSQL engine tag for archive names, e.g. pg16.4
get_pg_tag() {
  local ver
  ver=$(run_pg_cmd "psql -At -c \"SHOW server_version;\"" \
    | grep -oE '^[0-9]+(\.[0-9]+)?' || echo "unknown")
  echo "pg${ver}"
}

# Match a database name against TARGET_DBS (supports * and ? shell wildcards)
db_matches_target_patterns() {
  local candidate="$1"
  if [[ ${#TARGET_DBS[@]} -eq 0 ]]; then
    return 0
  fi
  for pat in "${TARGET_DBS[@]}"; do
    # shellcheck disable=SC2053
    if [[ "$candidate" == $pat ]]; then
      return 0
    fi
  done
  return 1
}

# Dump MySQL 8.0+ or MariaDB 10.4+ users, roles & grants safely (avoids ERROR 1133 on MariaDB roles/views)
#
# Every query is checked. Before, the account loops ran in pipelines with errors sent
# to /dev/null or "|| true", and the function returned the status of its last "echo" – so a
# failed query produced an incomplete grants file that try_step reported as OK.
# Now: listing failures abort immediately; per-account failures are reported on stderr, the
# remaining accounts are still processed (so all problems show in one run), and the function
# returns 1 at the end. Callers then discard the .tmp file and skip retention cleanup.
# -r (raw) is used for both flavors: without it, batch mode doubles backslashes, so a grant on
# `app\_db` was written as `app\\_db` (verified on MariaDB 11.4).
# Print_identified_with_as_hex exists from MySQL 8.0.17 on. On older servers the
# SET failed, so every SHOW CREATE USER failed and the grants dump aborted (8.0.0-8.0.16).
mysql_hex_ids_supported() {
  [[ "$IS_MARIADB" != "true" ]] || return 1
  local maj min pat
  IFS=. read -r maj min pat <<< "$(printf '%s' "$MYSQL_SERVER_VERSION" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || true)"
  [[ -n "$maj" ]] || return 0   # unknown format: assume a current server
  (( maj > 8 || (maj == 8 && (min > 0 || pat >= 17)) ))
}

# Query helper for the grants export: batch, no column names, raw (backslashes kept)
_mysql_grants_q() {
  "$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -r "$@" </dev/null
}

# Write CREATE ROLE / CREATE USER / GRANT statements of all non-system accounts to stdout
emit_mysql_grants_sql() {
  local tag="$1"
  local errors=0 list out item
  echo "-- MySQL/MariaDB (${tag}) Users, Roles & Grants Backup on ${HOST_TAG} (${BACKUP_DATE})"

  if [[ "$IS_MARIADB" == "true" ]]; then
    # 1. MariaDB roles (is_role = 'Y', empty Host in MariaDB 10.4+).
    #    MariaDB has no SHOW CREATE ROLE (ERROR 1064), so CREATE ROLE is generated here. All roles
    #    are created before any GRANT so that role-to-role grants find their target.
    if ! list=$(_mysql_grants_q -e "SELECT User FROM mysql.user WHERE is_role = 'Y' AND User != '' ORDER BY User;"); then
      log_err "Grants dump: cannot list MariaDB roles."
      return 1
    fi
    if [[ -n "$list" ]]; then
      while IFS= read -r item; do
        [[ -z "$item" ]] && continue
        # PUBLIC (MariaDB 10.11+) is a built-in pseudo-role: it is listed once something was
        # granted to it, but CREATE ROLE PUBLIC fails (ERROR 1959). Its grants are kept below.
        [[ "${item^^}" == "PUBLIC" ]] && continue
        echo "CREATE ROLE IF NOT EXISTS \`${item//\`/\`\`}\`;"
      done <<< "$list"
      echo ""
      while IFS= read -r item; do
        [[ -z "$item" ]] && continue
        if out=$(_mysql_grants_q -e "SHOW GRANTS FOR '${item//\'/\'\'}';"); then
          printf '%s\n' "$out" | sed 's/$/;/'
          echo ""
        else
          log_err "Grants dump: SHOW GRANTS FOR role '${item}' failed."
          errors=$((errors + 1))
        fi
      done <<< "$list"
    fi

    # 2. Regular MariaDB user accounts (is_role = 'N', non-empty Host, excluding internal accounts)
    if ! list=$(_mysql_grants_q -e "SELECT CONCAT('\'', REPLACE(User, '\'', '\'\''), '\'@\'', REPLACE(Host, '\'', '\'\''), '\'') FROM mysql.user WHERE COALESCE(is_role, 'N') = 'N' AND User NOT IN ('mysql.sys', 'mysql.session', 'mysql.infoschema', 'mariadb.sys') AND User != '' AND Host != '' ORDER BY User, Host;"); then
      log_err "Grants dump: cannot list MariaDB user accounts."
      return 1
    fi
    while IFS= read -r item; do
      [[ -z "$item" ]] && continue
      if ! out=$(_mysql_grants_q -e "SHOW CREATE USER ${item};"); then
        log_err "Grants dump: SHOW CREATE USER ${item} failed."
        errors=$((errors + 1))
        continue
      fi
      printf '%s\n' "$out" | sed 's/$/;/'
      if out=$(_mysql_grants_q -e "SHOW GRANTS FOR ${item};"); then
        printf '%s\n' "$out" | sed 's/$/;/'
      else
        log_err "Grants dump: SHOW GRANTS FOR ${item} failed."
        errors=$((errors + 1))
      fi
      echo ""
    done <<< "$list"
  else
    if ! list=$(_mysql_grants_q -e "SELECT CONCAT('\'', REPLACE(user, '\'', '\'\''), '\'@\'', REPLACE(host, '\'', '\'\''), '\'') FROM mysql.user WHERE user NOT IN ('mysql.sys', 'mysql.session', 'mysql.infoschema') AND user != '' AND host != '' ORDER BY user, host;"); then
      log_err "Grants dump: cannot list MySQL user accounts."
      return 1
    fi
    local hex_set="SET SESSION print_identified_with_as_hex = ON; "
    if ! mysql_hex_ids_supported; then
      hex_set=""
      log_warn "MySQL ${MYSQL_SERVER_VERSION} has no print_identified_with_as_hex (8.0.17+): password hashes are dumped as-is; accounts whose hash contains binary bytes (caching_sha2_password) may need a new password after a restore."
    fi
    while IFS= read -r item; do
      [[ -z "$item" ]] && continue
      # Hashes (caching_sha2_password) contain binary bytes -> print them as hex (MySQL >= 8.0.17);
      # otherwise many accounts cannot be created or cannot log in after a restore.
      if ! out=$(_mysql_grants_q -e "${hex_set}SHOW CREATE USER ${item};"); then
        log_err "Grants dump: SHOW CREATE USER ${item} failed."
        errors=$((errors + 1))
        continue
      fi
      # Without hex output (MySQL < 8.0.17) the hash literal holds raw bytes; a newline,
      # CR, tab or ^Z in it split the statement over several lines, and both the line-wise ";"
      # above and the restore's line parser cut it apart (ERROR 1410 for the account's GRANTs).
      # Write them as string escapes, which CREATE USER ... AS '...' reads back unchanged.
      out=${out//$'\n'/\\n}; out=${out//$'\r'/\\r}; out=${out//$'\t'/\\t}; out=${out//$'\x1a'/\\Z}
      printf '%s;\n' "$out"
      if out=$(_mysql_grants_q -e "SHOW GRANTS FOR ${item};"); then
        printf '%s\n' "$out" | sed 's/$/;/'
      else
        log_err "Grants dump: SHOW GRANTS FOR ${item} failed."
        errors=$((errors + 1))
      fi
      echo ""
    done <<< "$list"
  fi

  echo "FLUSH PRIVILEGES;"

  if [[ "$errors" -gt 0 ]]; then
    log_err "Grants dump: ${errors} account/role statement(s) failed; users & grants export is incomplete."
    return 1
  fi
}

# The databases of $1 (newline-separated) that are named by --db (all of them without --db)
filter_target_dbs() {
  local available="$1"
  if [[ ${#TARGET_DBS[@]} -eq 0 ]]; then
    printf '%s\n' "$available"
    return
  fi
  for tdb in "${TARGET_DBS[@]}"; do
    printf '%s\n' "$available" | grep -Fx "$tdb" || true
  done
}


# Filter a MySQL/MariaDB grants SQL stream so ONLY CREATE USER IF NOT EXISTS + GRANT statements
# targeting TARGET_DBS are emitted (never touches unrelated accounts or global grants).
filter_mysql_grants_for_dbs() {
  local target_csv
  target_csv=$(IFS=','; echo "${TARGET_DBS[*]}")

  SB_MARIADB="$IS_MARIADB" awk -v dbs_csv="$target_csv" '
    BEGIN {
      n = split(dbs_csv, arr, ",")
      for (i = 1; i <= n; i++) {
        db = arr[i]
        targets[db] = 1
        esc = db
        gsub(/_/, "\\_", esc)
        targets[esc] = 1
      }
      create_stmt = ""
      matched_count = 0
    }
    /^CREATE USER / {
      create_stmt = $0
      sub(/^CREATE USER /, "CREATE USER IF NOT EXISTS ", create_stmt)
      # Roles are not part of a --db scoped restore; a DEFAULT ROLE clause naming a
      # role that does not exist would fail the whole CREATE USER.
      sub(/ DEFAULT ROLE `[^`]*`@`[^`]*`(,`[^`]*`@`[^`]*`)*/, "", create_stmt)
      # MySQL role / locked account without password -> CREATE ROLE (see mysql_grants_restore_sql)
      if (ENVIRON["SB_MARIADB"] != "true" && create_stmt ~ /ACCOUNT LOCK/ \
          && (i = index(create_stmt, " IDENTIFIED WITH \047")) > 0) {
        rest = substr(create_stmt, i + 18)
        if (match(rest, /^[^\047]*\047/) && substr(rest, RLENGTH + 1) !~ /^ (AS|BY) /)
          create_stmt = "CREATE ROLE IF NOT EXISTS " substr(create_stmt, 27, i - 27) ";"
      }
      delete matched_grants
      matched_count = 0
      next
    }
    /^GRANT / {
      if (match($0, / ON `[^`]+`\./)) {
        raw = substr($0, RSTART + 5, RLENGTH - 7)
        if (raw in targets) {
          matched_grants[++matched_count] = $0
        }
      }
      next
    }
    /^$/ {
      if (create_stmt != "" && matched_count > 0) {
        print create_stmt
        for (j = 1; j <= matched_count; j++) {
          print matched_grants[j]
        }
        print ""
      }
      create_stmt = ""
      matched_count = 0
      next
    }
    END {
      if (create_stmt != "" && matched_count > 0) {
        print create_stmt
        for (j = 1; j <= matched_count; j++) {
          print matched_grants[j]
        }
        print ""
      }
      print "FLUSH PRIVILEGES;"
    }
  '
}

# Role names referenced (as owner or grantee) by PostgreSQL dump SQL on stdin, comma-separated.
pg_referenced_roles() {
  sed -nE \
    -e 's/^ALTER (DATABASE|SCHEMA|TABLE|SEQUENCE|VIEW|MATERIALIZED VIEW|FUNCTION|PROCEDURE|AGGREGATE|TYPE|DOMAIN) .* OWNER TO ([^;]+);$/\2/p' \
    -e 's/^(GRANT|REVOKE) .* (TO|FROM) ([^;]+);$/\3/p' \
  | tr ',' '\n' \
  | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/^"//; s/"$//' \
  | { grep -Ev '^(PUBLIC|postgres|pg_.*|)$' || true; } \
  | sort -u | paste -sd',' -
}

# Filter pg_dumpall -g SQL on stdin down to CREATE/ALTER ROLE + role GRANTs for the given roles.
pg_filter_globals_sql() {
  local roles_csv="$1"
  if [[ -z "$roles_csv" ]]; then
    cat >/dev/null
    echo "-- No non-system roles referenced in selected PostgreSQL database(s)"
    return 0
  fi
  awk -v roles_csv="$roles_csv" '
    BEGIN {
      n = split(roles_csv, arr, ",")
      for (i = 1; i <= n; i++) {
        r = arr[i]
        roles[r] = 1
        roles["\"" r "\""] = 1
      }
    }
    /^(CREATE|ALTER) ROLE / {
      tok = $3
      sub(/;$/, "", tok)
      if (tok in roles) {
        print $0
      }
      next
    }
    /^GRANT / {
      role1 = $2
      role2 = $4
      sub(/;$/, "", role2)
      if ((role1 in roles) || (role2 in roles)) {
        print $0
      }
      next
    }
  '
}

# Extract referenced role names from one or more PostgreSQL dump archives, then filter
# pg_dumpall -g SQL stream to only CREATE/ALTER/GRANT statements for those roles.
filter_pg_globals_for_dump_files() {
  local globals_file="$1"
  shift
  local roles_csv df
  roles_csv=$(for df in "$@"; do decompress_stream "$df"; done | pg_referenced_roles)
  decompress_stream "$globals_file" | pg_filter_globals_sql "$roles_csv"
}

# ------------------------------------------------------------------------------
# PostgreSQL MULTI archives are
#   <header> [pg_dumpall -g output] { "\connect postgres" + pg_dump -C <db> }...
# pg_dumpall -g contains no \connect line, so the globals section ends at the first
# "\connect postgres" line written by the backup. Role filtering must only touch that
# section: the old  grep -Ev '^(CREATE ROLE |ALTER ROLE |GRANT .+ TO )'  over the whole
# file also deleted every table/schema/sequence GRANT of the restored databases.
# ------------------------------------------------------------------------------
pg_multi_globals_section() {
  decompress_stream "$1" | sed '/^\\connect postgres$/,$d'
}

# Database part of a PostgreSQL MULTI archive: from the first "\connect postgres" on
pg_multi_db_section() {
  decompress_stream "$1" | sed -n '/^\\connect postgres$/,$p'
}

# Database names of a MULTI archive, from its file name (MULTI_<db1>-<db2>-...)
multi_archive_dbs() {
  archive_parse "$1" && [[ "$AP_KIND" == "MULTI" ]] && multi_slug_dbs "$AP_NAME" "$1"
  return 0
}

# Make role statements in PostgreSQL SQL (stdin -> stdout) safe to replay on a
# live cluster, so that every remaining ERROR is a real one:
#   CREATE ROLE x;                -> DO block that ignores "role already exists"
#                                    (the following ALTER ROLE still resets its attributes/password)
#   DROP ROLE IF EXISTS <self>;   -> skipped (pg_dumpall --clean; "current user cannot be dropped")
# COPY data blocks are passed through untouched.
pg_make_roles_idempotent() {
  SB_PG_USER="$PG_CURRENT_USER" awk '
    BEGIN { cu = ENVIRON["SB_PG_USER"] }
    incopy { print; if ($0 == "\\.") incopy = 0; next }
    /^COPY .* FROM stdin;$/ { incopy = 1; print; next }
    /^DROP ROLE IF EXISTS [^;]*;$/ {
      r = $0; sub(/^DROP ROLE IF EXISTS /, "", r); sub(/;$/, "", r); gsub(/"/, "", r)
      if (cu != "" && r == cu) { print "-- sqlbackup: skipped, the restoring role cannot drop itself: " $0; next }
      print; next
    }
    /^CREATE ROLE [^;]*;$/ {
      r = $0; sub(/^CREATE ROLE /, "", r); sub(/;$/, "", r)
      print "DO $sqlbackup$ BEGIN CREATE ROLE " r "; EXCEPTION WHEN duplicate_object THEN NULL; END $sqlbackup$;"
      next
    }
    { print }
  '
}

# Turn a MySQL/MariaDB users & grants export (stdin) into SQL that brings existing
# accounts back to the backup state instead of failing on them:
#   1. CREATE ROLE/USER IF NOT EXISTS for every role and account (without DEFAULT ROLE, which
#      may name a role created later in the file)
#   2. ALTER USER <acct> <options>  -> password/plugin, TLS, expiry, lock state as in the backup
#   3. REVOKE ALL PRIVILEGES, GRANT OPTION -> drop privileges granted after the backup
#      (MariaDB also drops role memberships here; MySQL keeps memberships granted later)
#   4. all GRANT / SET DEFAULT ROLE statements, now that every grantee and role exists
#   5. MySQL: ALTER USER <acct> DEFAULT ROLE ...
# The account running the restore ($MYSQL_CURRENT_ACCOUNT) is left completely untouched.
# Accounts are never dropped. Accounts created after the backup are kept as they are.
# GRANT PROXY statements are only replayed if the restoring account may grant PROXY; otherwise
# they are skipped with a warning (they would fail with ERROR 1698). REVOKE ALL does not touch
# proxy grants, so existing ones are kept either way.
mysql_grants_restore_sql() {
  SB_CUR="$MYSQL_CURRENT_ACCOUNT" SB_PROXY="$MYSQL_CAN_GRANT_PROXY" SB_MARIADB="$IS_MARIADB" awk '
    function norm(a) { gsub(/`/, "", a); return a }
    function bt(x) { gsub(/`/, "``", x); return x }
    # single-quoted string at the start of s (handles doubled quotes and backslash escapes) -> SQ_VAL, SQ_LEN
    function parse_sq(s,    i, c, v) {
      if (substr(s, 1, 1) != "\047") return 0
      v = ""
      for (i = 2; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\") { v = v substr(s, ++i, 1); continue }
        if (c == "\047") {
          if (substr(s, i + 1, 1) == "\047") { v = v c; i++; continue }
          SQ_VAL = v; SQ_LEN = i; return 1
        }
        v = v c
      }
      return 0
    }
    BEGIN { cu = ENVIRON["SB_CUR"]; can_proxy = (ENVIRON["SB_PROXY"] == "true"); mariadb = (ENVIRON["SB_MARIADB"] == "true"); nc = 0; na = 0; nr = 0; ng = 0; nd = 0; ns = 0; np = 0; skip = 0 }
    /^CREATE ROLE IF NOT EXISTS / {
      role = $0; sub(/^CREATE ROLE IF NOT EXISTS /, "", role); sub(/;$/, "", role)
      # MariaDB PUBLIC always exists and cannot be created (archives of older versions have it);
      # it is still reset and re-granted like the other roles
      if (toupper(role) != "`PUBLIC`" && toupper(role) != "PUBLIC") creates[++nc] = "CREATE ROLE IF NOT EXISTS " role ";"
      revokes[++nr] = "REVOKE ALL PRIVILEGES, GRANT OPTION FROM " role ";"
      skip = 0; next
    }
    # MySQL < 8.0.17 writes CREATE USER '\''u'\''@'\''h'\'' - rewrite to the `u`@`h` form below
    /^CREATE USER \047/ {
      rest = substr($0, 13)
      if (parse_sq(rest)) {
        u = SQ_VAL; rest = substr(rest, SQ_LEN + 1)
        if (substr(rest, 1, 1) == "@" && parse_sq(substr(rest, 2))) {
          h = SQ_VAL; rest = substr(rest, SQ_LEN + 2)
          $0 = "CREATE USER `" bt(u) "`@`" bt(h) "`" rest
        }
      }
    }
    /^CREATE USER `/ {
      line = $0; sub(/;$/, "", line)
      if (!match(line, /^CREATE USER `([^`]|``)*`@`([^`]|``)*`/)) { creates[++nc] = line ";"; next }
      acct = substr(line, 13, RLENGTH - 12)
      opts = substr(line, RLENGTH + 2)
      if (cu != "" && norm(acct) == cu) { skip = 1; skipped[++ns] = acct; next }
      skip = 0
      if (match(opts, /DEFAULT ROLE `[^`]*`@`[^`]*`(,`[^`]*`@`[^`]*`)*/)) {
        defaults[++nd] = "ALTER USER " acct " " substr(opts, RSTART, RLENGTH) ";"
        opts = substr(opts, 1, RSTART - 1) substr(opts, RSTART + RLENGTH)
        gsub(/  +/, " ", opts); sub(/^ /, "", opts); sub(/ $/, "", opts)
      }
      # MySQL roles (and other locked accounts) have no password: SHOW CREATE USER writes
      # "IDENTIFIED WITH <plugin>" without AS. Replaying that as CREATE USER fails on servers
      # with a password policy (validate_password: ERROR 1819), so it becomes CREATE ROLE,
      # which creates the same locked, password-less account; the other options follow
      # with ALTER USER.
      if (!mariadb && opts ~ /ACCOUNT LOCK/ && match(opts, /^IDENTIFIED WITH \047[^\047]*\047/) \
          && substr(opts, RLENGTH + 1) !~ /^ (AS|BY) /) {
        opts = substr(opts, RLENGTH + 1); sub(/^ /, "", opts)
        creates[++nc] = "CREATE ROLE IF NOT EXISTS " acct ";"
        if (opts != "") alters[++na] = "ALTER USER " acct " " opts ";"
        revokes[++nr] = "REVOKE ALL PRIVILEGES, GRANT OPTION FROM " acct ";"
        next
      }
      creates[++nc] = "CREATE USER IF NOT EXISTS " acct (opts != "" ? " " opts : "") ";"
      if (opts != "") alters[++na] = "ALTER USER " acct " " opts ";"
      revokes[++nr] = "REVOKE ALL PRIVILEGES, GRANT OPTION FROM " acct ";"
      next
    }
    /^$/ { skip = 0; next }
    /^GRANT PROXY ON / && !can_proxy { if (!skip) proxies[++np] = $0; next }
    /^(GRANT |SET DEFAULT ROLE )/ { if (!skip) grants[++ng] = $0; next }
    { next }
    END {
      for (i = 1; i <= np; i++) {
        print "[WARN] Skipped (restoring account " cu " cannot grant PROXY): " proxies[i] > "/dev/stderr"
      }
      print "-- sqlbackup: users & grants restore (idempotent replay)"
      for (i = 1; i <= ns; i++) print "-- sqlbackup: skipped the restoring account " skipped[i]
      for (i = 1; i <= nc; i++) print creates[i]
      for (i = 1; i <= na; i++) print alters[i]
      for (i = 1; i <= nr; i++) print revokes[i]
      for (i = 1; i <= ng; i++) print grants[i]
      for (i = 1; i <= nd; i++) print defaults[i]
      print "FLUSH PRIVILEGES;"
    }
  '
}

# Run a client that must keep going after a failed statement (a half-applied
# users/roles restore is worse than one that applies everything it can), but never report
# success when a statement failed. stderr is captured, shown, and searched for errors.
#   $1 = label, $2 = ERE matching an error line; the client command follows.
run_client_checked() {
  local label="$1" err_re="$2"
  shift 2
  local errf rc=0 nerr=0
  errf=$(mktemp "${TMPDIR:-/tmp}/sqlbackup-client.XXXXXX")
  "$@" 2>"$errf" >/dev/null || rc=$?
  if [[ -s "$errf" ]]; then
    cat "$errf" >&2
  fi
  nerr=$(grep -cE "$err_re" "$errf" || true)
  rm -f "$errf"
  if [[ "$nerr" -gt 0 ]]; then
    log_err "${label}: ${nerr} statement(s) failed (errors above); the restore is incomplete."
    return 1
  fi
  if [[ "$rc" -ne 0 ]]; then
    log_err "${label}: client exited with code ${rc}."
    return 1
  fi
  return 0
}

# MySQL/MariaDB client in --force mode with error detection (SQL on stdin)
mysql_force_checked() {
  run_client_checked "${MYSQL_BIN} restore" '^ERROR [0-9]+' \
    "$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" --max-allowed-packet="$MYSQL_MAX_PACKET" --force
}

# psql with ON_ERROR_STOP=0 and error detection (SQL on stdin)
psql_continue_checked() {
  run_client_checked "psql restore" '(^|: )(ERROR|FATAL|PANIC):' \
    run_pg_cmd "psql -v ON_ERROR_STOP=0 -d postgres"
}

# Terminate connections to the given PostgreSQL databases (names as arguments)
pg_terminate_connections() {
  local list="" d
  for d in "$@"; do
    list+="${list:+, }'${d//\'/\'\'}'"
  done
  [[ -z "$list" ]] && return 0
  # SQL goes to psql on stdin - before, it was embedded in the "su -c" command line,
  # where a database name containing $(...) or a double quote was run as shell code.
  pg_admin_sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname IN (${list}) AND pid <> pg_backend_pid();" >/dev/null
}

# ------------------------------------------------------------------------------
# Archive names  <engineVer>_<payload>_<host>_<YYYY-MM-DD_HHMM>.sql.<gz|bz2>
#   payload = FULL | grants (MySQL/MariaDB) | globals (PostgreSQL) | MULTI_<db1>-<db2>-...
#             | <db>
# Database names are encoded for file names: every byte outside [A-Za-z0-9_.] becomes %XX
# (so '-', '/', '%', glob characters, spaces, quotes never appear raw), and a name starting
# with a reserved word (FULL, MULTI, grants, globals) gets its first character encoded.
# The kind of an archive is read from the payload's POSITION, never by searching the whole
# name for "_FULL_" etc. (before, a database called "x_FULL_y" or "a_grants_b" was neither
# restored nor pruned, and names with '-' broke MULTI archives). Archives written by older
# versions (unencoded names) are still read.
# ------------------------------------------------------------------------------
SB_NAME_SAFE='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.'

# Database name -> file-name form (see above); plain names are returned unchanged
name_encode() {
  local s="$1" out="" hex b i plain=true
  for ((i = 0; i < ${#s}; i++)); do
    [[ "$SB_NAME_SAFE" == *"${s:i:1}"* ]] || { plain=false; break; }
  done
  if [[ "$plain" == "true" && -n "$s" && ! "$s" =~ ^(FULL|MULTI|grants|globals)(_|$) ]]; then
    printf '%s' "$s"
    return 0
  fi
  for hex in $(printf '%s' "$s" | od -An -v -tx1); do
    printf -v b '%b' "\\x${hex}"
    if [[ ${#b} -eq 1 && "$SB_NAME_SAFE" == *"$b"* ]]; then out+="$b"; else out+="%${hex^^}"; fi
  done
  if [[ "$s" =~ ^(FULL|MULTI|grants|globals)(_|$) ]]; then
    printf -v hex '%02X' "'${s:0:1}"
    out="%${hex}${out:1}"
  fi
  printf '%s' "$out"
}

# File-name form -> database name (%XX sequences decoded)
name_decode() {
  local s="${1//\\/\\\\}"
  printf '%b' "${s//%/\\x}"
}

# MULTI payload slug for newline-separated DB names
format_db_slug() {
  local db slug=""
  while IFS= read -r db; do
    [[ -z "$db" ]] && continue
    slug+="${slug:+-}$(name_encode "$db")"
  done <<< "$1"
  printf '%s\n' "${slug:-none}"
}

# A file name may have at most 255 bytes. When "<tag>_MULTI_<slug>_<host>_<ts>.<ext>.tmp"
# would be longer (many or long database names), the archive is named
#   <tag>_MULTI_+<count>dbs_<sha256 of the slug, 16 hex>_<host>_<ts>.<ext>
# and the full slug is stored in the archive's header line "-- sqlbackup-dbs: <slug>".
# Before, the dump failed with "File name too long". ('+' never occurs in an encoded name.)
#   $1 = full slug, $2 = file name length without the slug
multi_file_slug() {
  local slug="$1" fixed="$2" n
  if (( ${#slug} + fixed <= 255 )); then
    printf '%s\n' "$slug"
    return 0
  fi
  n=$(printf '%s' "$slug" | tr '-' '\n' | grep -c . || true)
  printf '+%sdbs_%s\n' "$n" "$(printf '%s' "$slug" | sha256sum | cut -c1-16)"
}

# Full slug from the header of a MULTI archive (hashed names)
multi_header_slug() {
  { decompress_stream "$1" 2>/dev/null | head -n 5 | sed -n 's/^-- sqlbackup-dbs: //p' | head -n 1; } || true
}

# Decoded DB names of a MULTI slug, one per line ($2: archive path, needed for hashed slugs)
multi_slug_dbs() {
  local slug="$1" part parts=()
  if [[ "$slug" == +* ]]; then
    slug=""
    [[ -n "${2:-}" && -f "${2:-}" ]] && slug=$(multi_header_slug "$2")
    if [[ -z "$slug" ]]; then
      log_warn "Cannot read the database list of MULTI archive ${2:-$1} (missing '-- sqlbackup-dbs:' header)."
      return 0
    fi
  fi
  IFS='-' read -ra parts <<< "$slug"
  for part in "${parts[@]+"${parts[@]}"}"; do
    [[ -n "$part" ]] && printf '%s\n' "$(name_decode "$part")"
  done
  return 0
}

# Parse an archive path/name into AP_FAMILY (mysql|pg; MariaDB counts as mysql),
# AP_KIND (FULL|grants|globals|MULTI|db), AP_NAME (decoded DB name; MULTI: the raw slug),
# AP_TS. Returns 1 for anything that is not a finished archive.
AP_FAMILY="" AP_KIND="" AP_NAME="" AP_TS="" AP_HOST="" AP_PATH=""
archive_parse() {
  local base="${1##*/}" payload
  AP_PATH="$1"
  [[ "$base" =~ ^(mysql|mariadb|pg)([^_]*)_(.+)_([^_]+)_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4})\.sql\.(gz|bz2)$ ]] || return 1
  AP_FAMILY="${BASH_REMATCH[1]}"
  [[ "$AP_FAMILY" == "mariadb" ]] && AP_FAMILY="mysql"
  payload="${BASH_REMATCH[3]}"
  AP_HOST="${BASH_REMATCH[4]}"
  AP_TS="${BASH_REMATCH[5]}"
  AP_NAME=""
  if [[ "$payload" == "FULL" ]]; then
    AP_KIND="FULL"
  elif [[ "$payload" == "grants" && "$AP_FAMILY" == "mysql" ]]; then
    AP_KIND="grants"
  elif [[ "$payload" == "globals" && "$AP_FAMILY" == "pg" ]]; then
    AP_KIND="globals"
  elif [[ "$payload" == MULTI_* ]]; then
    AP_KIND="MULTI"
    AP_NAME="${payload#MULTI_}"
  else
    AP_KIND="db"
    AP_NAME=$(name_decode "$payload")
  fi
  return 0
}

# Decoded database name of a per-DB archive (empty for any other archive)
archive_payload() {
  archive_parse "$1" && [[ "$AP_KIND" == "db" ]] && printf '%s\n' "$AP_NAME"
  return 0
}

# Archives of several hosts can share one BACKUP_DIR (the host is part of every
# archive name). Before, restore/expire/retention ignored it: a restore could pick another
# host's newest set and a host's retention pruned the other hosts' archives.
# ARCHIVE_HOST (set by resolve_archive_host / the backup mode) limits every archive lookup to
# one host; empty = all hosts (--list without --from-host).
ARCHIVE_HOST=""

# Finished archives in BACKUP_DIR (sorted paths) of ARCHIVE_HOST; extra find tests as arguments
archive_find() {
  [[ -d "$BACKUP_DIR" ]] || return 0
  local f
  while IFS= read -r f; do
    if [[ -n "$ARCHIVE_HOST" ]]; then
      archive_parse "$f" || continue
      [[ "$AP_HOST" == "$ARCHIVE_HOST" ]] || continue
    fi
    printf '%s\n' "$f"
  done < <(find "$BACKUP_DIR" -maxdepth 1 -type f \( -name '*.sql.gz' -o -name '*.sql.bz2' \) "$@" | sort)
}

# All finished archives of ARCHIVE_HOST (sorted paths)
list_archives() {
  archive_find
}

# Host tags of the archives of the active engine(s), one per line
archive_hosts() {
  local f fams
  fams=" $(active_engine_keys | paste -sd' ' -) "
  while IFS= read -r f; do
    archive_parse "$f" || continue
    [[ "$fams" == *" $AP_FAMILY "* ]] && printf '%s\n' "$AP_HOST"
  done < <(ARCHIVE_HOST="" archive_find)
  return 0
}

# Restore / expire: use --from-host, else this host's archives, else those of the only host
# present. Several other hosts and none of this one: refuse (which one is meant is unknowable).
resolve_archive_host() {
  if [[ -n "$FROM_HOST" ]]; then
    ARCHIVE_HOST="$FROM_HOST"
    [[ "$FROM_HOST" != "$HOST_TAG" ]] && log "INFO:  Using archives of host '${FROM_HOST}' (--from-host)"
    return 0
  fi
  local hosts others
  hosts=$(archive_hosts | LC_ALL=C sort -u)
  [[ -z "$hosts" ]] && { ARCHIVE_HOST="$HOST_TAG"; return 0; }
  others=$(printf '%s\n' "$hosts" | grep -vxF -- "$HOST_TAG" | paste -sd' ' - || true)
  if grep -qxF -- "$HOST_TAG" <<< "$hosts"; then
    ARCHIVE_HOST="$HOST_TAG"
    [[ -n "$others" ]] && log "INFO:  Using archives of this host (${HOST_TAG}); other hosts in ${BACKUP_DIR}: ${others} (select one with --from-host)"
  elif [[ "$others" != *" "* ]]; then
    ARCHIVE_HOST="$others"
    log "INFO:  Using archives of host '${others}' (this host, ${HOST_TAG}, has none in ${BACKUP_DIR})"
  else
    log_err "${BACKUP_DIR} holds archives of several hosts (${others}) and none of this host (${HOST_TAG}). Choose one with --from-host <host>."
    exit 2
  fi
  return 0
}

# archives_where <mysql|pg> <kind> [<timestamp> [<db name>]] -> matching archive paths
archives_where() {
  local fam="$1" kind="$2" ts="${3:-}" want_name=false want="" f
  if [[ $# -ge 4 ]]; then want_name=true; want="$4"; fi
  while IFS= read -r f; do
    archive_parse "$f" || continue
    [[ "$AP_FAMILY" == "$fam" && "$AP_KIND" == "$kind" ]] || continue
    [[ -z "$ts" || "$AP_TS" == "$ts" ]] || continue
    [[ "$want_name" == "false" || "$AP_NAME" == "$want" ]] || continue
    printf '%s\n' "$f"
  done < <(list_archives)
}

# ------------------------------------------------------------------------------
# Database names are data, never shell or connection-string syntax.
#   sh_quote          POSIX single-quoting for strings run via "su -l postgres -c"
#   pg_dbname_conninfo  dbname='...' with libpq escaping (a bare name containing '=' would
#                     be read by pg_dump as a connection string, e.g. "host=other dbname=x")
# ------------------------------------------------------------------------------
sh_quote() {
  printf "'%s'" "${1//"'"/"'\\''"}"
}

# dbname='...' conninfo for a database name (libpq quoting of \ and ')
pg_dbname_conninfo() {
  local v="${1//\\/\\\\}"
  v="${v//"'"/"\\'"}"
  printf "dbname='%s'" "$v"
}

# pg_dump command line (for run_pg_cmd / display) for database $1, extra options after it
pg_dump_cmd() {
  local db="$1"
  shift
  printf '%s pg_dump %s-d %s' "$NICE_CMD" "${*:+$* }" "$(sh_quote "$(pg_dbname_conninfo "$db")")"
}

# ------------------------------------------------------------------------------
# Restore timestamp selection, scoped to the requested engine(s) and DB(s).
# Before, "latest" was the newest timestamp of ANY per-DB/grants archive in BACKUP_DIR,
# regardless of --engine/--db. An ad-hoc "--db x" backup (which also writes a full grants
# file) thus became "the latest set": a plain --restore restored only x + all grants and
# reported success, and "--restore --db y" aborted because y had no archive at that time.
#
# Complete per-DB runs (no --db, no --onefile/--full, no failed item for that engine) now
# leave a marker file  BACKUP_DIR/.complete_<mysql|pg>_<timestamp>  (pruned by retention).
# ------------------------------------------------------------------------------
log_warn() {
  local line
  line="[$(timestamp)] [WARN] $*"
  if [[ "$SILENT_OK" == "true" ]]; then
    LOG_BUFFER+="${line}"$'\n'      # --silent-ok: shown with the trace only if the run fails
  else
    echo "$line" >&2
  fi
}

# Engine keys active for this run: "mysql" (includes MariaDB) and/or "pg"
active_engine_keys() {
  [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) ]] && echo "mysql"
  [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) ]] && echo "pg"
  return 0
}

# One line per finished archive: <engine>|<timestamp>|<kind>|<name>   (engine: mysql or pg)
archive_index() {
  local f
  while IFS= read -r f; do
    archive_parse "$f" || continue
    printf '%s|%s|%s|%s\n' "$AP_FAMILY" "$AP_TS" "$AP_KIND" "$AP_NAME"
  done < <(list_archives)
}

# index_ts <index> <engine> <kind> [<db>]  -> sorted unique timestamps
#   kind=grants : grants (mysql) / globals (pg) archive
#   kind=perdb  : any per-DB archive (not FULL / MULTI / grants / globals)
#   kind=db     : per-DB archive whose database name is exactly <db>
index_ts() {
  local idx="$1" eng="$2" kind="$3" db="${4:-}"
  [[ -z "$idx" ]] && return 0
  printf '%s\n' "$idx" | SB_DB="$db" awk -F'|' -v eng="$eng" -v kind="$kind" '
    $1 != eng { next }
    { name = substr($0, length($1) + length($2) + length($3) + 4) }
    kind == "grants" { if ($3 == "grants" || $3 == "globals") print $2; next }
    $3 != "db" { next }
    kind == "perdb" { print $2; next }
    kind == "db" && name == ENVIRON["SB_DB"] { print $2 }
  ' | sort -u
}

# Complete-run markers of an engine: "<timestamp>|<host>|<path>" per line, sorted by timestamp.
# Markers are named .complete_<eng>_<host>_<ts> (two hosts sharing BACKUP_DIR wrote the
# same .complete_<eng>_<ts> before); for older markers the host comes from their host= line.
marker_files() {
  local eng="$1" f base host
  [[ -d "$BACKUP_DIR" ]] || return 0
  while IFS= read -r f; do
    base="${f##*/}"
    [[ "$base" =~ ^\.complete_${eng}_(([A-Za-z0-9.-]+)_)?([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4})$ ]] || continue
    host="${BASH_REMATCH[2]}"
    [[ -z "$host" ]] && host=$(sed -n 's/^host=//p' "$f" 2>/dev/null | head -n 1 || true)
    printf '%s|%s|%s\n' "${BASH_REMATCH[3]}" "$host" "$f"
  done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name ".complete_${eng}_*")  | LC_ALL=C sort
}

# Incomplete marked sets: what a marked set lacks now, one item per line (empty = complete).
# A marker lists the set's databases (db=<encoded name>) and whether it has a grants/globals
# archive; markers of older versions only hold the database count. Before, the marker alone
# made a timestamp "complete", so after "--expire --db x" (or a manual delete) removed x from
# that set, a plain --restore still chose it and silently restored the set without x.
#   $1 = engine, $2 = timestamp, $3 = marker file, $4 = archive_index output
marker_set_missing() {
  local eng="$1" ts="$2" mf="$3" idx="$4" line enc name n have
  local -A present=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && present["$line"]=1
  done < <(printf '%s\n' "$idx" | awk -F'|' -v e="$eng" -v t="$ts" '$1 == e && $2 == t')
  if grep -q '^db=' "$mf" 2>/dev/null; then
    while IFS= read -r enc; do
      name=$(name_decode "$enc")
      [[ -n "${present["${eng}|${ts}|db|${name}"]-}" ]] || printf 'database %s\n' "$name"
    done < <(sed -n 's/^db=//p' "$mf")
    if grep -qx 'grants=yes' "$mf" \
       && [[ -z "${present["${eng}|${ts}|grants|"]-}${present["${eng}|${ts}|globals|"]-}" ]]; then
      printf 'users & grants archive\n'
    fi
  else
    n=$(sed -n 's/^databases=//p' "$mf" | head -n 1)
    have=$(printf '%s\n' "${!present[@]}" | grep -c "^${eng}|${ts}|db|" || true)
    if [[ "$n" =~ ^[0-9]+$ ]] && (( have < n )); then
      printf '%s of %s database archive(s)\n' "$(( n - have ))" "$n"
    fi
  fi
  return 0
}

# Timestamps of complete per-DB runs for an engine (ARCHIVE_HOST's markers whose set is intact)
complete_marker_ts() {
  local eng="$1" idx="${2:-}" ts host mf missing
  [[ -n "$idx" ]] || idx=$(archive_index)
  while IFS='|' read -r ts host mf; do
    [[ -z "$ARCHIVE_HOST" || -z "$host" || "$host" == "$ARCHIVE_HOST" ]] || continue
    missing=$(marker_set_missing "$eng" "$ts" "$mf" "$idx")
    if [[ -n "$missing" ]]; then
      log_warn "Backup set ${eng} ${ts} is no longer complete (missing: $(printf '%s\n' "$missing" | paste -sd',' - | sed 's/,/, /g')); not used as the latest set."
      continue
    fi
    printf '%s\n' "$ts"
  done < <(marker_files "$eng")
}

# Prune this host's markers older than N days, but never the newest one (its archives
# are kept as the newest of their series)
prune_complete_markers() {
  local eng="$1" days="$2" mode="${3:-delete}" ts host mf newest=""
  local mine=()
  while IFS='|' read -r ts host mf; do
    [[ -z "$host" || "$host" == "$HOST_TAG" ]] || continue
    mine+=("$mf")
    newest="$mf"
  done < <(marker_files "$eng")
  for mf in "${mine[@]+"${mine[@]}"}"; do
    [[ "$mf" == "$newest" ]] && continue
    [[ -n "$(find "$mf" -maxdepth 0 -mmin +"$((days * 1440))" 2>/dev/null)" ]] || continue
    if [[ "$mode" == "dry" ]]; then log_dry "rm -f $(printf '%q' "$mf")"; else rm -f "$mf"; fi
  done
  return 0
}

# Timestamps (newline-separated) present in both $1 and $2
ts_intersect() {
  comm -12 <(printf '%s\n' "$1" | sed '/^$/d' | sort -u) <(printf '%s\n' "$2" | sed '/^$/d' | sort -u)
}

# Timestamps (newline-separated) present in $1 or $2, sorted and unique
ts_union() {
  printf '%s\n%s\n' "$1" "$2" | sed '/^$/d' | sort -u
}

# Print the newest timestamp usable for a per-DB / grants-only restore (empty if none).
#   grants only (--grants, no --db): a grants/globals archive for EVERY requested engine
#   --db a,b                       : an exact-name archive for EVERY requested DB
#                                    (+ grants/globals for every engine with --grants)
#   everything (no --db)           : a complete-run marker + archives for EVERY engine
#                                    (directories without markers: legacy rule + warning)
select_perdb_restore_ts() {
  local grants_only="$1"
  local idx engines eng tdb s result="" have=false
  idx=$(archive_index)
  engines=$(active_engine_keys)

  _sel_acc() {
    if [[ "$have" == "false" ]]; then result="$1"; have=true
    else result=$(ts_intersect "$result" "$1"); fi
  }

  if [[ "$grants_only" == "true" ]]; then
    for eng in $engines; do _sel_acc "$(index_ts "$idx" "$eng" grants)"; done
  elif [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
    for tdb in "${TARGET_DBS[@]}"; do
      s=""
      for eng in $engines; do s=$(ts_union "$s" "$(index_ts "$idx" "$eng" db "$tdb")"); done
      _sel_acc "$s"
    done
    if [[ "$GRANTS_MODE" == "true" ]]; then
      for eng in $engines; do _sel_acc "$(index_ts "$idx" "$eng" grants)"; done
    fi
  else
    local markers avail
    for eng in $engines; do
      avail=$(ts_union "$(index_ts "$idx" "$eng" perdb)" "$(index_ts "$idx" "$eng" grants)")
      markers=$(complete_marker_ts "$eng" "$idx")
      if [[ -n "$markers" ]]; then
        _sel_acc "$(ts_intersect "$markers" "$avail")"
      elif marker_files "$eng" | awk -F'|' -v h="$ARCHIVE_HOST" 'h == "" || $2 == "" || $2 == h { f = 1 } END { exit !f }'; then
        _sel_acc ""   # markers exist, but no marked set is intact any more (warned above)
      else
        log_warn "No complete-run markers (.complete_${eng}_*) in ${BACKUP_DIR} (backups made by an older sqlbackup.sh version?)."
        log_warn "Falling back to the newest ${eng} archive timestamp; it may belong to an ad-hoc --db backup. Check the restore plan or pass -t."
        _sel_acc "$avail"
      fi
    done
  fi

  printf '%s\n' "$result" | sed '/^$/d' | tail -n 1
}

# Per-DB archives of a timestamp whose database name matches EXACTLY
# (a pattern like "mysql*_${db}_*" would also match "${db}_dev").
#   $1 = prefixes (e.g. "mysql mariadb" or "pg"), $2 = database, $3 = timestamp
find_db_archives_exact() {
  local prefixes="$1" tdb="$2" ts="$3" fam="mysql"
  [[ "$prefixes" == "pg" ]] && fam="pg"
  archives_where "$fam" db "$ts" "$tdb"
}

# Check if a MULTI_<slug> archive matches TARGET_DBS:
#   mode="any"   -> at least one DB in slug matches TARGET_DBS (supports * and ? wildcards)
#   mode="all"   -> every DB in slug matches TARGET_DBS literally (subset/equal)
#   mode="exact" -> the set of DBs in slug equals TARGET_DBS literally (order-independent)
multi_slug_matches_targets() {
  local multi_slug="$1"
  local mode="$2"

  local multi_dbs=()
  mapfile -t multi_dbs < <(multi_slug_dbs "$multi_slug" "${3:-}")

  local sanitized_targets=()
  for tdb in "${TARGET_DBS[@]}"; do
    sanitized_targets+=("$(printf '%s' "$tdb" | tr -cd 'a-zA-Z0-9.*?_-')")
  done

  if [[ "$mode" == "any" ]]; then
    for i in "${!TARGET_DBS[@]}"; do
      local pat_raw="${TARGET_DBS[$i]}"
      local pat_san="${sanitized_targets[$i]}"
      for mdb in "${multi_dbs[@]}"; do
        # shellcheck disable=SC2053
        if [[ "$mdb" == $pat_raw || "$mdb" == $pat_san ]]; then
          return 0
        fi
      done
    done
    return 1
  fi

  # Verify every mdb in multi_dbs is in TARGET_DBS (literal match for expire/restore)
  for mdb in "${multi_dbs[@]}"; do
    local found=false
    for i in "${!TARGET_DBS[@]}"; do
      if [[ "$mdb" == "${TARGET_DBS[$i]}" || "$mdb" == "${sanitized_targets[$i]}" ]]; then
        found=true
        break
      fi
    done
    [[ "$found" == "false" ]] && return 1
  done

  if [[ "$mode" == "all" ]]; then
    return 0
  fi

  # For mode="exact", also verify every target DB is present in multi_dbs
  for i in "${!TARGET_DBS[@]}"; do
    local found=false
    for mdb in "${multi_dbs[@]}"; do
      if [[ "$mdb" == "${TARGET_DBS[$i]}" || "$mdb" == "${sanitized_targets[$i]}" ]]; then
        found=true
        break
      fi
    done
    [[ "$found" == "false" ]] && return 1
  done

  return 0
}

# Shared archive filter used by --list (multi_match=any), --expire (multi_match=all), and --restore --onefile (multi_match=exact)
# Usage: collect_matching_archives <multi_match: any|all|exact> <strict_tier: true|false> [max_age_days]
collect_matching_archives() {
  local multi_match="$1"
  local strict_tier="$2"
  local age_days="${3:-}"

  local find_args=()
  if [[ -n "$age_days" && "$age_days" -gt 0 ]]; then
    # Older than N*24h. "-mtime +N" only matched files older than N+1 full days.
    find_args+=(-mmin +"$((age_days * 1440))")
  fi

  local all_candidates=()
  while IFS= read -r f; do
    [[ -n "$f" ]] && all_candidates+=("$f")
  done < <(archive_find "${find_args[@]+"${find_args[@]}"}")

  for f in "${all_candidates[@]+"${all_candidates[@]}"}"; do
    local base
    base=$(basename "$f")
    archive_parse "$f" || continue

    # 1. Engine filter (matches both mysql* and mariadb* for --engine mysql)
    if [[ "$TARGET_ENGINE" == "mysql" && "$base" != mysql* && "$base" != mariadb* ]]; then
      continue
    fi
    if [[ "$TARGET_ENGINE" == "postgres" && "$base" != pg* ]]; then
      continue
    fi

    # 2. --grants filter (when used with --list)
    if [[ "$GRANTS_MODE" == "true" && "$MODE" == "list" ]]; then
      if [[ "$AP_KIND" != "grants" && "$AP_KIND" != "globals" ]]; then
        continue
      fi
      printf '%s\n' "$f"
      continue
    fi

    # 3. --full tier filter
    if [[ "$FULL_MODE" == "true" ]]; then
      [[ "$AP_KIND" != "FULL" ]] && continue
    elif [[ "$strict_tier" == "true" ]]; then
      [[ "$AP_KIND" == "FULL" ]] && continue
    fi

    # 4. --db filter
    if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
      # Skip FULL, grants, and globals when filtering by specific DB(s)
      if [[ "$AP_KIND" != "db" && "$AP_KIND" != "MULTI" ]]; then
        continue
      fi
      local payload="$AP_NAME"

      local db_hit=false
      if [[ "$AP_KIND" == "MULTI" ]]; then
        local multi_slug="$AP_NAME"
        if multi_slug_matches_targets "$multi_slug" "$multi_match" "$f"; then
          db_hit=true
        fi
      elif [[ "$multi_match" == "any" ]]; then
        if db_matches_target_patterns "$payload"; then
          db_hit=true
        fi
      elif [[ "$multi_match" != "exact" ]]; then
        for tdb in "${TARGET_DBS[@]}"; do
          if [[ "$payload" == "$tdb" ]]; then
            db_hit=true
            break
          fi
        done
      fi

      [[ "$db_hit" == "false" ]] && continue
    fi

    printf '%s\n' "$f"
  done
}

# ------------------------------------------------------------------------------
# Retention / expire helpers
#   - age is "older than N*24 hours" (find -mmin), not "-mtime +N" (N+1 full days)
#   - the newest archive of every series (engine family + kind + database / database set)
#     is never deleted, unless --expire is run with --include-latest. A database whose
#     backups stopped (dropped, renamed, or failing) thus keeps its last good archive, and
#     "--expire 0" cannot wipe the backup directory.
# ------------------------------------------------------------------------------
archive_series_key() {   # uses AP_* of the last archive_parse
  local name="$AP_NAME"
  if [[ "$AP_KIND" == "MULTI" ]]; then
    name=$(multi_slug_dbs "$AP_NAME" "$AP_PATH" | LC_ALL=C sort | paste -sd'/' -)
    [[ -n "$name" ]] || name="$AP_NAME"
  fi
  printf '%s|%s|%s|%s' "$AP_FAMILY" "$AP_HOST" "$AP_KIND" "$name"
}

declare -A SERIES_NEWEST=()
# SERIES_NEWEST[<series key>] = newest timestamp of every archive series (see archive_series_key)
build_series_newest() {
  SERIES_NEWEST=()
  local f key
  while IFS= read -r f; do
    archive_parse "$f" || continue
    key=$(archive_series_key)
    if [[ -z "${SERIES_NEWEST[$key]-}" || "${SERIES_NEWEST[$key]}" < "$AP_TS" ]]; then
      SERIES_NEWEST[$key]="$AP_TS"
    fi
  done < <(list_archives)
}

# Split the paths in the array named $1 into KEEP_LATEST_DELETE / KEEP_LATEST_KEPT
KEEP_LATEST_DELETE=()
KEEP_LATEST_KEPT=()
split_keep_latest() {
  local -n _cands="$1"
  local f key
  KEEP_LATEST_DELETE=()
  KEEP_LATEST_KEPT=()
  build_series_newest
  for f in "${_cands[@]+"${_cands[@]}"}"; do
    if archive_parse "$f"; then
      key=$(archive_series_key)
      if [[ "${SERIES_NEWEST[$key]-}" == "$AP_TS" ]]; then
        KEEP_LATEST_KEPT+=("$f")
        continue
      fi
    fi
    KEEP_LATEST_DELETE+=("$f")
  done
}

# Retention candidates: archives of engine family $1 (mysql|pg), tier $2 (FULL: FULL archives;
# DB: per-DB, grants/globals and MULTI archives), older than $3 days.
retention_candidates() {
  local fam="$1" tier="$2" days="$3" f
  [[ -d "$BACKUP_DIR" ]] || return 0
  while IFS= read -r f; do
    archive_parse "$f" || continue
    [[ "$AP_FAMILY" == "$fam" ]] || continue
    case "${tier}:${AP_KIND}" in
      FULL:FULL|DB:db|DB:grants|DB:globals|DB:MULTI) printf '%s\n' "$f" ;;
    esac
  done < <(archive_find -mmin +"$((days * 1440))")
}

# MULTI archives in automatic retention (runs over all databases) and --expire. A MULTI archive
# is the only one of its database set unless the same set is bundled again, so "newest of its
# series" would keep every one-off "--db a,b --onefile" archive forever. Instead a MULTI archive
# is kept only while it holds the newest backup of at least one of its databases (no newer
# per-DB or MULTI archive of that database, same engine family and host); otherwise it is
# moved from KEEP_LATEST_KEPT to KEEP_LATEST_DELETE. Run after split_keep_latest.
retention_resolve_multi() {
  local f d covering key
  local -A newest=()
  while IFS= read -r f; do
    archive_parse "$f" || continue
    case "$AP_KIND" in
      db)    key="${AP_FAMILY}|${AP_HOST}|${AP_NAME}"
             [[ "${newest[$key]-}" < "$AP_TS" ]] && newest[$key]="$AP_TS" ;;
      MULTI) while IFS= read -r d; do
               [[ -z "$d" ]] && continue
               key="${AP_FAMILY}|${AP_HOST}|${d}"
               [[ "${newest[$key]-}" < "$AP_TS" ]] && newest[$key]="$AP_TS"
             done < <(multi_slug_dbs "$AP_NAME" "$f") ;;
    esac
  done < <(list_archives)
  local kept=()
  for f in "${KEEP_LATEST_KEPT[@]+"${KEEP_LATEST_KEPT[@]}"}"; do
    if archive_parse "$f" && [[ "$AP_KIND" == "MULTI" ]]; then
      local ts="$AP_TS" name="$AP_NAME" pfx="${AP_FAMILY}|${AP_HOST}|" mdbs
      mdbs=$(multi_slug_dbs "$name" "$f")
      covering=false
      [[ -z "$mdbs" ]] && covering=true   # database list unreadable: keep it rather than guess
      while IFS= read -r d; do
        [[ -n "$d" && "${newest[${pfx}${d}]-}" == "$ts" ]] && { covering=true; break; }
      done <<< "$mdbs"
      if [[ "$covering" != "true" ]]; then
        KEEP_LATEST_DELETE+=("$f")
        continue
      fi
    fi
    kept+=("$f")
  done
  KEEP_LATEST_KEPT=("${kept[@]+"${kept[@]}"}")
}

# ==============================================================================
# LIST-DBS MODE (-ld / --list-dbs)
# ==============================================================================
do_list_dbs() {
  local total_found=0

  printf "%-14s  %s\n" "ENGINE" "DATABASE"
  printf "%-14s  %s\n" "--------------" "----------------------------------------"

  if [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) ]]; then
    local mysql_tag all_mysql_dbs
    mysql_tag=$(get_mysql_tag)
    all_mysql_dbs=$("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -r -e "SHOW DATABASES;" \
      | grep -Ev '^(information_schema|performance_schema|sys|mysql)$' | sort || true)

    while IFS= read -r db; do
      [[ -z "$db" ]] && continue
      if db_matches_target_patterns "$db"; then
        printf "%-14s  %s\n" "$mysql_tag" "$db"
        total_found=$((total_found + 1))
      fi
    done <<< "$all_mysql_dbs"
  fi

  if [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) ]]; then
    local pg_tag all_pg_dbs
    pg_tag=$(get_pg_tag)
    all_pg_dbs=$(run_pg_cmd "psql -At -c \"SELECT datname FROM pg_database WHERE NOT datistemplate ORDER BY datname;\"" || true)

    while IFS= read -r db; do
      [[ -z "$db" ]] && continue
      if db_matches_target_patterns "$db"; then
        printf "%-14s  %s\n" "$pg_tag" "$db"
        total_found=$((total_found + 1))
      fi
    done <<< "$all_pg_dbs"
  fi

  echo ""
  echo "Total: ${total_found} database(s) (engine=${TARGET_ENGINE}, filter=${TARGET_DBS[*]:-*})"
}

# ==============================================================================
# LIST-GRANTS MODE (-lg / --list-grants)
# ==============================================================================
do_list_grants() {
  local any_printed=false

  if [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) ]]; then
    local mysql_tag
    mysql_tag=$(get_mysql_tag)
    echo "=== ${mysql_tag} Users, Roles & Grants (filter=${TARGET_DBS[*]:-*}) ==="

    local accounts
    if [[ "$IS_MARIADB" == "true" ]]; then
      accounts=$("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -e \
        "SELECT CONCAT('\'', REPLACE(User, '\'', '\'\''), '\'@\'', REPLACE(Host, '\'', '\'\''), '\'') FROM mysql.user WHERE COALESCE(is_role, 'N') = 'N' AND User NOT IN ('mysql.sys', 'mysql.session', 'mysql.infoschema', 'mariadb.sys') AND User != '' AND Host != '' ORDER BY User, Host;" || true)
    else
      accounts=$("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -e \
        "SELECT CONCAT('\'', REPLACE(user, '\'', '\'\''), '\'@\'', REPLACE(host, '\'', '\'\''), '\'') FROM mysql.user WHERE user NOT IN ('mysql.sys', 'mysql.session', 'mysql.infoschema') AND user != '' AND host != '' ORDER BY user, host;" || true)
    fi

    local mysql_matched_accounts=0
    while IFS= read -r account; do
      [[ -z "$account" ]] && continue
      local grants_out
      grants_out=$("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -e "SHOW GRANTS FOR ${account};" 2>/dev/null || true)

      if [[ ${#TARGET_DBS[@]} -eq 0 ]]; then
        echo "-- Account: ${account}"
        printf '%s\n' "$grants_out" | sed 's/$/;/'
        echo ""
        mysql_matched_accounts=$((mysql_matched_accounts + 1))
        any_printed=true
      else
        local matching_lines=()
        while IFS= read -r gline; do
          [[ -z "$gline" ]] && continue
          local target_schema=""
          if [[ "$gline" =~ ON[[:space:]]+\`([^\`]+)\`\. ]]; then
            target_schema="${BASH_REMATCH[1]}"
            local unescaped_schema="${target_schema//\\_/_}"
            if db_matches_target_patterns "$unescaped_schema" || db_matches_target_patterns "$target_schema"; then
              matching_lines+=("${gline};")
            fi
          elif [[ "$gline" =~ ON[[:space:]]+\*\.\*[[:space:]] ]]; then
            if db_matches_target_patterns "*"; then
              matching_lines+=("${gline};")
            fi
          fi
        done <<< "$grants_out"

        if [[ ${#matching_lines[@]} -gt 0 ]]; then
          echo "-- Account: ${account}"
          for ml in "${matching_lines[@]}"; do
            echo "$ml"
          done
          echo ""
          mysql_matched_accounts=$((mysql_matched_accounts + 1))
          any_printed=true
        fi
      fi
    done <<< "$accounts"

    if [[ "$mysql_matched_accounts" -eq 0 ]]; then
      echo "(no matching MySQL/MariaDB accounts/grants found)"
      echo ""
    fi
  fi

  if [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) ]]; then
    local pg_tag
    pg_tag=$(get_pg_tag)
    echo "=== ${pg_tag} Roles & Database Grants (filter=${TARGET_DBS[*]:-*}) ==="

    local pg_db_rows
    pg_db_rows=$(run_pg_cmd "psql -At -F '|' -c \"SELECT d.datname, pg_catalog.pg_get_userbyid(d.datdba), COALESCE(array_to_string(d.datacl, ', '), '(default)') FROM pg_database d WHERE NOT d.datistemplate ORDER BY d.datname;\"" || true)

    local matched_pg_dbs=()
    local referenced_roles=()

    echo "-- Database Owners & ACLs:"
    local db_acl_count=0
    while IFS='|' read -r dbname dbowner dbacl; do
      [[ -z "$dbname" ]] && continue
      if db_matches_target_patterns "$dbname"; then
        printf "  %-24s owner=%-16s acl=%s\n" "$dbname" "$dbowner" "$dbacl"
        matched_pg_dbs+=("$dbname")
        referenced_roles+=("$dbowner")
        IFS=',' read -ra acl_items <<< "$dbacl"
        for item in "${acl_items[@]}"; do
          item="${item#"${item%%[![:space:]]*}"}"
          if [[ "$item" == *=* ]]; then
            local grantee="${item%%=*}"
            [[ -n "$grantee" ]] && referenced_roles+=("$grantee")
          fi
        done
        db_acl_count=$((db_acl_count + 1))
        any_printed=true
      fi
    done <<< "$pg_db_rows"

    if [[ "$db_acl_count" -eq 0 ]]; then
      echo "  (no matching PostgreSQL databases found)"
    fi
    echo ""

    echo "-- Cluster Roles:"
    local pg_role_rows
    pg_role_rows=$(run_pg_cmd "psql -At -F '|' -c \"SELECT r.rolname, r.rolsuper, r.rolcreaterole, r.rolcreatedb, r.rolcanlogin, COALESCE((SELECT string_agg(g.rolname, ',') FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid WHERE m.member = r.oid), '-') FROM pg_roles r WHERE r.rolname !~ '^pg_' ORDER BY r.rolname;\"" || true)

    local role_count=0
    while IFS='|' read -r rname rsuper rcreaterole rcreatedb rlogin rmemberof; do
      [[ -z "$rname" ]] && continue
      local show_role=false
      if [[ ${#TARGET_DBS[@]} -eq 0 ]]; then
        show_role=true
      else
        for rr in "${referenced_roles[@]+"${referenced_roles[@]}"}"; do
          if [[ "$rr" == "$rname" ]]; then
            show_role=true
            break
          fi
        done
      fi

      if [[ "$show_role" == "true" ]]; then
        local attrs=()
        [[ "$rsuper" == "t" ]] && attrs+=("SUPERUSER")
        [[ "$rcreaterole" == "t" ]] && attrs+=("CREATEROLE")
        [[ "$rcreatedb" == "t" ]] && attrs+=("CREATEDB")
        [[ "$rlogin" == "t" ]] && attrs+=("LOGIN")
        local attr_str
        attr_str=$(IFS=','; echo "${attrs[*]:-NOLOGIN}")
        printf "  %-24s [%s]  member_of=%s\n" "$rname" "$attr_str" "$rmemberof"
        role_count=$((role_count + 1))
        any_printed=true
      fi
    done <<< "$pg_role_rows"

    if [[ "$role_count" -eq 0 ]]; then
      echo "  (no matching PostgreSQL roles found)"
    fi
    echo ""
  fi

  if [[ "$any_printed" == "false" ]]; then
    exit 0
  fi
}

# ==============================================================================
# LIST MODE (-l / --list)
# ==============================================================================
do_list() {
  ARCHIVE_HOST="$FROM_HOST"   # All hosts unless --from-host
  local matched_files=()
  while IFS= read -r f; do
    [[ -n "$f" ]] && matched_files+=("$f")
  done < <(collect_matching_archives "any" "false")

  if [[ ${#matched_files[@]} -eq 0 ]]; then
    echo "No matching dump files found in ${BACKUP_DIR} (engine=${TARGET_ENGINE}, full=${FULL_MODE}, grants=${GRANTS_MODE}, dbs=${TARGET_DBS[*]:-ALL})."
    exit 0
  fi

  printf "%-8s  %-15s  %-19s  %s\n" "SIZE" "TIMESTAMP" "MODIFIED" "FILE"
  printf "%-8s  %-15s  %-19s  %s\n" "--------" "---------------" "-------------------" "------------------------------------------------------------"
  for f in "${matched_files[@]}"; do
    local base size ts mtime
    base=$(basename "$f")
    size=$(du -h "$f" | awk '{print $1}')
    ts=$(echo "$base" | sed -nE 's/.*_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4})\.sql\.(gz|bz2)$/\1/p')
    mtime=$(date -r "$f" +"%Y-%m-%d %H:%M:%S")
    printf "%-8s  %-15s  %-19s  %s\n" "$size" "${ts:-unknown}" "$mtime" "$base"
  done
  echo ""
  echo "Total: ${#matched_files[@]} file(s) in ${BACKUP_DIR}"
}

# ==============================================================================
# EXPIRE MODE
# ==============================================================================
do_expire() {
  acquire_lock
  resolve_archive_host     # One host's archives only
  # multi_match=all (delete MULTI only if ALL DBs match), strict_tier=true (don't delete FULL unless --full)
  local expired_files=()
  while IFS= read -r f; do
    [[ -n "$f" ]] && expired_files+=("$f")
  done < <(collect_matching_archives "all" "true" "$EXPIRE_DAYS")

  if [[ "$INCLUDE_LATEST" != "true" ]]; then
    split_keep_latest expired_files
    retention_resolve_multi   # same MULTI rule as the automatic retention
    expired_files=("${KEEP_LATEST_DELETE[@]+"${KEEP_LATEST_DELETE[@]}"}")
    local kept
    for kept in "${KEEP_LATEST_KEPT[@]+"${KEEP_LATEST_KEPT[@]}"}"; do
      log "KEEP:  $(basename "$kept") (newest archive of its series / of one of its databases; --include-latest deletes it too)"
    done
  fi

  if [[ ${#expired_files[@]} -eq 0 ]]; then
    log "No expired dump files found older than ${EXPIRE_DAYS} day(s) (engine=${TARGET_ENGINE}, full=${FULL_MODE}, dbs=${TARGET_DBS[*]:-ALL})."
    exit 0
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    for f in "${expired_files[@]}"; do
      log_dry "rm -f $(printf '%q' "$f")"
    done
    log "DRY-RUN EXPIRE COMPLETED: Would delete ${#expired_files[@]} file(s)"
    exit 0
  fi

  if [[ "$FORCE_ACTION" != "true" ]]; then
    echo ""
    echo "==================== EXPIRE PLAN (> ${EXPIRE_DAYS} day(s)) ===================="
    for f in "${expired_files[@]}"; do
      local size mtime
      size=$(du -h "$f" | awk '{print $1}')
      mtime=$(date -r "$f" +"%Y-%m-%d %H:%M:%S")
      printf "  -> %-10s  %-19s  %s\n" "$size" "$mtime" "$(basename "$f")"
    done
    echo "====================================================================="
    echo "WARNING: This will permanently delete ${#expired_files[@]} backup file(s)."

    read -r -p "Type 'EXPIRE ${EXPIRE_DAYS}' to proceed: " CONFIRM
    if [[ "$CONFIRM" != "EXPIRE ${EXPIRE_DAYS}" ]]; then
      echo "Expire aborted by user."
      exit 1
    fi
  fi

  for f in "${expired_files[@]}"; do
    run_step "Delete expired dump: $(basename "$f")" rm -f "$f"
  done

  log "EXPIRE COMPLETED: Deleted ${#expired_files[@]} file(s)"
}

# mysqldump / mariadb-dump flags for the detected server flavor & user privileges (MYSQL_DUMP_FLAGS)
build_mysql_dump_flags() {
  MYSQL_DUMP_FLAGS=(--single-transaction --quick --routines --triggers --max-allowed-packet="${MYSQL_MAX_PACKET}")
  [[ "$MYSQL_CAN_EVENTS" == "true" ]] && MYSQL_DUMP_FLAGS+=(--events)
  [[ "$MYSQL_CAN_PROCESS" != "true" ]] && MYSQL_DUMP_FLAGS+=(--no-tablespaces)
  [[ "$MYSQL_CAN_LOCK_TABLES" != "true" ]] && MYSQL_DUMP_FLAGS+=(--skip-add-locks)
  # Options depend on the dump tool's flavor, not only on the server's
  if [[ "$MYSQLDUMP_FLAVOR" == "mysql" ]]; then
    if [[ "$IS_MARIADB" == "true" ]]; then
      MYSQL_DUMP_FLAGS+=(--column-statistics=0)     # MariaDB has no COLUMN_STATISTICS table
    else
      MYSQL_DUMP_FLAGS+=(--set-gtid-purged=OFF)     # MySQL-only option, unknown to mariadb-dump
    fi
  fi
  if [[ "$MYSQL_CAN_DROP_DB" == "true" ]]; then
    MYSQL_DUMP_FLAGS+=(--add-drop-database)
  else
    MYSQL_DUMP_FLAGS+=(--no-create-db)
  fi
  return 0
}

# ==============================================================================
# BACKUP MODE
# ==============================================================================

# Mark a complete per-DB backup run of one engine (see select_perdb_restore_ts).
# Only for full per-DB runs (no --db, no --onefile/--full), never for dry-runs, and only if no
# item of that engine failed in this run.
#   $1 = engine key (mysql|pg), $2 = number of FAILED_ITEMS before the engine block,
#   $3 = newline-separated database list of the run
write_complete_marker() {
  local eng="$1" fail_before="$2" dbs="$3"
  [[ "$DRY_RUN" == "true" || "$ONEFILE_MODE" == "true" || ${#TARGET_DBS[@]} -gt 0 ]] && return 0
  if [[ ${#FAILED_ITEMS[@]} -gt "$fail_before" ]]; then
    log "SKIP:  Not marking ${eng} run ${BACKUP_DATE} as complete ($(( ${#FAILED_ITEMS[@]} - fail_before )) item(s) failed)"
    return 0
  fi
  local marker="${BACKUP_DIR}/.complete_${eng}_${HOST_TAG}_${BACKUP_DATE}" db grants=no gkind=grants
  [[ "$eng" == "pg" ]] && gkind=globals
  [[ -n "$(archives_where "$eng" "$gkind" "$BACKUP_DATE")" ]] && grants=yes
  {
    printf 'epoch=%s\ntimestamp=%s\nengine=%s\ndatabases=%s\nhost=%s\ngrants=%s\n' \
      "$(date +%s)" "$BACKUP_DATE" "$eng" "$(printf '%s\n' "$dbs" | awk 'NF' | wc -l)" "$HOST_TAG" "$grants"
    # the set's members, so a restore can check the set is still intact
    while IFS= read -r db; do
      [[ -n "$db" ]] && printf 'db=%s\n' "$(name_encode "$db")"
    done <<< "$dbs"
  } > "${marker}.tmp"
  mv "${marker}.tmp" "$marker"
  log "OK:    Marked ${eng} backup set ${BACKUP_DATE} as complete (${marker})"
}

# Backup mode: dump the selected databases of every active engine (per-DB, MULTI or FULL),
# write the users & grants archive, mark complete runs, then apply the retention policy
do_backup() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log_dry "umask 0077 && mkdir -p $(printf '%q' "$BACKUP_DIR") && chmod 0700 $(printf '%q' "$BACKUP_DIR")"
  else
    umask 0077
    run_step "Ensure backup directory ${BACKUP_DIR} (mode 0700)" bash -c 'mkdir -p "$1" && chmod 0700 "$1"' _ "$BACKUP_DIR"
  fi
  acquire_lock
  ARCHIVE_HOST="$HOST_TAG"   # Retention only prunes this host's archives

  local matched_dbs=()

  local engine_fail_before

  # --- 1. MYSQL / MARIADB BACKUP ---
  engine_fail_before=${#FAILED_ITEMS[@]}
  if [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) ]]; then
    CURRENT_STEP="MySQL/MariaDB fetch database list"
    log "START: ${CURRENT_STEP}"
    ALL_MYSQL_DBS=$("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -r -e "SHOW DATABASES;" \
      | grep -Ev '^(information_schema|performance_schema|sys|mysql)$' || true)
    log "OK:    ${CURRENT_STEP}"

    MYSQL_DBS=$(filter_target_dbs "$ALL_MYSQL_DBS")
    # Iterate over an array; "for DB in $MYSQL_DBS" split names at spaces
    local MYSQL_DB_LIST=()
    mapfile -t MYSQL_DB_LIST < <(printf '%s\n' "$MYSQL_DBS" | sed '/^$/d')

    # Engine-specific dump flags based on detected server flavor & user privileges
    build_mysql_dump_flags
    local mysql_dump_flags=("${MYSQL_DUMP_FLAGS[@]}")

    if [[ -n "$MYSQL_DBS" || ${#TARGET_DBS[@]} -eq 0 ]]; then
      CURRENT_STEP="Detect MySQL/MariaDB version"
      log "START: ${CURRENT_STEP}"
      MYSQL_TAG=$(get_mysql_tag)
      log "OK:    ${CURRENT_STEP} (${MYSQL_TAG})"

      for DB in "${MYSQL_DB_LIST[@]+"${MYSQL_DB_LIST[@]}"}"; do
        matched_dbs+=("$DB")
      done

      if [[ "$ONEFILE_MODE" == "true" ]]; then
        if [[ "$FULL_MODE" == "true" ]]; then
          ONE_LABEL="FULL"
          OUT_FILE="${BACKUP_DIR}/${MYSQL_TAG}_FULL_${HOST_TAG}_${BACKUP_DATE}.${COMP_EXT}"
        else
          ONE_LABEL="MULTI"
          DB_SLUG_FULL=$(format_db_slug "$MYSQL_DBS")
          DB_SLUG=$(multi_file_slug "$DB_SLUG_FULL" $(( ${#MYSQL_TAG} + ${#HOST_TAG} + ${#COMP_EXT} + 29 )))
          OUT_FILE="${BACKUP_DIR}/${MYSQL_TAG}_MULTI_${DB_SLUG}_${HOST_TAG}_${BACKUP_DATE}.${COMP_EXT}"
        fi
        TMP_FILE="${OUT_FILE}.tmp"
        register_tmp "$TMP_FILE"

        local per_run_flags=("${mysql_dump_flags[@]}")
        for DB in "${MYSQL_DB_LIST[@]+"${MYSQL_DB_LIST[@]}"}"; do
          if ! mysql_user_can_drop_tables_in_db "$DB"; then
            per_run_flags+=(--skip-add-drop-table)
            break
          fi
        done

        if [[ "$DRY_RUN" == "true" ]]; then
          local dbs_oneline grants_part=""
          dbs_oneline=""
          for DB in "${MYSQL_DB_LIST[@]+"${MYSQL_DB_LIST[@]}"}"; do dbs_oneline+="${dbs_oneline:+ }$(printf '%q' "$DB")"; done
          if [[ "$MYSQL_CAN_READ_GRANTS" == "true" ]]; then
            grants_part="; $(format_mysql_grants_cmd_for_display); echo 'FLUSH PRIVILEGES;'"
          fi
          log_dry "{ echo 'SET FOREIGN_KEY_CHECKS=0;'; ${NICE_CMD} ${MYSQLDUMP_BIN} --defaults-file=$(printf '%q' "$MYSQL_DEFAULTS_FILE") ${per_run_flags[*]} --databases ${dbs_oneline}${grants_part}; echo 'SET FOREIGN_KEY_CHECKS=1;'; } | ${COMP_CMD} > $(printf '%q' "$TMP_FILE") && mv $(printf '%q' "$TMP_FILE") $(printf '%q' "$OUT_FILE")"
        else
          dump_mysql_onefile() {
            {
              echo "-- ${ONE_LABEL} DUMP (${MYSQL_TAG} on ${HOST_TAG} @ ${BACKUP_DATE})"
              [[ "$ONE_LABEL" == "MULTI" ]] && echo "-- sqlbackup-dbs: ${DB_SLUG_FULL}"
              echo "SET FOREIGN_KEY_CHECKS=0;"
              if [[ ${#MYSQL_DB_LIST[@]} -gt 0 ]]; then
                "${NICE_ARGS[@]}" "$MYSQLDUMP_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" \
                  "${per_run_flags[@]}" --databases "${MYSQL_DB_LIST[@]}"
              fi
              if [[ "$MYSQL_CAN_READ_GRANTS" == "true" ]]; then
                echo ""
                emit_mysql_grants_sql "$MYSQL_TAG"
              else
                echo "-- Users & grants skipped (current user lacks SELECT on mysql.user)"
              fi
              echo "SET FOREIGN_KEY_CHECKS=1;"
            } | $COMP_CMD > "$TMP_FILE"
            mv "$TMP_FILE" "$OUT_FILE"
          }

          run_step "MySQL/MariaDB ${ONE_LABEL} onefile dump -> ${OUT_FILE}" dump_mysql_onefile
        fi
      else
        if [[ "$MYSQL_CAN_READ_GRANTS" == "true" ]]; then
          GRANTS_FILE="${BACKUP_DIR}/${MYSQL_TAG}_grants_${HOST_TAG}_${BACKUP_DATE}.${COMP_EXT}"
          GRANTS_TMP="${GRANTS_FILE}.tmp"
          register_tmp "$GRANTS_TMP"

          if [[ "$DRY_RUN" == "true" ]]; then
            log_dry "{ $(format_mysql_grants_cmd_for_display); echo 'FLUSH PRIVILEGES;'; } | ${COMP_CMD} > $(printf '%q' "$GRANTS_TMP") && mv $(printf '%q' "$GRANTS_TMP") $(printf '%q' "$GRANTS_FILE")"
          else
            dump_mysql_grants() {
              emit_mysql_grants_sql "$MYSQL_TAG" | $COMP_CMD > "$GRANTS_TMP" || return 1
              mv "$GRANTS_TMP" "$GRANTS_FILE"
            }

            try_step "MySQL/MariaDB dump users & grants -> ${GRANTS_FILE}" dump_mysql_grants || rm -f "$GRANTS_TMP"
          fi
        else
          log "SKIP:  MySQL/MariaDB dump users & grants (current user lacks SELECT on mysql.user)"
        fi

        for DB in "${MYSQL_DB_LIST[@]+"${MYSQL_DB_LIST[@]}"}"; do
          OUT_FILE="${BACKUP_DIR}/${MYSQL_TAG}_$(name_encode "$DB")_${HOST_TAG}_${BACKUP_DATE}.${COMP_EXT}"
          TMP_FILE="${OUT_FILE}.tmp"
          register_tmp "$TMP_FILE"
          local db_flags=("${mysql_dump_flags[@]}")
          if ! mysql_user_can_drop_tables_in_db "$DB"; then
            db_flags+=(--skip-add-drop-table)
          fi

          if [[ "$DRY_RUN" == "true" ]]; then
            log_dry "${NICE_CMD} ${MYSQLDUMP_BIN} --defaults-file=$(printf '%q' "$MYSQL_DEFAULTS_FILE") ${db_flags[*]} --databases $(printf '%q' "$DB") | ${COMP_CMD} > $(printf '%q' "$TMP_FILE") && mv $(printf '%q' "$TMP_FILE") $(printf '%q' "$OUT_FILE")"
          else
            dump_mysql_db() {
              "${NICE_ARGS[@]}" "$MYSQLDUMP_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" \
                "${db_flags[@]}" --databases "$DB" | $COMP_CMD > "$TMP_FILE" || return 1
              mv "$TMP_FILE" "$OUT_FILE"
            }

            # A failing database is reported; the next database is still backed up
            try_step "MySQL/MariaDB dump database '${DB}' -> ${OUT_FILE}" dump_mysql_db || rm -f "$TMP_FILE"
          fi
        done
      fi
    fi
  fi

  if [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) ]]; then
    write_complete_marker mysql "$engine_fail_before" "${MYSQL_DBS:-}"
  fi

  # --- 2. POSTGRESQL BACKUP ---
  engine_fail_before=${#FAILED_ITEMS[@]}
  if [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) ]]; then
    CURRENT_STEP="PostgreSQL fetch database list"
    log "START: ${CURRENT_STEP}"
    ALL_PG_DBS=$(run_pg_cmd "psql -At -c \"SELECT datname FROM pg_database WHERE NOT datistemplate;\"" || true)
    log "OK:    ${CURRENT_STEP}"

    PG_DBS=$(filter_target_dbs "$ALL_PG_DBS")
    local PG_DB_LIST=()
    mapfile -t PG_DB_LIST < <(printf '%s\n' "$PG_DBS" | sed '/^$/d')

    if [[ -n "$PG_DBS" || ${#TARGET_DBS[@]} -eq 0 ]]; then
      CURRENT_STEP="Detect PostgreSQL version"
      log "START: ${CURRENT_STEP}"
      PG_TAG=$(get_pg_tag)
      log "OK:    ${CURRENT_STEP} (${PG_TAG})"

      for DB in "${PG_DB_LIST[@]+"${PG_DB_LIST[@]}"}"; do
        matched_dbs+=("$DB")
      done

      if [[ "$ONEFILE_MODE" == "true" ]]; then
        if [[ "$FULL_MODE" == "true" ]]; then
          OUT_FILE="${BACKUP_DIR}/${PG_TAG}_FULL_${HOST_TAG}_${BACKUP_DATE}.${COMP_EXT}"
          TMP_FILE="${OUT_FILE}.tmp"
          register_tmp "$TMP_FILE"

          if [[ "$DRY_RUN" == "true" ]]; then
            log_dry "$(format_pg_cmd_for_display "${NICE_CMD} pg_dumpall --clean --if-exists") | ${COMP_CMD} > $(printf '%q' "$TMP_FILE") && mv $(printf '%q' "$TMP_FILE") $(printf '%q' "$OUT_FILE")"
          else
            dump_pg_full() {
              run_pg_cmd "${NICE_CMD} pg_dumpall --clean --if-exists" | $COMP_CMD > "$TMP_FILE"
              mv "$TMP_FILE" "$OUT_FILE"
            }

            run_step "PostgreSQL FULL onefile dump (all roles, tablespaces & DBs) -> ${OUT_FILE}" dump_pg_full
          fi
        else
          DB_SLUG_FULL=$(format_db_slug "$PG_DBS")
          DB_SLUG=$(multi_file_slug "$DB_SLUG_FULL" $(( ${#PG_TAG} + ${#HOST_TAG} + ${#COMP_EXT} + 29 )))
          OUT_FILE="${BACKUP_DIR}/${PG_TAG}_MULTI_${DB_SLUG}_${HOST_TAG}_${BACKUP_DATE}.${COMP_EXT}"
          TMP_FILE="${OUT_FILE}.tmp"
          register_tmp "$TMP_FILE"
          local pg_clean_flag=""
          [[ "$PG_CAN_CREATEDB" == "true" ]] && pg_clean_flag="--clean --if-exists"

          if [[ "$DRY_RUN" == "true" ]]; then
            local pg_cmds=""
            if [[ "$PG_CAN_SUPERUSER" == "true" ]]; then
              pg_cmds+="$(format_pg_cmd_for_display "${NICE_CMD} pg_dumpall -g"); "
            fi
            for DB in "${PG_DB_LIST[@]+"${PG_DB_LIST[@]}"}"; do
              pg_cmds+="$(format_pg_cmd_for_display "$(pg_dump_cmd "$DB" -C ${pg_clean_flag})"); "
            done
            log_dry "{ ${pg_cmds}} | ${COMP_CMD} > $(printf '%q' "$TMP_FILE") && mv $(printf '%q' "$TMP_FILE") $(printf '%q' "$OUT_FILE")"
          else
            dump_pg_multi_onefile() {
              {
                echo "-- PostgreSQL MULTI-DB dump (${PG_TAG} on ${HOST_TAG} @ ${BACKUP_DATE})"
                echo "-- sqlbackup-dbs: ${DB_SLUG_FULL}"
                if [[ "$PG_CAN_SUPERUSER" == "true" ]]; then
                  run_pg_cmd "${NICE_CMD} pg_dumpall -g"
                fi
                for DB in "${PG_DB_LIST[@]+"${PG_DB_LIST[@]}"}"; do
                  echo ""
                  echo "\\connect postgres"
                  run_pg_cmd "$(pg_dump_cmd "$DB" -C ${pg_clean_flag})"
                done
              } | $COMP_CMD > "$TMP_FILE"
              mv "$TMP_FILE" "$OUT_FILE"
            }

            run_step "PostgreSQL MULTI onefile dump -> ${OUT_FILE}" dump_pg_multi_onefile
          fi
        fi
      else
        if [[ "$PG_CAN_SUPERUSER" == "true" ]]; then
          GLOBALS_FILE="${BACKUP_DIR}/${PG_TAG}_globals_${HOST_TAG}_${BACKUP_DATE}.${COMP_EXT}"
          GLOBALS_TMP="${GLOBALS_FILE}.tmp"
          register_tmp "$GLOBALS_TMP"

          if [[ "$DRY_RUN" == "true" ]]; then
            log_dry "$(format_pg_cmd_for_display "${NICE_CMD} pg_dumpall -g") | ${COMP_CMD} > $(printf '%q' "$GLOBALS_TMP") && mv $(printf '%q' "$GLOBALS_TMP") $(printf '%q' "$GLOBALS_FILE")"
          else
            dump_pg_globals() {
              run_pg_cmd "${NICE_CMD} pg_dumpall -g" | $COMP_CMD > "$GLOBALS_TMP" || return 1
              mv "$GLOBALS_TMP" "$GLOBALS_FILE"
            }

            try_step "PostgreSQL dump global roles & tablespaces -> ${GLOBALS_FILE}" dump_pg_globals || rm -f "$GLOBALS_TMP"
          fi
        else
          log "SKIP:  PostgreSQL dump global roles & tablespaces (requires SUPERUSER)"
        fi

        for DB in "${PG_DB_LIST[@]+"${PG_DB_LIST[@]}"}"; do
          OUT_FILE="${BACKUP_DIR}/${PG_TAG}_$(name_encode "$DB")_${HOST_TAG}_${BACKUP_DATE}.${COMP_EXT}"
          TMP_FILE="${OUT_FILE}.tmp"
          register_tmp "$TMP_FILE"

          if [[ "$DRY_RUN" == "true" ]]; then
            log_dry "$(format_pg_cmd_for_display "$(pg_dump_cmd "$DB" -C)") | ${COMP_CMD} > $(printf '%q' "$TMP_FILE") && mv $(printf '%q' "$TMP_FILE") $(printf '%q' "$OUT_FILE")"
          else
            dump_pg_db() {
              run_pg_cmd "$(pg_dump_cmd "$DB" -C)" | $COMP_CMD > "$TMP_FILE" || return 1
              mv "$TMP_FILE" "$OUT_FILE"
            }

            try_step "PostgreSQL dump database '${DB}' -> ${OUT_FILE}" dump_pg_db || rm -f "$TMP_FILE"
          fi
        done
      fi
    fi
  fi

  if [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) ]]; then
    write_complete_marker pg "$engine_fail_before" "${PG_DBS:-}"
  fi

  # Verify every requested --db was found
  if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
    local missing_dbs=()
    for req_db in "${TARGET_DBS[@]}"; do
      local found=false
      for m_db in "${matched_dbs[@]+"${matched_dbs[@]}"}"; do
        [[ "$m_db" == "$req_db" ]] && found=true && break
      done
      [[ "$found" == "false" ]] && missing_dbs+=("$req_db")
    done

    if [[ ${#missing_dbs[@]} -gt 0 ]]; then
      log_err "Database(s) not found on target engine(s) (${TARGET_ENGINE}): ${missing_dbs[*]}"
      exit 1
    fi
  fi

  # --- 3. SCOPED RETENTION CLEANUP (per-engine and per-tier; skipped for --db) ---
  #   --db ... [--onefile]       : no retention at all (ad-hoc backup)
  #   all databases [--onefile]  : DB tier - per-DB, grants/globals and MULTI archives older than
  #                                RETENTION_DAYS_DB (newest backup of every database kept)
  #   --full                     : FULL tier - only FULL archives, RETENTION_DAYS_FULL
  # Do NOT clean up after failures - otherwise the last good dumps of a database whose backup
  # keeps failing would disappear.
  if [[ ${#FAILED_ITEMS[@]} -gt 0 ]]; then
    log "SKIP:  Retention cleanup skipped because ${#FAILED_ITEMS[@]} item(s) failed"
  elif [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
    log "SKIP:  Retention cleanup skipped for targeted database backup (dbs=${TARGET_DBS[*]})"
  else
    ENGINES_TO_PRUNE=()
    if [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) ]]; then
      ENGINES_TO_PRUNE+=("mysql")
    fi
    if [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) ]]; then
      ENGINES_TO_PRUNE+=("pg")
    fi

    # Exact age (N*24h), positional archive kinds, newest archive of every
    # series kept (a database that is no longer backed up keeps its last archive).
    local PRUNE_TIER PRUNE_DAYS prune_cands=() pf
    for PREFIX in "${ENGINES_TO_PRUNE[@]+"${ENGINES_TO_PRUNE[@]}"}"; do
      if [[ "$FULL_MODE" == "true" ]]; then
        PRUNE_TIER=FULL; PRUNE_DAYS="$RETENTION_DAYS_FULL"
      else
        PRUNE_TIER=DB; PRUNE_DAYS="$RETENTION_DAYS_DB"
      fi
      # shellcheck disable=SC2034  # read by split_keep_latest through a name reference
      mapfile -t prune_cands < <(retention_candidates "$PREFIX" "$PRUNE_TIER" "$PRUNE_DAYS")
      split_keep_latest prune_cands
      [[ "$PRUNE_TIER" == "DB" ]] && retention_resolve_multi
      if [[ "$DRY_RUN" == "true" ]]; then
        for pf in "${KEEP_LATEST_DELETE[@]+"${KEEP_LATEST_DELETE[@]}"}"; do log_dry "rm -f $(printf '%q' "$pf")"; done
        [[ "$PRUNE_TIER" == "DB" ]] && prune_complete_markers "$PREFIX" "$PRUNE_DAYS" dry
      else
        cleanup_old_backups() {
          local x
          for x in "${KEEP_LATEST_DELETE[@]+"${KEEP_LATEST_DELETE[@]}"}"; do
            rm -f "$x" && log "INFO:  Retention: deleted $(basename "$x")"
          done
          for x in "${KEEP_LATEST_KEPT[@]+"${KEEP_LATEST_KEPT[@]}"}"; do
            log "INFO:  Retention: kept $(basename "$x") (newest archive of its series / of one of its databases)"
          done
          if [[ "$PRUNE_TIER" == "DB" ]]; then
            # Complete-run markers age out together with the per-DB archives
            prune_complete_markers "$PREFIX" "$PRUNE_DAYS"
          fi
        }
        run_step "Retention cleanup for ${PREFIX} ${PRUNE_TIER} backups (older than ${PRUNE_DAYS} days)" cleanup_old_backups
      fi
    done
  fi

  if [[ ${#FAILED_ITEMS[@]} -gt 0 ]]; then
    flush_log_buffer
    log_err "BACKUP FINISHED WITH ${#FAILED_ITEMS[@]} FAILURE(S):"
    local item
    for item in "${FAILED_ITEMS[@]}"; do
      log_err "  - ${item}"
    done
    exit 1
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    log "DRY-RUN BACKUP COMPLETED (no changes made)"
  else
    # Status file for monitoring (only complete, error-free runs; not for --db)
    if [[ ${#TARGET_DBS[@]} -eq 0 ]]; then
      local status_file="${BACKUP_DIR}/.last_success"
      [[ "$FULL_MODE" == "true" ]] && status_file="${BACKUP_DIR}/.last_success_full"
      printf 'epoch=%s\ntimestamp=%s\ndatabases=%s\nhost=%s\n' \
        "$(date +%s)" "$BACKUP_DATE" "${#matched_dbs[@]}" "$HOST_TAG" > "${status_file}.tmp"
      mv "${status_file}.tmp" "$status_file"
    fi
    log "BACKUP COMPLETED SUCCESSFULLY"
  fi
}

# ==============================================================================
# RESTORE SAFETY (keep the current database until the restore has succeeded)
# ==============================================================================
declare -A SAFETY_MYSQL_FILE=()   # db -> safety dump file ("" = db did not exist)
declare -A SAFETY_PG_KEEP=()      # db -> renamed-aside name ("" = db did not exist)
SAFETY_SEQ=0

mysql_sql_str() {   # quote a value as a MySQL string literal
  local v="${1//\\/\\\\}"
  printf "'%s'" "${v//\'/\'\'}"
}

# Does MySQL/MariaDB database $1 exist? (exit 2 if the query fails)
mysql_db_exists() {
  local n
  n=$("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -e \
    "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = $(mysql_sql_str "$1");" </dev/null) || return 2
  [[ "$n" -gt 0 ]]
}

# Run SQL (from $1) in the postgres database; SQL travels on stdin, so database names are only
# quoted for SQL, never for the shell.
pg_admin_sql() {
  printf '%s\n' "$1" | run_pg_cmd "psql -X -q -At -v ON_ERROR_STOP=1 -d postgres"
}

pg_ident() {   # quote an identifier for PostgreSQL
  printf '"%s"' "${1//\"/\"\"}"
}

# Does PostgreSQL database $1 exist? (exit 2 if the query fails)
pg_db_exists() {
  local n
  n=$(pg_admin_sql "SELECT count(*) FROM pg_database WHERE datname = '${1//\'/\'\'}';") || return 2
  [[ "$n" -gt 0 ]]
}

# SQL that ends all other sessions connected to database $1
pg_terminate_sessions_sql() {
  printf "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname = '%s' AND pid <> pg_backend_pid();" "${1//\'/\'\'}"
}

# Secure the current state of <db> before it is overwritten.
safety_prepare() {
  local eng="$1" db="$2" rc
  if [[ "$eng" == "mysql" ]]; then
    rc=0; mysql_db_exists "$db" || rc=$?
    if [[ $rc -eq 1 ]]; then SAFETY_MYSQL_FILE["$db"]=""; return 0; fi
    [[ $rc -ne 0 ]] && return 1
    local file flags=("${MYSQL_DUMP_FLAGS[@]}")
    mysql_user_can_drop_tables_in_db "$db" || flags+=(--skip-add-drop-table)
    file="${PRERESTORE_DIR%/}/sqlbackup-prerestore_${HOST_TAG}_$(date +%Y-%m-%d_%H%M%S)_$$_${SAFETY_SEQ}_$(printf '%s' "$db" | tr -cd 'a-zA-Z0-9._-').${COMP_EXT}"
    SAFETY_SEQ=$((SAFETY_SEQ + 1))
    log "INFO:  Safety copy of current '${db}' -> ${file}"
    ( umask 0077
      "$MYSQLDUMP_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" "${flags[@]}" --databases "$db" | $COMP_CMD > "$file" ) || {
      rm -f "$file"
      log_err "Safety copy of '${db}' failed (directory ${PRERESTORE_DIR}, see SQLBACKUP_PRERESTORE_DIR)."
      return 1
    }
    SAFETY_MYSQL_FILE["$db"]="$file"
  else
    rc=0; pg_db_exists "$db" || rc=$?
    if [[ $rc -eq 1 ]]; then SAFETY_PG_KEEP["$db"]=""; return 0; fi
    [[ $rc -ne 0 ]] && return 1
    local keep
    keep="sbkeep_$(date +%s)_$$_${SAFETY_SEQ}"
    SAFETY_SEQ=$((SAFETY_SEQ + 1))
    log "INFO:  Keeping current '${db}' as '${keep}' until the restore has succeeded"
    pg_admin_sql "$(pg_terminate_sessions_sql "$db")" >/dev/null || return 1
    pg_admin_sql "ALTER DATABASE $(pg_ident "$db") RENAME TO $(pg_ident "$keep");" || {
      log_err "Could not rename '${db}' aside (sessions still connected?)."
      return 1
    }
    SAFETY_PG_KEEP["$db"]="$keep"
  fi
}

# Put <db> back into its pre-restore state.
safety_rollback() {
  local eng="$1" db="$2"
  if [[ "$eng" == "mysql" ]]; then
    local file="${SAFETY_MYSQL_FILE[$db]-}"
    if [[ -z "$file" ]]; then
      log "INFO:  '${db}' did not exist before the restore; dropping the partial database"
      "$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -e "DROP DATABASE IF EXISTS \`${db//\`/\`\`}\`;" </dev/null && return 0
      log_err "Could not drop partially restored '${db}'."
      return 1
    fi
    log "INFO:  Rolling back '${db}' from safety copy ${file}"
    if mysql_restore_db_archive "$file" "$db"; then
      rm -f "$file"
      log "OK:    '${db}' rolled back to its pre-restore state"
      return 0
    fi
    log_err "ROLLBACK OF '${db}' FAILED - the pre-restore state is kept in ${file}"
    return 1
  else
    local keep="${SAFETY_PG_KEEP[$db]-}"
    pg_admin_sql "$(pg_terminate_sessions_sql "$db")" >/dev/null || true
    if ! pg_admin_sql "DROP DATABASE IF EXISTS $(pg_ident "$db");"; then
      log_err "Could not drop partially restored '${db}'${keep:+; the pre-restore state is kept as '${keep}'}."
      return 1
    fi
    [[ -z "$keep" ]] && { log "INFO:  '${db}' did not exist before the restore; partial database dropped"; return 0; }
    if pg_admin_sql "ALTER DATABASE $(pg_ident "$keep") RENAME TO $(pg_ident "$db");"; then
      log "OK:    '${db}' rolled back to its pre-restore state"
      return 0
    fi
    log_err "ROLLBACK OF '${db}' FAILED - the pre-restore state is kept as database '${keep}'"
    return 1
  fi
}

# Restore succeeded: remove the safety copy / renamed-aside database.
safety_discard() {
  local eng="$1" db="$2"
  if [[ "$eng" == "mysql" ]]; then
    local file="${SAFETY_MYSQL_FILE[$db]-}"
    [[ -n "$file" ]] && rm -f "$file"
  else
    local keep="${SAFETY_PG_KEEP[$db]-}"
    if [[ -n "$keep" ]] && ! pg_admin_sql "DROP DATABASE IF EXISTS $(pg_ident "$keep");"; then
      log_warn "Restore of '${db}' succeeded, but the old copy '${keep}' could not be dropped; drop it manually."
    fi
  fi
  return 0
}

# protected_restore <mysql|pg> <description> <newline-separated DBs> <command...>
# Secures every DB, runs the command, then discards (success) or rolls back (failure).
# A failure always ends the run with exit 1.
protected_restore() {
  local eng="$1" desc="$2" dbs_nl="$3"
  shift 3
  local db prepared=()
  CURRENT_STEP="$desc"
  log "START: ${desc}"
  if [[ "$PRERESTORE_SAFETY" == "true" ]]; then
    while IFS= read -r db; do
      [[ -z "$db" || ( "$eng" == "pg" && "$db" == "postgres" ) ]] && continue
      if ! safety_prepare "$eng" "$db"; then
        log_err "Could not secure the current '${db}'; nothing was restored. (--restore-fast or SQLBACKUP_PRERESTORE_SAFETY=false restores without this safety step.)"
        for db in "${prepared[@]+"${prepared[@]}"}"; do safety_rollback "$eng" "$db" || true; done
        exit 1
      fi
      prepared+=("$db")
    done <<< "$dbs_nl"
  fi

  if "$@"; then
    for db in "${prepared[@]+"${prepared[@]}"}"; do safety_discard "$eng" "$db"; done
    log "OK:    ${desc}"
    return 0
  fi

  log_err "FAILED: ${desc}"
  if [[ ${#prepared[@]} -eq 0 ]]; then
    log_err "No safety copy was taken (${PRERESTORE_SAFETY_SRC}); the database(s) may be partially restored."
  else
    local rb_failed=0
    for db in "${prepared[@]}"; do safety_rollback "$eng" "$db" || rb_failed=1; done
    [[ $rb_failed -eq 0 ]] && log_err "All affected database(s) were rolled back to their pre-restore state."
  fi
  exit 1
}

log_dry_safety() {   # dry-run description of the safety step for the given DBs
  local eng="$1" db
  shift
  [[ "$PRERESTORE_SAFETY" == "true" ]] || { log_dry "(no pre-restore safety step: ${PRERESTORE_SAFETY_SRC})"; return 0; }
  for db in "$@"; do
    if [[ "$eng" == "mysql" ]]; then
      log_dry "safety copy: ${MYSQLDUMP_BIN} --defaults-file=$(printf '%q' "$MYSQL_DEFAULTS_FILE") ... --databases $(printf '%q' "$db") | ${COMP_CMD} > ${PRERESTORE_DIR%/}/sqlbackup-prerestore_..._${db}.${COMP_EXT}  (restored automatically if the restore fails)"
    elif [[ "$db" != "postgres" ]]; then
      log_dry "$(format_pg_cmd_for_display "psql -d postgres -c 'ALTER DATABASE \"${db}\" RENAME TO sbkeep_<epoch>_<pid>_<n>'")  (renamed back if the restore fails, dropped after success)"
    fi
  done
}

# Restore one per-DB MySQL/MariaDB archive (also used for safety-copy rollbacks)
# Build the statement filter from each missing privilege independently.
#  - Missing global DROP: strip CREATE DATABASE / USE and target the DB on the client CLI
#    (archives containing DROP DATABASE were already refused before).
#  - Missing LOCK TABLES: strip only LOCK / UNLOCK TABLES. The dump's own
#    DROP DATABASE / CREATE DATABASE / USE sequence stays intact.
mysql_restore_filter() {   # prints the ERE of statements to strip ("" = none)
  local parts=()
  [[ "$MYSQL_CAN_DROP_DB" != "true" ]] && parts+=("(/\\*![0-9]+[[:space:]]*)?DROP DATABASE" "CREATE DATABASE" "USE ")
  [[ "$MYSQL_CAN_LOCK_TABLES" != "true" ]] && parts+=("LOCK TABLES " "UNLOCK TABLES")
  if [[ ${#parts[@]} -gt 0 ]]; then
    printf '^[[:space:]]*(%s)' "$(IFS='|'; echo "${parts[*]}")"
  fi
  return 0
}

# ------------------------------------------------------------------------------
# --to-db / --clone: restore a per-DB archive under another database name.
# Only the statements that NAME the database are rewritten, while streaming:
#   MySQL/MariaDB  /*!40000 DROP DATABASE ... `src`*/;  CREATE DATABASE ... `src` ...;  USE `src`;
#   PostgreSQL     CREATE / ALTER / DROP [IF EXISTS] / COMMENT ON / GRANT|REVOKE ... ON /
#                  SECURITY LABEL ... ON DATABASE <src>, and every \connect line (pg_dump -C
#                  writes several; MULTI archives come from pg_dump --clean and DROP the source!)
# Table data (MySQL INSERT lines, PostgreSQL COPY blocks) is never touched. References to the
# source name inside view, routine or trigger bodies are not rewritten (see sqlbackup.md).
# Names travel through ENVIRON (awk -v would interpret backslashes).
# ------------------------------------------------------------------------------
# Target name of source database $1 (--to-db position mapping; unchanged without --to-db)
to_db_for() {
  local i
  for i in "${!TARGET_DBS[@]}"; do
    if [[ "${TARGET_DBS[$i]}" == "$1" && -n "${TO_DBS[$i]-}" ]]; then
      printf '%s\n' "${TO_DBS[$i]}"
      return 0
    fi
  done
  printf '%s\n' "$1"
}

# Target names (--to-db mapping applied) of the databases on stdin, one per line
map_to_targets() {
  local d
  while IFS= read -r d; do [[ -n "$d" ]] && to_db_for "$d"; done
  return 0
}

to_db_pairs_text() {   # "a -> a_dev, b -> b_dev"
  local i out=""
  for i in "${!TARGET_DBS[@]}"; do out+="${out:+, }${TARGET_DBS[$i]} -> ${TO_DBS[$i]-${TARGET_DBS[$i]}}"; done
  printf '%s\n' "$out"
}

# "src1 tgt1 src2 tgt2 ..." of the --to-db mapping, one per line (for the *_retarget_* filters)
to_db_pairs() {
  local i
  for i in "${!TARGET_DBS[@]}"; do
    [[ -n "${TO_DBS[$i]-}" ]] && printf '%s\n%s\n' "${TARGET_DBS[$i]}" "${TO_DBS[$i]}"
  done
  return 0
}

# Quote a MySQL identifier with backticks
mysql_bt() { printf '`%s`' "${1//\`/\`\`}"; }

# MySQL SHOW GRANTS writes a database name with its wildcards escaped: `app\_db`
mysql_grant_esc() { local v="${1//_/\\_}"; printf '%s' "${v//%/\\%}"; }

mysql_retarget_sql() {   # <src1> <tgt1> [<src2> <tgt2> ...]: rewrite a mysqldump --databases stream
  local map=""
  while [[ $# -ge 2 ]]; do map+="$(mysql_bt "$1")"$'\034'"$(mysql_bt "$2")"$'\034'; shift 2; done
  SB_MAP="$map" awk '
    BEGIN { n = split(ENVIRON["SB_MAP"], a, "\034"); np = 0
            for (i = 1; i + 1 <= n; i += 2) { np++; from[np] = a[i]; to[np] = a[i + 1] } }
    /^(\/\*![0-9]+ )?DROP DATABASE |^CREATE DATABASE |^USE / {
      done = 0
      for (k = 1; k <= np; k++) {
        i = index($0, from[k])
        if (i) { $0 = substr($0, 1, i - 1) to[k] substr($0, i + length(from[k])); done = 1; break }
      }
      # never drop (or switch to) a database that is not a target: stop, the restore fails and is rolled back
      if (!done && $0 ~ /DROP DATABASE |^USE /) { print "sqlbackup --to-db: unmapped database statement, stopping: " $0 > "/dev/stderr"; exit 3 }
    }
    { print }
  '
}

# Users & grants (output of filter_mysql_grants_for_dbs) for the source databases -> the same
# rights on the target databases (plain and wildcard-escaped database names).
mysql_retarget_grants() {   # <src1> <tgt1> [...]
  local map=""
  while [[ $# -ge 2 ]]; do
    map+="ON $(mysql_bt "$1")."$'\034'"ON $(mysql_bt "$2")."$'\034'
    map+="ON $(mysql_bt "$(mysql_grant_esc "$1")")."$'\034'"ON $(mysql_bt "$(mysql_grant_esc "$2")")."$'\034'
    shift 2
  done
  SB_MAP="$map" awk '
    BEGIN { n = split(ENVIRON["SB_MAP"], a, "\034"); np = 0
            for (i = 1; i + 1 <= n; i += 2) { np++; from[np] = a[i]; to[np] = a[i + 1] } }
    /^GRANT / {
      for (k = 1; k <= np; k++) {
        i = index($0, from[k])
        if (i) { $0 = substr($0, 1, i - 1) to[k] substr($0, i + length(from[k])); break }
      }
    }
    { print }
  '
}

# Rewrite a pg_dump -C stream (per-DB archive) or the database part of a MULTI archive.
# The \connect lines of a database section connect to the target named by the section's
# CREATE DATABASE; "\connect postgres" (MULTI section separator) is kept.
pg_retarget_sql() {      # <src1> <tgt1> [<src2> <tgt2> ...]
  local map="" conn
  while [[ $# -ge 2 ]]; do
    conn=$(pg_dbname_conninfo "$2")
    map+="$1"$'\034'"$(pg_ident "$1")"$'\034'"$(pg_ident "$2")"$'\034'"\\connect -reuse-previous=on \"${conn//\"/\"\"}\""$'\034'
    shift 2
  done
  SB_MAP="$map" awk '
    BEGIN { n = split(ENVIRON["SB_MAP"], a, "\034"); np = 0; cur = 0
            for (i = 1; i + 3 <= n; i += 4) { np++; raw[np] = a[i]; q[np] = a[i + 1]; to[np] = a[i + 2]; cn[np] = a[i + 3] } }
    # replace "DATABASE [IF EXISTS] <name>" (followed by a space, ";" or the line end) once
    function retarget1(line, pre, name, target,    key, i, rest, c) {
      key = pre name
      i = index(line, key)
      if (!i) return ""
      rest = substr(line, i + length(key)); c = substr(rest, 1, 1)
      if (c != "" && c != " " && c != ";") return ""
      return substr(line, 1, i - 1) pre target rest
    }
    function retarget(line, name, target,    r) {
      r = retarget1(line, "DATABASE IF EXISTS ", name, target)
      if (r == "") r = retarget1(line, "DATABASE ", name, target)
      return r
    }
    incopy { if ($0 == "\\.") incopy = 0; print; next }
    /^COPY .* FROM stdin;$/ { incopy = 1; print; next }
    $0 == "\\connect postgres" { cur = 0; print; next }
    /^\\connect / { if (cur) print cn[cur]; else print; next }
    /^(CREATE|ALTER|DROP|COMMENT ON|GRANT|REVOKE|SECURITY LABEL)( .*)? DATABASE / {
      done = 0
      for (k = 1; k <= np; k++) {
        r = retarget($0, q[k], to[k]); if (r == "") r = retarget($0, raw[k], to[k])
        if (r != "") { $0 = r; done = 1; if ($0 ~ /^CREATE DATABASE /) cur = k; break }
      }
      # never drop a database that is not a target: stop, the restore fails and is rolled back
      if (!done && $0 ~ /^DROP DATABASE /) { print "sqlbackup --to-db: unmapped database statement, stopping: " $0 > "/dev/stderr"; exit 3 }
    }
    { print }
  '
}

# Without global DROP the archive's DROP/CREATE DATABASE statements are stripped and the target
# is prepared here instead: created if missing, otherwise emptied view by view and table by
# table (DROP privilege on the tables is enough; pre-checked by mysql_check_target_droppable).
mysql_prepare_target_db() {   # <db>
  local db="$1" list sql type name
  if ! mysql_db_exists "$db"; then
    "$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -e "CREATE DATABASE $(mysql_bt "$db");" </dev/null
    return
  fi
  list=$("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -r -e \
    "SELECT TABLE_TYPE, TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = $(mysql_sql_str "$db") ORDER BY TABLE_TYPE = 'VIEW' DESC, TABLE_NAME;" </dev/null) || return 1
  [[ -z "$list" ]] && return 0
  sql="SET FOREIGN_KEY_CHECKS=0;"
  while IFS=$'\t' read -r type name; do
    [[ -z "$name" ]] && continue
    if [[ "$type" == "VIEW" ]]; then sql+=" DROP VIEW IF EXISTS $(mysql_bt "$db").$(mysql_bt "$name");"
    else sql+=" DROP TABLE IF EXISTS $(mysql_bt "$db").$(mysql_bt "$name");"; fi
  done <<< "$list"
  printf '%s\n' "$sql" | "$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE"
}

# Pre-check for mysql_prepare_target_db: prints why the target cannot be prepared ("" = it can)
mysql_check_target_droppable() {   # <db>
  local db="$1" name missing=()
  if ! mysql_db_exists "$db"; then
    mysql_has_priv_on_db "$db" CREATE || printf "database '%s' does not exist and the user lacks CREATE on it" "$db"
    return 0
  fi
  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    mysql_has_priv_on_table "$db" "$name" DROP || missing+=("$name")
  done < <("$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" -N -B -r -e \
    "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = $(mysql_sql_str "$db") ORDER BY TABLE_NAME;" </dev/null)
  if [[ ${#missing[@]} -gt 0 ]]; then
    printf "the user lacks global DROP (so '%s' is emptied table by table instead of dropped) and has no DROP privilege on: %s" \
      "$db" "$(printf '%s\n' "${missing[@]}" | head -n 5 | paste -sd',' - | sed 's/,/, /g')$( [[ ${#missing[@]} -gt 5 ]] && echo ", ...")"
  fi
  return 0
}

mysql_restore_db_archive() {   # <file> <target db> [<source db> (--to-db)]
  local file="$1" db="$2" src="${3:-$2}" filter_re db_arg=()
  filter_re=$(mysql_restore_filter)
  if [[ "$MYSQL_CAN_DROP_DB" != "true" ]]; then
    db_arg=("$db")
    mysql_prepare_target_db "$db" || return 1   # instead of the archive's DROP/CREATE DATABASE
  fi
  _mysql_restore_stream() {
    if [[ "$src" != "$db" ]]; then decompress_stream "$file" | mysql_retarget_sql "$src" "$db"
    else decompress_stream "$file"; fi
  }
  if [[ -z "$filter_re" ]]; then
    _mysql_restore_stream \
      | "$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" --max-allowed-packet="$MYSQL_MAX_PACKET" "${db_arg[@]+"${db_arg[@]}"}"
  else
    _mysql_restore_stream \
      | grep -viE "$filter_re" \
      | "$MYSQL_BIN" --defaults-file="$MYSQL_DEFAULTS_FILE" --max-allowed-packet="$MYSQL_MAX_PACKET" "${db_arg[@]+"${db_arg[@]}"}"
  fi
}

# ==============================================================================
# SAFE RESTORE MODE (SPECIFIC OR LATEST DUMP)
# ==============================================================================
do_restore() {
  SILENT_OK=false # Always show full progress during restore
  acquire_lock
  build_mysql_dump_flags   # used for the pre-restore safety copies
  resolve_archive_host     # One host's archives only

  local GRANTS_ONLY=false
  if [[ "$GRANTS_MODE" == "true" && ${#TARGET_DBS[@]} -eq 0 ]]; then
    GRANTS_ONLY=true
  fi

  local RESTORE_TS=""
  if [[ -n "$TARGET_TS" ]]; then
    RESTORE_TS="$TARGET_TS"
    log "Using requested backup timestamp: ${RESTORE_TS} (full=${FULL_MODE}, onefile=${ONEFILE_MODE}, grants=${GRANTS_MODE})"
  else
    if [[ "$FULL_MODE" == "true" ]]; then
      RESTORE_TS=$(collect_matching_archives "exact" "true" \
        | sed -nE 's/.*_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4})\.sql\.(gz|bz2)$/\1/p' \
        | sort -u | tail -n 1)
    elif [[ "$ONEFILE_MODE" == "true" ]]; then
      RESTORE_TS=$(collect_matching_archives "exact" "true" \
        | grep -E '/(mysql|mariadb|pg)[^_]+_MULTI_' \
        | sed -nE 's/.*_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4})\.sql\.(gz|bz2)$/\1/p' \
        | sort -u | tail -n 1 || true)
    else
      # Per-DB / grants-only restores pick the newest timestamp that actually holds
      # the requested set (engine(s), DB(s), grants) – see select_perdb_restore_ts.
      RESTORE_TS=$(select_perdb_restore_ts "$GRANTS_ONLY")
    fi

    if [[ -z "$RESTORE_TS" ]]; then
      log_err "No matching backup archives found in ${BACKUP_DIR} (full=${FULL_MODE}, onefile=${ONEFILE_MODE}, grants=${GRANTS_MODE}, engine=${TARGET_ENGINE}, dbs=${TARGET_DBS[*]:-ALL})."
      if [[ "$FULL_MODE" != "true" && "$ONEFILE_MODE" != "true" ]]; then
        if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
          local need_txt="an archive for every requested database"
          [[ "$GRANTS_MODE" == "true" ]] && need_txt+=" and the grants/globals file(s)"
          log_err "No single timestamp holds ${need_txt}; restore them separately or pass -t."
        elif [[ "$GRANTS_ONLY" != "true" ]]; then
          log_err "No complete backup run found for engine(s): $(active_engine_keys | paste -sd' ' -). Use -l to inspect and -t to pick a timestamp."
        fi
      fi
      exit 1
    fi

    log "Detected latest backup timestamp: ${RESTORE_TS} (full=${FULL_MODE}, onefile=${ONEFILE_MODE}, grants=${GRANTS_MODE})"
  fi

  MYSQL_ONE_FILES=()
  PG_ONE_FILES=()
  MYSQL_GRANTS_FILE=""
  MYSQL_DB_FILES=()
  PG_GLOBALS_FILE=""
  PG_DB_FILES=()
  ALL_FILES=()

  local INCLUDE_GRANTS=false
  if [[ ${#TARGET_DBS[@]} -eq 0 || "$GRANTS_MODE" == "true" ]]; then
    INCLUDE_GRANTS=true
  fi

  if [[ "$ONEFILE_MODE" == "true" ]]; then
    if [[ "$FULL_MODE" == "true" ]]; then
      if [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) ]]; then
        while IFS= read -r f; do [[ -n "$f" ]] && MYSQL_ONE_FILES+=("$f"); done < <(
          archives_where mysql FULL "$RESTORE_TS"
        )
      fi
      if [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) ]]; then
        while IFS= read -r f; do [[ -n "$f" ]] && PG_ONE_FILES+=("$f"); done < <(
          archives_where pg FULL "$RESTORE_TS"
        )
      fi
    else
      if [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) ]]; then
        while IFS= read -r f; do [[ -n "$f" ]] && MYSQL_ONE_FILES+=("$f"); done < <(
          collect_matching_archives "exact" "true" | grep -E "/(mysql|mariadb)[^_]+_MULTI_.*_${RESTORE_TS}\.sql\.(gz|bz2)$" | sort || true
        )
        if [[ ${#MYSQL_ONE_FILES[@]} -gt 1 && ${#TARGET_DBS[@]} -eq 0 ]]; then
          log_err "Multiple MySQL/MariaDB MULTI archives found for ${RESTORE_TS}. Specify --db <db1,db2,...> to select which one to restore."
          exit 1
        fi
      fi
      if [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) ]]; then
        while IFS= read -r f; do [[ -n "$f" ]] && PG_ONE_FILES+=("$f"); done < <(
          collect_matching_archives "exact" "true" | grep -E "/pg[^_]+_MULTI_.*_${RESTORE_TS}\.sql\.(gz|bz2)$" | sort || true
        )
        if [[ ${#PG_ONE_FILES[@]} -gt 1 && ${#TARGET_DBS[@]} -eq 0 ]]; then
          log_err "Multiple PostgreSQL MULTI archives found for ${RESTORE_TS}. Specify --db <db1,db2,...> to select which one to restore."
          exit 1
        fi
      fi
    fi

    [[ ${#MYSQL_ONE_FILES[@]} -gt 0 ]] && ALL_FILES+=("${MYSQL_ONE_FILES[@]}")
    [[ ${#PG_ONE_FILES[@]} -gt 0 ]] && ALL_FILES+=("${PG_ONE_FILES[@]}")
  else
    if [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) ]]; then
      if [[ "$INCLUDE_GRANTS" == "true" ]]; then
        MYSQL_GRANTS_FILE=$(archives_where mysql grants "$RESTORE_TS" | head -n 1 || true)
      fi
      if [[ "$GRANTS_ONLY" != "true" ]]; then
        if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
          for tdb in "${TARGET_DBS[@]}"; do
            while IFS= read -r f; do [[ -n "$f" ]] && MYSQL_DB_FILES+=("$f"); done < <(
              find_db_archives_exact "mysql mariadb" "$tdb" "$RESTORE_TS"
            )
          done
        else
          while IFS= read -r f; do [[ -n "$f" ]] && MYSQL_DB_FILES+=("$f"); done < <(
            archives_where mysql db "$RESTORE_TS"
          )
        fi
      fi
    fi

    if [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) ]]; then
      if [[ "$INCLUDE_GRANTS" == "true" ]]; then
        PG_GLOBALS_FILE=$(archives_where pg globals "$RESTORE_TS" | head -n 1 || true)
      fi
      if [[ "$GRANTS_ONLY" != "true" ]]; then
        if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
          for tdb in "${TARGET_DBS[@]}"; do
            while IFS= read -r f; do [[ -n "$f" ]] && PG_DB_FILES+=("$f"); done < <(
              find_db_archives_exact "pg" "$tdb" "$RESTORE_TS"
            )
          done
        else
          while IFS= read -r f; do [[ -n "$f" ]] && PG_DB_FILES+=("$f"); done < <(
            archives_where pg db "$RESTORE_TS"
          )
        fi
      fi
    fi

    # Every requested database needs its own archive - otherwise abort instead of a silent partial restore
    if [[ "$GRANTS_ONLY" != "true" && ${#TARGET_DBS[@]} -gt 0 ]]; then
      local tdb_check found_any f_chk
      for tdb_check in "${TARGET_DBS[@]}"; do
        found_any=false
        for f_chk in "${MYSQL_DB_FILES[@]+"${MYSQL_DB_FILES[@]}"}" "${PG_DB_FILES[@]+"${PG_DB_FILES[@]}"}"; do
          [[ "$(archive_payload "$f_chk")" == "$tdb_check" ]] && found_any=true && break
        done
        if [[ "$found_any" != "true" ]]; then
          log_err "No archive for database '${tdb_check}' at timestamp ${RESTORE_TS} in ${BACKUP_DIR}."
          exit 1
        fi
      done
    fi

    if [[ "$GRANTS_MODE" == "true" ]]; then
      if [[ "$ENABLE_MYSQL" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "mysql" ) && -z "$MYSQL_GRANTS_FILE" ]]; then
        log_err "MySQL/MariaDB grants archive (*_grants_*_${RESTORE_TS}.sql.*) not found in ${BACKUP_DIR}."
        exit 1
      fi
      if [[ "$ENABLE_POSTGRES" == "true" && ( "$TARGET_ENGINE" == "all" || "$TARGET_ENGINE" == "postgres" ) && -z "$PG_GLOBALS_FILE" ]]; then
        log_err "PostgreSQL globals archive (pg*_globals_*_${RESTORE_TS}.sql.*) not found in ${BACKUP_DIR}."
        exit 1
      fi
    fi

    [[ -n "$MYSQL_GRANTS_FILE" ]] && ALL_FILES+=("$MYSQL_GRANTS_FILE")
    [[ ${#MYSQL_DB_FILES[@]} -gt 0 ]] && ALL_FILES+=("${MYSQL_DB_FILES[@]}")
    [[ -n "$PG_GLOBALS_FILE" ]] && ALL_FILES+=("$PG_GLOBALS_FILE")
    [[ ${#PG_DB_FILES[@]} -gt 0 ]] && ALL_FILES+=("${PG_DB_FILES[@]}")
  fi

  if [[ ${#ALL_FILES[@]} -eq 0 ]]; then
    log_err "No matching dump files found for timestamp '${RESTORE_TS}' (full=${FULL_MODE}, onefile=${ONEFILE_MODE}, grants=${GRANTS_MODE}, engine=${TARGET_ENGINE}, dbs=${TARGET_DBS[*]:-ALL})."
    exit 1
  fi

  # 1. Pre-flight integrity verification BEFORE modifying any database
  for f in "${ALL_FILES[@]}"; do
    run_step "Verify archive integrity: $(basename "$f")" verify_archive "$f"
  done

  # 2. Check database-level & table-level DROP privileges before executing destructive SQL
  local f_chk2 chk_targets=() tdb_t why
  for f_chk2 in "${MYSQL_ONE_FILES[@]+"${MYSQL_ONE_FILES[@]}"}" "${MYSQL_DB_FILES[@]+"${MYSQL_DB_FILES[@]}"}"; do
    archive_parse "$f_chk2" || continue
    [[ "$AP_KIND" == "FULL" ]] && continue   # --full needs global DROP (checked in pre-flight)
    # databases this archive is restored INTO (--to-db names when given)
    chk_targets=()
    if [[ "$AP_KIND" == "MULTI" ]]; then
      local mdb
      while IFS= read -r mdb; do
        [[ -n "$mdb" ]] && chk_targets+=("$(to_db_for "$mdb")")
      done < <(if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then printf '%s\n' "${TARGET_DBS[@]}"; else multi_archive_dbs "$f_chk2"; fi)
    else
      chk_targets=("$(to_db_for "$(archive_payload "$f_chk2")")")
    fi
    for tdb_t in "${chk_targets[@]+"${chk_targets[@]}"}"; do
      if ! mysql_user_can_drop_tables_in_db "$tdb_t" && archive_has_line "$f_chk2" '^[[:space:]]*DROP TABLE'; then
        log_err "Refusing restore of '$(basename "$f_chk2")': archive contains 'DROP TABLE' statements, which the current MySQL/MariaDB user lacks DROP privilege on '${tdb_t}' to execute."
        exit 1
      fi
      # Without global DROP the archive's DROP/CREATE DATABASE are stripped and the target is
      # emptied table by table (or created) instead - before, such archives were refused.
      if [[ "$MYSQL_CAN_DROP_DB" != "true" ]]; then
        why=$(mysql_check_target_droppable "$tdb_t")
        if [[ -n "$why" ]]; then
          log_err "Refusing restore of '$(basename "$f_chk2")' into '${tdb_t}': ${why}."
          exit 1
        fi
      fi
    done
  done

  # 3. Show restore plan and require explicit confirmation
  echo ""
  echo "==================== RESTORE PLAN (${RESTORE_TS}) ===================="
  for f in "${ALL_FILES[@]}"; do
    echo "  -> $(basename "$f")"
  done
  if [[ ${#TO_DBS[@]} -gt 0 ]]; then
    local mi
    for mi in "${!TARGET_DBS[@]}"; do
      echo "  [NOTE] '${TARGET_DBS[$mi]}' is restored AS '${TO_DBS[$mi]}' (created or replaced); '${TARGET_DBS[$mi]}' itself is not touched."
    done
    [[ "$INCLUDE_GRANTS" == "true" ]] && echo "  [NOTE] Accounts with rights on the source database(s) are created if missing and get the same rights on the target(s)."
  fi
  if [[ ${#TARGET_DBS[@]} -gt 0 && "$INCLUDE_GRANTS" == "true" ]]; then
    echo "  [NOTE] Users/grants will be filtered to match ONLY: ${TARGET_DBS[*]}"
  elif [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
    echo "  [NOTE] Users/grants will NOT be restored (pass --grants to include filtered users/grants)"
  fi
  echo "====================================================================="
  echo "WARNING: This will overwrite existing data in the target instance(s)."

  if [[ "$DRY_RUN" != "true" && "$FORCE_ACTION" != "true" ]]; then
    read -r -p "Type 'RESTORE ${RESTORE_TS}' to proceed: " CONFIRM
    if [[ "$CONFIRM" != "RESTORE ${RESTORE_TS}" ]]; then
      echo "Restore aborted by user."
      exit 1
    fi
  fi

  # 4A. ONEFILE / FULL RESTORE PATH
  if [[ "$ONEFILE_MODE" == "true" ]]; then
    if [[ ${#MYSQL_ONE_FILES[@]} -gt 0 ]]; then
      for f in "${MYSQL_ONE_FILES[@]}"; do
        local dec_cmd
        dec_cmd=$(get_decompress_cmd "$f")
        if [[ "$DRY_RUN" == "true" ]]; then
          if [[ "$FULL_MODE" != "true" ]]; then
            local dry_one_dbs=()
            if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then mapfile -t dry_one_dbs < <(printf '%s\n' "${TARGET_DBS[@]}" | map_to_targets)
            else mapfile -t dry_one_dbs < <(multi_archive_dbs "$f"); fi
            log_dry_safety mysql "${dry_one_dbs[@]}"
            [[ ${#TO_DBS[@]} -gt 0 ]] && log_dry "rename databases in the archive: $(to_db_pairs_text)"
            [[ "$MYSQL_CAN_DROP_DB" != "true" ]] && log_dry "no global DROP: strip DROP/CREATE DATABASE; create or empty (DROP VIEW/TABLE) ${dry_one_dbs[*]}"
          fi
          if [[ "$FULL_MODE" == "true" || ${#TARGET_DBS[@]} -eq 0 ]]; then
            log_dry "{ ${dec_cmd} | sed '/^-- MySQL\\/MariaDB (.*) Users, Roles & Grants Backup/,\$d'; ${dec_cmd} | sed -n '/^-- MySQL\\/MariaDB (.*) Users, Roles & Grants Backup/,\$p' | <idempotent users & grants replay, skipping ${MYSQL_CURRENT_ACCOUNT}>; echo 'SET FOREIGN_KEY_CHECKS=1;'; } | ${MYSQL_BIN} --defaults-file=$(printf '%q' "$MYSQL_DEFAULTS_FILE") --max-allowed-packet=$(printf '%q' "$MYSQL_MAX_PACKET") --force  # fails if any statement fails"
          elif [[ "$INCLUDE_GRANTS" == "true" ]]; then
            local target_csv
            target_csv=$(IFS=','; echo "${TARGET_DBS[*]}")
            log_dry "{ ${dec_cmd} | sed '/^-- MySQL\\/MariaDB (.*) Users, Roles & Grants Backup/,\$d'; ${dec_cmd} | sed -n '/^-- MySQL\\/MariaDB (.*) Users, Roles & Grants Backup/,\$p' | awk -v dbs_csv=$(printf '%q' "$target_csv") '...'; echo 'SET FOREIGN_KEY_CHECKS=1;'; } | ${MYSQL_BIN} --defaults-file=$(printf '%q' "$MYSQL_DEFAULTS_FILE") --max-allowed-packet=$(printf '%q' "$MYSQL_MAX_PACKET") --force"
          else
            log_dry "{ ${dec_cmd} | sed '/^-- MySQL\\/MariaDB (.*) Users, Roles & Grants Backup/,\$d'; echo 'SET FOREIGN_KEY_CHECKS=1;'; } | ${MYSQL_BIN} --defaults-file=$(printf '%q' "$MYSQL_DEFAULTS_FILE") --max-allowed-packet=$(printf '%q' "$MYSQL_MAX_PACKET") --force"
          fi
        else
          # The users & grants section is replayed idempotently (FULL / whole MULTI) or
          # filtered to the target DBs (--db --grants); --force keeps going after a failed
          # statement, but any failure now fails the step instead of being reported as success.
          restore_mysql_onefile() {
            local pairs=() t
            [[ ${#TO_DBS[@]} -gt 0 ]] && mapfile -t pairs < <(to_db_pairs)
            if [[ "$FULL_MODE" != "true" && "$MYSQL_CAN_DROP_DB" != "true" ]]; then
              # no global DROP: create or empty every target instead of DROP/CREATE DATABASE
              while IFS= read -r t; do
                [[ -n "$t" ]] && { mysql_prepare_target_db "$t" || return 1; }
              done <<< "$one_dbs"
            fi
            {
              decompress_stream "$f" | sed '/^-- MySQL\/MariaDB (.*) Users, Roles & Grants Backup/,$d' \
                | if [[ ${#pairs[@]} -gt 0 ]]; then mysql_retarget_sql "${pairs[@]}"; else cat; fi \
                | if [[ "$FULL_MODE" != "true" && "$MYSQL_CAN_DROP_DB" != "true" ]]; then
                    grep -viE '^[[:space:]]*((/\*![0-9]+[[:space:]]*)?DROP DATABASE|CREATE DATABASE)' || true
                  else cat; fi
              if [[ "$FULL_MODE" == "true" || ${#TARGET_DBS[@]} -eq 0 ]]; then
                decompress_stream "$f" | sed -n '/^-- MySQL\/MariaDB (.*) Users, Roles & Grants Backup/,$p' | mysql_grants_restore_sql
              elif [[ "$INCLUDE_GRANTS" == "true" ]]; then
                decompress_stream "$f" | sed -n '/^-- MySQL\/MariaDB (.*) Users, Roles & Grants Backup/,$p' | filter_mysql_grants_for_dbs \
                  | if [[ ${#pairs[@]} -gt 0 ]]; then mysql_retarget_grants "${pairs[@]}"; else cat; fi
              fi
              echo "SET FOREIGN_KEY_CHECKS=1;"
            } | mysql_force_checked
          }
          if [[ "$FULL_MODE" == "true" ]]; then
            log_warn "--full restore: no pre-restore safety copy (the whole server is replaced); take a backup first if needed."
            local one_dbs=""
            run_step "MySQL/MariaDB onefile restore from $(basename "$f")" restore_mysql_onefile
          else
            # Safety copies of every database in the MULTI archive
            local one_dbs
            if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then one_dbs=$(printf '%s\n' "${TARGET_DBS[@]}" | map_to_targets); else one_dbs=$(multi_archive_dbs "$f"); fi
            protected_restore mysql "MySQL/MariaDB onefile restore from $(basename "$f")" "$one_dbs" restore_mysql_onefile
          fi
        fi
      done
    fi

    if [[ ${#PG_ONE_FILES[@]} -gt 0 ]]; then
      for f in "${PG_ONE_FILES[@]}"; do
        local dec_cmd
        dec_cmd=$(get_decompress_cmd "$f")
        if [[ "$DRY_RUN" == "true" ]]; then
          local psql_disp
          psql_disp="$(format_pg_cmd_for_display "psql -v ON_ERROR_STOP=0 -d postgres")  # fails if any statement fails"
          if [[ "$FULL_MODE" == "true" ]]; then
            log_dry "$(format_pg_cmd_for_display "psql -v ON_ERROR_STOP=1 -d postgres -c \"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname NOT IN ('postgres', 'template0', 'template1') AND pid <> pg_backend_pid();\"")"
          else
            local dry_dbs=()
            if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then mapfile -t dry_dbs < <(printf '%s\n' "${TARGET_DBS[@]}" | map_to_targets)
            else mapfile -t dry_dbs < <(multi_archive_dbs "$f"); fi
            [[ ${#TO_DBS[@]} -gt 0 ]] && log_dry "rename databases in the archive: $(to_db_pairs_text)"
            log_dry "terminate connections to: ${dry_dbs[*]}"
            log_dry_safety pg "${dry_dbs[@]}"
          fi
          if [[ "$FULL_MODE" == "true" || ${#TARGET_DBS[@]} -eq 0 ]]; then
            log_dry "${dec_cmd} | <idempotent CREATE ROLE> | ${psql_disp}"
          elif [[ "$INCLUDE_GRANTS" == "true" ]]; then
            log_dry "{ ${dec_cmd} | sed '/^\\\\connect postgres\$/,\$d' | <globals filtered to roles used by (${TARGET_DBS[*]})>; ${dec_cmd} | sed -n '/^\\\\connect postgres\$/,\$p'; } | <idempotent CREATE ROLE> | ${psql_disp}"
          else
            log_dry "${dec_cmd} | sed -n '/^\\\\connect postgres\$/,\$p' | ${psql_disp}"
          fi
        else
          # PostgreSQL FULL / MULTI restore:
          #  - FULL replaces the whole cluster: all connections are terminated. A MULTI restore
          #    only terminates connections to the databases in the archive.
          #  - With --db, role filtering only touches the globals section; the database dumps
          #    (including their table/schema GRANTs) are replayed unmodified.
          #  - CREATE ROLE is made idempotent and the restoring role's own DROP ROLE is skipped,
          #    so the expected "already exists" errors disappear; any other error fails the step.
          restore_pg_onefile() {
            if [[ "$FULL_MODE" == "true" ]]; then
              run_pg_cmd "psql -v ON_ERROR_STOP=1 -d postgres -c \"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname NOT IN ('postgres', 'template0', 'template1') AND pid <> pg_backend_pid();\"" >/dev/null
            else
              local term_dbs=()
              if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then mapfile -t term_dbs < <(printf '%s\n' "${TARGET_DBS[@]}" | map_to_targets)
              else mapfile -t term_dbs < <(multi_archive_dbs "$f"); fi
              pg_terminate_connections "${term_dbs[@]}"
            fi
            if [[ "$FULL_MODE" == "true" || ${#TARGET_DBS[@]} -eq 0 ]]; then
              decompress_stream "$f" | pg_make_roles_idempotent | psql_continue_checked
            else
              {
                if [[ "$INCLUDE_GRANTS" == "true" ]]; then
                  local multi_roles
                  multi_roles=$(pg_multi_db_section "$f" | pg_referenced_roles)
                  pg_multi_globals_section "$f" | pg_filter_globals_sql "$multi_roles"
                fi
                if [[ ${#TO_DBS[@]} -gt 0 ]]; then
                  local pairs=()
                  mapfile -t pairs < <(to_db_pairs)
                  pg_multi_db_section "$f" | pg_retarget_sql "${pairs[@]}"
                else
                  pg_multi_db_section "$f"
                fi
              } | pg_make_roles_idempotent | psql_continue_checked
            fi
          }
          if [[ "$FULL_MODE" == "true" ]]; then
            log_warn "--full restore: no pre-restore safety copy (the whole cluster is replaced); take a backup first if needed."
            run_step "PostgreSQL onefile restore from $(basename "$f")" restore_pg_onefile
          else
            # Every database in the MULTI archive is renamed aside until success
            local one_pg_dbs
            if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then one_pg_dbs=$(printf '%s\n' "${TARGET_DBS[@]}" | map_to_targets); else one_pg_dbs=$(multi_archive_dbs "$f"); fi
            protected_restore pg "PostgreSQL onefile restore from $(basename "$f")" "$one_pg_dbs" restore_pg_onefile
          fi
        fi
      done
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
      log "DRY-RUN RESTORE OF ${RESTORE_TS} COMPLETED (no changes made)"
    else
      log "RESTORE OF ${RESTORE_TS} COMPLETED SUCCESSFULLY"
    fi
    return
  fi

  # 4B. GRANULAR RESTORE PATH
  if [[ ${#MYSQL_DB_FILES[@]} -gt 0 ]]; then
    for f in "${MYSQL_DB_FILES[@]}"; do
      BASE=$(basename "$f")
      DB_NAME=$(archive_payload "$f")
      RESTORE_AS=$(to_db_for "$DB_NAME")
      local dec_cmd retarget_txt=""
      dec_cmd=$(get_decompress_cmd "$f")
      [[ "$RESTORE_AS" != "$DB_NAME" ]] && retarget_txt=" | <rename database ${DB_NAME} -> ${RESTORE_AS} in DROP/CREATE DATABASE and USE>"

      if [[ "$DRY_RUN" == "true" ]]; then
        local filter_re dry_db_arg=""
        filter_re=$(mysql_restore_filter)
        [[ "$MYSQL_CAN_DROP_DB" != "true" ]] && dry_db_arg=" $(printf '%q' "$RESTORE_AS")"
        log_dry_safety mysql "$RESTORE_AS"
        if [[ -z "$filter_re" ]]; then
          log_dry "${dec_cmd}${retarget_txt} | ${MYSQL_BIN} --defaults-file=$(printf '%q' "$MYSQL_DEFAULTS_FILE") --max-allowed-packet=$(printf '%q' "$MYSQL_MAX_PACKET")${dry_db_arg}"
        else
          log_dry "${dec_cmd}${retarget_txt} | grep -viE '${filter_re}' | ${MYSQL_BIN} --defaults-file=$(printf '%q' "$MYSQL_DEFAULTS_FILE") --max-allowed-packet=$(printf '%q' "$MYSQL_MAX_PACKET")${dry_db_arg}"
        fi
      else
        # Safety copy first; rolled back automatically if the restore fails
        local as_txt=""
        [[ "$RESTORE_AS" != "$DB_NAME" ]] && as_txt=" as '${RESTORE_AS}'"
        protected_restore mysql "MySQL/MariaDB restore database '${DB_NAME}'${as_txt} from ${BASE}" "$RESTORE_AS" \
          mysql_restore_db_archive "$f" "$RESTORE_AS" "$DB_NAME"
      fi
    done
  fi

  if [[ -n "$MYSQL_GRANTS_FILE" && "$INCLUDE_GRANTS" == "true" ]]; then
    local dec_cmd
    dec_cmd=$(get_decompress_cmd "$MYSQL_GRANTS_FILE")
    if [[ "$DRY_RUN" == "true" ]]; then
      if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
        local target_csv
        target_csv=$(IFS=','; echo "${TARGET_DBS[*]}")
        local rt_txt=""
        [[ ${#TO_DBS[@]} -gt 0 ]] && rt_txt=" | <GRANT ... ON source -> ON target database>"
        log_dry "${dec_cmd} | awk -v dbs_csv=$(printf '%q' "$target_csv") '/^CREATE USER / || /^GRANT / { ... }'${rt_txt} | ${MYSQL_BIN} --defaults-file=$(printf '%q' "$MYSQL_DEFAULTS_FILE") --max-allowed-packet=$(printf '%q' "$MYSQL_MAX_PACKET") --force  # fails if any statement fails"
      else
        log_dry "${dec_cmd} | <idempotent users & grants replay, skipping ${MYSQL_CURRENT_ACCOUNT}> | ${MYSQL_BIN} --defaults-file=$(printf '%q' "$MYSQL_DEFAULTS_FILE") --max-allowed-packet=$(printf '%q' "$MYSQL_MAX_PACKET") --force  # fails if any statement fails"
      fi
    else
      restore_mysql_grants() {
        # Idempotent replay (full) / additive filtered grants (--db); failures are reported
        if [[ ${#TO_DBS[@]} -gt 0 ]]; then
          local pairs=()
          mapfile -t pairs < <(to_db_pairs)
          decompress_stream "$MYSQL_GRANTS_FILE" | filter_mysql_grants_for_dbs | mysql_retarget_grants "${pairs[@]}" | mysql_force_checked
        elif [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
          decompress_stream "$MYSQL_GRANTS_FILE" | filter_mysql_grants_for_dbs | mysql_force_checked
        else
          decompress_stream "$MYSQL_GRANTS_FILE" | mysql_grants_restore_sql | mysql_force_checked
        fi
      }
      run_step "MySQL/MariaDB restore users & grants from $(basename "$MYSQL_GRANTS_FILE")" restore_mysql_grants
    fi
  fi

  if [[ -n "$PG_GLOBALS_FILE" && "$INCLUDE_GRANTS" == "true" ]]; then
    local dec_cmd
    dec_cmd=$(get_decompress_cmd "$PG_GLOBALS_FILE")
    if [[ "$DRY_RUN" == "true" ]]; then
      if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
        log_dry "${dec_cmd} | <globals filtered to roles used by (${TARGET_DBS[*]})> | <idempotent CREATE ROLE> | $(format_pg_cmd_for_display "psql -v ON_ERROR_STOP=0 -d postgres")  # fails if any statement fails"
      else
        log_dry "${dec_cmd} | <idempotent CREATE ROLE> | $(format_pg_cmd_for_display "psql -v ON_ERROR_STOP=0 -d postgres")  # fails if any statement fails"
      fi
    else
      restore_pg_globals() {
        if [[ ${#TARGET_DBS[@]} -gt 0 ]]; then
          filter_pg_globals_for_dump_files "$PG_GLOBALS_FILE" "${PG_DB_FILES[@]}" \
            | pg_make_roles_idempotent | psql_continue_checked
        else
          decompress_stream "$PG_GLOBALS_FILE" | pg_make_roles_idempotent | psql_continue_checked
        fi
      }
      run_step "PostgreSQL restore global roles from $(basename "$PG_GLOBALS_FILE")" restore_pg_globals
    fi
  fi

  if [[ ${#PG_DB_FILES[@]} -gt 0 ]]; then
    for f in "${PG_DB_FILES[@]}"; do
      BASE=$(basename "$f")
      DB_NAME=$(archive_payload "$f")
      RESTORE_AS=$(to_db_for "$DB_NAME")
      if [[ "$RESTORE_AS" == "postgres" && "$DB_NAME" != "postgres" ]]; then
        log_err "Refusing to restore '${DB_NAME}' into the 'postgres' maintenance database; choose another --to-db name."
        exit 1
      fi
      local dec_cmd retarget_txt=""
      dec_cmd=$(get_decompress_cmd "$f")
      [[ "$RESTORE_AS" != "$DB_NAME" ]] && retarget_txt=" | <rename database ${DB_NAME} -> ${RESTORE_AS} in DATABASE statements and \\connect>"

      if [[ "$DRY_RUN" == "true" ]]; then
        if [[ "$RESTORE_AS" != "postgres" ]]; then
          log_dry "$(format_pg_cmd_for_display "psql -v ON_ERROR_STOP=1 -d postgres -c \"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${RESTORE_AS}' AND pid <> pg_backend_pid();\"")"
          log_dry_safety pg "$RESTORE_AS"   # the safety step, or that it is skipped
          if [[ "$PRERESTORE_SAFETY" != "true" ]]; then
            log_dry "$(format_pg_cmd_for_display "psql -v ON_ERROR_STOP=1 -d postgres -c \"DROP DATABASE IF EXISTS \\\"${RESTORE_AS}\\\";\"")"
          fi
          log_dry "${dec_cmd}${retarget_txt} | $(format_pg_cmd_for_display "psql -v ON_ERROR_STOP=1 -d postgres")"
        else
          log_dry "${dec_cmd} | grep -Ev '^(CREATE DATABASE postgres|ALTER DATABASE postgres|\\\\connect postgres)' | $(format_pg_cmd_for_display "psql -v ON_ERROR_STOP=1 -d postgres")"
        fi
      else
        # With PRERESTORE_SAFETY the current database was already renamed aside by
        # protected_restore (and is renamed back if this fails); only without it is it dropped here.
        restore_pg_db() {
          if [[ "$RESTORE_AS" != "postgres" ]]; then
            if [[ "$PRERESTORE_SAFETY" != "true" ]]; then
              pg_admin_sql "$(pg_terminate_sessions_sql "$RESTORE_AS")" >/dev/null || return 1
              pg_admin_sql "DROP DATABASE IF EXISTS $(pg_ident "$RESTORE_AS");" || return 1
            fi
            if [[ "$RESTORE_AS" != "$DB_NAME" ]]; then
              decompress_stream "$f" | pg_retarget_sql "$DB_NAME" "$RESTORE_AS" \
                | run_pg_cmd "psql -v ON_ERROR_STOP=1 -d postgres" >/dev/null
            else
              decompress_stream "$f" | run_pg_cmd "psql -v ON_ERROR_STOP=1 -d postgres" >/dev/null
            fi
          else
            decompress_stream "$f" \
              | grep -Ev '^(CREATE DATABASE postgres|ALTER DATABASE postgres|\\connect postgres)' \
              | run_pg_cmd "psql -v ON_ERROR_STOP=1 -d postgres" >/dev/null
          fi
        }

        local as_txt=""
        [[ "$RESTORE_AS" != "$DB_NAME" ]] && as_txt=" as '${RESTORE_AS}'"
        protected_restore pg "PostgreSQL restore database '${DB_NAME}'${as_txt} from ${BASE}" "$RESTORE_AS" restore_pg_db
      fi
    done
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    log "DRY-RUN RESTORE OF ${RESTORE_TS} COMPLETED (no changes made)"
  else
    log "RESTORE OF ${RESTORE_TS} COMPLETED SUCCESSFULLY"
  fi
}

# ==============================================================================
# CLONE MODE (--clone --db <src> --to-db <new>)
# ==============================================================================
# An ad-hoc backup of <src> (a normal per-DB archive, kept like any other --db backup), then a
# restore of exactly that archive as <new>. Both run under the same lock; if the backup fails
# nothing is restored.
do_clone() {
  log "CLONE: $(to_db_pairs_text) (engine=${TARGET_ENGINE}, onefile=${ONEFILE_MODE}, grants=${GRANTS_MODE})"
  do_backup
  if [[ "$DRY_RUN" == "true" ]]; then
    local extra=""
    [[ "$ONEFILE_MODE" == "true" ]] && extra+=" --onefile"
    [[ "$GRANTS_MODE" == "true" ]] && extra+=" --grants"
    local rmode="--restore"
    [[ "$PRERESTORE_SAFETY" != "true" ]] && rmode="--restore-fast"
    log_dry "then: restore of the new archive(s) (${BACKUP_DATE}) under the new names, i.e. $0 ${rmode} --db $(printf '%q' "$(IFS=','; echo "${TARGET_DBS[*]}")") --to-db $(printf '%q' "$TO_DB")${extra} -t ${BACKUP_DATE}"
    log "DRY-RUN CLONE COMPLETED (no changes made)"
    return 0
  fi
  TARGET_TS="$BACKUP_DATE"
  FROM_HOST="$HOST_TAG"
  do_restore
  log "CLONE COMPLETED: $(to_db_pairs_text)"
}

preflight_check

case "$MODE" in
  list)        do_list ;;
  list-dbs)    do_list_dbs ;;
  list-grants) do_list_grants ;;
  expire)      do_expire ;;
  restore)     do_restore ;;
  clone)       do_clone ;;
  *)           do_backup ;;
esac
