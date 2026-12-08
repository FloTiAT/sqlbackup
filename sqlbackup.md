# `sqlbackup.sh` — Automated Multi-Engine Database Backup & Recovery Utility

`sqlbackup.sh` is a self-contained Bash utility for backing up, inspecting, expiring, and restoring **MySQL 8.0+**, **MariaDB 10.4+**, and **PostgreSQL 10+** databases. It supports per-database archives, multi-database bundles, full disaster-recovery (DR) and major-version migration dumps, granular privilege-filtered restores, dry-run command previews (`-n / --dry-run`), and pre-flight permission validation.

---

## 1. Prerequisites & Configuration

### Credentials & Client Binaries

* **MySQL / MariaDB:** Store client credentials in `~/.my.cnf` (mode `0600`) or pass an alternate path via `--credentials` (loaded strictly via `--defaults-file` so `~/.my.cnf` never overrides `-c`):
  ```ini
  [client]
  user=backup_admin
  password=your_secret_password
  host=localhost
  ```
  * Selects the client tools by the **server's** flavor: `mysql`/`mysqldump` for MySQL, `mariadb`/`mariadb-dump` for MariaDB (detected via `--version`, since on MariaDB systems `mysql`/`mysqldump` are often links to the MariaDB tools). If only tools of the other flavor are installed they are used with compatible options (`mysqldump` → MariaDB: `--column-statistics=0`; `mariadb-dump` → MySQL: no `--set-gtid-purged`) and a warning is logged. The first connection tries every installed client (e.g. MariaDB 11.4+ clients reject MySQL's self-signed certificate unless `skip-ssl-verify-server-cert` is set in the options file).
  * Automatically detects MariaDB servers via `SELECT VERSION();`, tagging archives with `mariadb<ver>`, omitting MySQL-only `--set-gtid-purged=OFF`, and handling MariaDB roles (`is_role = 'Y'`) and `mysql.global_priv` safely.
* **PostgreSQL:** Uses peer/local authentication via the `postgres` operating system user. Execute the script as `root` (which switches via `su -l postgres`) or directly as the `postgres` user.

### Script-Level Defaults

Edit the top configuration block of `sqlbackup.sh` to match host-level defaults:

