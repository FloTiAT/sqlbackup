# `sqlbackup-test.sh` — Automated Integration Test Suite Documentation

`sqlbackup-test.sh` is an end-to-end verification suite for `sqlbackup.sh`. It creates isolated test databases and non-admin database users across **MySQL 8.0+**, **MariaDB 10.4+**, and **PostgreSQL 10+**, populates multi-table schemas with randomized payloads, executes backup/restore/list/expire workflows, verifies SHA-256 data integrity and user authentication after every restore, and cleans up all artifacts automatically upon exit.

---

## 1. Prerequisites & Configuration

### Execution Requirements

* **Location:** Place `sqlbackup-test.sh` in the same directory as `sqlbackup.sh`, with executable permissions (`chmod +x sqlbackup-test.sh`). The optional container runner `sqlbackup-matrix.sh` (section 5) belongs in the same directory.
* **Privileges:** Run as `root` (or a user with admin access to MySQL/MariaDB via `~/.my.cnf` and PostgreSQL via `su -l postgres`) so the harness can provision and drop isolated test databases and users.
* **Safety & Isolation:**
  * Phases 5 and 7 back up (and Phase 5 restores) **every** database on the server, not only the test fixtures. Only run the suite against disposable dev/CI servers.
  * Every run generates a unique `RUN_ID` (`<epoch>_<pid>`).
  * All test databases (`sbtest_<RUN_ID>_alpha`, `sbtest_<RUN_ID>_beta`, `sbtest_<RUN_ID>_gamma`, `sbtest_<RUN_ID>_alpha_dev`, `sbtest_<RUN_ID>_broken`), test accounts, and dump archives (`/tmp/sqlbackup-test-<RUN_ID>`) are isolated from existing production data and `/var/backup/sql`.
  * A `trap cleanup EXIT` handler removes all test databases, users, and temporary directories whether the test suite succeeds or fails.

### Configurable Variables

Edit the top configuration block of `sqlbackup-test.sh` to select engines and credentials:

| Variable | Default | Description |
| :--- | :--- | :--- |
| `SQLBACKUP_BIN` | `${SCRIPT_DIR}/sqlbackup.sh` | Path to the `sqlbackup.sh` executable under test. |
| `TEST_MYSQL` | `${SBTEST_MYSQL:-true}` | Enables MySQL / MariaDB test scenarios (auto-selects `mariadb` CLI when available). |
| `TEST_POSTGRES` | `${SBTEST_POSTGRES:-false}` | Enables PostgreSQL test scenarios. |

Both switches accept only `true` / `false`. The suite exports `SQLBACKUP_ENABLE_MYSQL` / `SQLBACKUP_ENABLE_POSTGRES` with the same values, so `sqlbackup.sh` manages exactly the tested engines; its own `ENABLE_*` defaults need no editing.
| `MYSQL_ADMIN_CNF` | `${HOME}/.my.cnf` | Admin MySQL/MariaDB client options file used to create/drop test databases and users (`--defaults-file`). |
| `UNATTENDED` | `${SBTEST_UNATTENDED:-no}` | `yes` skips the interactive confirmation prompt (CI, scripted runs). Set it in the environment (`SBTEST_UNATTENDED=yes`) or edit the default. Any value other than `yes`/`no` is rejected. |

### Remote MySQL/MariaDB Servers

`MYSQL_ADMIN_CNF` may point to a server on another host (`host=`, `port=` or `socket=` are honored). Test accounts are created for `localhost`, `127.0.0.1` **and** the client host the server reports for the admin connection (`USER()`), and every test login uses the admin file's `[client]` options (host, port, socket, TLS settings, …) with its own user and password, so the suite works the same locally and over TCP. PostgreSQL is always tested locally (`su -l postgres`).

### Confirmation Prompt

Because Phase 5 restores a `--full` dump over the whole server, the suite asks for the phrase `yes, this is a dev system` before doing anything. Without a terminal (cron, CI) and without `SBTEST_UNATTENDED=yes`, it aborts with exit code `1` instead of waiting.

---

## 2. Test Fixture Design

For each enabled engine, the harness provisions **5 databases** and **5 dedicated non-admin users**:

| Identifier | Database Name | Non-Admin User | Granted Scope |
| :--- | :--- | :--- | :--- |
| `alpha` | `sbtest_<RUN_ID>_alpha` | `sbu_<RUN_ID>_alpha` | Full table/DML/DDL privileges on `alpha` only |
| `beta` | `sbtest_<RUN_ID>_beta` | `sbu_<RUN_ID>_beta` | Full table/DML/DDL privileges on `beta` only |
| `gamma` | `sbtest_<RUN_ID>_gamma` | `sbu_<RUN_ID>_gamma` | Restricted: no global `DROP`, `PROCESS`, `LOCK TABLES`, or `mysql.user` access |
| `alpha_dev` | `sbtest_<RUN_ID>_alpha_dev` | `sbu_<RUN_ID>_alpha_dev` | Exact Match Target: ensures restoring `alpha` doesn't overwrite `alpha_dev` |
| `broken` | `sbtest_<RUN_ID>_broken` | `sbu_<RUN_ID>_broken` | Error Handling: dump must fail. MySQL/MariaDB: a view referencing a dropped table. PostgreSQL: `ALLOW_CONNECTIONS false` (PostgreSQL's dependency tracking drops such a view with the table, so a broken view is impossible there) |

The regression phases 12–16 and 20 (MySQL/MariaDB), 17 (PostgreSQL) and 21–24 (both) add:

| Fixture | Name | Purpose |
| :--- | :--- | :--- |
| Large DB | `sbtest_<RUN_ID>_big` | ~30 MB table so archives exceed the pipe buffer |
| `lim` user | `sbu_<RUN_ID>_lim` | DB-level rights on `big`, **no** `DROP` |
| `own` user | `sbu_<RUN_ID>_own` | `ALL` on `big` (dump contains `DROP TABLE`, no `DROP DATABASE`) |
| `dropper` user | `sbu_<RUN_ID>_dropper` | Global `DROP`/`CREATE`, **no** `LOCK TABLES` |
| `reader` user | `sbu_<RUN_ID>_reader` | `SELECT` on `mysql.user` (MySQL) / `mysql.global_priv` (MariaDB) only: passes pre-flight but cannot export other accounts |
| `ruser` user | `sbu_<RUN_ID>_ruser` | Grant on the escaped name `` `sbtest\_…\_beta` ``; member of the MariaDB role |
| Role (MariaDB) | `sbr_<RUN_ID>_role` | Role export/restore |
| `idem` user | `sbu_<RUN_ID>_idem` | Phase 16: password, privileges and role changed after the backup |
| Role (both flavors) | `sbr_<RUN_ID>_role2` | Phase 16: default role of `idem`, dropped after the backup |
| `nosuch` user | `sbu_<RUN_ID>_nosuch` | Phase 16: never exists; target of a deliberately failing `GRANT` |
| PostgreSQL role | `sbr_<RUN_ID>_ro` | Phase 17: table `GRANT`s inside `alpha`/`beta` |
| `fp` user | `sbu_<RUN_ID>_fp` | Phase 20: `CREATE ROUTINE` (+ MySQL `DROP ROLE`) on `*.*` — neither is `CREATE` / `DROP` |
| `rp` user + role | `sbu_<RUN_ID>_rp`, `sbr_<RUN_ID>_role3` | Phase 20: all privileges come from the default role |
| `wc` user | `sbu_<RUN_ID>_wc` | Phase 20: `ALL` on a wildcard database pattern matching `gamma` |
| Unusual DBs | `sbtest_<RUN_ID>_FULL_x`, `MULTI_sbtest_<RUN_ID>`, `sbtest <RUN_ID> a-b`, `sbtest_<RUN_ID>_$(id>/tmp/sbp_<cksum of RUN_ID>)` (PostgreSQL also `sbtest_<RUN_ID> dbname=postgres`, `sbtest_<RUN_ID>_q'"x`; MySQL `sbtest_<RUN_ID>_$(x)`) | Phase 21; dropped at the end of the phase and on cleanup |
| Long DBs | `sbtest_<RUN_ID>_long1_xxx…` … `long4_…` (60 characters each) | Phase 23: their `MULTI` archive name would exceed 255 bytes; dropped at the end of the phase and on cleanup |
| Clone targets | `sbtest_<RUN_ID>_clone`, `sbtest <RUN_ID> clone-2`, `…_c_alpha`, `…_c_beta`, `…_c_grants`, `…_c_nodrop` | Phase 24; dropped at the end of the phase and on cleanup |
| `tbl` / `notbl` users | `sbu_<RUN_ID>_tbl`, `sbu_<RUN_ID>_notbl` | Phase 24 (MySQL/MariaDB): rights on `…_c_nodrop` only, with / without `DROP`, no global `DROP` |
| `col` user | `sbu_<RUN_ID>_col` | Phase 20 (MySQL): column-level `SELECT` on `mysql.user` only |

All of them are dropped by the cleanup trap as well. At startup the suite checks that every fixture name fits the server limits (PostgreSQL 63 bytes, MySQL/MariaDB 64 characters for databases and 32 for users) even for the longest possible `RUN_ID` (10-digit epoch + 7-digit PID), and stops with a list of offending names otherwise.

Valid test databases contain **3 tables** (`items`, `events`, `settings`) populated with cryptographic random tokens (`/dev/urandom`). Immediately after seeding, the test suite computes a deterministic **SHA-256 fingerprint** across ordered query results for every `<engine>:<database>` pair and stores it in `EXPECTED_HASHES`. For MySQL hex tests, `HEX_HASHES` caches raw `authentication_string` values.

---

## 3. Test Execution Phases

| Phase | Scenario Tested | Verification Performed |
| :--- | :--- | :--- |
| **1. Seeding** | Fixture creation | Seeds 5 DBs, records hashes, verifies non-admin logins. |
| **2. Error Handling** | Backing up `beta` alongside `broken` DB | Per engine: the run exits non-zero, the failure list names the `broken` dump (not `beta`), and `beta` is still backed up. `--onefile --silent-ok` with `broken` prints nothing on stdout and the buffered trace plus the failing step on stderr; a successful `--silent-ok` run prints nothing at all. |
| **3. Locking** | Concurrent backup execution | Spawns a background `flock` and confirms a simultaneous backup run is refused **because of the lock** ("Another sqlbackup run … is active"). |
| **4. Live Inspection** | `-ld` and `-lg` with wildcards | Confirms wildcard matches and correct role lists. |
| **5. Full DR Backup/Restore** | `--full` & `--restore --full` | Drops all DBs/users. Restores `--full`. Verifies all SHA-256 hashes and user logins. On MariaDB 10.11+ a grant to the built-in `PUBLIC` role is backed up, revoked and must come back with the restore (no `CREATE ROLE PUBLIC`). |
| **6. Exact Match** | `--db alpha` & `--restore --db alpha` | Drops `alpha` and `alpha_dev`. Restores `alpha`. Verifies `alpha` succeeds while `alpha_dev` is NOT silently recreated. `alpha_dev` is then re-seeded with new data and its expected fingerprint, checksum and login are refreshed. |
| **7. Single-DB (With Grants)** | `--restore --db alpha --grants` | Drops `alpha` DB and user. Verifies DB + user are cleanly recreated with original hashes. |
| **8. Multi-DB `--onefile`** | `--db alpha,beta --onefile` | Drops `alpha` & `beta` DBs/users. Verifies order-independent `--db beta,alpha` restore. |
| **9. Non-Admin (Guardrails)** | MySQL/MariaDB: `--credentials nonadmin.my.cnf --db gamma`. PostgreSQL: `sqlbackup.sh` as OS user `nobody`, and backup/restore of `gamma` (owned by its non-admin role) | MySQL/MariaDB: `--full` backup refused for the missing grants privilege; after the non-admin backup exists, `--restore --grants` and a full restore are refused by the users/grants guard (each checked by its error message); the dump omits `DROP/CREATE DATABASE` and `LOCK TABLES`; data and login survive a non-admin restore. PostgreSQL: running as an unprivileged OS user is refused (skipped if `nobody` cannot execute the script); a restore through `sqlbackup.sh` keeps database and table ownership and the role's access. |
| **10. Expiration Rules** | `--expire 0 --db alpha` (with an added older copy of each alpha archive) | Without `--include-latest` only the newest alpha archive per engine is left; with `--include-latest` none is left. `beta` and `alpha_dev` (exact name match) are untouched, and the `MULTI_alpha-beta` archive is preserved because `beta` is not targeted. |
| **11. Restore Selection** (all engines) | Leftover `.tmp` + ad-hoc `--db` backup | A `.tmp` copy of a finished archive is ignored by `--restore`. After moving a complete set to an old timestamp and taking an ad-hoc `--db alpha` backup: plain `--restore` still picks the complete set (incl. `beta`); `--db beta` and `--db alpha,beta` pick the newest timestamp holding them; `--db alpha` picks the ad-hoc backup; a newer archive of a non-selected engine is ignored. |
| **12. DROP Guards** | `lim` user restores a ~30 MB archive (`--dry-run`) | Refused for both the admin archive (`DROP DATABASE` in `/*!40000 … */` form plus `DROP TABLE`) and the owner archive (`DROP TABLE`), because `lim` has no `DROP` at all; each repeated 3× to catch the pipe race. (A user without global `DROP` but with `DROP` on the tables can restore the admin archive; see phase 24.) |
| **13. Restore without LOCK TABLES** | `dropper` user `--restore --db big` | Restore exits 0 and the database is recreated with identical row count + CRC (it used to be dropped and left missing). |
| **14. Grants Export Failure** | `reader` user `--db beta` | Exit ≠ 0, step reported as `FAILED`, no grants archive kept, `beta` dump still written. |
| **15. Grants Export Content** | Admin `--db beta`, `--restore --grants` | Grant on an escaped DB name is exported verbatim (no `\\_`). MariaDB: role exported as `CREATE ROLE IF NOT EXISTS`, and role + membership are restored after being dropped. |
| **16. Users & Grants Replay** (MySQL/MariaDB) | `--restore --grants` after changing `idem` | Exit 0 and no `ERROR 1396`; `idem` logs in with the backed-up password, a privilege granted after the backup is revoked, the dropped role is recreated, granted and set as default role again; fixture accounts unchanged. A crafted grants archive with a failing `GRANT` makes the restore exit ≠ 0 ("statement(s) failed"). |
| **17. PostgreSQL MULTI Restore** | `--restore --db alpha,beta --onefile --grants` | Exit 0; a session on `gamma` (not in the archive) survives; table `GRANT`s to `sbr_<RUN_ID>_ro` survive in both databases; checksums match. A crafted globals archive with a failing `GRANT` makes the restore exit ≠ 0. |
| **18. Restore Safety** (both engines) | Archives with an appended failing statement (per-DB and `MULTI`), after changing the databases | Restore exits ≠ 0 and reports the rollback; every database is back in its **pre-restore** state (incl. rows added after the backup); no safety copies (`MySQL`) or `sbkeep_…` databases (PostgreSQL) are left behind; a regular restore with the safety step still succeeds. `-rfast` / `--restore-fast` (both engines): the dry-run says the safety step is skipped; a real restore of `alpha` takes no safety copy and still restores it exactly; a normal `--restore` afterwards still takes one. |
| **19. Shared Run Lock** (any engine) | `--expire` as OS user `nobody` | With a `0600` root lock file (older versions): `nobody` warns and falls back instead of failing; the next root run repairs the mode to `0644`; then `nobody` uses the shared lock read-only, and is refused while root holds it. Skipped without a writable `/run/lock` or a `nobody` user that can execute the script. |
| **20. Privilege Detection** (MySQL/MariaDB) | `--dry-run` backups/restores as `fp`, `rp`, `wc`, `col` | `CREATE ROUTINE` does not allow a restore and `DROP ROLE` does not add `DROP DATABASE`; privileges from the default role allow the restore; a wildcard database grant keeps `DROP TABLE` in the dump; a column-level `SELECT` on `mysql.user` skips the users & grants export. |
| **21. Unusual Database Names** (both engines) | Databases named `…_FULL_x`, `MULTI_…`, `… a-b` (space, dash), `…_$(id>…)` and, for PostgreSQL, `… dbname=postgres` and `…_q'"x` | Per-DB backup exits 0 and no name is run as shell code (marker file absent); each database is restored from its own archive; the `_FULL_x` archive is not listed by `-l --full`; a `MULTI` backup/restore of names with spaces and `-` works; `--expire --db MULTI_…` removes only that database's archive. |
| **22. Retention Boundaries** (any engine) | Fake archives aged `N×24h ± 1h`, `N+1` days, 1 h, a lone 10-day-old archive, four fake `MULTI` archives and two old `FULL` archives | `--expire N` selects exactly the archives older than `N×24h`; `--expire 0` keeps the newest of each series; `--include-latest` selects all; `--expire` applies the same `MULTI` rule as the retention (old bundles whose databases all have newer backups are selected, `retdb-retm` and the young `retx` are not, unless `--include-latest`); a complete backup run's retention deletes the same set as `--expire N` and keeps the lone archive. `--db a,b` and `--db a,b --onefile` backups prune nothing. The run over all databases deletes old `MULTI` archives whose databases all have newer backups, and keeps the one holding the only backup of `retm` plus a young one. `--full` deletes the old `FULL` archives and nothing else. |
| **23. Option Values, Priority, Shared Hosts, Long Names, Incomplete Sets** (all engines) | Options without values; dry-run of a backup; a backup directory shared with fake hosts `sbother`, `sbold`, `sbone`, `sbtwo`; a `MULTI` backup of four 60-character names; a complete set that loses `alpha` to `--expire 0 --db alpha` | `-d` given last and `--db --restore` exit `2` with a message; every dump command runs under `nice`/`ionice`; plain `--restore` ignores a newer set of another host, `--from-host` selects it; this host's retention keeps other hosts' old archives; `--expire` only selects this host's archives (or `--from-host`'s); a directory with one other host is used for a restore, one with two other hosts is refused; the long `MULTI` archive is written with a hashed name ≤ 255 bytes, listed, restored and expired; plain `--restore` skips the incomplete set with "no longer complete" (also for an older-format marker), while `--restore --db beta` still uses it. |
| **24. Clone & `--to-db`** (all engines) | `beta` (and `alpha`) copied to the clone targets; MySQL/MariaDB users `sbu_<RUN_ID>_tbl` / `_notbl` with rights on one target database only | `-c` (short for `--clone`) and `--clone` without `--to-db`, the removed `--credentials-file` option, `-e` without a value, two different modes in one call, `--include-latest` without `--expire`, `--onefile` with `-l`, a `--to-db` name equal to a source, and lists of different length are refused; `--clone --dry-run` creates nothing; `--clone` copies `beta` (same fingerprint) and replaces a changed existing target; `-cfast` / `--clone-fast` does the same without a safety copy (its dry-run names `--restore-fast`); `--restore --to-db` restores into a name with a space and a dash; `--clone --onefile --db alpha,beta --to-db c_alpha,c_beta` writes one `MULTI` archive and copies both in order, and a restore of it with the `--db` order reversed still maps by position; the sources stay unchanged (this caught PostgreSQL `MULTI` archives dropping their sources through `DROP DATABASE IF EXISTS`). `--grants`: MySQL/MariaDB gives `beta`'s account access to the target, and recreates it with the same password, with no rights on `beta`, after it was dropped; PostgreSQL keeps database and table ownership. No global `DROP` (MySQL/MariaDB): a user without `DROP` on the target's tables is refused before anything changes; a user with it restores an admin archive (with `DROP DATABASE`) by dropping the target's table and view one by one. |

