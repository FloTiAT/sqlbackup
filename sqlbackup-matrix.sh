#!/usr/bin/env bash
# ==============================================================================
# sqlbackup-matrix.sh - run sqlbackup-test.sh against several database server
# versions, each in its own throwaway container (podman or docker).
#
# Each target gets a fresh container with this directory mounted read-only at
# /admin, the client tools the suite needs, and an unattended run of
# sqlbackup-test.sh. Containers are removed afterwards; the host's own database
# servers are never touched.
#
# Usage: ./sqlbackup-matrix.sh [-j N] [-l LOGDIR] [-k] [TARGET ...]
# Exit code: 0 if every target passed, 1 otherwise, 2 on usage errors.
# SPDX-License-Identifier: MIT-0
# ==============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_TARGETS=(mysql:8.0.16 mysql:8.0 mysql:8.4 mysql:9.7 mariadb:10.11 mariadb:11.4 mariadb:12.3 mysql-tcp:8.4 mariadb-tcp:11.4 mysql-strict:8.4 mysql:8.4@mariadb:11.4 mariadb:11.4@mysql:8.4 postgres:10.23-bullseye postgres:16 postgres:19 both)

RUNTIME="${SBMATRIX_RUNTIME:-}"          # podman | docker (auto-detected if empty)
REGISTRY="${SBMATRIX_REGISTRY:-docker.io/library}"
BOTH_IMAGE="${SBMATRIX_BOTH_IMAGE:-mariadb:11.4}"   # base image of the combined target
JOBS=4
LOG_DIR=""
KEEP_FAILED=false
READY_TIMEOUT=180                        # seconds to wait for the server(s) to accept connections

# Built-in help (-h)
usage() {
  cat <<EOF
Usage: $0 [-j N] [-l LOGDIR] [-k] [TARGET ...]

Runs sqlbackup-test.sh unattended in one throwaway container per TARGET.

Targets (default: all of them):
  mysql:<tag>       Official MySQL image (Oracle Linux; util-linux etc. installed via microdnf)
  mariadb:<tag>     Official MariaDB image
  mysql-tcp:<tag>, mariadb-tcp:<tag>
                    Same images, but the admin options file connects over TCP to the
                    container's own IP, so the server sees a non-local client host
  mysql-strict:<tag>
                    MySQL with the validate_password component at policy STRONG
                    (as on hardened servers)
  <server>@<client> e.g. mysql:8.4@mariadb:11.4 - server and client tools of different
                    images: the suite runs in a <client> container (its own server not
                    started) against a <server> container on a private network
  postgres:<tag>    Official PostgreSQL image (PostgreSQL-only run)
  both              ${BOTH_IMAGE} + distribution PostgreSQL in ONE container (--engine all)
  Default list: ${DEFAULT_TARGETS[*]}

Options:
  -j N       Run at most N targets in parallel (default: ${JOBS})
  -l LOGDIR  Directory for the per-target logs (default: a new directory under \${TMPDIR:-/tmp})
  -k         Keep the containers of failed targets for inspection (removed otherwise)
  -h         Show this help

Environment:
  SBMATRIX_RUNTIME     podman or docker (default: podman if installed, else docker)
  SBMATRIX_REGISTRY    image registry/namespace (default: docker.io/library)
  SBMATRIX_BOTH_IMAGE  base image for the 'both' target (default: mariadb:11.4)

Needs network access in the containers for the mysql:* (microdnf) and 'both' (apt-get) targets.
EOF
}

while getopts ":j:l:kh" opt; do
  case "$opt" in
    j) JOBS="$OPTARG" ;;
    l) LOG_DIR="$OPTARG" ;;
    k) KEEP_FAILED=true ;;
    h) usage; exit 0 ;;
    :) echo "Error: -${OPTARG} requires a value." >&2; usage >&2; exit 2 ;;
    *) echo "Error: unknown option -${OPTARG}." >&2; usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