| Variable | Default | Description |
| :--- | :--- | :--- |
| `BACKUP_DIR` | `/var/backup/sql` | Target directory for dump archives (created with mode `0700`). |
| `MYSQL_DEFAULTS_FILE` | `${HOME}/.my.cnf` | Default MySQL/MariaDB options/credentials file. |
| `RETENTION_DAYS_DB` | `2` | Retention period (days) for per-database, `grants`/`globals` and `MULTI` archives, applied by backup runs over all databases. They are deleted once older than `N × 24 h`, except the newest archive of each database / `grants` / `globals` series, and a `MULTI` archive that still holds the newest backup of one of its databases. |
| `RETENTION_DAYS_FULL` | `1` | Retention period (days) for `--full` single-file DR/migration archives (older than `N × 24 h`; the newest `FULL` archive per engine is always kept). |
| `ENABLE_MYSQL` | `true` | Enables MySQL/MariaDB management on the host. Override: env `SQLBACKUP_ENABLE_MYSQL=true\|false`. |
| `ENABLE_POSTGRES` | `false` | Enables PostgreSQL management on the host. Override: env `SQLBACKUP_ENABLE_POSTGRES=true\|false`. |
| `PRERESTORE_SAFETY` | `true` | Keep the current database until a per-DB or `MULTI` restore has succeeded, and roll back automatically if it fails (see *Restore safety*). Override: env `SQLBACKUP_PRERESTORE_SAFETY=true\|false`, or `-rfast, --restore-fast` / `-cfast, --clone-fast` for one run. |
| `PRERESTORE_DIR` | `${TMPDIR:-/tmp}` | Where MySQL/MariaDB safety copies are written during a restore (needs room for a compressed dump of the restored database). Override: env `SQLBACKUP_PRERESTORE_DIR`. |
| `COMP_THREADS` | `2` | Threads for `pigz`/`pbzip2`. The dump tools (`mysqldump`/`mariadb-dump`, `pg_dump`, `pg_dumpall`) and the compressor run with `nice -n 10` and `ionice -c2 -n7`, so other work on the host keeps priority. (This lowers the priority of the client tools only; the database server's own work for the dump is not affected.) |
| `MYSQL_MAX_PACKET` | `1G` | `--max-allowed-packet` for `mysqldump` and for the `mysql` client during restore. Needed because `--defaults-file` does not read `/etc/my.cnf`. The server's own `max_allowed_packet` must also be large enough for restores. |
| `TARGET_ENGINE` | `mysql` | Default runtime engine (`mysql`, `postgres`, or `all`). |

### Compression

The script automatically selects the fastest available compressor in order of preference:
1. `pigz -p COMP_THREADS` (parallel gzip -> `.sql.gz`)
2. `pbzip2 -pCOMP_THREADS` (parallel bzip2 -> `.sql.bz2`)
3. `gzip` (standard fallback -> `.sql.gz`)

---

## 2. Archive Naming Convention

All dump files follow a deterministic naming schema that encodes engine version, payload type, database scope, hostname, and ISO-8601 timestamp (`YYYY-MM-DD_HHMM`):

```text
<engineVer>_<payload>_<host>_<YYYY-MM-DD_HHMM>.sql.<gz|bz2>
```

| Archive Type | Filename Example | Contents |
| :--- | :--- | :--- |
| **Single Database** | `mysql8.4_app_prod_web01_2026-12-05_0200.sql.gz`<br>`mariadb12.3_app_prod_web01_2026-12-05_0200.sql.gz` | Schema, data, routines, triggers, and events for `app_prod`. |
| **Users & Grants (MySQL/MariaDB)** | `mysql8.4_grants_web01_2026-12-05_0200.sql.gz` | `CREATE ROLE` / `CREATE USER` and `GRANT` statements for all non-system accounts. |
| **Global Roles (PostgreSQL)** | `pg16.4_globals_web01_2026-12-05_0200.sql.gz` | Output of `pg_dumpall -g` (roles, role memberships, and tablespaces). |
| **Multi-DB Bundle (`--onefile`)** | `mysql8.4_MULTI_app_prod-auth_web01_2026-12-05_0200.sql.gz`<br>`mysql8.4_MULTI_+40dbs_3fa2c9e01b7d4a65_web01_2026-12-05_0200.sql.gz` | Selected databases combined with users/grants in one archive. If the list of names would make the file name longer than 255 bytes, the name holds the number of databases and a hash instead, and the list is read from the archive's first lines (`-- sqlbackup-dbs: …`). |
| **Full DR / Migration (`--full`)** | `mysql8.4_FULL_web01_2026-12-05_0300.sql.gz` | All user databases + all users/grants/roles in a single atomic file. |

**Database names in file names.** Every byte outside `A–Z a–z 0–9 _ .` is written as `%XX` (e.g. `my-app` → `my%2Dapp`, `a b` → `a%20b`, `Ü` → `%C3%9C`), and a name that starts with a reserved word (`FULL`, `MULTI`, `grants`, `globals`) gets its first character encoded (`MULTI_x` → `%4DULTI_x`). The archive type is read from the position after the engine tag only, so databases such as `x_FULL_y` or `a_grants_b` are ordinary per-DB archives, and `-` inside a name can no longer split a `MULTI` bundle. `--db`, `-l`, restore and expire always use the real (decoded) names. The host part never contains `_` (it is replaced by `-`). Archives written by older versions with plain names are still read.

**Several hosts in one directory.** The host part keeps archives of different hosts apart when they share `BACKUP_DIR` (e.g. an NFS share):
* Retention during a backup run only prunes the archives and markers of the host running it.
* `--restore` and `--expire` use one host's archives: `--from-host <host>` if given, otherwise this host's, otherwise those of the only host found (a restore on a replacement machine). If the directory holds archives of several other hosts and none of this host, they stop and ask for `--from-host`.
* `-l` lists all hosts unless `--from-host` is given.

> **MySQL `mysqldump` limitation:** MySQL's own `mysqldump` fails on database names containing `'` or `"` when routines are dumped (it runs ``use `q\'x` ``). `mariadb-dump` handles them. The failure is reported as a failed item.

---

## 3. Command-Line Reference

All value-taking long flags accept both space-separated (`--engine all`) and equals-separated (`--engine=all`) syntax; short flags take a space-separated value (`-e 7`, `-d /path`). Short forms: `-e` `--expire`, `-r` `--restore`, `-rfast` `--restore-fast`, `-c` `--clone`, `-cfast` `--clone-fast`, `-f` `--full`, `-g` `--grants`, `-1` `--onefile` (and `-l`, `-ld`, `-lg`, `-d`, `-t`, `-n`, `-q`, `-y`, `-h`). Only one mode option (`-l`, `-ld`, `-lg`, `-e`, `-r`, `-rfast`, `-c`, `-cfast`) may be given per call; two different ones are a usage error (exit code `2`). A flag given without its value (last on the line, or followed by another option such as `--db --restore`) is a usage error (exit code `2`); a value that starts with `-` needs the `--flag=<value>` form.

### Operation Modes

| Flag | Mode | Description |
| :--- | :--- | :--- |
| *(none)* | **Backup** | Creates database dumps and runs tier-scoped retention cleanup. |
| `-l, --list` | **List Dumps** | Lists dump archives in `BACKUP_DIR` with size, timestamp, and mtime. |
| `-ld, --list-dbs` | **List Live DBs** | Queries live database server(s) and lists available user databases. |
| `-lg, --list-grants` | **List Live Grants** | Queries live database server(s) and displays accounts, roles, and ACLs. |
| `-e, --expire <days>` | **Expire Dumps** | Permanently deletes matching dump files older than `<days> × 24 h`. The newest archive of every series (a database, `FULL`, `grants`, `globals`) is kept, and a `MULTI` archive is kept while it holds the newest backup of one of its databases (the same rule as the automatic retention), so even `--expire 0` never deletes the last backup of anything. |
| `--include-latest` | **Expire** | Only with `--expire` (a usage error otherwise): also delete the newest archive of each series (e.g. `--expire 0 --db dropped_db --include-latest`). |
| `-r, --restore` | **Restore** | Verifies archive integrity and restores matching dumps into target DB(s). |
| `-rfast, --restore-fast` | **Restore** | Same as `--restore`, but per-DB and `MULTI` restores skip the pre-restore safety step for this run (`PRERESTORE_SAFETY=false`; see *Restore safety*). |
| `-c, --clone` | **Clone** | Copies database(s) under new names in one step: an ad-hoc backup of `--db <src,...>` (with `--onefile`: one `MULTI` archive), then a restore of exactly that archive with `--to-db <new,...>` (see *Cloning a database*). |
| `-cfast, --clone-fast` | **Clone** | Same as `--clone`, but the restore skips the pre-restore safety step for this run (`PRERESTORE_SAFETY=false`): an existing target is dropped (PostgreSQL) or overwritten (MySQL/MariaDB) without a safety copy, and a failed restore is not rolled back. |

### Filter, Path & Behavior Flags

| Flag | Compatible Modes | Description |
| :--- | :--- | :--- |
| `-d, --backup-dir <path>` | All | Overrides `BACKUP_DIR`. |
| `--credentials <path>` | Backup, Restore, Clone, `-ld`, `-lg` | Overrides `MYSQL_DEFAULTS_FILE` (`--defaults-file`). |
| `--engine <mysql\|postgres\|all>` | All | Restricts operation to `mysql` (includes MariaDB), `postgres`, or `all` enabled engines. |
| `--db <name[,name2,...]>` | All | Targets specific database(s). Accepts comma-separated lists or repeated flags. Supports `*` and `?` wildcards in `-l`, `-ld`, and `-lg`. |
| `-f, --full` | Backup, Restore, List, Expire | Targets/creates single-file full DR/migration dumps (`*_FULL_*`). Incompatible with `--db`. |
| `-1, --onefile` | Backup, Restore, Clone | Backup/Clone: bundles the selected `--db` databases (all databases without `--db`) into a single `*_MULTI_*` file per engine. Restore: restores the `MULTI` archive whose database set equals `--db`. `-l` and `--expire` always include `MULTI` archives, so `--onefile` is refused there. |
| `-g, --grants` | Restore, Clone, List | With `--list`: shows only `grants`/`globals` files. With `--restore`: restores only grants (without `--db`) or DBs + filtered grants (with `--db`). |
| `--from-host <host>` | Restore, Expire, List | Use the archives of `<host>` (the host part of the file names); see *Several hosts in one directory*. Env: `SQLBACKUP_FROM_HOST`. |
| `--to-db <name[,name2,...]>` | Restore, Clone | Restores the `--db` databases under these names, matched by position (`--db a,b --to-db a_dev,b_dev`). Targets are created, or replaced if they exist; the sources are not touched. Works for per-DB and `--onefile` (`MULTI`) restores. All source and target names must be different. With `--grants`, see *Cloning a database*. Not combinable with `--full`. |
| `-t, --timestamp <YYYY-MM-DD_HHMM>` | Restore | Restores a specific backup snapshot instead of auto-detecting the latest one. |
| `-n, --dry-run` | Backup, Restore, Clone, Expire | Runs read-only pre-flight checks and prints the exact `[DRY-RUN]` shell commands that would execute without modifying files or databases. Overrides `-q / --silent-ok`. |
| `-q, --silent-ok` | Backup | Prints nothing on success: log lines, warnings and the stderr of the dump tools are buffered and printed (with the failing step) only if the run fails (ideal for `cron`). |
| `-y, --yes` | Restore, Clone, Expire | Bypasses interactive confirmation prompts. |
| `-h, --help` | All | Prints built-in usage summary and exits. |

---

## 4. Usage Matrices

### A. Restore Matrix (`--restore`)

To prevent accidental privilege escalation or overwriting unrelated accounts during partial recoveries, users/grants are **never** restored on `--db` runs unless `--grants` is explicitly passed.

| Command | Databases Restored | Users & Grants Restored |
| :--- | :--- | :--- |
| `--restore` | All DBs in latest per-DB set | All users & grants |
| `--restore --full` | All DBs in latest `FULL` dump | All users & grants |
| `--restore --grants` | **None** | All users & grants only |
| `--restore --db app1,app2` | `app1` and `app2` only | **None** |
| `--restore --db app1,app2 --grants` | `app1` and `app2` only | Filtered users & grants matching `app1`/`app2` only |
| `--restore --db app1,app2 --onefile` | `app1` and `app2` from `MULTI` | **None** |
| `--restore --db app1,app2 --onefile --grants` | `app1` and `app2` from `MULTI` | Filtered users & grants matching `app1`/`app2` only |
| `--restore --db app1 --to-db app1_copy` | `app1`'s archive into `app1_copy` (`app1` untouched) | **None** |
| `--clone --db app1 --to-db app1_copy` | a fresh backup of `app1` into `app1_copy` | **None** |
| `--clone --onefile --db app1,app2 --to-db app1_dev,app2_dev` | a fresh `MULTI` backup of both, into `app1_dev` / `app2_dev` | **None** |
| `--restore --db app1 --to-db app1_copy --grants` | `app1`'s archive into `app1_copy` | Accounts with rights on `app1`: created if missing, same rights on `app1_copy` |

### Cloning a database (`--clone`, `--to-db`)

`--clone --db app --to-db app_test` runs `--db app` backup and `--restore --db app --to-db app_test -t <that backup>` in one locked run. If the backup fails, nothing is restored. The archive is a normal ad-hoc backup: it stays in `BACKUP_DIR`, and `--restore --db app --to-db …` can restore it again later. With `--dry-run` the backup commands are printed and the restore is only described (there is no archive to plan with yet).

Several databases are mapped by position: `--db db1,db2,db3 --to-db db1_dev,db2_dev,db3_dev` restores `db1` as `db1_dev`, and so on. Every source and target name must be different. With `--onefile`, `--clone` writes one `MULTI` archive. `--restore --onefile --to-db` needs `--db` to name exactly the archive's databases, in any order: the mapping follows the order of `--db`, not the archive's.

**`--grants`:** accounts that have rights on a source database are created if they don't exist (with the password hash from the archive), and get the same rights on its target database. Their rights on the source are not restored, and existing accounts keep their password.
* MySQL/MariaDB: the `GRANT … ON source.*` / `` `source\_db`.* `` lines are rewritten to the target.
* PostgreSQL: the roles referenced by the archive are created if missing; ownership and `GRANT`s inside the database come with the dump.

How the new name gets in: while the archive is streamed into the server, only the statements that name the database are rewritten. Table data is passed through unchanged.
* MySQL/MariaDB: `DROP DATABASE`, `CREATE DATABASE` (character set and collation are kept) and `USE`.
* PostgreSQL: `CREATE`/`ALTER`/`COMMENT ON DATABASE` and every `\connect` line of the `pg_dump -C` archive.

The target gets the same restore safety as a normal restore: an existing target is kept aside until the restore has succeeded and is put back if it fails. `-cfast, --clone-fast` skips this for one run, which is faster for large databases, but an existing target is lost if the restore fails.

Limits:
* **Without `--grants`, users & grants are not touched.** Accounts that may use `app` get no rights on `app_test`.
* **Safety stop:** in `--to-db` mode, a `DROP DATABASE` or `USE` of a database that is not a target stops the restore with an error, and the restore is rolled back, instead of touching that database. PostgreSQL `MULTI` archives are written with `pg_dump --clean` and contain `DROP DATABASE IF EXISTS <source>`; these lines are rewritten to the target like the others.
* **Explicit references to the source name inside code stay as they are.** For example, a procedure body that queries `app.t` still reads `app`. Views are fine on MySQL/MariaDB, because `mysqldump` writes view definitions without their own schema name. Triggers and routines of the database itself move with it.
* **PostgreSQL 10** archives carry no database-level settings (`ALTER DATABASE … SET`; `pg_dump` adds them from version 11), so neither a normal restore nor a clone sets them.
* The `postgres` maintenance database is refused as a `--to-db` target.
### How users, grants and roles are restored

* **Full users & grants restore** (`--restore`, `--restore --full`, `--restore --grants`, MySQL/MariaDB) replays the export idempotently instead of re-running `CREATE USER` (which failed on every existing account):
  1. `CREATE ROLE/USER IF NOT EXISTS` for all roles and accounts, then
  2. `ALTER USER` with the backed-up password/plugin, TLS, expiry and lock options,
  3. `REVOKE ALL PRIVILEGES, GRANT OPTION` (removes privileges granted after the backup; MariaDB also removes role memberships, MySQL keeps memberships granted later),
  4. all `GRANT` / `SET DEFAULT ROLE` statements, then MySQL `DEFAULT ROLE` settings, so roles always exist before they are granted.

  Accounts are never dropped, accounts created after the backup are kept, and **the account running the restore is left untouched**. MySQL roles and other locked accounts without a password are recreated with `CREATE ROLE IF NOT EXISTS`, and their other options are applied with `ALTER USER`. A password-less `CREATE USER` would be refused by servers with a password policy (`validate_password`: ERROR 1819). MariaDB's built-in `PUBLIC` role (10.11+) is never created (that fails with ERROR 1959); its grants are reset and replayed like those of any other role. `GRANT PROXY` statements are replayed only if the restoring account itself holds `PROXY … WITH GRANT OPTION` (e.g. MySQL's `root@localhost`, but not `root@'%'` of the official images); otherwise they are skipped with a `[WARN]` line, and existing proxy grants stay in place.