---

## 4. Running the Test Suite

### Basic Execution

```bash
chmod +x sqlbackup.sh sqlbackup-test.sh
./sqlbackup-test.sh
```

### Unattended Execution (CI / Scripts)

```bash
SBTEST_UNATTENDED=yes ./sqlbackup-test.sh
```

### Testing Both MySQL/MariaDB and PostgreSQL

No file edits needed; select the engines from the environment:

```bash
# MySQL/MariaDB and PostgreSQL on the same host (--engine all)
SBTEST_POSTGRES=true ./sqlbackup-test.sh
```

```bash
# PostgreSQL only
SBTEST_MYSQL=false SBTEST_POSTGRES=true ./sqlbackup-test.sh
```

Combine with `SBTEST_UNATTENDED=yes` for CI.

### Exit Codes & Output

* **`0`:** Every assertion across all 24 phases passed (`[PASS]`), and all temporary databases, users, and files were cleaned up.
* **`1`:** An assertion failed (`[FAIL]`) or an unexpected command error occurred; execution halts immediately at the failing step and triggers the cleanup trap.

---

## 5. Version Matrix in Containers (`sqlbackup-matrix.sh`)

`sqlbackup-matrix.sh` runs the whole suite against several server versions without touching any database on the host: every target gets its own throwaway container (podman or docker) with the script directory mounted read-only at `/admin`, and an unattended `sqlbackup-test.sh` run inside it. This is the recommended way to run the destructive suite on a workstation or in CI.