TARGETS=("$@")
[[ ${#TARGETS[@]} -eq 0 ]] && TARGETS=("${DEFAULT_TARGETS[@]}")

if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: -j needs a positive integer (got '${JOBS}')." >&2
  exit 2
fi
for t in "${TARGETS[@]}"; do
  case "$t" in
    mysql:?*@mysql:?*|mysql:?*@mariadb:?*|mariadb:?*@mysql:?*|mariadb:?*@mariadb:?*) ;;
    *@*) echo "Error: unknown target '${t}' (cross targets: <mysql|mariadb>:<tag>@<mysql|mariadb>:<tag>)." >&2; exit 2 ;;
    mysql:?*|mariadb:?*|mysql-tcp:?*|mariadb-tcp:?*|mysql-strict:?*|postgres:?*|both) ;;
    *) echo "Error: unknown target '${t}' (expected mysql[-tcp|-strict]:<tag>, mariadb[-tcp]:<tag>, <server>@<client>, postgres:<tag> or both)." >&2; exit 2 ;;
  esac
done

if [[ -z "$RUNTIME" ]]; then
  if command -v podman >/dev/null 2>&1; then RUNTIME=podman
  elif command -v docker >/dev/null 2>&1; then RUNTIME=docker
  else echo "Error: neither podman nor docker found (set SBMATRIX_RUNTIME)." >&2; exit 2
  fi
fi
for f in sqlbackup.sh sqlbackup-test.sh; do
  if [[ ! -x "${SCRIPT_DIR}/${f}" ]]; then
    echo "Error: ${SCRIPT_DIR}/${f} not found or not executable." >&2
    exit 2
  fi
done

if [[ -z "$LOG_DIR" ]]; then
  LOG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sqlbackup-matrix.XXXXXX")
else
  mkdir -p "$LOG_DIR"
fi

RUN_TAG="sbmatrix-$$"

# Container name of a target (unique per matrix run)
container_name() {
  printf '%s-%s' "$RUN_TAG" "$(printf '%s' "$1" | tr -c 'a-zA-Z0-9\n' '-')"
}

# Log file of a target
log_file() {
  printf '%s/%s.log' "$LOG_DIR" "$(printf '%s' "$1" | tr -c 'a-zA-Z0-9.\n' '-')"
}

# Run the container runtime (podman or docker)
rt() { "$RUNTIME" "$@"; }

# Wait until the server(s) in the container accept connections
wait_ready() {
  local n="$1" t="$2" i
  for ((i = 0; i < READY_TIMEOUT / 2; i++)); do
    case "$t" in
      postgres:*) rt exec "$n" su -l postgres -c 'psql -Atc "select 1"' >/dev/null 2>&1 && return 0 ;;
      both)       rt exec "$n" mariadb -e 'select 1' >/dev/null 2>&1 \
                    && rt exec "$n" su -l postgres -c 'psql -Atc "select 1"' >/dev/null 2>&1 && return 0 ;;
      *)          rt exec "$n" bash -c '$(command -v mariadb || command -v mysql) -e "select 1"' >/dev/null 2>&1 && return 0 ;;
    esac
    sleep 2
  done
  return 1
}

install_mysql_image_tools() {   # slim Oracle Linux MySQL image: flock/ionice, hostname, find, /run/lock
  # (images before 8.0.2x are Debian-based and already have these tools)
  rt exec "$1" bash -c '{ ! command -v microdnf >/dev/null \
                          || microdnf install -y util-linux procps-ng hostname findutils >/dev/null 2>&1; } \
                        && command -v flock hostname find >/dev/null \
                        && mkdir -p -m 1777 /run/lock' || { echo "installing flock/hostname/find failed"; return 1; }
}