* **`--db … --grants`** stays additive: `CREATE USER IF NOT EXISTS` (without `DEFAULT ROLE`) plus the grants on the selected databases; passwords and other privileges of existing accounts are not changed.
* **PostgreSQL**: `CREATE ROLE` is replayed so that an existing role is kept (the following `ALTER ROLE` resets its attributes and password); the restoring role's own `DROP ROLE` from a `--full` dump is skipped.
* **Errors are never hidden.** Restores that must continue past a failed statement (MySQL `--force`, `psql -v ON_ERROR_STOP=0` for full/MULTI/globals restores) collect the client's errors, print them, and fail the step (exit `1`) if any statement failed.
* **PostgreSQL `MULTI` restores** only terminate connections to the databases in the archive (`--full` still terminates all), and with `--db … --grants` only the archive's globals section is filtered to the referenced roles: object `GRANT`s inside the database dumps are restored unchanged.

### Restore safety (per-DB and `MULTI` restores)

A restore no longer destroys the current database before the new one has loaded:

* **PostgreSQL:** the current database is renamed to `sbkeep_<epoch>_<pid>_<n>` (instant). After a successful restore it is dropped; if the restore fails, the partial database is dropped and the original is renamed back.
* **MySQL/MariaDB:** a compressed safety dump of the current database is written to `PRERESTORE_DIR` first (with the same privilege-adapted options as a backup). After success it is deleted; if the restore fails, it is restored automatically and then deleted.
* A database that did not exist before the restore is dropped again on failure.
* If the safety step itself fails (e.g. no space in `PRERESTORE_DIR`), nothing is restored. If a rollback fails, the log names the safety file / `sbkeep_…` database that still holds the pre-restore state.
* A failed restore always exits `1` and says whether all databases were rolled back.
* Not covered: `--full` restores (they replace the whole server; take a backup first) and the users/grants part of a restore. To skip the safety step, use `-rfast, --restore-fast` instead of `--restore` (or `-cfast, --clone-fast` instead of `--clone`) for a single run, or set `SQLBACKUP_PRERESTORE_SAFETY=false` (e.g. no space for a second copy, or a large database where the copy takes too long). Without it, PostgreSQL drops the current database before loading the archive, and MySQL/MariaDB loads the archive over it. A failed restore then leaves a partially restored database, with no rollback.