### Requirements

* `podman` or `docker` on the host (auto-detected; override with `SBMATRIX_RUNTIME`).
* `sqlbackup.sh`, `sqlbackup-test.sh` and `sqlbackup-matrix.sh` in the same directory, executable.
* Network access from the containers: the `mysql:*` targets install `util-linux`, `hostname` and `findutils` with `microdnf`; the `both` target installs PostgreSQL with `apt-get`.
* Each parallel target runs a full database server; lower `-j` on small machines.

### Usage

```bash
# All default targets, 4 in parallel
./sqlbackup-matrix.sh
```

```bash
# Selected targets, logs in a fixed directory
./sqlbackup-matrix.sh -l /var/tmp/sbmatrix mysql:8.4 postgres:16
```

```bash
# Keep the containers of failed targets for debugging
./sqlbackup-matrix.sh -k mariadb:10.11
```

| Option | Description |
| :--- | :--- |
| `-j N` | Run at most `N` targets in parallel (default `4`). |
| `-l LOGDIR` | Directory for the per-target logs (default: new directory under `${TMPDIR:-/tmp}`). |
| `-k` | Keep the containers of failed targets (`podman exec -it <name> bash`); they are removed otherwise. |
| `-h` | Help. |

### Targets

| Target | Container | Suite run |
| :--- | :--- | :--- |
| `mysql:<tag>` | Official MySQL image (Oracle Linux) | MySQL only |
| `mariadb:<tag>` | Official MariaDB image | MariaDB only |
| `<server>@<client>` (e.g. `mysql:8.4@mariadb:11.4`) | Server container + a client-only container of the other image on a private network | MySQL/MariaDB only, with client tools of a different flavor than the server (tool selection) |
| `mysql-tcp:<tag>`, `mariadb-tcp:<tag>` | Same images; `~/.my.cnf` connects over TCP to the container's own IP | MySQL/MariaDB only, as a remote client (`root@%`) |
| `mysql-strict:<tag>` | Official MySQL image with the `validate_password` component at policy `STRONG` | MySQL only, as on hardened servers: every test password must pass the policy, and users & grants restores must not run into ERROR 1819 |
| `postgres:<tag>` | Official PostgreSQL image | `SBTEST_MYSQL=false SBTEST_POSTGRES=true` |
| `both` | `mariadb:11.4` (override: `SBMATRIX_BOTH_IMAGE`) + the distribution's PostgreSQL | `SBTEST_POSTGRES=true` (`--engine all`) |