# <server>@<client>: server container + client-only container on a private network
prepare_cross() {
  local t="$1" n="$2" srv_img="${1%@*}" cli_img="${1#*@}"
  local net="${n}-net" srv="${n}-srv" pw_var=MYSQL_ROOT_PASSWORD
  [[ "$srv_img" == mariadb:* ]] && pw_var=MARIADB_ROOT_PASSWORD
  rt network create "$net" >/dev/null || return 1
  rt run -d --name "$srv" --network "$net" -e "${pw_var}=rootpw" "${REGISTRY}/${srv_img}" >/dev/null || return 1
  rt run -d --name "$n" --network "$net" -v "${SCRIPT_DIR}:/admin:ro,Z" --entrypoint sleep "${REGISTRY}/${cli_img}" infinity >/dev/null || return 1
  if [[ "$cli_img" == mysql:* ]]; then install_mysql_image_tools "$n" || return 1; fi
  local extra=""
  # MariaDB 11.4+ clients verify the server certificate by default; MySQL's is self-signed
  if [[ "$cli_img" == mariadb:* && "$srv_img" == mysql:* ]]; then extra="skip-ssl-verify-server-cert"; fi
  rt exec "$n" bash -c "printf '[client]\nuser=root\npassword=rootpw\nhost=%s\nport=3306\n%s\n' '${srv}' '${extra}' > /root/.my.cnf && chmod 600 /root/.my.cnf" || return 1
  wait_ready "$n" "$cli_img" || { echo "server not ready after ${READY_TIMEOUT}s"; return 1; }
}

# Remove every container / network of a target
remove_target() {
  local n="$1" c
  # One name per call: Podman 4.9 skips the whole "rm -f a b" (exit 0, nothing removed)
  # when one of the names does not exist, and only cross targets have a "-srv" container.
  for c in "$n" "${n}-srv"; do
    rt rm -f "$c" >/dev/null 2>&1
  done
  rt network rm "${n}-net" >/dev/null 2>&1
  return 0
}

# Start and prepare the container for target $1 (output goes to the target's log)
prepare() {
  local t="$1" n="$2" tcp=false
  local vol=(-v "${SCRIPT_DIR}:/admin:ro,Z")
  if [[ "$t" == *@* ]]; then
    prepare_cross "$t" "$n"
    return
  fi
  local strict=false
  if [[ "$t" == *-tcp:* ]]; then
    tcp=true
    t="${t/-tcp:/:}"
  fi
  if [[ "$t" == mysql-strict:* ]]; then
    strict=true
    t="${t/-strict:/:}"
  fi
  case "$t" in
    mysql:*)
      rt run -d --name "$n" -e MYSQL_ROOT_PASSWORD=rootpw "${vol[@]}" "${REGISTRY}/${t}" >/dev/null || return 1
      install_mysql_image_tools "$n" || return 1
      ;;
    mariadb:*)
      rt run -d --name "$n" -e MARIADB_ROOT_PASSWORD=rootpw "${vol[@]}" "${REGISTRY}/${t}" >/dev/null || return 1
      ;;
    postgres:*)
      rt run -d --name "$n" -e POSTGRES_PASSWORD=pgpw "${vol[@]}" "${REGISTRY}/${t}" >/dev/null || return 1
      ;;
    both)
      rt run -d --name "$n" -e MARIADB_ROOT_PASSWORD=rootpw "${vol[@]}" "${REGISTRY}/${BOTH_IMAGE}" >/dev/null || return 1
      rt exec "$n" bash -c 'export DEBIAN_FRONTEND=noninteractive
                            apt-get update -qq >/dev/null && apt-get install -y -qq postgresql >/dev/null 2>&1 || exit 1
                            ver=$(ls /etc/postgresql | sort -V | tail -n 1)
                            pg_ctlcluster "$ver" main start' || { echo "PostgreSQL install/start failed"; return 1; }
      ;;
  esac
  if [[ "$t" != postgres:* ]]; then
    rt exec "$n" bash -c 'printf "[client]\nuser=root\npassword=rootpw\n" > /root/.my.cnf && chmod 600 /root/.my.cnf' || return 1
  fi
  if [[ "$tcp" == "true" ]]; then
    # Admin connection over TCP to the container's own address (root@% exists in these images)
    rt exec "$n" bash -c 'ip=$(hostname -i | awk "{print \$1}"); [[ -n "$ip" ]] || exit 1
                          printf "[client]\nuser=root\npassword=rootpw\nhost=%s\nport=3306\n" "$ip" > /root/.my.cnf' \
      || { echo "cannot determine container IP"; return 1; }
  fi
  wait_ready "$n" "$t" || { echo "server not ready after ${READY_TIMEOUT}s"; return 1; }
  if [[ "$strict" == "true" ]]; then
    # password policy STRONG: >= 8 characters, mixed case, a digit and a special character
    rt exec "$n" mysql -e "INSTALL COMPONENT 'file://component_validate_password'; SET PERSIST validate_password.policy = 'STRONG';" \
      || { echo "cannot enable validate_password"; return 1; }
  fi
}