### B. Multi-Database Archive (`MULTI`) Matching Matrix

| Mode | Flag Behavior with `--db db1,db2` | Matching Rule for `MULTI_<slug>` |
| :--- | :--- | :--- |
| **`-l / --list`** | Discovery / inspection | **Any match (`any`):** Lists `MULTI` archives containing *at least one* matching DB (supports `*` and `?` wildcards). |
| **`--expire <days>`** | Safe deletion | **Subset/exact match (`all`):** Deletes a `MULTI` archive *only if every DB* inside the archive is in `--db`. |
| **`--restore --onefile`** | Deterministic recovery | **Exact set match (`exact`):** Restores a `MULTI` archive *only if its DB set equals* `--db` (order-independent). |

### C. Retention Cleanup Matrix (During Backup Runs)

| Backup Invocation | Retention Cleanup Action |
| :--- | :--- |
| `sqlbackup.sh` (all databases, per-DB) and `sqlbackup.sh --onefile` (all databases in one `MULTI`) | Prunes this host's per-DB, `grants`/`globals` **and `MULTI`** archives older than `RETENTION_DAYS_DB × 24 h` for the active engine(s). The newest archive of every database / `grants` / `globals` series is kept, so a database that is no longer backed up keeps its last archive. A `MULTI` archive is kept while it holds the newest backup of at least one of its databases; otherwise an old ad-hoc `--db a,b --onefile` bundle is deleted like any other old archive. Never touches `FULL` archives. |
| `sqlbackup.sh --full` | Prunes this host's `FULL` archives older than `RETENTION_DAYS_FULL × 24 h` for the active engine(s), keeping the newest one. Never touches per-DB, `grants`/`globals` or `MULTI` archives. |
| `sqlbackup.sh --db a,b` and `sqlbackup.sh --db a,b --onefile` | **Skipped completely.** Ad-hoc backups of selected databases, per-DB or `MULTI`, never prune anything. Their archives are pruned later by the next run over all databases. |
| any run with a failed item | **Skipped completely.** The last good dumps of a database whose backup keeps failing are never pruned. |

