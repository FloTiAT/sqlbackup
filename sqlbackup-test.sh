#!/usr/bin/env bash
# ==============================================================================
# sqlbackup-test.sh - integration test suite for sqlbackup.sh. Creates its own
# test databases and accounts on the configured servers, runs every backup /
# restore / clone / expire scenario and removes everything again.
# WARNING: phase 5 restores a full dump over the whole server - dev systems only.
#
# Usage: ./sqlbackup-test.sh   (documentation: sqlbackup-test.md)
# SPDX-License-Identifier: MIT-0
# ==============================================================================
set -euo pipefail

# ==============================================================================
# Configuration
# ==============================================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQLBACKUP_BIN="${SCRIPT_DIR}/sqlbackup.sh"

# Toggle engines to test (true/false). Overridable from the environment:
#   SBTEST_MYSQL=false SBTEST_POSTGRES=true ./sqlbackup-test.sh
TEST_MYSQL="${SBTEST_MYSQL:-true}"
TEST_POSTGRES="${SBTEST_POSTGRES:-false}"
for _sw in TEST_MYSQL TEST_POSTGRES; do
  if [[ "${!_sw}" != "true" && "${!_sw}" != "false" ]]; then
    echo "Error: ${_sw} (env SB${_sw}) must be 'true' or 'false' (got '${!_sw}')." >&2
    exit 1
  fi
done

# sqlbackup.sh under test manages exactly the engines being tested, regardless of the
# ENABLE_MYSQL / ENABLE_POSTGRES defaults in its config block (see SQLBACKUP_ENABLE_* there).
export SQLBACKUP_ENABLE_MYSQL="$TEST_MYSQL"
export SQLBACKUP_ENABLE_POSTGRES="$TEST_POSTGRES"

# Admin MySQL/MariaDB defaults file (must have full privileges to create test DBs & users)
MYSQL_ADMIN_CNF="${HOME}/.my.cnf"

# Unattended run (CI / scripted): skip the interactive confirmation prompt.
# Set here or via the environment:  SBTEST_UNATTENDED=yes ./sqlbackup-test.sh
# Only do this on disposable dev/CI database servers (see the warning below).
UNATTENDED="${SBTEST_UNATTENDED:-no}"

# Prefer mariadb client binary when available, fallback to mysql
if command -v mariadb >/dev/null 2>&1; then
  MYSQL_CLI="mariadb"
else
  MYSQL_CLI="mysql"
fi

# Unique run ID to isolate test DBs, users, and backup directory
RUN_ID="$(date +%s)_$$"
# Host tag sqlbackup.sh puts into archive names (restore/expire/retention use this host's archives)
SB_HOST=$(hostname -s | tr '_' '-' | tr -cd 'a-zA-Z0-9.-'); SB_HOST="${SB_HOST:-localhost}"
TEST_BACKUP_DIR="/tmp/sqlbackup-test-${RUN_ID}"
NONADMIN_CNF="${TEST_BACKUP_DIR}/nonadmin.my.cnf"

# Test databases and distinct non-admin users per engine
DB_NAMES=(
  "sbtest_${RUN_ID}_alpha"
  "sbtest_${RUN_ID}_beta"
  "sbtest_${RUN_ID}_gamma"
  "sbtest_${RUN_ID}_alpha_dev" # For exact match testing vs alpha
  "sbtest_${RUN_ID}_broken"    # For the error handling test (phase 2)
)
DB_USERS=(
  "sbu_${RUN_ID}_alpha"
  "sbu_${RUN_ID}_beta"
  "sbu_${RUN_ID}_gamma"
  "sbu_${RUN_ID}_alpha_dev"
  "sbu_${RUN_ID}_broken"
)
DB_PASSWORDS=(
  "PwAlpha_${RUN_ID}!9a"
  "PwBeta_${RUN_ID}!9b"
  "PwGamma_${RUN_ID}!9c"
  "PwAlphaDev_${RUN_ID}!9d"
  "PwBroken_${RUN_ID}!9e"
)

# Extra MySQL/MariaDB fixtures for the regression phases 12-15 (created there, dropped by cleanup)
REG_BIG_DB="sbtest_${RUN_ID}_big"
REG_USER_LIMITED="sbu_${RUN_ID}_lim"      # DB-level rights on big, no DROP
REG_USER_OWNER="sbu_${RUN_ID}_own"        # ALL on big (dump has DROP TABLE, no DROP DATABASE)
REG_USER_DROPPER="sbu_${RUN_ID}_dropper"  # global DROP/CREATE, but no LOCK TABLES
REG_USER_READER="sbu_${RUN_ID}_reader"    # can read mysql.user / global_priv only -> grants export fails
REG_USER_RUSER="sbu_${RUN_ID}_ruser"      # grant on an escaped DB name (+ MariaDB role member)
REG_ROLE="sbr_${RUN_ID}_role"             # MariaDB role
REG_PASSWORD="PwReg_${RUN_ID}!9r"
# Phase 16 (MySQL/MariaDB grants replay) / phase 17 (PostgreSQL MULTI restore)
REG_USER_IDEM="sbu_${RUN_ID}_idem"        # changed after the backup; restore must reset it
REG_USER_NOSUCH="sbu_${RUN_ID}_nosuch"    # never created; target of a deliberately failing GRANT
REG_ROLE2="sbr_${RUN_ID}_role2"           # default role of REG_USER_IDEM (both flavors)
REG_PG_ROLE="sbr_${RUN_ID}_ro"            # PostgreSQL role with table GRANTs inside alpha/beta
# Phase 20 (privilege detection)
REG_USER_FP="sbu_${RUN_ID}_fp"            # CREATE ROUTINE (+ MySQL: DROP ROLE) on *.* -> no CREATE / no global DROP
REG_USER_RP="sbu_${RUN_ID}_rp"            # privileges only through its default role
REG_USER_WC="sbu_${RUN_ID}_wc"            # privileges through a wildcard database grant
REG_USER_COL="sbu_${RUN_ID}_col"          # column-level SELECT on mysql.user only (MySQL)
REG_ROLE3="sbr_${RUN_ID}_role3"
REG_USER_TBL="sbu_${RUN_ID}_tbl"          # phase 24: DROP etc. on one target database only, no global DROP
REG_USER_NOTBL="sbu_${RUN_ID}_notbl"      # phase 24: same database, without DROP
REG_MYSQL_USERS=("$REG_USER_TBL" "$REG_USER_NOTBL" "$REG_USER_LIMITED" "$REG_USER_OWNER" "$REG_USER_DROPPER" "$REG_USER_READER" "$REG_USER_RUSER" "$REG_USER_IDEM" "$REG_USER_NOSUCH" "$REG_USER_FP" "$REG_USER_RP" "$REG_USER_WC" "$REG_USER_COL")
NOBODY_DIR=""                             # phase 19 scratch directory (owned by nobody)
# Phase 21: database names that used to break archive names or the shell
# (short path: it is part of a database name, and PostgreSQL names have at most 63 bytes)
PWN_MARKER="/tmp/sbp_$(printf '%s' "$RUN_ID" | cksum | cut -d' ' -f1)"
# (no quotes: MySQL's mysqldump --routines fails on names with ' or " itself - "use `q\'x`")
ODD_MYSQL_DBS=("sbtest_${RUN_ID}_FULL_x" "MULTI_sbtest_${RUN_ID}" "sbtest ${RUN_ID} a-b" "sbtest_${RUN_ID}_\$(x)")
ODD_PG_DBS=("sbtest_${RUN_ID}_FULL_x" "MULTI_sbtest_${RUN_ID}" "sbtest ${RUN_ID} a-b"
            "sbtest_${RUN_ID}_\$(id>${PWN_MARKER})" "sbtest_${RUN_ID} dbname=postgres" "sbtest_${RUN_ID}_q'\"x")