# Prepare, test and remove one target; prints its result line
run_target() {
  local t="$1" n log rc env=(-e SBTEST_UNATTENDED=yes)
  n=$(container_name "$t")
  log=$(log_file "$t")
  remove_target "$n"
  {
    echo "### target=${t} container=${n} runtime=${RUNTIME}"
    if ! prepare "$t" "$n"; then
      echo "### SETUP FAILED"
      echo "### rc=setup"
    else
      case "$t" in
        postgres:*) env+=(-e SBTEST_MYSQL=false -e SBTEST_POSTGRES=true) ;;
        both)       env+=(-e SBTEST_POSTGRES=true) ;;
      esac
      rc=0
      rt exec "${env[@]}" "$n" /admin/sqlbackup-test.sh </dev/null 2>&1 || rc=$?
      echo "### rc=${rc}"
    fi
  } > "$log" 2>&1
  if [[ "$KEEP_FAILED" == "true" ]] && ! grep -q '^### rc=0$' "$log"; then
    if rt inspect "$n" >/dev/null 2>&1; then
      echo "### container kept: ${n}" >> "$log"
    fi
  else
    remove_target "$n"
  fi
}

# Ctrl-C / TERM: remove the containers of this run and exit
cleanup_on_signal() {
  echo "Interrupted - removing containers of this run." >&2
  rt ps -aq --filter "name=${RUN_TAG}-" | xargs -r "$RUNTIME" rm -f >/dev/null 2>&1
  rt network ls -q --filter "name=${RUN_TAG}-" | xargs -r "$RUNTIME" network rm >/dev/null 2>&1
  exit 130
}
trap cleanup_on_signal INT TERM

echo "sqlbackup matrix: ${#TARGETS[@]} target(s), ${JOBS} in parallel, runtime=${RUNTIME}, logs in ${LOG_DIR}"
START=$(date +%s)
for t in "${TARGETS[@]}"; do
  while [[ $(jobs -rp | wc -l) -ge "$JOBS" ]]; do
    wait -n 2>/dev/null || true
  done
  echo "  started: ${t}"
  run_target "$t" &
done
wait

echo ""
printf '%-28s %-8s %s\n' "TARGET" "RESULT" "DETAILS"
FAILED=0
for t in "${TARGETS[@]}"; do
  log=$(log_file "$t")
  passed=$(sed -nE 's/.*ALL INTEGRATION TESTS PASSED \(([0-9]+) assertions verified\).*/\1/p' "$log" | tail -n 1)
  if grep -q '^### rc=0$' "$log" && [[ -n "$passed" ]]; then
    printf '%-28s %-8s %s\n' "$t" "PASS" "${passed} assertions"
  else
    FAILED=$((FAILED + 1))
    if grep -q '^### rc=setup$' "$log"; then
      printf '%-28s %-8s %s\n' "$t" "SETUP" "container setup failed - see ${log}"
    else
      printf '%-28s %-8s %s\n' "$t" "FAIL" "$(grep -m1 -E '\[FAIL\]' "$log" | sed 's/^ *//' | cut -c1-120)"
      [[ -z "$(grep -m1 -E '\[FAIL\]' "$log")" ]] && tail -n 5 "$log" | sed 's/^/      /'
    fi
    grep -q '^### container kept' "$log" && grep '^### container kept' "$log" | sed 's/^### /      /'
  fi
done
echo ""
echo "Duration: $(( $(date +%s) - START ))s. Logs: ${LOG_DIR}"
[[ "$FAILED" -eq 0 ]] && exit 0
echo "${FAILED} target(s) failed." >&2
exit 1