--- | :--- |
| `sqlbackup.sh` (per-DB run) | Prunes this host's per-DB and `grants`/`globals` files older than `RETENTION_DAYS_DB × 24 h` for active engine(s), keeping the newest archive of every series (a database that is no longer backed up keeps its last archive). Never touches `FULL` or `MULTI` archives. |
| `sqlbackup.sh --full` | Prunes this host's `FULL` archives older than `RETENTION_DAYS_FULL × 24 h` for active engine(s), keeping the newest one. Never touches per-DB archives. |
| `sqlbackup.sh --db <name>` | **Skipped completely.** Ad-hoc single/multi-DB backups never prune existing backups. |
| any run with a failed item | **Skipped completely.** The last good dumps of a database whose backup keeps failing are never pruned. |

---

## 5. Pre-Flight Privilege & Safety Checks

Before modifying files or executing SQL, `preflight_check` validates filesystem permissions and database grants:

1. **Filesystem Access:** Verifies write/execute permissions on `BACKUP_DIR` (or its nearest existing parent during backup) and read permissions on `MYSQL_DEFAULTS_FILE`.
2. **Privilege detection:** the script parses `SHOW GRANTS` of the current session (this includes privileges of the active/default roles, nested roles too) into exact privileges per scope (global, database, table). `CREATE ROUTINE` is not `CREATE`, `DROP ROLE` is not `DROP`, column-level privileges (`SELECT (col)`) do not count as table privileges, and database grants with wildcards (`` `app\_%`.* ``) apply to every matching database.
3. **Adaptive Dump Flags for Restricted Users:**
   * **Missing global `DROP`:** Omits `--add-drop-database` and adds `--no-create-db` during backup. During restore, the archive's `DROP DATABASE` / `CREATE DATABASE` statements are stripped, and the target database is emptied instead: its views and tables are dropped one by one (with foreign-key checks off), or the database is created if it doesn't exist. This works for per-DB and `MULTI` restores, including archives made by an admin (which contain `DROP DATABASE`). Before, those were refused. A per-DB restore also strips `USE` and names the database on the client command line.
     * It needs `DROP` on every table and view of the target (database- or table-level grant), or `CREATE` on the target if it doesn't exist. Otherwise the restore is refused before anything changes, naming the tables.
     * A target created this way gets the server's default character set and collation (the archive's `CREATE DATABASE` is stripped); tables keep their own.
     * On MySQL 8, a view, trigger or routine whose `DEFINER` is an admin account (with `SYSTEM_USER`) can only be dropped or created by a user who also has `SYSTEM_USER`. Such a restore fails and is rolled back.
   * **Missing `DROP` on target DB tables:** Adds `--skip-add-drop-table` during backup so `DROP TABLE IF EXISTS` is omitted.
   * **Missing `PROCESS`:** Adds `--no-tablespaces` automatically on MySQL 8.0+ / MariaDB.
   * **Missing `EVENT`:** Omits `--events` automatically.
   * **Missing `LOCK TABLES`:** Adds `--skip-add-locks` automatically (and strips `LOCK TABLES` / `UNLOCK TABLES` during restore); the dump's own `DROP DATABASE` / `CREATE DATABASE` / `USE` statements are left intact when the user has global `DROP`).