Default list: `mysql:8.0.16 mysql:8.0 mysql:8.4 mysql:9.7 mariadb:10.11 mariadb:11.4 mariadb:12.3 mysql-tcp:8.4 mariadb-tcp:11.4 mysql-strict:8.4 mysql:8.4@mariadb:11.4 mariadb:11.4@mysql:8.4 postgres:10.23-bullseye postgres:16 postgres:19 both`. Any other tag of the official images can be given (PostgreSQL 10 only exists as `10.23-bullseye` on Docker Hub). `mysql:8.0.16` covers servers without `print_identified_with_as_hex` (before 8.0.17); its image is Debian-based and already has the tools that the newer Oracle Linux images get installed. Images are pulled from `docker.io/library` (override: `SBMATRIX_REGISTRY`, e.g. for a registry mirror).

### Output & Exit Codes

```text
TARGET                       RESULT   DETAILS
mysql:8.0.16                 PASS     180 assertions
mysql:8.0                    PASS     180 assertions
mysql:8.4                    PASS     180 assertions
mysql:9.7                    PASS     180 assertions
mariadb:10.11                PASS     183 assertions
mariadb:11.4                 PASS     183 assertions
mariadb:12.3                 PASS     183 assertions
mysql-tcp:8.4                PASS     180 assertions
mariadb-tcp:11.4             PASS     183 assertions
mysql-strict:8.4             PASS     180 assertions
mysql:8.4@mariadb:11.4       PASS     180 assertions
mariadb:11.4@mysql:8.4       PASS     183 assertions
postgres:10.23-bullseye      PASS     145 assertions
postgres:16                  PASS     145 assertions
postgres:19                  PASS     145 assertions
both                         PASS     266 assertions
```

* `PASS` — the suite passed; `FAIL` — the first failed assertion (or the end of the log if the suite aborted); `SETUP` — the container could not be created, prepared or did not become ready within 180 s.
* Exit code `0` if every target passed, `1` if any failed, `2` on usage errors. Ctrl-C removes the containers of the current run.
* The full output of every target is in `<LOGDIR>/<target>.log`.