# Phase 23: four 60-character names - their MULTI archive name would exceed 255 bytes
LONG_DBS=()
for _i in 1 2 3 4; do
  _n="sbtest_${RUN_ID}_long${_i}_"
  while [[ ${#_n} -lt 60 ]]; do _n+="x"; done
  LONG_DBS+=("$_n")
done
# Phase 24 (--clone / --to-db): target names (the second one has a space and a dash)
CLONE_DBS=("sbtest_${RUN_ID}_clone" "sbtest ${RUN_ID} clone-2" "sbtest_${RUN_ID}_c_alpha" "sbtest_${RUN_ID}_c_beta"
           "sbtest_${RUN_ID}_c_grants" "sbtest_${RUN_ID}_c_nodrop")

# Every fixture name must fit the server limits for ANY run id: PostgreSQL truncates names
# longer than 63 bytes (the test then cannot find its own database), MySQL/MariaDB allow 64
# characters for database and 32 for user names. Checked against the longest possible
# RUN_ID (10-digit epoch + "_" + 7-digit PID), so containers with short PIDs catch it too.
check_fixture_names() {
  local worst=$((10 + 1 + 7)) bad=() n len
  _len_check() {   # <limit> <names...>
    local limit="$1"; shift
    for n in "$@"; do
      len=$(LC_ALL=C; printf '%s' "$n" | wc -c)
      local rest="$n" k=0
      while [[ "$rest" == *"$RUN_ID"* ]]; do rest="${rest#*"$RUN_ID"}"; k=$((k + 1)); done
      len=$((len + k * (worst - ${#RUN_ID})))   # every occurrence at its longest
      (( len <= limit )) || bad+=("${n} (${len} > ${limit})")
    done
  }
  _len_check 63 "${DB_NAMES[@]}" "$REG_BIG_DB" "${ODD_MYSQL_DBS[@]}" "${ODD_PG_DBS[@]}" "${CLONE_DBS[@]}" \
    "${DB_USERS[@]}" "$REG_PG_ROLE"
  # LONG_DBS are padded to a fixed 60 characters
  for n in "${LONG_DBS[@]}"; do (( ${#n} <= 63 )) || bad+=("${n} (${#n} > 63)"); done
  _len_check 32 "${DB_USERS[@]}" "${REG_MYSQL_USERS[@]}" "$REG_ROLE" "$REG_ROLE2" "$REG_ROLE3"
  if [[ ${#bad[@]} -gt 0 ]]; then
    printf 'Error: fixture name(s) too long for the server limits:\n' >&2
    printf '  %s\n' "${bad[@]}" >&2
    exit 1
  fi
}
check_fixture_names

# Associative array storing expected SHA-256 content fingerprints per "<engine>:<db>"
declare -A EXPECTED_HASHES
declare -A HEX_HASHES

PASS_COUNT=0
FAIL_COUNT=0

# ==============================================================================
# Safeguard Prompt
# ==============================================================================
echo "======================================================================"
echo "WARNING: DESTRUCTIVE INTEGRATION TEST SUITE"
echo "======================================================================"
echo "This test suite will execute full backup and restore operations."
echo "During Phase 5 (--restore --full), ALL DATABASES AND USERS on the"
echo "target instance(s) will be dropped and restored from the backup."
echo "Do NOT run this on a production server."
echo ""
case "${UNATTENDED,,}" in
  yes|true|1)
    echo "Unattended run (SBTEST_UNATTENDED=${UNATTENDED}): confirmation prompt skipped."
    ;;
  no|false|0|"")
    CONFIRM_DEV=""
    # read fails on a closed/empty stdin (e.g. cron, CI) -> treated as "not confirmed"
    read -r -p "If you understand the risks, type 'yes, this is a dev system' to proceed: " CONFIRM_DEV || true
    if [[ "$CONFIRM_DEV" != "yes, this is a dev system" ]]; then
      echo "Test suite aborted (no confirmation; set SBTEST_UNATTENDED=yes for unattended runs)."
      exit 1
    fi
    ;;
  *)
    echo "Error: SBTEST_UNATTENDED must be 'yes' or 'no' (got '${UNATTENDED}')." >&2
    exit 1
    ;;
esac

# ==============================================================================
# Logging & Assertions
# ==============================================================================
log_section() {
  echo ""
  echo "======================================================================"
  echo "  $*"
  echo "======================================================================"
}

# Progress line of a test step
log_step() {
  echo "[TEST] $*"
}

# Record a passed assertion
pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "  [PASS] $*"
}

# Record a failed assertion and stop the suite (the cleanup trap still runs)
fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  echo "  [FAIL] $*" >&2
  exit 1
}

# assert_eq <expected> <actual> <description>
assert_eq() {
  local expected="$1"
  local actual="$2"
  local msg="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$msg"
  else
    fail "$msg (expected='$expected', actual='$actual')"
  fi
}

# T3: a refusal must fail for the expected reason, not for any reason (a missing directory,
# a typo in the command line, a connection error, ...).
#   assert_fails_with <description> <text expected in the output> <command...>
assert_fails_with() {
  local desc="$1" expected="$2" out rc=0
  shift 2
  out=$("$@" 2>&1) || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    fail "Expected failure but command succeeded: ${desc}"
  elif [[ "$out" != *"$expected"* ]]; then
    fail "${desc}: failed (rc=${rc}) but not for the expected reason '${expected}': $(grep -E 'ERROR|Error' <<< "$out" | head -n 2 | tr '\n' ' ')"
  else
    pass "Correctly refused (${expected}): ${desc}"
  fi
}

# Does a dump archive contain a line matching <ERE> (case-insensitive)?
# pipefail is switched off in the subshell: grep -q exits on the first match and the
# decompressor then dies of SIGPIPE, which with pipefail would turn a hit into a miss.
archive_has_line() {
  local f="$1" ere="$2"
  # shellcheck disable=SC2337  # pipefail is off in this subshell on purpose
  ( set +o pipefail
    case "$f" in
      *.gz)  gzip -dc "$f" ;;
      *.bz2) bzip2 -dc "$f" ;;
      *)     exit 2 ;;
    esac | grep -qiE "$ere" )
}

# Run a command, capturing combined output in RUN_OUT and its exit code in RUN_RC (never aborts)
run_capture() {
  RUN_RC=0
  RUN_OUT=$("$@" 2>&1) || RUN_RC=$?
}

# ==============================================================================
# Cleanup Trap (removes all test DBs, test users, and temp backup dir)
# ==============================================================================
cleanup() {
  echo ""
  log_section "Cleaning up test artifacts (RUN_ID=${RUN_ID})"
  if [[ "$TEST_MYSQL" == "true" && -r "$MYSQL_ADMIN_CNF" ]]; then
    for i in "${!DB_NAMES[@]}"; do
      "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "DROP DATABASE IF EXISTS \`${DB_NAMES[$i]}\`;" 2>/dev/null || true
      "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "DROP USER IF EXISTS $(mysql_user_list "${DB_USERS[$i]}");" 2>/dev/null || true
    done
    "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "DROP DATABASE IF EXISTS \`${REG_BIG_DB}\`;" 2>/dev/null || true
    for u in "${REG_MYSQL_USERS[@]}"; do
      "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "DROP USER IF EXISTS $(mysql_user_list "$u");" 2>/dev/null || true
    done
    "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "DROP ROLE IF EXISTS '${REG_ROLE}';" 2>/dev/null || true
    "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "DROP ROLE IF EXISTS '${REG_ROLE2}';" 2>/dev/null || true
    "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "DROP ROLE IF EXISTS '${REG_ROLE3}';" 2>/dev/null || true
  fi

  if [[ "$TEST_MYSQL" == "true" && -r "$MYSQL_ADMIN_CNF" ]]; then
    "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "REVOKE SELECT ON \`${DB_NAMES[0]}\`.* FROM PUBLIC;" 2>/dev/null || true
  fi

  if [[ "$TEST_POSTGRES" == "true" ]]; then
    for i in "${!DB_NAMES[@]}"; do
      su -l postgres -c "psql -d postgres -c \"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${DB_NAMES[$i]}' AND pid <> pg_backend_pid();\"" >/dev/null 2>&1 || true
      su -l postgres -c "psql -d postgres -c \"DROP DATABASE IF EXISTS \\\"${DB_NAMES[$i]}\\\";\"" >/dev/null 2>&1 || true
      su -l postgres -c "psql -d postgres -c \"DROP ROLE IF EXISTS \\\"${DB_USERS[$i]}\\\";\"" >/dev/null 2>&1 || true
    done
    su -l postgres -c "psql -d postgres -c \"DROP ROLE IF EXISTS \\\"${REG_PG_ROLE}\\\";\"" >/dev/null 2>&1 || true
  fi

  if [[ "$TEST_MYSQL" == "true" ]]; then
    for _odd in "${ODD_MYSQL_DBS[@]}"; do
      "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "DROP DATABASE IF EXISTS \`${_odd}\`;" 2>/dev/null || true
    done
  fi
  if [[ "$TEST_POSTGRES" == "true" ]]; then
    for _odd in "${ODD_PG_DBS[@]}"; do
      pg_sql_db postgres "DROP DATABASE IF EXISTS $(pg_qident "$_odd");" >/dev/null 2>&1 || true
    done
  fi
  if [[ "$TEST_MYSQL" == "true" ]]; then
    for _odd in "${LONG_DBS[@]}"; do
      "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "DROP DATABASE IF EXISTS \`${_odd}\`;" 2>/dev/null || true
    done
  fi
  if [[ "$TEST_POSTGRES" == "true" ]]; then
    for _odd in "${LONG_DBS[@]}"; do
      pg_sql_db postgres "DROP DATABASE IF EXISTS $(pg_qident "$_odd");" >/dev/null 2>&1 || true
    done
  fi
  if [[ "$TEST_MYSQL" == "true" ]]; then
    for _odd in "${CLONE_DBS[@]}"; do
      "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" -e "DROP DATABASE IF EXISTS \`${_odd}\`;" 2>/dev/null || true
    done
  fi
  if [[ "$TEST_POSTGRES" == "true" ]]; then
    for _odd in "${CLONE_DBS[@]}"; do
      pg_sql_db postgres "DROP DATABASE IF EXISTS $(pg_qident "$_odd");" >/dev/null 2>&1 || true
    done
  fi
  rm -f "$PWN_MARKER" 2>/dev/null || true
  rm -rf "$TEST_BACKUP_DIR" 2>/dev/null || true
  [[ -n "$NOBODY_DIR" ]] && rm -rf "$NOBODY_DIR" 2>/dev/null || true
  echo "Cleanup complete. Passed: ${PASS_COUNT}, Failed: ${FAIL_COUNT}"
}
trap cleanup EXIT

# ==============================================================================
# Pre-flight Check
# ==============================================================================
if [[ ! -x "$SQLBACKUP_BIN" ]]; then
  echo "Error: ${SQLBACKUP_BIN} not found or not executable." >&2
  exit 1
fi

if [[ "$TEST_MYSQL" != "true" && "$TEST_POSTGRES" != "true" ]]; then
  echo "Error: Enable at least one engine (TEST_MYSQL or TEST_POSTGRES)." >&2
  exit 1
fi

mkdir -p "$TEST_BACKUP_DIR"
chmod 0700 "$TEST_BACKUP_DIR"

# ==============================================================================
# MySQL / MariaDB Helper Functions
# ==============================================================================
mysql_admin() {
  "$MYSQL_CLI" --defaults-file="$MYSQL_ADMIN_CNF" "$@"
}

# T9: test accounts are created for every host a test connection can come from:
# localhost / 127.0.0.1 plus the client host the server sees for connections made with the
# admin options file (e.g. this machine's address when MYSQL_ADMIN_CNF points to another host).
# TEST_LOGIN_HOST is that host; all test logins use the admin file's host/port/socket.
TEST_USER_HOSTS=(localhost 127.0.0.1)
TEST_LOGIN_HOST="localhost"

# Host the server sees for the admin connection; test accounts are also created for it
mysql_detect_client_host() {
  local h
  h=$(mysql_admin -N -B -e "SELECT SUBSTRING_INDEX(USER(), '@', -1);")
  [[ -n "$h" ]] || return 1
  TEST_LOGIN_HOST="$h"
  local known
  for known in "${TEST_USER_HOSTS[@]}"; do [[ "$known" == "$h" ]] && return 0; done
  TEST_USER_HOSTS+=("$h")
}

# 'usr'@'host1', 'usr'@'host2', ... for all TEST_USER_HOSTS
mysql_user_list() {
  local usr="$1" h out=""
  for h in "${TEST_USER_HOSTS[@]}"; do out+="${out:+, }'${usr}'@'${h}'"; done
  printf '%s' "$out"
}

# CREATE USER <user>@<host> with password $2 for every host in TEST_USER_HOSTS
mysql_create_user_all_hosts() {
  local usr="$1" pwd="$2" h
  for h in "${TEST_USER_HOSTS[@]}"; do
    mysql_admin -e "CREATE USER '${usr}'@'${h}' IDENTIFIED BY '${pwd}';"
  done
}

# Write a [client] options file for a test account: every [client] option of the admin file
# (host, port, socket, TLS settings, ...) except its user and password.
write_client_cnf() {
  local usr="$1" pwd="$2" out="$3"
  {
    echo "[client]"
    echo "user=${usr}"
    echo "password=\"${pwd}\""
    awk '
      /^[[:space:]]*\[/ { in_client = ($0 ~ /^[[:space:]]*\[client\]/); next }
      !in_client || /^[[:space:]]*([#;]|$)/ { next }
      /^[[:space:]]*(user|password)[[:space:]]*(=|$)/ { next }
      { print }
    ' "$MYSQL_ADMIN_CNF"
  } > "$out"
  chmod 0600 "$out"
}

# Run the client as a test account (options file created on first use)
mysql_as_user() {
  local usr="$1" pwd="$2" cnf
  shift 2
  cnf="${TEST_BACKUP_DIR}/client_${usr}.cnf"
  write_client_cnf "$usr" "$pwd" "$cnf"
  "$MYSQL_CLI" --defaults-file="$cnf" "$@"
}

# Create fixture database DB_NAMES[$1] with its tables and data, and its non-admin user
mysql_seed_db_and_user() {
  local idx="$1"
  local db="${DB_NAMES[$idx]}"
  local usr="${DB_USERS[$idx]}"
  local pwd="${DB_PASSWORDS[$idx]}"

  mysql_admin -e "DROP DATABASE IF EXISTS \`${db}\`;"
  mysql_admin -e "DROP USER IF EXISTS $(mysql_user_list "$usr");"
  mysql_admin -e "CREATE DATABASE \`${db}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
  mysql_create_user_all_hosts "$usr" "$pwd"
  
  if [[ "$db" == *"_gamma" ]]; then
     # Grant DB-level rights WITHOUT global DROP, PROCESS, LOCK TABLES, or mysql.user privileges (for non-admin testing)
     mysql_admin -e "GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, ALTER, INDEX, REFERENCES, CREATE ROUTINE, ALTER ROUTINE, EVENT, TRIGGER ON \`${db}\`.* TO $(mysql_user_list "$usr");"
  else
     # Grant full DB privileges to standard test users
     mysql_admin -e "GRANT ALL PRIVILEGES ON \`${db}\`.* TO $(mysql_user_list "$usr");"
  fi
  mysql_admin -e "FLUSH PRIVILEGES;"

  if [[ "$db" == *"_broken" ]]; then
    # Create a broken view to simulate a dump failure
    mysql_admin "$db" -e "CREATE TABLE missing_table (id INT);"
    mysql_admin "$db" -e "CREATE SQL SECURITY DEFINER VIEW broken_view AS SELECT id FROM missing_table;"
    mysql_admin "$db" -e "DROP TABLE missing_table;"
  else
    # Create 3 tables with randomized data
    local r1 r2 r3 r4 r5
    r1="tok_$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    r2="tok_$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    r3="tok_$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    r4="tok_$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    r5="tok_$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"

    mysql_admin "$db" <<EOF
CREATE TABLE items (
  id INT AUTO_INCREMENT PRIMARY KEY,
  code VARCHAR(64) NOT NULL,
  qty INT NOT NULL
);
CREATE TABLE events (
  id INT AUTO_INCREMENT PRIMARY KEY,
  tag VARCHAR(64) NOT NULL,
  payload TEXT NOT NULL
);
CREATE TABLE settings (
  k VARCHAR(64) PRIMARY KEY,
  v VARCHAR(128) NOT NULL
);
INSERT INTO items (code, qty) VALUES ('${r1}', 11), ('${r2}', 22), ('${r3}', 33);
INSERT INTO events (tag, payload) VALUES ('init', '${r4}'), ('sync', '${r5}');
INSERT INTO settings (k, v) VALUES ('owner', '${usr}'), ('seed', '${r1}_${r5}');
EOF
  fi
  
  # Extract hash (hex export verification)
  local hash_val
  hash_val=$(mysql_admin -N -B -e "SELECT authentication_string FROM mysql.user WHERE user='${usr}' AND host='${TEST_LOGIN_HOST}';")
  HEX_HASHES["mysql:${usr}"]="$hash_val"
}

# SHA-256 fingerprint of the content of fixture database $1
mysql_compute_hash() {
  local db="$1"
  {
    mysql_admin -N -B "$db" -e "SELECT id, code, qty FROM items ORDER BY id;"
    mysql_admin -N -B "$db" -e "SELECT id, tag, payload FROM events ORDER BY id;"
    mysql_admin -N -B "$db" -e "SELECT k, v FROM settings ORDER BY k;"
  } | sha256sum | awk '{print $1}'
}

# Assert that fixture database DB_NAMES[$1] matches its fingerprint from seeding
mysql_verify_db() {
  local idx="$1"
  local db="${DB_NAMES[$idx]}"
  local actual_hash
  actual_hash=$(mysql_compute_hash "$db")
  assert_eq "${EXPECTED_HASHES["mysql:${db}"]}" "$actual_hash" "MySQL/MariaDB DB '${db}' content checksum matches"
}

# Assert that user DB_USERS[$1] can log in with its password and use its database
mysql_verify_user_login() {
  local idx="$1"
  local db="${DB_NAMES[$idx]}"
  local usr="${DB_USERS[$idx]}"
  local pwd="${DB_PASSWORDS[$idx]}"
  local cnt
  cnt=$(mysql_as_user "$usr" "$pwd" -N -B "$db" -e "SELECT COUNT(*) FROM items;" 2>/dev/null || echo "ERR")
  assert_eq "3" "$cnt" "MySQL/MariaDB non-admin user '${usr}' can authenticate & query '${db}'"
  
  # Verify hash matches exact original
  local current_hash
  current_hash=$(mysql_admin -N -B -e "SELECT authentication_string FROM mysql.user WHERE user='${usr}' AND host='${TEST_LOGIN_HOST}';")
  assert_eq "${HEX_HASHES["mysql:${usr}"]}" "$current_hash" "MySQL/MariaDB User '${usr}' authentication hash is identical to pre-backup"
}

# Drop fixture database DB_NAMES[$1]
mysql_drop_db() {
  local db="$1"
  mysql_admin -e "DROP DATABASE IF EXISTS \`${db}\`;"
}

# Drop user DB_USERS[$1] on all hosts
mysql_drop_user() {
  local usr="$1"
  mysql_admin -e "DROP USER IF EXISTS $(mysql_user_list "$usr");"
  mysql_admin -e "FLUSH PRIVILEGES;"
}

# Drop the tables of fixture database DB_NAMES[$1] but keep the database
mysql_drop_tables_only() {
  local db="$1"
  mysql_admin "$db" -e "DROP TABLE IF EXISTS items, events, settings;"
}

# ==============================================================================
# PostgreSQL Helper Functions
# ==============================================================================
# POSIX single-quoting and libpq dbname quoting (names are never interpreted by a shell)
sb_sh_quote() { printf "'%s'" "${1//"'"/"'\\''"}"; }
# dbname='...' conninfo for a database name (libpq quoting)
sb_conninfo() { local v="${1//\\/\\\\}"; v="${v//"'"/"\\'"}"; printf "dbname='%s'" "$v"; }
# Run SQL (stdin of psql) in database $1 as postgres - safe for any database name
pg_sql_db() {
  printf '%s\n' "$2" | su -l postgres -c "psql -X -q -At -v ON_ERROR_STOP=1 -d $(sb_sh_quote "$(sb_conninfo "$1")")"
}
# Quote a PostgreSQL identifier
pg_qident() { printf '"%s"' "${1//\"/\"\"}"; }

# Run a command string as the postgres OS user
pg_admin() {
  su -l postgres -c "$1"
}

# PostgreSQL counterpart of mysql_seed_db_and_user
pg_seed_db_and_user() {
  local idx="$1"
  local db="${DB_NAMES[$idx]}"
  local usr="${DB_USERS[$idx]}"
  local pwd="${DB_PASSWORDS[$idx]}"

  pg_admin "psql -d postgres -c \"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${db}' AND pid <> pg_backend_pid();\"" >/dev/null 2>&1 || true
  pg_admin "psql -v ON_ERROR_STOP=1 -d postgres -c \"DROP DATABASE IF EXISTS \\\"${db}\\\";\"" >/dev/null
  pg_admin "psql -v ON_ERROR_STOP=1 -d postgres -c \"DROP ROLE IF EXISTS \\\"${usr}\\\";\"" >/dev/null
  pg_admin "psql -v ON_ERROR_STOP=1 -d postgres -c \"CREATE ROLE \\\"${usr}\\\" LOGIN PASSWORD '${pwd}';\"" >/dev/null
  pg_admin "psql -v ON_ERROR_STOP=1 -d postgres -c \"CREATE DATABASE \\\"${db}\\\" OWNER \\\"${usr}\\\";\"" >/dev/null

  if [[ "$db" == *"_broken" ]]; then
      # Make pg_dump fail for this database.
      # (A "broken view" cannot be built in PostgreSQL: dependency tracking makes
      #  DROP TABLE ... CASCADE drop the view too, so pg_dump used to succeed.)
      # A database that refuses all connections - superusers included - makes
      # pg_dump fail with "database ... is not currently accepting connections".
      pg_admin "psql -v ON_ERROR_STOP=1 -d \"${db}\" -c \"CREATE TABLE marker (id INT);\"" >/dev/null
      pg_admin "psql -v ON_ERROR_STOP=1 -d postgres -c \"ALTER DATABASE \\\"${db}\\\" ALLOW_CONNECTIONS false;\"" >/dev/null
  else
      local r1 r2 r3 r4 r5
      r1="tok_$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
      r2="tok_$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
      r3="tok_$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
      r4="tok_$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
      r5="tok_$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"

      pg_admin "psql -v ON_ERROR_STOP=1 -d \"${db}\" <<'EOF'
CREATE TABLE items (
  id SERIAL PRIMARY KEY,
  code VARCHAR(64) NOT NULL,
  qty INT NOT NULL
);
CREATE TABLE events (
  id SERIAL PRIMARY KEY,
  tag VARCHAR(64) NOT NULL,
  payload TEXT NOT NULL
);
CREATE TABLE settings (
  k VARCHAR(64) PRIMARY KEY,
  v VARCHAR(128) NOT NULL
);
INSERT INTO items (code, qty) VALUES ('${r1}', 11), ('${r2}', 22), ('${r3}', 33);
INSERT INTO events (tag, payload) VALUES ('init', '${r4}'), ('sync', '${r5}');
INSERT INTO settings (k, v) VALUES ('owner', '${usr}'), ('seed', '${r1}_${r5}');
ALTER TABLE items OWNER TO \"${usr}\";
ALTER TABLE events OWNER TO \"${usr}\";
ALTER TABLE settings OWNER TO \"${usr}\";
EOF" >/dev/null
  fi
}

# SHA-256 fingerprint of the content of PostgreSQL fixture database $1
pg_compute_hash() {
  local db="$1"
  {
    pg_admin "psql -At -F '|' -d \"${db}\" -c \"SELECT id, code, qty FROM items ORDER BY id;\""
    pg_admin "psql -At -F '|' -d \"${db}\" -c \"SELECT id, tag, payload FROM events ORDER BY id;\""
    pg_admin "psql -At -F '|' -d \"${db}\" -c \"SELECT k, v FROM settings ORDER BY k;\""
  } | sha256sum | awk '{print $1}'
}

# Assert that PostgreSQL fixture database DB_NAMES[$1] matches its fingerprint
pg_verify_db() {
  local idx="$1"
  local db="${DB_NAMES[$idx]}"
  local actual_hash
  actual_hash=$(pg_compute_hash "$db")
  assert_eq "${EXPECTED_HASHES["pg:${db}"]}" "$actual_hash" "PostgreSQL DB '${db}' content checksum matches"
}

# Assert that role DB_USERS[$1] can log in and use its database
pg_verify_user_login() {
  local idx="$1"
  local db="${DB_NAMES[$idx]}"
  local usr="${DB_USERS[$idx]}"
  local pwd="${DB_PASSWORDS[$idx]}"
  local cnt
  cnt=$(PGPASSWORD="$pwd" psql -h 127.0.0.1 -U "$usr" -d "$db" -At -c "SELECT COUNT(*) FROM items;" 2>/dev/null || echo "ERR")
  assert_eq "3" "$cnt" "PostgreSQL non-admin user '${usr}' can authenticate & query '${db}'"
}

# Drop PostgreSQL fixture database DB_NAMES[$1] (ending its sessions first)
pg_drop_db() {
  local db="$1"
  pg_admin "psql -d postgres -c \"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${db}' AND pid <> pg_backend_pid();\"" >/dev/null 2>&1 || true
  pg_admin "psql -v ON_ERROR_STOP=1 -d postgres -c \"DROP DATABASE IF EXISTS \\\"${db}\\\";\"" >/dev/null
}

# Drop PostgreSQL role DB_USERS[$1]
pg_drop_user() {
  local usr="$1"
  pg_admin "psql -v ON_ERROR_STOP=1 -d postgres -c \"DROP ROLE IF EXISTS \\\"${usr}\\\";\"" >/dev/null
}

# Drop the tables of PostgreSQL fixture database DB_NAMES[$1] but keep the database
pg_drop_tables_only() {
  local db="$1"
  pg_admin "psql -v ON_ERROR_STOP=1 -d \"${db}\" -c \"DROP TABLE IF EXISTS items, events, settings;\"" >/dev/null
}

# ==============================================================================
# Build Active Engine Flag for sqlbackup.sh
# ==============================================================================
if [[ "$TEST_MYSQL" == "true" && "$TEST_POSTGRES" == "true" ]]; then
  ENGINE_ARG="all"
elif [[ "$TEST_MYSQL" == "true" ]]; then
  ENGINE_ARG="mysql"
else
  ENGINE_ARG="postgres"
fi

# ==============================================================================
# STEP 1: Seed Test Databases + Non-Admin Users per Engine
# ==============================================================================
log_section "1. Seeding test databases & non-admin users (engine=${ENGINE_ARG})"

if [[ "$TEST_MYSQL" == "true" ]]; then
  mysql_detect_client_host || { echo "Error: cannot connect with ${MYSQL_ADMIN_CNF}." >&2; exit 1; }
  log_step "MySQL/MariaDB test accounts are created for host(s): ${TEST_USER_HOSTS[*]} (this client is seen as '${TEST_LOGIN_HOST}')"
fi

for i in "${!DB_NAMES[@]}"; do
  if [[ "$TEST_MYSQL" == "true" ]]; then
    mysql_seed_db_and_user "$i"
    if [[ "${DB_NAMES[$i]}" != *"_broken" ]]; then
       EXPECTED_HASHES["mysql:${DB_NAMES[$i]}"]=$(mysql_compute_hash "${DB_NAMES[$i]}")
       mysql_verify_user_login "$i"
    fi
  fi
  if [[ "$TEST_POSTGRES" == "true" ]]; then
    pg_seed_db_and_user "$i"
    if [[ "${DB_NAMES[$i]}" != *"_broken" ]]; then
       EXPECTED_HASHES["pg:${DB_NAMES[$i]}"]=$(pg_compute_hash "${DB_NAMES[$i]}")
       pg_verify_user_login "$i"
    fi
  fi
done

# ==============================================================================
# STEP 2: Error Handling (Broken DB stopping other backups)
# ==============================================================================
log_section "2. Testing Error Handling (broken DB does not halt backup of valid DBs)"

# Run a backup of beta and broken
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --db "${DB_NAMES[1]},${DB_NAMES[4]}" --silent-ok
if [[ "$RUN_RC" -ne 0 ]]; then
  pass "Backup containing broken DB fails with non-zero exit code (${RUN_RC})"
else
  fail "Backup containing broken DB unexpectedly succeeded"
fi

# Per engine: the failure must be the broken DB's dump, and beta must still be backed up
F3_ENGINES=()
[[ "$TEST_MYSQL" == "true" ]] && F3_ENGINES+=("mysql:MySQL/MariaDB")
[[ "$TEST_POSTGRES" == "true" ]] && F3_ENGINES+=("postgres:PostgreSQL")
for f3 in "${F3_ENGINES[@]}"; do
  f3_engine="${f3%%:*}"
  f3_label="${f3#*:}"
  if [[ "$RUN_OUT" == *"FAILED: ${f3_label} dump database '${DB_NAMES[4]}'"* ]]; then
    pass "${f3_label}: failure reported for broken DB '${DB_NAMES[4]}'"
  else
    fail "${f3_label}: no failure reported for broken DB '${DB_NAMES[4]}' (it must fail to dump): $(grep -E 'ERROR' <<< "$RUN_OUT" | head -n 2)"
  fi
  if [[ "$RUN_OUT" == *"FAILED: ${f3_label} dump database '${DB_NAMES[1]}'"* ]]; then
    fail "${f3_label}: dump of valid DB '${DB_NAMES[1]}' failed"
  fi
  LIST_OUT=$("$SQLBACKUP_BIN" -d "$TEST_BACKUP_DIR" --engine="$f3_engine" -l --db="${DB_NAMES[1]}")
  if [[ "$LIST_OUT" == *"${DB_NAMES[1]}"* ]]; then
    pass "${f3_label}: valid DB (${DB_NAMES[1]}) was backed up despite error in broken DB"
  else
    fail "${f3_label}: valid DB (${DB_NAMES[1]}) was skipped because broken DB halted execution"
  fi
done

# A failing step under --silent-ok must print the buffered trace and the failing step.
# A MULTI (--onefile) dump runs as run_step, so the broken DB aborts the run there; before the
# fix only the dump tool's own error appeared (the ERR trap never fired inside functions).
for f3 in "${F3_ENGINES[@]}"; do
  f3_engine="${f3%%:*}"
  f3_label="${f3#*:}"
  SILENT_ERR="${TEST_BACKUP_DIR}/silent_${f3_engine}.err"
  SILENT_RC=0
  SILENT_OUT=$("$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "${TEST_BACKUP_DIR}/silent_${f3_engine}" --engine="$f3_engine" \
    --db "${DB_NAMES[1]},${DB_NAMES[4]}" --onefile --silent-ok 2>"$SILENT_ERR") || SILENT_RC=$?
  SILENT_STDERR=$(cat "$SILENT_ERR")
  if [[ "$SILENT_RC" -ne 0 && -z "$SILENT_OUT" \
        && "$SILENT_STDERR" == *"[INFO] START: ${f3_label} MULTI onefile dump"* \
        && "$SILENT_STDERR" == *"failed at line"* ]]; then
    pass "${f3_label}: --silent-ok failure prints the buffered trace and the failing step (exit ${SILENT_RC})"
  else
    fail "${f3_label}: --silent-ok failure trace missing (rc=${SILENT_RC}, stdout=${#SILENT_OUT} bytes): $(head -c 300 <<< "$SILENT_STDERR")"
  fi

  SILENT_RC=0
  SILENT_ALL=$("$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "${TEST_BACKUP_DIR}/silent_${f3_engine}" --engine="$f3_engine" \
    --db "${DB_NAMES[1]}" --silent-ok 2>&1) || SILENT_RC=$?
  if [[ "$SILENT_RC" -eq 0 && -z "$SILENT_ALL" ]]; then
    pass "${f3_label}: successful --silent-ok run prints nothing"
  else
    fail "${f3_label}: successful --silent-ok run printed output or failed (rc=${SILENT_RC}): $(head -c 300 <<< "$SILENT_ALL")"
  fi
done

# Drop broken DBs as they are no longer needed
if [[ "$TEST_MYSQL" == "true" ]]; then mysql_drop_db "${DB_NAMES[4]}"; mysql_drop_user "${DB_USERS[4]}"; fi
if [[ "$TEST_POSTGRES" == "true" ]]; then pg_drop_db "${DB_NAMES[4]}"; pg_drop_user "${DB_USERS[4]}"; fi

# ==============================================================================
# STEP 3: Concurrency & Locking
# ==============================================================================
log_section "3. Testing Concurrency & Locking"

# Start a background sleep holding the lock
if [[ -d /run/lock && -w /run/lock ]]; then
  LOCKFILE="/run/lock/sqlbackup.lock"
else
  LOCKFILE="${TEST_BACKUP_DIR}/.sqlbackup.lock"
fi
( flock -n 9; sleep 3 ) 9>"$LOCKFILE" &
BG_PID=$!
sleep 0.5

assert_fails_with "Concurrent backup execution is blocked by flock" "Another sqlbackup run (backup/restore/expire) is active" \
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --db "${DB_NAMES[0]}" --silent-ok

wait $BG_PID
pass "Lock released and tests can continue"

# ==============================================================================
# STEP 4: Live Inspection (-ld and -lg with wildcards)
# ==============================================================================
log_section "4. Testing live inspection (-ld and -lg with wildcards)"

LD_OUT=$("$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" -ld --db="sbtest_${RUN_ID}_*")
for idx in 0 1 2 3; do
  db="${DB_NAMES[$idx]}"
  if [[ "$LD_OUT" == *"$db"* ]]; then
    pass "-ld wildcard matched '${db}'"
  else
    fail "-ld wildcard did not list '${db}'"
  fi
done

LG_OUT=$("$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" -lg --db="sbtest_${RUN_ID}_alpha")
if [[ "$LG_OUT" == *"${DB_USERS[0]}"* ]]; then
  pass "-lg matched user '${DB_USERS[0]}' for alpha DB"
else
  fail "-lg did not match user '${DB_USERS[0]}'"
fi

# ==============================================================================
# STEP 5: Test --full Backup & Full Disaster-Recovery Restore
# ==============================================================================
log_section "5. Testing --full backup & --restore --full (dropping all DBs & users first)"

# MariaDB 10.11+: a grant to the built-in PUBLIC role lists PUBLIC as a role; the users & grants
# export must not write CREATE ROLE PUBLIC (refused with ERROR 1959) but keep its grants.
PUBLIC_TESTED=false
if [[ "$TEST_MYSQL" == "true" ]] && mysql_admin -e "GRANT SELECT ON \`${DB_NAMES[0]}\`.* TO PUBLIC;" 2>/dev/null; then
  PUBLIC_TESTED=true
fi

"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --full
if [[ "$PUBLIC_TESTED" == "true" ]]; then
  mysql_admin -e "REVOKE SELECT ON \`${DB_NAMES[0]}\`.* FROM PUBLIC;"   # must come back with the restore
fi

# Delete all 4 valid DBs and users before restoring
for idx in 0 1 2 3; do
  if [[ "$TEST_MYSQL" == "true" ]]; then mysql_drop_db "${DB_NAMES[$idx]}"; mysql_drop_user "${DB_USERS[$idx]}"; fi
  if [[ "$TEST_POSTGRES" == "true" ]]; then pg_drop_db "${DB_NAMES[$idx]}"; pg_drop_user "${DB_USERS[$idx]}"; fi
done

"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --restore --full --yes

for idx in 0 1 2 3; do
  if [[ "$TEST_MYSQL" == "true" ]]; then mysql_verify_db "$idx"; mysql_verify_user_login "$idx"; fi
  if [[ "$TEST_POSTGRES" == "true" ]]; then pg_verify_db "$idx"; pg_verify_user_login "$idx"; fi
done
if [[ "$PUBLIC_TESTED" == "true" ]]; then
  PUBLIC_GRANTS=$(mysql_admin -N -B -r -e "SHOW GRANTS FOR PUBLIC;" 2>/dev/null | grep -cF "\`${DB_NAMES[0]}\`" || true)
  assert_eq "1" "$PUBLIC_GRANTS" "MariaDB: grant to PUBLIC restored by --restore --full (no CREATE ROLE PUBLIC)"
fi

# ==============================================================================
# STEP 6: Single --db Exact Match & Exact Hash Verification
# ==============================================================================
log_section "6. Testing single --db backup & restore with exact match (alpha vs alpha_dev)"

TARGET_SINGLE_DB="${DB_NAMES[0]}"
TARGET_DEV_DB="${DB_NAMES[3]}"

"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --db "$TARGET_SINGLE_DB"

if [[ "$TEST_MYSQL" == "true" ]]; then mysql_drop_db "$TARGET_SINGLE_DB"; fi
if [[ "$TEST_POSTGRES" == "true" ]]; then pg_drop_db "$TARGET_SINGLE_DB"; fi

# Restore alpha ONLY. alpha_dev should remain untouched (we haven't dropped it, but the dump shouldn't overwrite it).
# To verify it doesn't overwrite, we drop it; if it gets recreated, Exact Match failed.
if [[ "$TEST_MYSQL" == "true" ]]; then mysql_drop_db "$TARGET_DEV_DB"; fi
if [[ "$TEST_POSTGRES" == "true" ]]; then pg_drop_db "$TARGET_DEV_DB"; fi

"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --restore --db "$TARGET_SINGLE_DB" --yes

if [[ "$TEST_MYSQL" == "true" ]]; then
  mysql_verify_db 0
  mysql_verify_user_login 0
  if mysql_admin -e "USE \`${TARGET_DEV_DB}\`;" >/dev/null 2>&1; then
      fail "Exact Match Failed: Restore of '${TARGET_SINGLE_DB}' recreated '${TARGET_DEV_DB}'"
  else
      pass "Exact Match Success: Restore of '${TARGET_SINGLE_DB}' did not touch '${TARGET_DEV_DB}'"
  fi
  # recreate dev db for further tests (T6: new random data -> new expected fingerprint)
  mysql_seed_db_and_user 3
  EXPECTED_HASHES["mysql:${TARGET_DEV_DB}"]=$(mysql_compute_hash "$TARGET_DEV_DB")
  mysql_verify_db 3
  mysql_verify_user_login 3
fi
if [[ "$TEST_POSTGRES" == "true" ]]; then
  pg_verify_db 0
  pg_verify_user_login 0
  if grep -q "${TARGET_DEV_DB}" <<< "$(pg_admin "psql -l")"; then
      fail "Exact Match Failed: Restore of '${TARGET_SINGLE_DB}' recreated '${TARGET_DEV_DB}'"
  else
      pass "Exact Match Success: Restore of '${TARGET_SINGLE_DB}' did not touch '${TARGET_DEV_DB}'"
  fi
  # recreate dev db for further tests (T6: new random data -> new expected fingerprint)
  pg_seed_db_and_user 3
  EXPECTED_HASHES["pg:${TARGET_DEV_DB}"]=$(pg_compute_hash "$TARGET_DEV_DB")
  pg_verify_db 3
  pg_verify_user_login 3
fi

# ==============================================================================
# STEP 7: Single --db Backup & Restore (WITH --grants)
# ==============================================================================
log_section "7. Testing single --db backup & restore WITH --grants (dropping DB + user first)"

"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG"

# Drop ONLY alpha DB and alpha user
if [[ "$TEST_MYSQL" == "true" ]]; then mysql_drop_db "$TARGET_SINGLE_DB"; mysql_drop_user "${DB_USERS[0]}"; fi
if [[ "$TEST_POSTGRES" == "true" ]]; then pg_drop_db "$TARGET_SINGLE_DB"; pg_drop_user "${DB_USERS[0]}"; fi

"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --restore --db "$TARGET_SINGLE_DB" --grants --yes

if [[ "$TEST_MYSQL" == "true" ]]; then mysql_verify_db 0; mysql_verify_user_login 0; fi
if [[ "$TEST_POSTGRES" == "true" ]]; then pg_verify_db 0; pg_verify_user_login 0; fi

# ==============================================================================
# STEP 8: Test --onefile (MULTI) Backup & Restore
# ==============================================================================
log_section "8. Testing --onefile (MULTI) backup & restore"

MULTI_DBS="${DB_NAMES[0]},${DB_NAMES[1]}"
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --db "$MULTI_DBS" --onefile

LIST_OUT=$("$SQLBACKUP_BIN" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" -l --db="sbtest_${RUN_ID}_alpha")
if [[ "$LIST_OUT" == *"_MULTI_"* ]]; then pass "-l --db wildcard matched MULTI archive"; else fail "-l --db wildcard failed to match MULTI archive"; fi

for idx in 0 1; do
  if [[ "$TEST_MYSQL" == "true" ]]; then mysql_drop_db "${DB_NAMES[$idx]}"; mysql_drop_user "${DB_USERS[$idx]}"; fi
  if [[ "$TEST_POSTGRES" == "true" ]]; then pg_drop_db "${DB_NAMES[$idx]}"; pg_drop_user "${DB_USERS[$idx]}"; fi
done

"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --restore --db "${DB_NAMES[1]},${DB_NAMES[0]}" --onefile --grants --yes

for idx in 0 1; do
  if [[ "$TEST_MYSQL" == "true" ]]; then mysql_verify_db "$idx"; mysql_verify_user_login "$idx"; fi
  if [[ "$TEST_POSTGRES" == "true" ]]; then pg_verify_db "$idx"; pg_verify_user_login "$idx"; fi
done

# ==============================================================================
# STEP 9: Non-Admin User & Privilege Guardrails
# ==============================================================================
log_section "9. Testing single --db backup/restore using non-admin user (Guardrails)"

if [[ "$TEST_MYSQL" == "true" ]]; then
  NONADMIN_DB="${DB_NAMES[2]}"
  NONADMIN_USR="${DB_USERS[2]}"
  NONADMIN_PWD="${DB_PASSWORDS[2]}"
  NONADMIN_BACKUP_DIR="${TEST_BACKUP_DIR}/nonadmin_dumps"

  write_client_cnf "$NONADMIN_USR" "$NONADMIN_PWD" "$NONADMIN_CNF"

  if ! "$MYSQL_CLI" --defaults-file="$NONADMIN_CNF" -N -B -e "SELECT 1;" >/dev/null 2>&1; then
    fail "Non-admin user '${NONADMIN_USR}' cannot connect using ${NONADMIN_CNF}"
  fi
  pass "Non-admin user '${NONADMIN_USR}' connected using ${NONADMIN_CNF}"

  assert_fails_with "non-admin --full backup refused" "Refusing --full MySQL/MariaDB backup" \
    "$SQLBACKUP_BIN" --credentials "$NONADMIN_CNF" -d "$NONADMIN_BACKUP_DIR" --engine=mysql --full

  "$SQLBACKUP_BIN" --credentials "$NONADMIN_CNF" -d "$NONADMIN_BACKUP_DIR" --engine=mysql --db "$NONADMIN_DB"

  # T2: only now does the backup directory (with an archive) exist, so the refusal can only
  # come from the privilege guard - before, it came from the missing directory.
  assert_fails_with "non-admin --restore --grants refused" "restoring users/grants requires CREATE USER and WITH GRANT OPTION" \
    "$SQLBACKUP_BIN" --credentials "$NONADMIN_CNF" -d "$NONADMIN_BACKUP_DIR" --engine=mysql --restore --db "$NONADMIN_DB" --grants --yes
  assert_fails_with "non-admin full restore (no --db) refused" "restoring users/grants requires CREATE USER and WITH GRANT OPTION" \
    "$SQLBACKUP_BIN" --credentials "$NONADMIN_CNF" -d "$NONADMIN_BACKUP_DIR" --engine=mysql --restore --yes

  DUMP_FILE=$(find "$NONADMIN_BACKUP_DIR" -maxdepth 1 -type f \( -name "mysql*_${NONADMIN_DB}_*.sql.*" -o -name "mariadb*_${NONADMIN_DB}_*.sql.*" \) | head -n 1)
  if [[ -z "$DUMP_FILE" ]]; then fail "Non-admin backup file was not created"; fi
  # mysqldump writes DROP DATABASE as "/*!40000 DROP DATABASE ...*/;" -> allow a versioned-comment prefix
  if archive_has_line "$DUMP_FILE" '^[[:space:]]*(/\*![0-9]+[[:space:]]*)?(DROP DATABASE|CREATE DATABASE|LOCK TABLES)'; then
    fail "Non-admin dump unexpectedly contains DROP/CREATE DATABASE or LOCK TABLES statement"
  else
    pass "Non-admin dump cleanly omitted forbidden statements"
  fi

  mysql_drop_tables_only "$NONADMIN_DB"
  "$SQLBACKUP_BIN" --credentials "$NONADMIN_CNF" -d "$NONADMIN_BACKUP_DIR" --engine=mysql --restore --db "$NONADMIN_DB" --yes

  mysql_verify_db 2
  mysql_verify_user_login 2
fi

# T5: the PostgreSQL part used to call pg_dump/psql directly, so sqlbackup.sh was never
# involved. sqlbackup.sh always works as the 'postgres' OS account (root -> su -l postgres),
# so its guardrails for a non-superuser role cannot be reached from outside; what it can be
# tested for is (a) refusing to run as any other OS user and (b) restoring a database owned
# by a non-admin role with ownership and the role's access intact.
if [[ "$TEST_POSTGRES" == "true" ]]; then
  NONADMIN_PG_DB="${DB_NAMES[2]}"
  NONADMIN_PG_USR="${DB_USERS[2]}"
  NONADMIN_PG_DIR="${TEST_BACKUP_DIR}/nonadmin_pg"

  # (a) an unprivileged OS user is refused before anything happens
  if id nobody >/dev/null 2>&1 && su -s /bin/bash nobody -c "test -x $(printf '%q' "$SQLBACKUP_BIN")" 2>/dev/null; then
    assert_fails_with "PostgreSQL operations as an unprivileged OS user refused" "PostgreSQL operations require running as 'root' or 'postgres'" \
      su -s /bin/bash nobody -c "SQLBACKUP_ENABLE_POSTGRES=true $(printf '%q' "$SQLBACKUP_BIN") --engine=postgres -ld"
  else
    log_step "SKIPPED: OS user 'nobody' missing or cannot execute ${SQLBACKUP_BIN} (unprivileged-user refusal not tested)"
  fi

  # (b) backup + restore through sqlbackup.sh of a database owned by the non-admin role
  "$SQLBACKUP_BIN" -d "$NONADMIN_PG_DIR" --engine=postgres --db "$NONADMIN_PG_DB" >/dev/null
  pg_drop_tables_only "$NONADMIN_PG_DB"
  "$SQLBACKUP_BIN" -d "$NONADMIN_PG_DIR" --engine=postgres --restore --db "$NONADMIN_PG_DB" --yes >/dev/null
  pg_verify_db 2
  pg_verify_user_login 2
  assert_eq "$NONADMIN_PG_USR" "$(pg_admin "psql -At -d postgres -c \"SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = '${NONADMIN_PG_DB}';\"")" \
    "PostgreSQL: restored database '${NONADMIN_PG_DB}' is still owned by '${NONADMIN_PG_USR}'"
  assert_eq "$NONADMIN_PG_USR" "$(pg_admin "psql -At -d \"${NONADMIN_PG_DB}\" -c \"SELECT tableowner FROM pg_tables WHERE schemaname = 'public' AND tablename = 'items';\"")" \
    "PostgreSQL: restored table 'items' is still owned by '${NONADMIN_PG_USR}'"
fi

# ==============================================================================
# STEP 10: Test --expire Rules
# ==============================================================================
log_section "10. Testing --expire rules"

# Number of per-DB archives in $1 whose database name is EXACTLY $2
count_db_archives() {
  find "$1" -maxdepth 1 -type f \( -name '*.sql.gz' -o -name '*.sql.bz2' \) -printf '%f\n' \
    | sed -nE 's/^(mysql|mariadb|pg)[^_]+_(.+)_[^_]+_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}\.sql\.(gz|bz2)$/\2/p' \
    | { grep -cxF "$2" || true; }
}

# T7: the expire must have something to delete, delete alpha's own archives, and keep the
# archives of other databases (beta, and alpha_dev whose name merely starts with alpha)
# An older copy of every alpha archive, so --expire has something besides the newest one
while IFS= read -r exp_src; do
  cp -p "$exp_src" "$(sed -E 's/_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}(\.sql\.(gz|bz2))$/_2000-01-01_0000\1/' <<< "$exp_src")"
done < <(find "$TEST_BACKUP_DIR" -maxdepth 1 -type f \( -name "*_${DB_NAMES[0]}_*.sql.gz" -o -name "*_${DB_NAMES[0]}_*.sql.bz2" \))
EXP_ALPHA_BEFORE=$(count_db_archives "$TEST_BACKUP_DIR" "${DB_NAMES[0]}")
EXP_BETA_BEFORE=$(count_db_archives "$TEST_BACKUP_DIR" "${DB_NAMES[1]}")
EXP_DEV_BEFORE=$(count_db_archives "$TEST_BACKUP_DIR" "${DB_NAMES[3]}")
# --expire keeps the newest archive of every series (here: one per engine family)
EXP_FAMILIES=0
[[ "$TEST_MYSQL" == "true" ]] && EXP_FAMILIES=$((EXP_FAMILIES + 1))
[[ "$TEST_POSTGRES" == "true" ]] && EXP_FAMILIES=$((EXP_FAMILIES + 1))
if [[ "$EXP_ALPHA_BEFORE" -gt "$EXP_FAMILIES" && "$EXP_BETA_BEFORE" -gt 0 && "$EXP_DEV_BEFORE" -gt 0 ]]; then
  pass "Before --expire: alpha=${EXP_ALPHA_BEFORE}, beta=${EXP_BETA_BEFORE}, alpha_dev=${EXP_DEV_BEFORE} per-DB archive(s)"
else
  fail "Expire test needs per-DB archives of alpha, beta and alpha_dev (alpha=${EXP_ALPHA_BEFORE}, beta=${EXP_BETA_BEFORE}, alpha_dev=${EXP_DEV_BEFORE})"
fi

"$SQLBACKUP_BIN" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --expire 0 --db "${DB_NAMES[0]}" --yes
assert_eq "$EXP_FAMILIES" "$(count_db_archives "$TEST_BACKUP_DIR" "${DB_NAMES[0]}")" "--expire 0 --db alpha kept only the newest alpha archive per engine"

"$SQLBACKUP_BIN" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --expire 0 --db "${DB_NAMES[0]}" --include-latest --yes
assert_eq "0" "$(count_db_archives "$TEST_BACKUP_DIR" "${DB_NAMES[0]}")" "--expire 0 --db alpha --include-latest deleted all per-DB archives of alpha"
assert_eq "$EXP_BETA_BEFORE" "$(count_db_archives "$TEST_BACKUP_DIR" "${DB_NAMES[1]}")" "--expire 0 --db alpha kept the archives of beta"
assert_eq "$EXP_DEV_BEFORE" "$(count_db_archives "$TEST_BACKUP_DIR" "${DB_NAMES[3]}")" "--expire 0 --db alpha kept the archives of alpha_dev (exact name match)"
REMAINING_MULTI=$("$SQLBACKUP_BIN" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" -l --db="${DB_NAMES[1]}")
if [[ "$REMAINING_MULTI" == *"_MULTI_"* ]]; then
  pass "--expire 0 --db alpha preserved MULTI_alpha-beta archive"
else
  fail "--expire 0 --db alpha deleted MULTI_alpha-beta archive prematurely"
fi

# ==============================================================================
# STEP 11-15: Regression checks for sqlbackup.sh fixes
#   11: leftover .tmp files & restore timestamp selection   [all engines]
#   12: DROP DATABASE / DROP TABLE guards on a large archive        [MySQL/MariaDB]
#   13: restore as user with global DROP but without LOCK TABLES    [MySQL/MariaDB]
#   14: failing users & grants export fails the step                [MySQL/MariaDB]
#   15: grants export content: escaped DB names, MariaDB roles      [MySQL/MariaDB]
# ==============================================================================
latest_archive_ts() {
  find "$1" -maxdepth 1 -type f \( -name '*.sql.gz' -o -name '*.sql.bz2' \) -printf '%f\n' \
    | sed -nE 's/.*_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4})\.sql\.(gz|bz2)$/\1/p' | sort -u | tail -n 1
}

# Timestamp shown in "RESTORE PLAN (<ts>)" of the captured output
plan_ts() {
  sed -nE 's/.*RESTORE PLAN \(([^)]*)\).*/\1/p' <<< "$1" | head -n 1
}


# Create a regression-test account (REG_PASSWORD) on all test hosts
mysql_create_reg_user() {
  local usr="$1"
  mysql_create_user_all_hosts "$usr" "$REG_PASSWORD"
}

# mysql_grant_reg_user "<privileges> ON <scope>" <user>: grant on all test hosts
mysql_grant_reg_user() {
  local privs_on="$1" usr="$2"
  mysql_admin -e "GRANT ${privs_on} TO $(mysql_user_list "$usr");"
}

# Row count + checksum of the large table of REG_BIG_DB
big_fingerprint() {
  mysql_admin -N -B "$REG_BIG_DB" -e "SELECT COUNT(*), SUM(CRC32(CONCAT_WS('|', id, payload))) FROM big;" 2>/dev/null || echo "MISSING"
}

# ------------------------------------------------------------------------------
log_section "11. Restore selection: leftover .tmp files & ad-hoc --db backups"

REG_DIR="${TEST_BACKUP_DIR}/regress_select"
mkdir -p "$REG_DIR"
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_DIR" --engine="$ENGINE_ARG" >/dev/null
REG_TS1=$(latest_archive_ts "$REG_DIR")
log_step "Complete per-DB backup set at ${REG_TS1}"

# A leftover .tmp copy of a finished archive (as after a killed backup) must be ignored
while IFS= read -r f; do
  cp "$f" "${f}.tmp"
done < <(find "$REG_DIR" -maxdepth 1 -type f \( -name "*_${DB_NAMES[0]}_*_${REG_TS1}.sql.gz" -o -name "*_${DB_NAMES[0]}_*_${REG_TS1}.sql.bz2" \))
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_DIR" --engine="$ENGINE_ARG" --restore --dry-run --yes
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" != *".tmp"* ]]; then
  pass "Restore ignores leftover .tmp archives"
else
  fail "Restore tripped over leftover .tmp archive (rc=${RUN_RC}): $(grep -E 'ERROR' <<< "$RUN_OUT" | head -n 2)"
fi
rm -f "$REG_DIR"/*.tmp

# Move the complete set (archives + markers) to an old timestamp, then make an ad-hoc
# "--db alpha" backup. The ad-hoc run must not be taken for the latest complete set.
REG_OLD="2000-01-01_0000"
for f in "$REG_DIR"/*"_${REG_TS1}".sql.gz "$REG_DIR"/*"_${REG_TS1}".sql.bz2 "$REG_DIR"/.complete_*"_${REG_TS1}"; do
  [[ -e "$f" ]] && mv "$f" "${f/${REG_TS1}/${REG_OLD}}"
done
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_DIR" --engine="$ENGINE_ARG" --db "${DB_NAMES[0]}" >/dev/null
REG_TS2=$(latest_archive_ts "$REG_DIR")
log_step "Complete set moved to ${REG_OLD}; ad-hoc --db ${DB_NAMES[0]} backup at ${REG_TS2}"

run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_DIR" --engine="$ENGINE_ARG" --restore --dry-run --yes
assert_eq "$REG_OLD" "$(plan_ts "$RUN_OUT")" "Plain --restore selects the latest COMPLETE set, not the ad-hoc --db backup"
if [[ "$RUN_OUT" == *"_${DB_NAMES[1]}_"* ]]; then
  pass "Plain --restore plan includes '${DB_NAMES[1]}' (not covered by the ad-hoc backup)"
else
  fail "Plain --restore plan is missing '${DB_NAMES[1]}'"
fi

run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_DIR" --engine="$ENGINE_ARG" --restore --dry-run --db "${DB_NAMES[1]}" --yes
assert_eq "$REG_OLD" "$(plan_ts "$RUN_OUT")" "--restore --db ${DB_NAMES[1]} finds its newest archive (rc=${RUN_RC})"

run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_DIR" --engine="$ENGINE_ARG" --restore --dry-run --db "${DB_NAMES[0]},${DB_NAMES[1]}" --yes
assert_eq "$REG_OLD" "$(plan_ts "$RUN_OUT")" "--restore --db alpha,beta selects the newest timestamp holding BOTH (rc=${RUN_RC})"

run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_DIR" --engine="$ENGINE_ARG" --restore --dry-run --db "${DB_NAMES[0]}" --yes
assert_eq "$REG_TS2" "$(plan_ts "$RUN_OUT")" "--restore --db alpha selects the ad-hoc backup (newest archive of alpha)"

# A newer archive of an engine that is NOT selected must not influence the timestamp choice
if [[ "$ENGINE_ARG" != "all" ]]; then
  if [[ "$ENGINE_ARG" == "mysql" ]]; then REG_FAKE="pg16.4_sbfake_${SB_HOST}_2099-12-31_2359.sql.gz"; else REG_FAKE="mysql8.4_sbfake_${SB_HOST}_2099-12-31_2359.sql.gz"; fi
  echo "-- fake" | gzip > "${REG_DIR}/${REG_FAKE}"
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_DIR" --engine="$ENGINE_ARG" --restore --dry-run --db "${DB_NAMES[0]}" --yes
  assert_eq "$REG_TS2" "$(plan_ts "$RUN_OUT")" "Newer archive of another engine is ignored for --engine ${ENGINE_ARG}"
  rm -f "${REG_DIR:?}/${REG_FAKE}"
fi

if [[ "$TEST_MYSQL" == "true" ]]; then
  # ----------------------------------------------------------------------------
  log_section "12. DROP DATABASE / DROP TABLE guards on a large archive"

  log_step "Seeding ${REG_BIG_DB} with ~30 MB of rows"
  mysql_admin -e "CREATE DATABASE \`${REG_BIG_DB}\`;"
  mysql_admin "$REG_BIG_DB" -e "CREATE TABLE big (id INT AUTO_INCREMENT PRIMARY KEY, payload VARCHAR(255)); INSERT INTO big (payload) VALUES (REPEAT('x', 200));"
  for _ in $(seq 1 17); do
    mysql_admin "$REG_BIG_DB" -e "INSERT INTO big (payload) SELECT CONCAT(LEFT(SHA2(RAND(), 256), 32), REPEAT('y', 180)) FROM big;"
  done
  REG_BIG_FP=$(big_fingerprint)

  REG_ADMIN_DIR="${TEST_BACKUP_DIR}/regress_admin"
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_ADMIN_DIR" --engine=mysql --db "$REG_BIG_DB" >/dev/null
  REG_ADMIN_TS=$(latest_archive_ts "$REG_ADMIN_DIR")

  mysql_create_reg_user "$REG_USER_LIMITED"
  mysql_grant_reg_user "SELECT, INSERT, UPDATE, DELETE, CREATE, ALTER, INDEX ON \`${REG_BIG_DB}\`.*" "$REG_USER_LIMITED"
  mysql_create_reg_user "$REG_USER_OWNER"
  mysql_grant_reg_user "ALL PRIVILEGES ON \`${REG_BIG_DB}\`.*" "$REG_USER_OWNER"
  REG_LIMITED_CNF="${TEST_BACKUP_DIR}/limited.my.cnf"
  REG_OWNER_CNF="${TEST_BACKUP_DIR}/owner.my.cnf"
  write_client_cnf "$REG_USER_LIMITED" "$REG_PASSWORD" "$REG_LIMITED_CNF"
  write_client_cnf "$REG_USER_OWNER" "$REG_PASSWORD" "$REG_OWNER_CNF"

  # Admin archive (DROP DATABASE + DROP TABLE) -> a user without any DROP privilege must be
  # refused. (Without global DROP the database is emptied table by table, see phase 24, which
  # needs DROP on the tables.)
  for run in 1 2 3; do
    run_capture "$SQLBACKUP_BIN" --credentials "$REG_LIMITED_CNF" -d "$REG_ADMIN_DIR" --engine=mysql --restore --dry-run --db "$REG_BIG_DB" -t "$REG_ADMIN_TS" --yes
    if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"lacks DROP privilege on"* ]]; then
      pass "DROP guard refuses restore of an admin archive by a user without DROP (run ${run}/3)"
    else
      fail "DROP guard bypassed (run ${run}/3, rc=${RUN_RC})"
    fi
  done

  # Owner archive has DROP TABLE but no DROP DATABASE -> user without DROP on the DB must be refused
  REG_OWNER_DIR="${TEST_BACKUP_DIR}/regress_owner"
  "$SQLBACKUP_BIN" --credentials "$REG_OWNER_CNF" -d "$REG_OWNER_DIR" --engine=mysql --db "$REG_BIG_DB" >/dev/null
  REG_OWNER_TS=$(latest_archive_ts "$REG_OWNER_DIR")
  for run in 1 2 3; do
    run_capture "$SQLBACKUP_BIN" --credentials "$REG_LIMITED_CNF" -d "$REG_OWNER_DIR" --engine=mysql --restore --dry-run --db "$REG_BIG_DB" -t "$REG_OWNER_TS" --yes
    if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"contains 'DROP TABLE'"* ]]; then
      pass "DROP TABLE guard refuses restore (run ${run}/3)"
    else
      fail "DROP TABLE guard bypassed (run ${run}/3, rc=${RUN_RC})"
    fi
  done

  # ----------------------------------------------------------------------------
  log_section "13. Restore as user with global DROP but without LOCK TABLES"

  mysql_create_reg_user "$REG_USER_DROPPER"
  mysql_grant_reg_user "SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, ALTER, INDEX, REFERENCES, CREATE VIEW, SHOW VIEW, TRIGGER, EVENT, CREATE ROUTINE, ALTER ROUTINE ON *.*" "$REG_USER_DROPPER"
  REG_DROPPER_CNF="${TEST_BACKUP_DIR}/dropper.my.cnf"
  write_client_cnf "$REG_USER_DROPPER" "$REG_PASSWORD" "$REG_DROPPER_CNF"

  mysql_admin "$REG_BIG_DB" -e "DELETE FROM big WHERE id % 2 = 0;"   # make a successful restore observable
  run_capture "$SQLBACKUP_BIN" --credentials "$REG_DROPPER_CNF" -d "$REG_ADMIN_DIR" --engine=mysql --restore --db "$REG_BIG_DB" -t "$REG_ADMIN_TS" --yes
  assert_eq "0" "$RUN_RC" "Restore as DROP-without-LOCK-TABLES user exits 0 $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
  assert_eq "$REG_BIG_FP" "$(big_fingerprint)" "Database '${REG_BIG_DB}' recreated and fully restored (row count + CRC)"

  # ----------------------------------------------------------------------------
  log_section "14. Failing users & grants export fails the backup step"

  if grep -qi mariadb <<< "$(mysql_admin -N -B -e "SELECT VERSION();")"; then
    REG_IS_MARIADB=true
    REG_READ_GRANT="SELECT ON \`mysql\`.\`global_priv\`"
  else
    REG_IS_MARIADB=false
    REG_READ_GRANT="SELECT ON \`mysql\`.\`user\`"
  fi
  # Enough to pass the pre-flight "can read grants" check, not enough to list/show other accounts
  mysql_create_reg_user "$REG_USER_READER"
  mysql_grant_reg_user "$REG_READ_GRANT" "$REG_USER_READER"
  mysql_grant_reg_user "SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES ON \`${DB_NAMES[1]}\`.*" "$REG_USER_READER"
  REG_READER_CNF="${TEST_BACKUP_DIR}/reader.my.cnf"
  write_client_cnf "$REG_USER_READER" "$REG_PASSWORD" "$REG_READER_CNF"

  REG_READER_DIR="${TEST_BACKUP_DIR}/regress_reader"
  run_capture "$SQLBACKUP_BIN" --credentials "$REG_READER_CNF" -d "$REG_READER_DIR" --engine=mysql --db "${DB_NAMES[1]}"
  if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"FAILED: MySQL/MariaDB dump users & grants"* ]]; then
    pass "Incomplete users & grants export is reported as FAILED (exit ${RUN_RC})"
  else
    fail "Failing users & grants export was not reported (rc=${RUN_RC})"
  fi
  if [[ -n "$(find "$REG_READER_DIR" -maxdepth 1 -name '*_grants_*')" ]]; then
    fail "Incomplete grants archive was kept"
  else
    pass "Incomplete grants archive was discarded"
  fi
  if [[ -n "$(find "$REG_READER_DIR" -maxdepth 1 -name "*_${DB_NAMES[1]}_*.sql.*" ! -name '*.tmp')" ]]; then
    pass "Database dump of '${DB_NAMES[1]}' still created despite grants failure"
  else
    fail "Database dump of '${DB_NAMES[1]}' missing"
  fi

  # ----------------------------------------------------------------------------
  log_section "15. Users & grants export content: escaped DB names, MariaDB roles"

  REG_ESC_DB=$(printf '%s' "${DB_NAMES[1]}" | sed 's/_/\\_/g')   # sbtest\_..._beta
  mysql_create_reg_user "$REG_USER_RUSER"
  mysql_grant_reg_user "SELECT ON \`${REG_ESC_DB}\`.*" "$REG_USER_RUSER"
  if [[ "$REG_IS_MARIADB" == "true" ]]; then
    mysql_admin -e "CREATE ROLE '${REG_ROLE}'; GRANT SELECT ON \`${DB_NAMES[0]}\`.* TO '${REG_ROLE}'; GRANT '${REG_ROLE}' TO '${REG_USER_RUSER}'@'${TEST_LOGIN_HOST}';"
  fi

  REG_GRANTS_DIR="${TEST_BACKUP_DIR}/regress_grants"
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_GRANTS_DIR" --engine=mysql --db "${DB_NAMES[1]}" >/dev/null
  REG_GRANTS_TS=$(latest_archive_ts "$REG_GRANTS_DIR")
  REG_GRANTS_FILE=$(find "$REG_GRANTS_DIR" -maxdepth 1 -type f \( -name '*_grants_*.sql.gz' -o -name '*_grants_*.sql.bz2' \) | head -n 1)
  [[ -n "$REG_GRANTS_FILE" ]] || fail "Grants archive was not created"
  case "$REG_GRANTS_FILE" in
    *.gz)  REG_GRANTS_SQL=$(gzip -dc "$REG_GRANTS_FILE") ;;
    *.bz2) REG_GRANTS_SQL=$(bzip2 -dc "$REG_GRANTS_FILE") ;;
  esac

  if grep -qF "ON \`${REG_ESC_DB}\`.*" <<< "$REG_GRANTS_SQL" && ! grep -qF '\\_' <<< "$REG_GRANTS_SQL"; then
    pass "Grant on escaped DB name exported verbatim (\`${REG_ESC_DB}\`)"
  else
    fail "Grant on escaped DB name mangled: $(grep -F "${REG_USER_RUSER}" <<< "$REG_GRANTS_SQL" | grep -F 'beta' | head -n 1)"
  fi

  if [[ "$REG_IS_MARIADB" == "true" ]]; then
    if grep -qF "CREATE ROLE IF NOT EXISTS \`${REG_ROLE}\`" <<< "$REG_GRANTS_SQL"; then
      pass "MariaDB role exported as CREATE ROLE"
    else
      fail "MariaDB role '${REG_ROLE}' has no CREATE statement in the grants export"
    fi

    mysql_admin -e "DROP USER $(mysql_user_list "$REG_USER_RUSER"); DROP ROLE '${REG_ROLE}';"
    "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_GRANTS_DIR" --engine=mysql --restore --grants -t "$REG_GRANTS_TS" --yes >/dev/null 2>&1
    assert_eq "1" "$(mysql_admin -N -B -e "SELECT COUNT(*) FROM mysql.user WHERE User='${REG_ROLE}' AND is_role='Y';")" "MariaDB role '${REG_ROLE}' restored"
    if grep -qF "${REG_ROLE}" <<< "$(mysql_admin -N -B -e "SHOW GRANTS FOR '${REG_USER_RUSER}'@'${TEST_LOGIN_HOST}';")"; then
      pass "MariaDB role membership of '${REG_USER_RUSER}' restored"
    else
      fail "MariaDB role membership of '${REG_USER_RUSER}' not restored"
    fi
  fi
else
  log_section "12-15. Skipped (MySQL/MariaDB-only regression checks; TEST_MYSQL=false)"
fi

# ==============================================================================
# STEP 16: Users & grants restore is idempotent and reports failures
# ==============================================================================
if [[ "$TEST_MYSQL" == "true" ]]; then
  log_section "16. Users & grants restore: reset existing accounts, roles, error reporting"

  mysql_create_reg_user "$REG_USER_IDEM"
  mysql_grant_reg_user "SELECT ON \`${DB_NAMES[0]}\`.*" "$REG_USER_IDEM"
  mysql_admin -e "CREATE ROLE '${REG_ROLE2}'; GRANT SELECT ON \`${DB_NAMES[1]}\`.* TO '${REG_ROLE2}'; GRANT '${REG_ROLE2}' TO '${REG_USER_IDEM}'@'${TEST_LOGIN_HOST}';"
  if [[ "$REG_IS_MARIADB" == "true" ]]; then
    mysql_admin -e "SET DEFAULT ROLE '${REG_ROLE2}' FOR '${REG_USER_IDEM}'@'${TEST_LOGIN_HOST}';"
  else
    mysql_admin -e "SET DEFAULT ROLE '${REG_ROLE2}' TO '${REG_USER_IDEM}'@'${TEST_LOGIN_HOST}';"
  fi

  REG_IDEM_DIR="${TEST_BACKUP_DIR}/regress_idem"
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_IDEM_DIR" --engine=mysql --db "${DB_NAMES[1]}" >/dev/null
  REG_IDEM_TS=$(latest_archive_ts "$REG_IDEM_DIR")

  # Changes after the backup: new password, extra global privilege, role (and with it the
  # membership and default role) dropped.
  mysql_admin -e "ALTER USER '${REG_USER_IDEM}'@'${TEST_LOGIN_HOST}' IDENTIFIED BY 'Changed_${RUN_ID}!x'; GRANT PROCESS ON *.* TO '${REG_USER_IDEM}'@'${TEST_LOGIN_HOST}'; DROP ROLE '${REG_ROLE2}';"

  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_IDEM_DIR" --engine=mysql --restore --grants -t "$REG_IDEM_TS" --yes
  assert_eq "0" "$RUN_RC" "Full users & grants restore over existing accounts exits 0 $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 2 | tr '\n' ' ')"
  if [[ "$RUN_OUT" == *"ERROR 1396"* ]]; then
    fail "Restore still issues CREATE USER for existing accounts (ERROR 1396)"
  else
    pass "No 'CREATE USER failed' errors for existing accounts"
  fi

  REG_LOGIN=$(mysql_as_user "$REG_USER_IDEM" "$REG_PASSWORD" -N -B -e "SELECT 1;" 2>/dev/null || echo "ERR")
  assert_eq "1" "$REG_LOGIN" "Password of existing account '${REG_USER_IDEM}' reset to the backup state"
  REG_IDEM_GRANTS=$(mysql_admin -N -B -e "SHOW GRANTS FOR '${REG_USER_IDEM}'@'${TEST_LOGIN_HOST}';")
  if [[ "$REG_IDEM_GRANTS" == *"PROCESS"* ]]; then
    fail "Privilege granted after the backup (PROCESS) survived the restore"
  else
    pass "Privilege granted after the backup (PROCESS) revoked"
  fi
  if [[ "$REG_IDEM_GRANTS" == *"${REG_ROLE2}"* ]]; then
    pass "Dropped role '${REG_ROLE2}' recreated and granted again"
  else
    fail "Role membership of '${REG_ROLE2}' not restored"
  fi
  if [[ "$REG_IS_MARIADB" == "true" ]]; then
    REG_DEF_ROLE=$(mysql_admin -N -B -e "SELECT default_role FROM mysql.user WHERE User='${REG_USER_IDEM}' AND Host='${TEST_LOGIN_HOST}';")
    assert_eq "$REG_ROLE2" "$REG_DEF_ROLE" "Default role restored (MariaDB)"
  else
    REG_DEF_ROLE=$(mysql_admin -N -B -e "SELECT COUNT(*) FROM mysql.default_roles WHERE USER='${REG_USER_IDEM}' AND HOST='${TEST_LOGIN_HOST}' AND DEFAULT_ROLE_USER='${REG_ROLE2}';")
    assert_eq "1" "$REG_DEF_ROLE" "Default role restored after its role was recreated (MySQL)"
  fi
  mysql_verify_user_login 0   # fixture accounts are untouched by the replay

  # A grants archive with a statement that must fail -> the restore must not report success
  REG_TAG=$(find "$REG_IDEM_DIR" -maxdepth 1 -name '*_grants_*' -printf '%f\n' | head -n 1 | cut -d_ -f1)
  printf '%s\n' "-- crafted" "GRANT SELECT ON \`${DB_NAMES[0]}\`.* TO \`${REG_USER_NOSUCH}\`@\`localhost\`;" "" "FLUSH PRIVILEGES;" \
    | gzip > "${REG_IDEM_DIR}/${REG_TAG}_grants_${SB_HOST}_2099-01-01_0000.sql.gz"
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_IDEM_DIR" --engine=mysql --restore --grants -t 2099-01-01_0000 --yes
  if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"statement(s) failed"* ]]; then
    pass "Failing statement in users & grants restore fails the restore (exit ${RUN_RC})"
  else
    fail "Failing statement in users & grants restore was not reported (rc=${RUN_RC})"
  fi
fi

# ==============================================================================
# STEP 17: PostgreSQL MULTI restore keeps object GRANTs and other sessions
# ==============================================================================
if [[ "$TEST_POSTGRES" == "true" ]]; then
  log_section "17. PostgreSQL MULTI restore: object GRANTs, other sessions, error reporting"

  pg_admin "psql -v ON_ERROR_STOP=1 -d postgres -c \"CREATE ROLE \\\"${REG_PG_ROLE}\\\" NOLOGIN;\"" >/dev/null
  for idx in 0 1; do
    pg_admin "psql -v ON_ERROR_STOP=1 -d \"${DB_NAMES[$idx]}\" -c \"GRANT SELECT ON items TO \\\"${REG_PG_ROLE}\\\";\"" >/dev/null
  done

  REG_PGM_DIR="${TEST_BACKUP_DIR}/regress_pg_multi"
  "$SQLBACKUP_BIN" -d "$REG_PGM_DIR" --engine=postgres --db "${DB_NAMES[0]},${DB_NAMES[1]}" --onefile >/dev/null
  REG_PGM_TS=$(latest_archive_ts "$REG_PGM_DIR")

  # A session on a database that is NOT part of the archive must survive the restore
  su -l postgres -c "psql -d \"${DB_NAMES[2]}\" -Atc \"SELECT pg_sleep(120);\"" >/dev/null 2>&1 &
  REG_BG_PID=$!
  REG_BG_UP=0
  for _ in $(seq 1 40); do
    REG_BG_UP=$(pg_admin "psql -At -d postgres -c \"SELECT count(*) FROM pg_stat_activity WHERE datname = '${DB_NAMES[2]}' AND query LIKE '%pg_sleep(120)%' AND pid <> pg_backend_pid();\"")
    [[ "$REG_BG_UP" -ge 1 ]] && break
    sleep 0.25
  done
  assert_eq "1" "$REG_BG_UP" "Background session on '${DB_NAMES[2]}' is running"

  run_capture "$SQLBACKUP_BIN" -d "$REG_PGM_DIR" --engine=postgres --restore --db "${DB_NAMES[0]},${DB_NAMES[1]}" --onefile --grants -t "$REG_PGM_TS" --yes
  assert_eq "0" "$RUN_RC" "MULTI --db --grants restore exits 0 $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 2 | tr '\n' ' ')"

  REG_BG_LEFT=$(pg_admin "psql -At -d postgres -c \"SELECT count(*) FROM pg_stat_activity WHERE datname = '${DB_NAMES[2]}' AND query LIKE '%pg_sleep(120)%' AND pid <> pg_backend_pid();\"")
  assert_eq "1" "$REG_BG_LEFT" "Session on '${DB_NAMES[2]}' (not in the archive) was NOT terminated"
  pg_admin "psql -At -d postgres -c \"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${DB_NAMES[2]}' AND pid <> pg_backend_pid();\"" >/dev/null
  wait "$REG_BG_PID" 2>/dev/null || true

  for idx in 0 1; do
    pg_verify_db "$idx"
    REG_PRIV=$(pg_admin "psql -At -d \"${DB_NAMES[$idx]}\" -c \"SELECT has_table_privilege('${REG_PG_ROLE}', 'public.items', 'SELECT');\"")
    assert_eq "t" "$REG_PRIV" "Table GRANT to '${REG_PG_ROLE}' in '${DB_NAMES[$idx]}' survived the MULTI restore"
  done

  # A globals archive with a statement that must fail -> the restore must not report success
  REG_PG_TAG=$(find "$REG_PGM_DIR" -maxdepth 1 -name 'pg*_MULTI_*' -printf '%f\n' | head -n 1 | cut -d_ -f1)
  printf '%s\n' "-- crafted" "GRANT \"sbr_${RUN_ID}_nosuch1\" TO \"sbr_${RUN_ID}_nosuch2\";" \
    | gzip > "${REG_PGM_DIR}/${REG_PG_TAG}_globals_${SB_HOST}_2099-01-01_0000.sql.gz"
  run_capture "$SQLBACKUP_BIN" -d "$REG_PGM_DIR" --engine=postgres --restore --grants -t 2099-01-01_0000 --yes
  if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"statement(s) failed"* ]]; then
    pass "Failing statement in PostgreSQL globals restore fails the restore (exit ${RUN_RC})"
  else
    fail "Failing statement in PostgreSQL globals restore was not reported (rc=${RUN_RC})"
  fi
fi

# ==============================================================================
# STEP 18: A failing restore rolls the database back to its pre-restore state
# ==============================================================================
log_section "18. Failing restores roll back to the pre-restore state"

REG_FAIL_TS="2099-01-01_0000"
# Copy an archive under timestamp REG_FAIL_TS with one failing SQL statement added.
#   mode=append         : at the end (inside the last database)
#   mode=before_grants  : before the users & grants section of a MySQL/MariaDB MULTI archive
craft_failing_archive() {
  local src="$1" ts="$2" line="$3" mode="${4:-append}" base dst
  base=$(basename "$src")
  base="${base/_${ts}.sql./_${REG_FAIL_TS}.sql.}"
  base="${base%.gz}"; base="${base%.bz2}.gz"
  dst="$(dirname "$src")/${base}"
  {
    case "$src" in
      *.gz)  gzip -dc "$src" ;;
      *.bz2) bzip2 -dc "$src" ;;
    esac
  } | if [[ "$mode" == "append" ]]; then
        cat; printf '%s\n' "$line"
      else
        awk -v l="$line" '/^-- MySQL\/MariaDB \(.*\) Users, Roles & Grants Backup/ && !done { print l; done = 1 } { print }'
      fi | gzip > "$dst"
  printf '%s\n' "$dst"
}

if [[ "$TEST_MYSQL" == "true" ]]; then
  REG_SAFE_DIR="${TEST_BACKUP_DIR}/regress_safety_mysql"
  REG_PRE_DIR="${REG_SAFE_DIR}/prerestore"
  mkdir -p "$REG_PRE_DIR"
  export SQLBACKUP_PRERESTORE_DIR="$REG_PRE_DIR"

  # --- per-DB restore
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_SAFE_DIR" --engine=mysql --db "${DB_NAMES[0]}" >/dev/null
  REG_SAFE_TS=$(latest_archive_ts "$REG_SAFE_DIR")
  REG_SRC=$(find "$REG_SAFE_DIR" -maxdepth 1 -type f -name "*_${DB_NAMES[0]}_*_${REG_SAFE_TS}.sql.*" ! -name '*.tmp' | head -n 1)
  craft_failing_archive "$REG_SRC" "$REG_SAFE_TS" "INSERT INTO sqlbackup_no_such_table VALUES (1);" >/dev/null

  mysql_admin "${DB_NAMES[0]}" -e "INSERT INTO settings (k, v) VALUES ('after_backup', 'kept-by-rollback');"
  REG_PRE_FP=$(mysql_compute_hash "${DB_NAMES[0]}")

  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_SAFE_DIR" --engine=mysql --restore --db "${DB_NAMES[0]}" -t "$REG_FAIL_TS" --yes
  if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"rolled back to its pre-restore state"* ]]; then
    pass "MySQL/MariaDB: failing per-DB restore exits ${RUN_RC} and reports the rollback"
  else
    fail "MySQL/MariaDB: failing per-DB restore not rolled back (rc=${RUN_RC}): $(grep -E 'ERROR' <<< "$RUN_OUT" | head -n 3 | tr '\n' ' ')"
  fi
  assert_eq "$REG_PRE_FP" "$(mysql_compute_hash "${DB_NAMES[0]}")" "MySQL/MariaDB: '${DB_NAMES[0]}' is back in its pre-restore state (incl. the row added after the backup)"
  assert_eq "" "$(find "$REG_PRE_DIR" -type f)" "MySQL/MariaDB: safety copy removed after a successful rollback"

  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_SAFE_DIR" --engine=mysql --restore --db "${DB_NAMES[0]}" -t "$REG_SAFE_TS" --yes
  assert_eq "0" "$RUN_RC" "MySQL/MariaDB: regular per-DB restore with safety copy exits 0"
  mysql_verify_db 0
  assert_eq "" "$(find "$REG_PRE_DIR" -type f)" "MySQL/MariaDB: safety copy removed after a successful restore"

  # --- MULTI restore (both databases must be rolled back)
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_SAFE_DIR" --engine=mysql --db "${DB_NAMES[0]},${DB_NAMES[1]}" --onefile >/dev/null
  REG_SRC=$(find "$REG_SAFE_DIR" -maxdepth 1 -type f -name "*_MULTI_*" ! -name "*${REG_FAIL_TS}*" ! -name '*.tmp' | sort | tail -n 1)
  REG_MULTI_TS=$(sed -nE 's/.*_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4})\.sql\.(gz|bz2)$/\1/p' <<< "$REG_SRC")
  craft_failing_archive "$REG_SRC" "$REG_MULTI_TS" "INSERT INTO sqlbackup_no_such_table VALUES (1);" before_grants >/dev/null
  mysql_admin "${DB_NAMES[1]}" -e "INSERT INTO settings (k, v) VALUES ('after_backup', 'kept-by-rollback');"
  REG_PRE_FP0=$(mysql_compute_hash "${DB_NAMES[0]}")
  REG_PRE_FP1=$(mysql_compute_hash "${DB_NAMES[1]}")

  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$REG_SAFE_DIR" --engine=mysql --restore --db "${DB_NAMES[0]},${DB_NAMES[1]}" --onefile -t "$REG_FAIL_TS" --yes
  if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"All affected database(s) were rolled back"* ]]; then
    pass "MySQL/MariaDB: failing MULTI restore exits ${RUN_RC} and rolls back all databases"
  else
    fail "MySQL/MariaDB: failing MULTI restore not rolled back (rc=${RUN_RC}): $(grep -E 'ERROR' <<< "$RUN_OUT" | head -n 3 | tr '\n' ' ')"
  fi
  assert_eq "$REG_PRE_FP0" "$(mysql_compute_hash "${DB_NAMES[0]}")" "MySQL/MariaDB: '${DB_NAMES[0]}' back in pre-restore state after failed MULTI restore"
  assert_eq "$REG_PRE_FP1" "$(mysql_compute_hash "${DB_NAMES[1]}")" "MySQL/MariaDB: '${DB_NAMES[1]}' back in pre-restore state after failed MULTI restore"
  assert_eq "" "$(find "$REG_PRE_DIR" -type f)" "MySQL/MariaDB: no safety copies left behind"
  unset SQLBACKUP_PRERESTORE_DIR
fi

if [[ "$TEST_POSTGRES" == "true" ]]; then
  REG_PGSAFE_DIR="${TEST_BACKUP_DIR}/regress_safety_pg"
  pg_keep_count() {
    pg_admin "psql -At -d postgres -c \"SELECT count(*) FROM pg_database WHERE datname LIKE 'sbkeep\\_%';\""
  }

  # --- per-DB restore
  "$SQLBACKUP_BIN" -d "$REG_PGSAFE_DIR" --engine=postgres --db "${DB_NAMES[0]}" >/dev/null
  REG_PGSAFE_TS=$(latest_archive_ts "$REG_PGSAFE_DIR")
  REG_SRC=$(find "$REG_PGSAFE_DIR" -maxdepth 1 -type f -name "pg*_${DB_NAMES[0]}_*_${REG_PGSAFE_TS}.sql.*" ! -name '*.tmp' | head -n 1)
  craft_failing_archive "$REG_SRC" "$REG_PGSAFE_TS" "SELECT * FROM sqlbackup_no_such_table;" >/dev/null

  pg_admin "psql -v ON_ERROR_STOP=1 -d \"${DB_NAMES[0]}\" -c \"INSERT INTO settings (k, v) VALUES ('after_backup', 'kept-by-rollback');\"" >/dev/null
  REG_PRE_FP=$(pg_compute_hash "${DB_NAMES[0]}")

  run_capture "$SQLBACKUP_BIN" -d "$REG_PGSAFE_DIR" --engine=postgres --restore --db "${DB_NAMES[0]}" -t "$REG_FAIL_TS" --yes
  if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"rolled back to its pre-restore state"* ]]; then
    pass "PostgreSQL: failing per-DB restore exits ${RUN_RC} and reports the rollback"
  else
    fail "PostgreSQL: failing per-DB restore not rolled back (rc=${RUN_RC}): $(grep -E 'ERROR' <<< "$RUN_OUT" | head -n 3 | tr '\n' ' ')"
  fi
  assert_eq "$REG_PRE_FP" "$(pg_compute_hash "${DB_NAMES[0]}")" "PostgreSQL: '${DB_NAMES[0]}' is back in its pre-restore state (incl. the row added after the backup)"
  pg_verify_user_login 0
  assert_eq "0" "$(pg_keep_count)" "PostgreSQL: no renamed-aside database left after rollback"

  run_capture "$SQLBACKUP_BIN" -d "$REG_PGSAFE_DIR" --engine=postgres --restore --db "${DB_NAMES[0]}" -t "$REG_PGSAFE_TS" --yes
  assert_eq "0" "$RUN_RC" "PostgreSQL: regular per-DB restore with rename-aside exits 0"
  pg_verify_db 0
  assert_eq "0" "$(pg_keep_count)" "PostgreSQL: renamed-aside database dropped after a successful restore"

  # --- MULTI restore
  "$SQLBACKUP_BIN" -d "$REG_PGSAFE_DIR" --engine=postgres --db "${DB_NAMES[0]},${DB_NAMES[1]}" --onefile >/dev/null
  REG_SRC=$(find "$REG_PGSAFE_DIR" -maxdepth 1 -type f -name "pg*_MULTI_*" ! -name "*${REG_FAIL_TS}*" ! -name '*.tmp' | sort | tail -n 1)
  REG_MULTI_TS=$(sed -nE 's/.*_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4})\.sql\.(gz|bz2)$/\1/p' <<< "$REG_SRC")
  craft_failing_archive "$REG_SRC" "$REG_MULTI_TS" "SELECT * FROM sqlbackup_no_such_table;" >/dev/null
  pg_admin "psql -v ON_ERROR_STOP=1 -d \"${DB_NAMES[1]}\" -c \"INSERT INTO settings (k, v) VALUES ('after_backup', 'kept-by-rollback');\"" >/dev/null
  REG_PRE_FP0=$(pg_compute_hash "${DB_NAMES[0]}")
  REG_PRE_FP1=$(pg_compute_hash "${DB_NAMES[1]}")

  run_capture "$SQLBACKUP_BIN" -d "$REG_PGSAFE_DIR" --engine=postgres --restore --db "${DB_NAMES[0]},${DB_NAMES[1]}" --onefile -t "$REG_FAIL_TS" --yes
  if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"All affected database(s) were rolled back"* ]]; then
    pass "PostgreSQL: failing MULTI restore exits ${RUN_RC} and rolls back all databases"
  else
    fail "PostgreSQL: failing MULTI restore not rolled back (rc=${RUN_RC}): $(grep -E 'ERROR' <<< "$RUN_OUT" | head -n 3 | tr '\n' ' ')"
  fi
  assert_eq "$REG_PRE_FP0" "$(pg_compute_hash "${DB_NAMES[0]}")" "PostgreSQL: '${DB_NAMES[0]}' back in pre-restore state after failed MULTI restore"
  assert_eq "$REG_PRE_FP1" "$(pg_compute_hash "${DB_NAMES[1]}")" "PostgreSQL: '${DB_NAMES[1]}' back in pre-restore state after failed MULTI restore"
  assert_eq "0" "$(pg_keep_count)" "PostgreSQL: no renamed-aside databases left after MULTI rollback"
fi

# --restore-fast (-rfast): the same restore without the pre-restore safety step
for rf_eng in mysql pg; do
  if [[ "$rf_eng" == "mysql" ]]; then
    [[ "$TEST_MYSQL" == "true" ]] || continue
    RF_ENGINE_ARG=mysql; RF_LABEL="MySQL/MariaDB"; rf_hash() { mysql_compute_hash "$1"; }
  else
    [[ "$TEST_POSTGRES" == "true" ]] || continue
    RF_ENGINE_ARG=postgres; RF_LABEL="PostgreSQL"; rf_hash() { pg_compute_hash "$1"; }
  fi
  RF_DIR="${TEST_BACKUP_DIR}/regress_restore_fast_${rf_eng}"
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$RF_DIR" --engine="$RF_ENGINE_ARG" --db "${DB_NAMES[0]}" >/dev/null
  RF_FP=$(rf_hash "${DB_NAMES[0]}")
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$RF_DIR" --engine="$RF_ENGINE_ARG" -rfast --db "${DB_NAMES[0]}" -n --yes
  assert_eq "0|1" "${RUN_RC}|$(grep -c 'no pre-restore safety step: --restore-fast' <<< "$RUN_OUT" || true)" "${RF_LABEL}: -rfast --dry-run shows that the safety step is skipped"
  odd_sql_rf() { if [[ "$rf_eng" == "mysql" ]]; then mysql_admin "${DB_NAMES[0]}" -e "DELETE FROM settings;"; else pg_sql_db "${DB_NAMES[0]}" "DELETE FROM settings;" >/dev/null; fi; }
  odd_sql_rf
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$RF_DIR" --engine="$RF_ENGINE_ARG" --restore-fast --db "${DB_NAMES[0]}" --yes
  RF_SAFETY=$(grep -cE "Safety copy of current|Keeping current" <<< "$RUN_OUT" || true)
  assert_eq "0|${RF_FP}|0" "${RUN_RC}|$(rf_hash "${DB_NAMES[0]}")|${RF_SAFETY}" "${RF_LABEL}: --restore-fast restores '${DB_NAMES[0]}' without a safety copy $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
  odd_sql_rf
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$RF_DIR" --engine="$RF_ENGINE_ARG" -r --db "${DB_NAMES[0]}" --yes
  RF_SAFETY=$(grep -cE "Safety copy of current|Keeping current" <<< "$RUN_OUT" || true)
  assert_eq "0|${RF_FP}|1" "${RUN_RC}|$(rf_hash "${DB_NAMES[0]}")|${RF_SAFETY}" "${RF_LABEL}: a normal --restore still takes the safety step"
done

# ==============================================================================
# STEP 19: The run lock is shared by all OS users
# ==============================================================================
log_section "19. Run lock shared across OS users"

if [[ -d /run/lock && -w /run/lock ]] && id nobody >/dev/null 2>&1 \
   && su -s /bin/bash nobody -c "test -x $(printf '%q' "$SQLBACKUP_BIN")" 2>/dev/null; then
  NOBODY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sbtest-nobody.XXXXXX")
  chown nobody "$NOBODY_DIR"
  SHARED_LOCK="/run/lock/sqlbackup.lock"
  nobody_expire() {
    su -s /bin/bash nobody -c "$(printf '%q' "$SQLBACKUP_BIN") -d $(printf '%q' "$NOBODY_DIR") --expire 1 --yes"
  }

  # A lock file left by an older version: created by root with mode 0600
  touch "$SHARED_LOCK"
  chmod 0600 "$SHARED_LOCK"
  run_capture nobody_expire
  if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"cannot be opened by user 'nobody'"* ]]; then
    pass "Unreadable legacy lock file: run as 'nobody' warns and falls back instead of failing"
  else
    fail "Run as 'nobody' with a 0600 root lock file failed (rc=${RUN_RC}): $(head -c 300 <<< "$RUN_OUT")"
  fi

  # The next root run makes the lock file usable for everyone
  "$SQLBACKUP_BIN" -d "$NOBODY_DIR" --expire 1 --yes >/dev/null
  assert_eq "644" "$(stat -c '%a' "$SHARED_LOCK")" "Root run repaired the lock file mode to 0644"
  run_capture nobody_expire
  if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" != *"cannot be opened"* ]]; then
    pass "Run as 'nobody' uses the shared lock file (read-only) without warnings"
  else
    fail "Run as 'nobody' could not use the shared lock file (rc=${RUN_RC}): $(head -c 300 <<< "$RUN_OUT")"
  fi

  # Mutual exclusion still works across users
  ( flock -n 9 && sleep 4 ) 9>>"$SHARED_LOCK" &
  LOCK_HOLDER=$!
  sleep 0.5
  assert_fails_with "Run as 'nobody' is blocked while root holds the lock" "Another sqlbackup run (backup/restore/expire) is active" \
    nobody_expire
  wait "$LOCK_HOLDER" || true
else
  log_step "SKIPPED: needs a writable /run/lock and an OS user 'nobody' that can execute ${SQLBACKUP_BIN}"
fi

# ==============================================================================
# STEP 20: Privilege detection: exact privileges, roles, wildcards, columns
# ==============================================================================
if [[ "$TEST_MYSQL" == "true" ]]; then
  log_section "20. Privilege detection: exact names, roles, wildcard and column grants"

  PRIV_DB="${DB_NAMES[2]}"
  PRIV_ARCHIVE_DIR="$NONADMIN_BACKUP_DIR"     # phase 9: per-DB archive of gamma (contains DROP TABLE)
  PRIV_DRY_DIR="${TEST_BACKUP_DIR}/regress_privs"
  PRIV_DB_PRIVS="SELECT, INSERT, UPDATE, DELETE, ALTER, INDEX, LOCK TABLES, SHOW VIEW, TRIGGER, EVENT"

  # (a) CREATE ROUTINE is not CREATE, DROP ROLE is not DROP
  mysql_create_reg_user "$REG_USER_FP"
  if [[ "$REG_IS_MARIADB" == "true" ]]; then
    mysql_grant_reg_user "CREATE ROUTINE ON *.*" "$REG_USER_FP"
  else
    mysql_grant_reg_user "CREATE ROUTINE, DROP ROLE ON *.*" "$REG_USER_FP"
  fi
  mysql_grant_reg_user "${PRIV_DB_PRIVS} ON \`${PRIV_DB}\`.*" "$REG_USER_FP"
  FP_CNF="${TEST_BACKUP_DIR}/fp.my.cnf"
  write_client_cnf "$REG_USER_FP" "$REG_PASSWORD" "$FP_CNF"
  assert_fails_with "'CREATE ROUTINE' does not count as CREATE (restore refused)" "lacks CREATE privilege" \
    "$SQLBACKUP_BIN" --credentials "$FP_CNF" -d "$PRIV_ARCHIVE_DIR" --engine=mysql --restore --dry-run --db "$PRIV_DB" --yes
  run_capture "$SQLBACKUP_BIN" --credentials "$FP_CNF" -d "$PRIV_DRY_DIR" --engine=mysql --dry-run --db "$PRIV_DB"
  if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"--no-create-db"* && "$RUN_OUT" != *"--add-drop-database"* ]]; then
    pass "No global DROP detected for '${REG_USER_FP}' (dump without DROP DATABASE)"
  else
    fail "Global DROP wrongly detected for '${REG_USER_FP}' (rc=${RUN_RC}): $(grep -E 'DRY-RUN.*--databases' <<< "$RUN_OUT" | head -n 1 | cut -c1-200)"
  fi

  # (b) privileges that only come from the (default) role count
  mysql_create_reg_user "$REG_USER_RP"
  mysql_admin -e "CREATE ROLE '${REG_ROLE3}'; GRANT ALL PRIVILEGES ON \`${PRIV_DB}\`.* TO '${REG_ROLE3}'; GRANT '${REG_ROLE3}' TO $(mysql_user_list "$REG_USER_RP");"
  for h in "${TEST_USER_HOSTS[@]}"; do
    if [[ "$REG_IS_MARIADB" == "true" ]]; then
      mysql_admin -e "SET DEFAULT ROLE '${REG_ROLE3}' FOR '${REG_USER_RP}'@'${h}';"
    else
      mysql_admin -e "SET DEFAULT ROLE '${REG_ROLE3}' TO '${REG_USER_RP}'@'${h}';"
    fi
  done
  RP_CNF="${TEST_BACKUP_DIR}/rp.my.cnf"
  write_client_cnf "$REG_USER_RP" "$REG_PASSWORD" "$RP_CNF"
  run_capture "$SQLBACKUP_BIN" --credentials "$RP_CNF" -d "$PRIV_ARCHIVE_DIR" --engine=mysql --restore --dry-run --db "$PRIV_DB" --yes
  assert_eq "0" "$RUN_RC" "Privileges granted through the default role are detected (restore allowed) $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"

  # (c) wildcard database grants count
  PRIV_WC_PATTERN="$(printf '%s' "${PRIV_DB%amma}" | sed 's/_/\\_/g')%"     # sbtest\_..\_g%
  mysql_create_reg_user "$REG_USER_WC"
  mysql_grant_reg_user "ALL PRIVILEGES ON \`${PRIV_WC_PATTERN}\`.*" "$REG_USER_WC"
  WC_CNF="${TEST_BACKUP_DIR}/wc.my.cnf"
  write_client_cnf "$REG_USER_WC" "$REG_PASSWORD" "$WC_CNF"
  run_capture "$SQLBACKUP_BIN" --credentials "$WC_CNF" -d "$PRIV_DRY_DIR" --engine=mysql --dry-run --db "$PRIV_DB"
  if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"--databases"* && "$RUN_OUT" != *"--skip-add-drop-table"* ]]; then
    pass "DROP through the wildcard grant \`${PRIV_WC_PATTERN}\` is detected (dump keeps DROP TABLE)"
  else
    fail "DROP through the wildcard grant \`${PRIV_WC_PATTERN}\` not detected (rc=${RUN_RC})"
  fi

  # (d) a column-level SELECT on mysql.user is not "can read users & grants" (MySQL)
  if [[ "$REG_IS_MARIADB" != "true" ]]; then
    mysql_create_reg_user "$REG_USER_COL"
    mysql_grant_reg_user "SELECT (User, Host) ON mysql.user" "$REG_USER_COL"
    mysql_grant_reg_user "${PRIV_DB_PRIVS} ON \`${PRIV_DB}\`.*" "$REG_USER_COL"
    COL_CNF="${TEST_BACKUP_DIR}/col.my.cnf"
    write_client_cnf "$REG_USER_COL" "$REG_PASSWORD" "$COL_CNF"
    run_capture "$SQLBACKUP_BIN" --credentials "$COL_CNF" -d "$PRIV_DRY_DIR" --engine=mysql --dry-run --db "$PRIV_DB"
    if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"SKIP:  MySQL/MariaDB dump users & grants"* ]]; then
      pass "Column-level SELECT on mysql.user is not treated as 'can read users & grants'"
    else
      fail "Column-level SELECT on mysql.user treated as 'can read users & grants' (rc=${RUN_RC})"
    fi
  fi
fi

# ==============================================================================
# STEP 21: Database names with reserved words, spaces, '-', quotes, $(...)
# ==============================================================================
log_section "21. Unusual database names: archive names, restore, shell safety"

# Join the arguments with commas (for --db / --to-db lists)
odd_csv() { local IFS=','; echo "$*"; }

odd_rows() {   # <mysql|pg> <db> -> "1,2,..."
  if [[ "$1" == "mysql" ]]; then
    mysql_admin -N -B -e "SELECT GROUP_CONCAT(i ORDER BY i) FROM \`${2}\`.t;"
  else
    pg_sql_db "$2" "SELECT string_agg(i::text, ',' ORDER BY i) FROM t;"
  fi
}
odd_sql() {    # <mysql|pg> <db> <sql on table t>
  if [[ "$1" == "mysql" ]]; then
    mysql_admin -e "USE \`${2}\`; $3"
  else
    pg_sql_db "$2" "$3" >/dev/null
  fi
}

ODD_ENGINES=()
[[ "$TEST_MYSQL" == "true" ]] && ODD_ENGINES+=(mysql)
[[ "$TEST_POSTGRES" == "true" ]] && ODD_ENGINES+=(pg)
for odd_eng in "${ODD_ENGINES[@]}"; do
  if [[ "$odd_eng" == "mysql" ]]; then
    ODD_DBS=("${ODD_MYSQL_DBS[@]}"); ODD_ENGINE_ARG=mysql; ODD_LABEL="MySQL/MariaDB"
  else
    ODD_DBS=("${ODD_PG_DBS[@]}"); ODD_ENGINE_ARG=postgres; ODD_LABEL="PostgreSQL"
  fi
  ODD_DIR="${TEST_BACKUP_DIR}/regress_odd_${odd_eng}"
  rm -f "$PWN_MARKER"

  for n in "${ODD_DBS[@]}"; do
    if [[ "$odd_eng" == "mysql" ]]; then
      mysql_admin -e "CREATE DATABASE \`${n}\`;"
    else
      pg_sql_db postgres "CREATE DATABASE $(pg_qident "$n");" >/dev/null
    fi
    odd_sql "$odd_eng" "$n" "CREATE TABLE t (i INT); INSERT INTO t VALUES (1), (2);"
  done

  # per-DB backup of all of them
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$ODD_DIR" --engine="$ODD_ENGINE_ARG" --db "$(odd_csv "${ODD_DBS[@]}")"
  assert_eq "0" "$RUN_RC" "${ODD_LABEL}: per-DB backup of ${#ODD_DBS[@]} unusual database names exits 0 $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR|FAILED' <<< "$RUN_OUT" | head -n 2 | tr '\n' ' ')"
  if [[ -e "$PWN_MARKER" ]]; then
    fail "${ODD_LABEL}: a database name was executed as shell code (${PWN_MARKER} exists)"
  else
    pass "${ODD_LABEL}: no database name was executed as shell code"
  fi

  # every one is found by its exact name and restored
  for n in "${ODD_DBS[@]}"; do
    odd_sql "$odd_eng" "$n" "INSERT INTO t VALUES (99);"
    run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$ODD_DIR" --engine="$ODD_ENGINE_ARG" --restore --db "$n" --yes
    assert_eq "0|1,2" "${RUN_RC}|$(odd_rows "$odd_eng" "$n")" "${ODD_LABEL}: '${n}' restored from its own archive $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
  done

  # an archive of a database named *_FULL_* is not a FULL archive
  ODD_FULL_LIST=$("$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$ODD_DIR" --engine="$ODD_ENGINE_ARG" -l --full 2>&1 || true)
  if [[ "$ODD_FULL_LIST" == *"_FULL_x_"* ]]; then
    fail "${ODD_LABEL}: archive of '${ODD_DBS[0]}' is listed as a FULL archive"
  else
    pass "${ODD_LABEL}: archive of '${ODD_DBS[0]}' is not treated as a FULL archive"
  fi

  # MULTI archive of names containing '-' and spaces
  ODD_PAIR="$(odd_csv "${ODD_DBS[2]}" "${ODD_DBS[1]}")"
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$ODD_DIR" --engine="$ODD_ENGINE_ARG" --db "$ODD_PAIR" --onefile
  assert_eq "0" "$RUN_RC" "${ODD_LABEL}: MULTI backup of '${ODD_DBS[2]}' + '${ODD_DBS[1]}' exits 0"
  odd_sql "$odd_eng" "${ODD_DBS[2]}" "INSERT INTO t VALUES (98);"
  odd_sql "$odd_eng" "${ODD_DBS[1]}" "INSERT INTO t VALUES (97);"
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$ODD_DIR" --engine="$ODD_ENGINE_ARG" --restore --db "$ODD_PAIR" --onefile --yes
  assert_eq "0|1,2|1,2" "${RUN_RC}|$(odd_rows "$odd_eng" "${ODD_DBS[2]}")|$(odd_rows "$odd_eng" "${ODD_DBS[1]}")" \
    "${ODD_LABEL}: MULTI restore of both databases $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"

  # expire by exact (decoded) name
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$ODD_DIR" --engine="$ODD_ENGINE_ARG" --expire 0 --db "${ODD_DBS[1]}" --include-latest --yes >/dev/null
  ODD_LEFT=$("$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$ODD_DIR" --engine="$ODD_ENGINE_ARG" -l 2>&1 | grep -c '\.sql\.' || true)
  ODD_LEFT_MULTI=$("$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$ODD_DIR" --engine="$ODD_ENGINE_ARG" -l --db "${ODD_DBS[1]}" 2>&1 | grep -c '\.sql\.' || true)
  assert_eq "1" "$ODD_LEFT_MULTI" "${ODD_LABEL}: --expire --db '${ODD_DBS[1]}' removed its own archive and kept the MULTI archive it shares"
  if [[ "$ODD_LEFT" -ge "${#ODD_DBS[@]}" ]]; then
    pass "${ODD_LABEL}: archives of the other databases were kept (${ODD_LEFT} left)"
  else
    fail "${ODD_LABEL}: --expire --db '${ODD_DBS[1]}' deleted other archives (${ODD_LEFT} left)"
  fi

  for n in "${ODD_DBS[@]}"; do
    if [[ "$odd_eng" == "mysql" ]]; then
      mysql_admin -e "DROP DATABASE IF EXISTS \`${n}\`;"
    else
      pg_sql_db postgres "DROP DATABASE IF EXISTS $(pg_qident "$n");" >/dev/null
    fi
  done
done

# ==============================================================================
# STEP 22: Retention and --expire age boundaries, newest archive kept
# ==============================================================================
log_section "22. Retention / --expire: exact age, newest archive of a series kept"

RET_DIR="${TEST_BACKUP_DIR}/regress_retention"
mkdir -p "$RET_DIR"
RET_DAYS=$(sed -nE 's/^RETENTION_DAYS_DB=([0-9]+).*/\1/p' "$SQLBACKUP_BIN")
RET_NOW=$(date +%s)
fake_archive() {   # <tag> <name> <ts> <age in minutes>
  local f="${RET_DIR}/${1}_${2}_${SB_HOST}_${3}.sql.gz"
  printf 'SELECT 1;\n' | gzip > "$f"
  touch -d "@$((RET_NOW - $4 * 60))" "$f"
}
RET_TAGS=()
[[ "$TEST_MYSQL" == "true" ]] && RET_TAGS+=(mysql9.9)
[[ "$TEST_POSTGRES" == "true" ]] && RET_TAGS+=(pg9.9)
for tag in "${RET_TAGS[@]}"; do
  fake_archive "$tag" retdb 2000-01-01_0000 $((RET_DAYS * 1440 + 1440 + 60))   # older than N+1 days
  fake_archive "$tag" retdb 2000-01-02_0000 $((RET_DAYS * 1440 + 60))          # just older than N days
  fake_archive "$tag" retdb 2000-01-03_0000 $((RET_DAYS * 1440 - 60))          # just younger than N days
  fake_archive "$tag" retdb 2000-01-04_0000 60                                  # newest
  fake_archive "$tag" retlone 2000-01-01_0000 $((RET_DAYS * 1440 + 10 * 1440)) # only archive of its series
  # MULTI archives: kept only while they hold the newest backup of one of their databases
  fake_archive "$tag" MULTI_retdb-retm 2000-01-01_0000 $((RET_DAYS * 1440 + 1440 + 60))  # only backup of retm -> kept
  fake_archive "$tag" MULTI_retdb 2000-01-02_0000 $((RET_DAYS * 1440 + 60))              # retdb has newer archives -> deleted
  fake_archive "$tag" MULTI_retdb-retx 2000-01-01_0000 $((RET_DAYS * 1440 + 1440 + 60))  # both newer elsewhere -> deleted
  fake_archive "$tag" MULTI_retx 2000-01-04_0000 60                                       # younger than N days -> kept
done
ret_multi_left() {   # sorted "<slug>/<ts>" of the fake MULTI archives still present
  find "$RET_DIR" -maxdepth 1 -name "*_MULTI_*_${SB_HOST}_2000-*" -printf '%f\n' \
    | sed -nE "s/.*_MULTI_(.+)_${SB_HOST}_([0-9-]+_[0-9]{4})\\.sql\\.gz\$/\\1\\/\\2/p" | LC_ALL=C sort -u | paste -sd' ' -
}
# Number of fake (year 2000) archives left in RET_DIR
ret_fake_count() { find "$RET_DIR" -maxdepth 1 -name "*_${SB_HOST}_2000-*" | wc -l; }
ret_planned() {   # dry-run expire -> sorted "<name>/<ts>" of files that would be deleted
  "$SQLBACKUP_BIN" -d "$RET_DIR" --engine="$ENGINE_ARG" -n "$@" 2>&1 | grep -v '_MULTI_' \
    | sed -nE "s/.*rm -f .*_(ret[a-z]+)_${SB_HOST}_([0-9-]+_[0-9]{4})\\.sql\\.gz\$/\\1\\/\\2/p" | sort -u | paste -sd' ' -
}
assert_eq "retdb/2000-01-01_0000 retdb/2000-01-02_0000" "$(ret_planned --expire "$RET_DAYS")" \
  "--expire ${RET_DAYS} selects archives older than ${RET_DAYS}x24h and keeps the only archive of a series"
assert_eq "retdb/2000-01-01_0000 retdb/2000-01-02_0000 retdb/2000-01-03_0000" "$(ret_planned --expire 0)" \
  "--expire 0 keeps the newest archive of every series"
assert_eq "retdb/2000-01-01_0000 retdb/2000-01-02_0000 retdb/2000-01-03_0000 retdb/2000-01-04_0000 retlone/2000-01-01_0000" \
  "$(ret_planned --expire 0 --include-latest)" "--expire 0 --include-latest selects everything"
ret_planned_multi() {   # dry-run expire -> sorted "<slug>/<ts>" of fake MULTI archives that would be deleted
  "$SQLBACKUP_BIN" -d "$RET_DIR" --engine="$ENGINE_ARG" -n "$@" 2>&1 \
    | sed -nE "s/.*rm -f .*_MULTI_(.+)_${SB_HOST}_(2000-[0-9-]+_[0-9]{4})\\.sql\\.gz\$/\\1\\/\\2/p" | LC_ALL=C sort -u | paste -sd' ' -
}
assert_eq "retdb-retx/2000-01-01_0000 retdb/2000-01-02_0000" "$(ret_planned_multi --expire "$RET_DAYS")" \
  "--expire ${RET_DAYS} uses the MULTI rule: deletes old MULTI archives whose databases all have newer backups"
assert_eq "retdb-retx/2000-01-01_0000 retdb/2000-01-02_0000" "$(ret_planned_multi --expire 0)" \
  "--expire 0 keeps a MULTI archive holding the newest backup of a database (retm, retx)"
assert_eq "retdb-retm/2000-01-01_0000 retdb-retx/2000-01-01_0000 retdb/2000-01-02_0000 retx/2000-01-04_0000" "$(ret_planned_multi --expire 0 --include-latest)" \
  "--expire 0 --include-latest selects every MULTI archive"

# ad-hoc runs with --db (per-DB and MULTI) never run retention
RET_FAKE_BEFORE=$(ret_fake_count)
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$RET_DIR" --engine="$ENGINE_ARG" --db "${DB_NAMES[0]},${DB_NAMES[1]}" >/dev/null
assert_eq "$RET_FAKE_BEFORE" "$(ret_fake_count)" "A per-DB backup with --db a,b runs no retention"
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$RET_DIR" --engine="$ENGINE_ARG" --db "${DB_NAMES[0]},${DB_NAMES[1]}" --onefile >/dev/null
assert_eq "$RET_FAKE_BEFORE" "$(ret_fake_count)" "A MULTI backup with --db a,b --onefile runs no retention"

# automatic retention of a complete backup run (RETENTION_DAYS_DB=${RET_DAYS})
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$RET_DIR" --engine="$ENGINE_ARG"
assert_eq "0" "$RUN_RC" "Complete backup run with retention exits 0 $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR|FAILED' <<< "$RUN_OUT" | head -n 2 | tr '\n' ' ')"
RET_LEFT=$(find "$RET_DIR" -maxdepth 1 -name "*_${SB_HOST}_*" ! -name '*_MULTI_*' -printf '%f\n' \
  | sed -nE "s/.*_(ret[a-z]+)_${SB_HOST}_([0-9-]+_[0-9]{4})\\.sql\\.gz\$/\\1\\/\\2/p" | sort -u | paste -sd' ' -)
assert_eq "retdb/2000-01-03_0000 retdb/2000-01-04_0000 retlone/2000-01-01_0000" "$RET_LEFT" \
  "Retention deleted exactly the archives older than ${RET_DAYS}x24h, except the only archive of a series"
assert_eq "retdb-retm/2000-01-01_0000 retx/2000-01-04_0000" "$(ret_multi_left)" \
  "Retention of a run over all databases prunes old MULTI archives, except one holding the newest backup of a database"

# --full keeps its own retention and only expires FULL archives
for tag in "${RET_TAGS[@]}"; do
  fake_archive "$tag" FULL 2000-01-01_0000 $((RET_DAYS * 1440 + 10 * 1440))
  fake_archive "$tag" FULL 2000-01-02_0000 $((RET_DAYS * 1440 + 10 * 1440 - 60))
done
RET_NONFULL_BEFORE=$(find "$RET_DIR" -maxdepth 1 -name "*_${SB_HOST}_2000-*" ! -name '*_FULL_*' | wc -l)
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$RET_DIR" --engine="$ENGINE_ARG" --full
RET_FULL_OLD=$(find "$RET_DIR" -maxdepth 1 -name "*_FULL_${SB_HOST}_2000-*" | wc -l)
assert_eq "0|0|${RET_NONFULL_BEFORE}" "${RUN_RC}|${RET_FULL_OLD}|$(find "$RET_DIR" -maxdepth 1 -name "*_${SB_HOST}_2000-*" ! -name '*_FULL_*' | wc -l)" \
  "--full retention deletes old FULL archives only (per-DB and MULTI archives untouched)"

# ==============================================================================
# STEP 23: Option values, dump priority, several hosts, long MULTI names
#          and marked sets made incomplete by --expire
# ==============================================================================
log_section "23. Option values, dump priority, shared hosts, long MULTI names, incomplete sets"

# --- option given without its value
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" --engine="$ENGINE_ARG" -l -d
assert_eq "2|1" "${RUN_RC}|$(grep -c 'requires a value' <<< "$RUN_OUT" || true)" "'-d' given last without a value is a usage error with a message"
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --db --restore --yes
assert_eq "2|1" "${RUN_RC}|$(grep -c 'requires a value' <<< "$RUN_OUT" || true)" "'--db --restore' is not taken as a database named '--restore'"

# --- the dump tools run at low priority, not only the compressor
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --db "${DB_NAMES[0]}" -n
RUN_OUT=$(sed 's/\\ / /g' <<< "$RUN_OUT")   # su -c display strings are %q-quoted
DUMP_LINES=$(grep -F '[DRY-RUN]' <<< "$RUN_OUT" | grep -E '(mysqldump|mariadb-dump|pg_dump) ' || true)
if [[ -n "$DUMP_LINES" ]] && ! grep -vqE 'nice -n 10 ([a-z]+ -c2 -n7 )?(mysqldump|mariadb-dump|pg_dump) ' <<< "$DUMP_LINES"; then
  pass "Every dump command runs under nice/ionice"
else
  fail "A dump command runs at normal priority: $(grep -vE 'nice -n 10 ([a-z]+ -c2 -n7 )?(mysqldump|mariadb-dump|pg_dump) ' <<< "$DUMP_LINES" | head -n 1)"
fi

# --- several hosts sharing one backup directory
HOST_DIR="${TEST_BACKUP_DIR}/regress_hosts"
mkdir -p "$HOST_DIR"
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$HOST_DIR" --engine="$ENGINE_ARG" >/dev/null
HOST_TS=$(latest_archive_ts "$HOST_DIR")
host_copy() {   # <src dir> <dst dir> <new host> <new ts> [age in days]: copy this host's set at HOST_TS
  local f b nb
  for f in "$1"/*"_${SB_HOST}_${HOST_TS}".sql.gz "$1"/*"_${SB_HOST}_${HOST_TS}".sql.bz2 "$1"/.complete_*"_${HOST_TS}"; do
    [[ -e "$f" ]] || continue
    b="${f##*/}"; nb="${b/_${SB_HOST}_${HOST_TS}/_${3}_${4}}"
    # markers in the format of older versions (no host in the name, host= line inside)
    [[ "$b" =~ ^\.complete_(mysql|pg)_ ]] && nb=".complete_${BASH_REMATCH[1]}_${4}"
    cp -p "$f" "$2/$nb"
    [[ "$b" == .complete_* ]] && sed -i "s/^host=.*/host=${3}/" "$2/$nb"
    [[ -n "${5:-}" ]] && touch -d "@$(( $(date +%s) - $5 * 86400 - 3600 ))" "$2/$nb"
  done
  return 0
}
host_copy "$HOST_DIR" "$HOST_DIR" sbother 2099-12-31_2359
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$HOST_DIR" --engine="$ENGINE_ARG" --restore --dry-run --yes
assert_eq "$HOST_TS" "$(plan_ts "$RUN_OUT")" "Plain --restore uses this host's newest set, not a newer set of another host"
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$HOST_DIR" --engine="$ENGINE_ARG" --restore --dry-run --yes --from-host sbother
if [[ "$(plan_ts "$RUN_OUT")" == "2099-12-31_2359" && "$RUN_OUT" != *"_${SB_HOST}_${HOST_TS}"* ]]; then
  pass "--restore --from-host sbother restores only that host's archives"
else
  fail "--restore --from-host sbother: plan ts '$(plan_ts "$RUN_OUT")' (rc=${RUN_RC})"
fi
# retention of this host's backup run leaves another host's old archives alone
RETAIN_DAYS=$(sed -nE 's/^RETENTION_DAYS_DB=([0-9]+).*/\1/p' "$SQLBACKUP_BIN")
host_copy "$HOST_DIR" "$HOST_DIR" sbold 2000-01-01_0000 $((RETAIN_DAYS + 5))
host_copy "$HOST_DIR" "$HOST_DIR" sbold 2000-01-02_0000 $((RETAIN_DAYS + 4))
HOST_OLD_BEFORE=$(find "$HOST_DIR" -maxdepth 1 -name '*_sbold_*' | wc -l)
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$HOST_DIR" --engine="$ENGINE_ARG" >/dev/null
assert_eq "$HOST_OLD_BEFORE" "$(find "$HOST_DIR" -maxdepth 1 -name '*_sbold_*' | wc -l)" "Retention of this host's backup run kept the old archives of another host"
# --expire works on one host (this one by default, else --from-host)
HOST_EXP=$("$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$HOST_DIR" --engine="$ENGINE_ARG" --expire 0 --include-latest -n 2>&1 | grep 'rm -f' || true)
if [[ -n "$HOST_EXP" && "$HOST_EXP" != *"_sbold_"* && "$HOST_EXP" != *"_sbother_"* ]]; then
  pass "--expire without --from-host only selects this host's archives"
else
  fail "--expire selected other hosts' archives or nothing: $(head -n 1 <<< "$HOST_EXP")"
fi
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$HOST_DIR" --engine="$ENGINE_ARG" --expire 0 --include-latest --from-host sbold --yes >/dev/null
assert_eq "0|$(find "$HOST_DIR" -maxdepth 1 -name '*_sbother_*.sql.*' | wc -l)" \
  "$(find "$HOST_DIR" -maxdepth 1 -name '*_sbold_*.sql.*' | wc -l)|$(find "$HOST_DIR" -maxdepth 1 -name '*_sbother_*.sql.*' | wc -l)" \
  "--expire --from-host sbold deleted only that host's archives"
# a directory with sets of two other hosts only: refuse instead of guessing; one other host: use it
HOST_DIR2="${TEST_BACKUP_DIR}/regress_hosts2"
mkdir -p "$HOST_DIR2"
host_copy "$HOST_DIR" "$HOST_DIR2" sbone 2001-01-01_0000
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$HOST_DIR2" --engine="$ENGINE_ARG" --restore --dry-run --yes
assert_eq "0|2001-01-01_0000" "${RUN_RC}|$(plan_ts "$RUN_OUT")" "Restore on a new machine uses the only host found in the directory"
host_copy "$HOST_DIR" "$HOST_DIR2" sbtwo 2002-01-01_0000
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$HOST_DIR2" --engine="$ENGINE_ARG" --restore --dry-run --yes
assert_eq "2|1" "${RUN_RC}|$(grep -c 'Choose one with --from-host' <<< "$RUN_OUT" || true)" "Restore refuses to guess between two other hosts"

# --- MULTI archive whose name would exceed 255 bytes
for long_eng in "${ODD_ENGINES[@]}"; do
  if [[ "$long_eng" == "mysql" ]]; then LONG_ENGINE_ARG=mysql; LONG_LABEL="MySQL/MariaDB"; else LONG_ENGINE_ARG=postgres; LONG_LABEL="PostgreSQL"; fi
  LONG_DIR="${TEST_BACKUP_DIR}/regress_long_${long_eng}"
  for n in "${LONG_DBS[@]}"; do
    if [[ "$long_eng" == "mysql" ]]; then
      mysql_admin -e "CREATE DATABASE \`${n}\`;"
    else
      pg_sql_db postgres "CREATE DATABASE $(pg_qident "$n");" >/dev/null
    fi
    odd_sql "$long_eng" "$n" "CREATE TABLE t (i INT); INSERT INTO t VALUES (1), (2);"
  done
  LONG_CSV=$(odd_csv "${LONG_DBS[@]}")
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$LONG_DIR" --engine="$LONG_ENGINE_ARG" --db "$LONG_CSV" --onefile
  LONG_FILE=$(find "$LONG_DIR" -maxdepth 1 -name '*_MULTI_*.sql.*' -printf '%f\n' | head -n 1)
  if [[ "$RUN_RC" -eq 0 && -n "$LONG_FILE" && ${#LONG_FILE} -le 255 ]]; then
    pass "${LONG_LABEL}: MULTI backup of 4 long names writes ${LONG_FILE}"
  else
    fail "${LONG_LABEL}: MULTI backup of 4 long names failed (rc=${RUN_RC}): $(grep -E 'ERROR|FAILED' <<< "$RUN_OUT" | head -n 1)"
  fi
  LONG_LISTED=$("$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$LONG_DIR" --engine="$LONG_ENGINE_ARG" -l --db "${LONG_DBS[2]}" 2>&1 | grep -c '_MULTI_' || true)
  assert_eq "1" "$LONG_LISTED" "${LONG_LABEL}: -l --db <one of them> finds the MULTI archive"
  for n in "${LONG_DBS[@]}"; do odd_sql "$long_eng" "$n" "INSERT INTO t VALUES (99);"; done
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$LONG_DIR" --engine="$LONG_ENGINE_ARG" --restore --onefile --db "$LONG_CSV" --yes
  LONG_ROWS=""
  for n in "${LONG_DBS[@]}"; do LONG_ROWS+="|$(odd_rows "$long_eng" "$n")"; done
  assert_eq "0|1,2|1,2|1,2|1,2" "${RUN_RC}${LONG_ROWS}" "${LONG_LABEL}: MULTI restore of the 4 databases $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
  LONG_EXP=$("$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$LONG_DIR" --engine="$LONG_ENGINE_ARG" --expire 0 --db "$LONG_CSV" --include-latest -n 2>&1 | grep -c 'rm -f .*_MULTI_' || true)
  assert_eq "1" "$LONG_EXP" "${LONG_LABEL}: --expire --db <all 4> selects the MULTI archive"
  for n in "${LONG_DBS[@]}"; do
    if [[ "$long_eng" == "mysql" ]]; then
      mysql_admin -e "DROP DATABASE IF EXISTS \`${n}\`;"
    else
      pg_sql_db postgres "DROP DATABASE IF EXISTS $(pg_qident "$n");" >/dev/null
    fi
  done
done

# --- incomplete marked set: "--expire --db x" removes x from a complete set
MRK_DIR="${TEST_BACKUP_DIR}/regress_marker"
mkdir -p "$MRK_DIR"
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$MRK_DIR" --engine="$ENGINE_ARG" >/dev/null
MRK_TS=$(latest_archive_ts "$MRK_DIR")
MRK_OLD="2000-01-01_0000"
for f in "$MRK_DIR"/*"_${MRK_TS}".sql.gz "$MRK_DIR"/*"_${MRK_TS}".sql.bz2 "$MRK_DIR"/.complete_*"_${MRK_TS}"; do
  [[ -e "$f" ]] && mv "$f" "${f/${MRK_TS}/${MRK_OLD}}"
done
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$MRK_DIR" --engine="$ENGINE_ARG" --db "${DB_NAMES[0]}" >/dev/null
"$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$MRK_DIR" --engine="$ENGINE_ARG" --expire 0 --db "${DB_NAMES[0]}" --yes >/dev/null
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$MRK_DIR" --engine="$ENGINE_ARG" --restore --dry-run --yes
if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"no longer complete"* && -z "$(plan_ts "$RUN_OUT")" ]]; then
  pass "Plain --restore does not use a marked set that lost '${DB_NAMES[0]}' to --expire"
else
  fail "Plain --restore used the incomplete set (rc=${RUN_RC}, plan ts '$(plan_ts "$RUN_OUT")')"
fi
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$MRK_DIR" --engine="$ENGINE_ARG" --restore --dry-run --yes --db "${DB_NAMES[1]}"
assert_eq "$MRK_OLD" "$(plan_ts "$RUN_OUT")" "--restore --db ${DB_NAMES[1]} still finds its archive in that set"
# markers written by older versions (database count only) are checked as well
for f in "$MRK_DIR"/.complete_*"_${MRK_OLD}"; do
  sed -i -e '/^db=/d' -e '/^grants=/d' "$f"
  mrk_legacy=$(sed -E "s/_${SB_HOST}_${MRK_OLD}\$/_${MRK_OLD}/" <<< "$f")
  [[ "$mrk_legacy" == "$f" ]] || mv "$f" "$mrk_legacy"
done
run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$MRK_DIR" --engine="$ENGINE_ARG" --restore --dry-run --yes
assert_eq "1|" "$([[ $RUN_RC -ne 0 ]] && echo 1 || echo 0)|$(plan_ts "$RUN_OUT")" "An older-format marker of an incomplete set is not used either"

# ==============================================================================
# STEP 24: --clone (backup + restore under a new name) and --restore --to-db
# ==============================================================================
log_section "24. --clone and --restore --to-db (copy a database under a new name)"

assert_fails_with "-c is the short form of --clone" "requires --to-db" \
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" -c --db "${DB_NAMES[1]}" --yes
assert_fails_with "the old --credentials-file option is gone" "Unknown option: --credentials-file" \
  "$SQLBACKUP_BIN" --credentials-file "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" -l
assert_fails_with "-e (--expire) needs a value" "option -e requires a value" \
  "$SQLBACKUP_BIN" -d "$TEST_BACKUP_DIR" -e
assert_fails_with "two different modes in one call are refused" "select different modes" \
  "$SQLBACKUP_BIN" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --restore --db "${DB_NAMES[0]}" --expire 7 --yes
assert_fails_with "--include-latest without --expire is refused" "only valid with --expire" \
  "$SQLBACKUP_BIN" -d "$TEST_BACKUP_DIR" -l --include-latest
assert_fails_with "--onefile with -l is refused" "--onefile is only valid" \
  "$SQLBACKUP_BIN" -d "$TEST_BACKUP_DIR" -l -1
assert_fails_with "--clone without --to-db is a usage error" "requires --to-db" \
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --clone --db "${DB_NAMES[1]}" --yes
assert_fails_with "--to-db equal to the source is a usage error" "every source and target name must be different" \
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --clone --db "${DB_NAMES[1]}" --to-db "${DB_NAMES[1]}" --yes
assert_fails_with "--to-db naming another source is a usage error" "every source and target name must be different" \
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --clone --onefile --db "${DB_NAMES[0]},${DB_NAMES[1]}" --to-db "x_${RUN_ID},${DB_NAMES[0]}" --yes
assert_fails_with "--to-db with fewer names than --db is a usage error" "matched by position" \
  "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$TEST_BACKUP_DIR" --engine="$ENGINE_ARG" --clone --onefile --db "${DB_NAMES[0]},${DB_NAMES[1]}" --to-db "x_${RUN_ID}" --yes

clone_hash() {   # <mysql|pg> <db>
  if [[ "$1" == "mysql" ]]; then mysql_compute_hash "$2"; else
    {
      pg_sql_db "$2" "SELECT id, code, qty FROM items ORDER BY id;"
      pg_sql_db "$2" "SELECT id, tag, payload FROM events ORDER BY id;"
      pg_sql_db "$2" "SELECT k, v FROM settings ORDER BY k;"
    } | sha256sum | awk '{print $1}'
  fi
}
clone_exists() {   # <mysql|pg> <db> -> 1/0
  if [[ "$1" == "mysql" ]]; then
    mysql_admin -N -B -e "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '${2//\'/\'\'}';"
  else
    pg_sql_db postgres "SELECT count(*) FROM pg_database WHERE datname = '${2//\'/\'\'}';"
  fi
}

CLONE_ENGINES=()
[[ "$TEST_MYSQL" == "true" ]] && CLONE_ENGINES+=(mysql)
[[ "$TEST_POSTGRES" == "true" ]] && CLONE_ENGINES+=(pg)
for cl_eng in "${CLONE_ENGINES[@]}"; do
  if [[ "$cl_eng" == "mysql" ]]; then CL_ENGINE_ARG=mysql; CL_LABEL="MySQL/MariaDB"; else CL_ENGINE_ARG=postgres; CL_LABEL="PostgreSQL"; fi
  CL_DIR="${TEST_BACKUP_DIR}/regress_clone_${cl_eng}"
  CL_SRC="${DB_NAMES[1]}"
  CL_SRC_HASH=$(clone_hash "$cl_eng" "$CL_SRC")

  # dry-run: nothing is created
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$CL_DIR" --engine="$CL_ENGINE_ARG" --clone --db "$CL_SRC" --to-db "${CLONE_DBS[0]}" -n
  assert_eq "0|0|0" "${RUN_RC}|$(clone_exists "$cl_eng" "${CLONE_DBS[0]}")|$(find "$CL_DIR" -maxdepth 1 -name '*.sql.*' 2>/dev/null | wc -l)" \
    "${CL_LABEL}: --clone --dry-run creates neither an archive nor the target database"

  # clone into a new database
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$CL_DIR" --engine="$CL_ENGINE_ARG" --clone --db "$CL_SRC" --to-db "${CLONE_DBS[0]}" --yes
  assert_eq "0|${CL_SRC_HASH}" "${RUN_RC}|$(clone_hash "$cl_eng" "${CLONE_DBS[0]}")" \
    "${CL_LABEL}: --clone copies '${CL_SRC}' to '${CLONE_DBS[0]}' $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
  assert_eq "$CL_SRC_HASH" "$(clone_hash "$cl_eng" "$CL_SRC")" "${CL_LABEL}: the source '${CL_SRC}' is unchanged"

  # clone again over the (changed) existing target
  odd_sql "$cl_eng" "${CLONE_DBS[0]}" "DELETE FROM settings;"
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$CL_DIR" --engine="$CL_ENGINE_ARG" --clone --db "$CL_SRC" --to-db "${CLONE_DBS[0]}" --yes
  assert_eq "0|${CL_SRC_HASH}" "${RUN_RC}|$(clone_hash "$cl_eng" "${CLONE_DBS[0]}")" "${CL_LABEL}: --clone replaces an existing target database"

  # --clone-fast (-cfast): the same without the pre-restore safety step
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$CL_DIR" --engine="$CL_ENGINE_ARG" -cfast --db "$CL_SRC" --to-db "${CLONE_DBS[0]}" -n
  assert_eq "0|1" "${RUN_RC}|$(grep -c -- '--restore-fast --db' <<< "$RUN_OUT" || true)" "${CL_LABEL}: -cfast --dry-run describes a restore without the safety step"
  odd_sql "$cl_eng" "${CLONE_DBS[0]}" "DELETE FROM settings;"
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$CL_DIR" --engine="$CL_ENGINE_ARG" --clone-fast --db "$CL_SRC" --to-db "${CLONE_DBS[0]}" --yes
  CL_SAFETY=$(grep -cE "Safety copy of current|Keeping current" <<< "$RUN_OUT" || true)
  assert_eq "0|${CL_SRC_HASH}|0" "${RUN_RC}|$(clone_hash "$cl_eng" "${CLONE_DBS[0]}")|${CL_SAFETY}" \
    "${CL_LABEL}: --clone-fast replaces the existing target without a safety copy $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"

  # --restore --to-db from the latest archive, into a name with a space and a dash
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$CL_DIR" --engine="$CL_ENGINE_ARG" --restore --db "$CL_SRC" --to-db "${CLONE_DBS[1]}" --yes
  assert_eq "0|${CL_SRC_HASH}" "${RUN_RC}|$(clone_hash "$cl_eng" "${CLONE_DBS[1]}")" \
    "${CL_LABEL}: --restore --db '${CL_SRC}' --to-db '${CLONE_DBS[1]}' $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
  assert_eq "$CL_SRC_HASH" "$(clone_hash "$cl_eng" "$CL_SRC")" "${CL_LABEL}: the source is still unchanged after --to-db restores"

  # --onefile: two databases into one MULTI archive, restored under two new names (by position)
  CL_A_HASH=$(clone_hash "$cl_eng" "${DB_NAMES[0]}")
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$CL_DIR" --engine="$CL_ENGINE_ARG" -c -1 \
    --db "${DB_NAMES[0]},${CL_SRC}" --to-db "${CLONE_DBS[2]},${CLONE_DBS[3]}" --yes
  assert_eq "0|${CL_A_HASH}|${CL_SRC_HASH}" "${RUN_RC}|$(clone_hash "$cl_eng" "${CLONE_DBS[2]}")|$(clone_hash "$cl_eng" "${CLONE_DBS[3]}")" \
    "${CL_LABEL}: --clone --onefile copies alpha,beta to their new names in order $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
  assert_eq "1" "$(find "$CL_DIR" -maxdepth 1 -name '*_MULTI_*' | wc -l)" "${CL_LABEL}: --clone --onefile wrote one MULTI archive"
  # restore the same MULTI archive again with the --db order reversed: the mapping follows --db
  odd_sql "$cl_eng" "${CLONE_DBS[2]}" "DELETE FROM settings;"
  run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$CL_DIR" --engine="$CL_ENGINE_ARG" -r -1 \
    --db "${CL_SRC},${DB_NAMES[0]}" --to-db "${CLONE_DBS[3]},${CLONE_DBS[2]}" --yes
  assert_eq "0|${CL_A_HASH}|${CL_SRC_HASH}" "${RUN_RC}|$(clone_hash "$cl_eng" "${CLONE_DBS[2]}")|$(clone_hash "$cl_eng" "${CLONE_DBS[3]}")" \
    "${CL_LABEL}: --restore --onefile --to-db maps names by position, independent of the archive's order"
  assert_eq "${CL_A_HASH}|${CL_SRC_HASH}" "$(clone_hash "$cl_eng" "${DB_NAMES[0]}")|$(clone_hash "$cl_eng" "$CL_SRC")" "${CL_LABEL}: the MULTI sources are unchanged"

  # --grants: the accounts of the source get the same rights on the target (created if missing)
  if [[ "$cl_eng" == "mysql" ]]; then
    run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$CL_DIR" --engine=mysql --clone --db "$CL_SRC" --to-db "${CLONE_DBS[4]}" --grants --yes
    CL_GR_TS=$(latest_archive_ts "$CL_DIR")
    CL_GR_ROWS=$(mysql_as_user "${DB_USERS[1]}" "${DB_PASSWORDS[1]}" -N -B -e "SELECT COUNT(*) > 0 FROM \`${CLONE_DBS[4]}\`.items;" 2>&1 || true)
    assert_eq "0|1" "${RUN_RC}|${CL_GR_ROWS}" "MySQL/MariaDB: --clone --grants gives '${DB_USERS[1]}' access to '${CLONE_DBS[4]}' $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
    # account missing: created from the archive (same password), rights only on the target
    mysql_admin -e "DROP USER IF EXISTS $(mysql_user_list "${DB_USERS[1]}");"
    run_capture "$SQLBACKUP_BIN" --credentials "$MYSQL_ADMIN_CNF" -d "$CL_DIR" --engine=mysql -r --db "$CL_SRC" --to-db "${CLONE_DBS[4]}" -g -t "$CL_GR_TS" -y
    CL_GR_ROWS=$(mysql_as_user "${DB_USERS[1]}" "${DB_PASSWORDS[1]}" -N -B -e "SELECT COUNT(*) > 0 FROM \`${CLONE_DBS[4]}\`.items;" 2>&1 || true)
    assert_eq "0|1" "${RUN_RC}|${CL_GR_ROWS}" "MySQL/MariaDB: --restore --to-db --grants recreated the missing '${DB_USERS[1]}' (same password) with access to '${CLONE_DBS[4]}' $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
    CL_GR_SRC=$(mysql_admin -N -B -e "SHOW GRANTS FOR '${DB_USERS[1]}'@'${TEST_LOGIN_HOST}';" | grep -cF "${CL_SRC}" || true)
    assert_eq "0" "$CL_GR_SRC" "MySQL/MariaDB: the recreated account got no rights on the source '${CL_SRC}'"
  else
    run_capture "$SQLBACKUP_BIN" -d "$CL_DIR" --engine=postgres --clone --db "$CL_SRC" --to-db "${CLONE_DBS[4]}" --grants --yes
    CL_GR_OWNER=$(pg_sql_db "${CLONE_DBS[4]}" "SELECT pg_get_userbyid(d.datdba) || '|' || t.tableowner FROM pg_database d, pg_tables t WHERE d.datname = current_database() AND t.tablename = 'items';")
    assert_eq "0|${DB_USERS[1]}|${DB_USERS[1]}" "${RUN_RC}|${CL_GR_OWNER}" "PostgreSQL: --clone --grants keeps database and table owner '${DB_USERS[1]}' on '${CLONE_DBS[4]}'"
  fi

  # no global DROP: the target is emptied table by table instead of DROP DATABASE (MySQL/MariaDB)
  if [[ "$cl_eng" == "mysql" ]]; then
    mysql_admin -e "CREATE DATABASE \`${CLONE_DBS[5]}\`; CREATE TABLE \`${CLONE_DBS[5]}\`.junk (i INT);"
    mysql_create_reg_user "$REG_USER_TBL"
    mysql_grant_reg_user "SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, ALTER, INDEX, REFERENCES, CREATE VIEW, SHOW VIEW, TRIGGER, LOCK TABLES, CREATE ROUTINE, ALTER ROUTINE ON \`${CLONE_DBS[5]}\`.*" "$REG_USER_TBL"
    mysql_create_reg_user "$REG_USER_NOTBL"
    mysql_grant_reg_user "SELECT, INSERT, UPDATE, DELETE, CREATE, ALTER, INDEX, SHOW VIEW, TRIGGER, LOCK TABLES ON \`${CLONE_DBS[5]}\`.*" "$REG_USER_NOTBL"
    CL_TBL_CNF="${TEST_BACKUP_DIR}/tbl.my.cnf"; CL_NOTBL_CNF="${TEST_BACKUP_DIR}/notbl.my.cnf"
    write_client_cnf "$REG_USER_TBL" "$REG_PASSWORD" "$CL_TBL_CNF"
    write_client_cnf "$REG_USER_NOTBL" "$REG_PASSWORD" "$CL_NOTBL_CNF"
    # (the view belongs to the restoring user: MySQL 8 lets no one without SYSTEM_USER drop
    #  objects whose DEFINER is an admin account)
    "$MYSQL_CLI" --defaults-file="$CL_TBL_CNF" -e "CREATE VIEW \`${CLONE_DBS[5]}\`.vjunk AS SELECT i FROM \`${CLONE_DBS[5]}\`.junk;"
    CL_ADMIN_TS=$(latest_archive_ts "$CL_DIR")
    run_capture "$SQLBACKUP_BIN" --credentials "$CL_NOTBL_CNF" -d "$CL_DIR" --engine=mysql --restore --db "$CL_SRC" --to-db "${CLONE_DBS[5]}" -t "$CL_ADMIN_TS" --yes
    if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"lacks DROP privilege on"* && "$(mysql_admin -N -B -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='${CLONE_DBS[5]}';")" == "2" ]]; then
      pass "MySQL/MariaDB: restore into '${CLONE_DBS[5]}' by a user without DROP on its tables is refused before anything changes"
    else
      fail "MySQL/MariaDB: user without DROP was not refused (rc=${RUN_RC}): $(grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
    fi
    run_capture "$SQLBACKUP_BIN" --credentials "$CL_TBL_CNF" -d "$CL_DIR" --engine=mysql --restore --db "$CL_SRC" --to-db "${CLONE_DBS[5]}" -t "$CL_ADMIN_TS" --yes
    CL_LEFT=$(mysql_admin -N -B -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='${CLONE_DBS[5]}' AND TABLE_NAME IN ('junk', 'vjunk');")
    assert_eq "0|${CL_SRC_HASH}|0" "${RUN_RC}|$(clone_hash mysql "${CLONE_DBS[5]}")|${CL_LEFT}" \
      "MySQL/MariaDB: user without global DROP restores an admin archive (with DROP DATABASE) by emptying the target table by table $( [[ $RUN_RC -ne 0 ]] && grep -E 'ERROR' <<< "$RUN_OUT" | head -n 1)"
  fi

  for n in "${CLONE_DBS[@]}"; do
    if [[ "$cl_eng" == "mysql" ]]; then
      mysql_admin -e "DROP DATABASE IF EXISTS \`${n}\`;"
    else
      pg_sql_db postgres "DROP DATABASE IF EXISTS $(pg_qident "$n");" >/dev/null
    fi
  done
done

log_section "ALL INTEGRATION TESTS PASSED (${PASS_COUNT} assertions verified)"