4. **Fail-Fast Destructive Guardrails:**
   * Refuses `--full` backup if the MySQL/MariaDB user cannot read `mysql.user` / `mysql.global_priv` or the PostgreSQL role is not `SUPERUSER`.
   * Refuses `--restore` with users/grants (`--full`, `--grants`, or full-server restore) if the MySQL/MariaDB user lacks `CREATE USER` + `WITH GRANT OPTION` or the PostgreSQL role lacks `CREATEROLE`/`SUPERUSER`.
   * Refuses `--restore` of archives containing `DROP TABLE` statements when the active user lacks `DROP` on the target database. Without global `DROP`, also refuses when the target's tables can't be dropped one by one (see above). Archives containing `DROP DATABASE` (`/*!40000 DROP DATABASE … */`) are no longer refused for users without global `DROP`; that statement is stripped instead.
   * Leaves no orphan `.tmp` files on failure via `trap cleanup EXIT` and atomic `mv` operations. Only the `.tmp` files of the current run are removed, never those of a concurrently running backup.
5. **Run lock:** Backup, restore and expire take an exclusive lock (`flock`, `/run/lock/sqlbackup.lock` or `BACKUP_DIR/.sqlbackup.lock`). A second run is refused while one is active. `--list`, `-ld`, `-lg` and `--dry-run` need no lock and are safe at any time. The lock file is shared by all OS users: it is created (and, on every root run, repaired to) mode `0644`, and users who cannot write it lock it read-only. If it cannot be opened at all (e.g. a `0600` file left by an older version, until the next root run), the run warns and uses the next location.

---

## 5a. Error Handling & Monitoring

* **Database names are data, never code.** PostgreSQL commands that run through `su -l postgres -c` quote every name for the shell and pass it to `pg_dump` as `dbname='…'` (a bare name containing `=` would be read as a connection string); SQL that names databases is sent to `psql` on stdin. MySQL/MariaDB tools receive names as separate arguments, and database lists are read with `-r` so names with `\`, tabs or spaces stay intact.

* **`--silent-ok` failures:** whatever way a run fails (a failing step, a pre-flight refusal, a failed item), the buffered log trace is printed to stderr once, followed by the failing step and line number. A successful silent run prints nothing.

* **Per-item failures do not stop the run.** If the dump of one database (or of the grants/globals) fails, the error is logged, the partial `.tmp` file is removed and the next database is dumped. At the end the run prints a list of all failed items to stderr and exits with code `1`; retention cleanup is skipped for that run.
* **Status files for monitoring:** after a complete, error-free run (not for `--db`, not for `--dry-run`), the script writes
  * `BACKUP_DIR/.last_success` (per-DB runs) or
  * `BACKUP_DIR/.last_success_full` (`--full` runs)

  containing `epoch=`, `timestamp=`, `databases=` and `host=`. Monitoring should alert if `epoch` is older than ~26 h.
* **MySQL users & grants** are exported with `print_identified_with_as_hex = ON` (MySQL ≥ 8.0.17), so `caching_sha2_password` hashes survive the dump/restore round trip unchanged. (MariaDB hashes are plain text and need no conversion.) MySQL 8.0.0–8.0.16 lacks this setting: the export works without it and prints a `[WARN]` line, because accounts whose hash contains binary bytes may need a new password after a restore. Control bytes in such a hash are written as string escapes (`\n`, `\t`, …), so each statement stays on one line, and the restore accepts both account quoting styles (`'u'@'h'` from MySQL < 8.0.17, `` `u`@`h` `` from newer servers).
* **Restore by `--db`** selects archives by the **exact** database name parsed from the file name (`k0003_db5089` no longer matches `k0003_db5089_dev`) and aborts if a requested database has no archive for the chosen timestamp.
* **Choosing the restore timestamp** (when `-t` is not given), per-DB and grants restores pick the newest timestamp that holds the requested set, scoped to `--engine`:
  * `--restore` (everything): the newest **complete** per-DB run. Complete runs (no `--db`, no `--onefile`/`--full`, no failed item for that engine) write a marker `BACKUP_DIR/.complete_<mysql|pg>_<host>_<timestamp>` listing the set's databases and whether it has a `grants`/`globals` archive. A marked set is used only while all of these archives still exist: if `--expire --db x` (or a manual delete) removed `x` from it, the restore skips it with a `[WARN]` line, and if no intact set is left it stops with an error instead of restoring the set without `x`. Markers of older versions (database count only) are checked by count. Markers are pruned together with the per-DB archives, except the newest one. An ad-hoc `--db` backup can therefore never be mistaken for a full set. Directories without markers (backups from older script versions) fall back to the newest archive timestamp and print a warning.
  * `--restore --db a,b`: the newest timestamp at which **every** requested database has an archive. With `--grants`, the grants/globals file must exist at that timestamp too.
  * `--restore --grants`: the newest grants/globals file of each requested engine.
* Only finished archives (`*.sql.gz`, `*.sql.bz2`) are considered; leftover `*.tmp` files of an interrupted run are ignored.
* **Users & grants export errors** (a failed `SHOW CREATE USER` / `SHOW GRANTS`, or a failed account listing) mark the grants step as failed: the incomplete file is discarded, the run exits `1`, and retention cleanup is skipped. MariaDB roles are exported as `CREATE ROLE IF NOT EXISTS` (MariaDB has no `SHOW CREATE ROLE`).

---

## 6. Practical Examples

### Daily & Weekly Cron Jobs

```cron
# Daily at 02:00 — Per-database backups + grants (silent unless an error occurs)
0 2 * * * /usr/local/sbin/sqlbackup.sh --silent-ok

# Weekly on Sunday at 03:00 — Single-file FULL disaster-recovery dump
0 3 * * 0 /usr/local/sbin/sqlbackup.sh --full --silent-ok
```

### Dry-Run Previews (`-n / --dry-run`)

```bash
# Preview a full backup and retention cleanup without creating or deleting files
./sqlbackup.sh -n --full

# Preview a targeted restore with filtered grants before modifying the database
./sqlbackup.sh --dry-run --restore --db app_prod --grants

# Preview which archives would be deleted by --expire
./sqlbackup.sh -n --expire 7
```

### Live Server Inspection (`-ld` and `-lg`)

```bash
# List all live databases on the default engine
./sqlbackup.sh -ld

# List live databases matching a wildcard across both MySQL/MariaDB and PostgreSQL
./sqlbackup.sh -ld --engine=all --db='prod_*'

# List all live users, roles, and privileges
./sqlbackup.sh -lg

# List only accounts/roles that have grants on databases matching 'shop_*'
./sqlbackup.sh -lg --db='shop_*'
```

### Ad-Hoc & Multi-Database Backups

```bash
# Backup a single database into its own archive (skips retention cleanup)
./sqlbackup.sh --db app_prod

# Bundle two related databases + users/grants into one MULTI archive
./sqlbackup.sh --db app_prod,app_auth --onefile

# Run as an unprivileged application user with custom credentials and output directory
./sqlbackup.sh --credentials ~/.my.app.cnf -d ~/db_backups --db app_prod
```

### Listing & Expiring Archives

```bash
# List all stored archives across all engines
./sqlbackup.sh -l --engine=all

# List all archives (both per-DB and MULTI bundles) containing databases matching 'app_*'
./sqlbackup.sh -l --db='app_*'

# List only user/grant archives
./sqlbackup.sh -l --grants

# Delete per-DB backups older than 7 days (interactive confirmation)
./sqlbackup.sh --expire 7

# Delete FULL backups older than 30 days without prompting
./sqlbackup.sh --expire 30 --full --yes

# Remove all archives of a decommissioned host from a shared backup directory
./sqlbackup.sh --expire 0 --from-host oldweb02 --include-latest --engine all
```

### Disaster Recovery & Point-in-Time Restores

```bash
# Restore a single database from the latest backup (does NOT touch users/grants)
./sqlbackup.sh --restore --db app_prod

# Restore a single database AND only the users/grants scoped to that database
./sqlbackup.sh --restore --db app_prod --grants

# Restore a specific older snapshot by timestamp
./sqlbackup.sh --restore --db app_prod -t 2026-12-04_2107

# Restore a multi-database --onefile bundle (order of --db names does not matter)
./sqlbackup.sh --restore --db app_auth,app_prod --onefile --grants

# Make a test copy of a production database (fresh backup + restore under the new name)
./sqlbackup.sh --clone --db app_prod --to-db app_test --yes

# Development copies of three databases from one MULTI archive, with their accounts' rights
./sqlbackup.sh --clone --onefile --grants --db db1,db2,db3 --to-db db1_dev,db2_dev,db3_dev --yes

# Restore yesterday's archive of app_prod next to the live database, for comparison
./sqlbackup.sh --restore --db app_prod --to-db app_prod_0412 -t 2026-12-04_0200

# Restore on a replacement machine from a share that holds several hosts' backups
./sqlbackup.sh --restore --from-host web01 --engine all

# Full disaster recovery or major-version upgrade restore (e.g., MySQL 8.0 -> 8.4)
./sqlbackup.sh --restore --full --engine mysql
```

---

## 7. Testing

The integration test suite `sqlbackup-test.sh` exercises backup, restore, list and expire against real MySQL/MariaDB and PostgreSQL servers (see `sqlbackup-test.md`). It is destructive, so run it in throwaway containers with the matrix runner:

```bash
./sqlbackup-matrix.sh
```

This tests MySQL 8.0.16/8.0/8.4/9.7, MariaDB 10.11/11.4/12.3 (locally and as a remote TCP client), MySQL with the `validate_password` policy `STRONG`, PostgreSQL 10/16/19 and a combined MariaDB + PostgreSQL host (`--engine all`) and exits non-zero if any of them fails.
