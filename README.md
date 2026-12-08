# sqlbackup

A self-contained Bash tool for backing up, restoring, cloning and expiring
**MySQL 8.0+**, **MariaDB 10.4+** and **PostgreSQL 10+** databases.

- **Archive types:** per-database archives, multi-database bundles (`--onefile`) and full disaster-recovery dumps (`--full`), compressed with pigz, pbzip2 or gzip.
- **Users & grants:** exported with every backup and restored idempotently: missing accounts are created, existing ones reset, the restoring account is never touched. MySQL roles and MariaDB's `PUBLIC` role are handled.
- **Restore safety:** the current database is kept (PostgreSQL: renamed aside; MySQL/MariaDB: safety dump) until the restore has succeeded, and rolled back if it fails. `--restore-fast` skips this for one run.
- **Clone:** `--clone --db app --to-db app_test` takes a fresh backup and restores it under a new name. This works for several databases at once (`--db a,b --to-db a_dev,b_dev`), optionally with the accounts' rights (`--grants`).
- **Retention:** applied by runs over all databases, with separate periods for per-DB/`MULTI` and `FULL` archives. The newest backup of every database is never deleted. `--expire` uses the same rules.
- **Safe for unusual names:** database names with spaces, quotes, `-`, `$(…)` or reserved words are encoded in file names and never run as shell code.
- **Restricted accounts:** detects the privileges of the account it runs as and adapts dump/restore options (e.g. no `DROP DATABASE` without global `DROP`), or refuses early with a reason.
- **Cron-friendly:** `--silent-ok` prints nothing on success, and a lock prevents overlapping runs. Status files support monitoring, and several hosts can share one backup directory.

## Quick start

```bash
# MySQL/MariaDB credentials in ~/.my.cnf (mode 0600), backups go to /var/backup/sql
./sqlbackup.sh --help

./sqlbackup.sh                                   # per-database backup of all databases
./sqlbackup.sh --full                            # single-file disaster-recovery dump
./sqlbackup.sh -l                                # list archives
./sqlbackup.sh --restore --db app_prod           # restore one database (latest backup)
./sqlbackup.sh --clone --db app_prod --to-db app_test --yes
./sqlbackup.sh --expire 7 --yes                  # delete archives older than 7 days

# PostgreSQL (run as root or postgres):
SQLBACKUP_ENABLE_POSTGRES=true ./sqlbackup.sh --engine all
```

Example cron jobs:

```cron
0 2 * * * /usr/local/sbin/sqlbackup.sh --silent-ok
0 3 * * 0 /usr/local/sbin/sqlbackup.sh --full --silent-ok
```

## Documentation

| File | Contents |
| :--- | :--- |
| [`sqlbackup.md`](sqlbackup.md) | Configuration, archive naming, all options, restore/retention rules, privilege checks, examples |
| [`sqlbackup-test.md`](sqlbackup-test.md) | Test suite and container test matrix |

## Testing

`sqlbackup-test.sh` is an integration test suite. It creates its own databases and accounts, runs every backup, restore, clone and expire scenario and removes everything again. Phase 5 restores a full dump over the whole server, so run it on **development systems only**.

`sqlbackup-matrix.sh` runs the suite in throwaway podman or docker containers against MySQL 8.0.16 to 9.7 (including a strict password policy and remote TCP clients), MariaDB 10.11 to 12.3, mixed MySQL/MariaDB client and server tools, PostgreSQL 10 to 19, and a combined MariaDB + PostgreSQL host:

```bash
./sqlbackup-matrix.sh                 # all default targets
./sqlbackup-matrix.sh mariadb:11.4 postgres:16
```

## Requirements

- Bash 4.4+, coreutils, findutils, `gzip` (optional: `pigz` / `pbzip2`), `flock` (util-linux)
- MySQL/MariaDB client tools (`mysql`/`mariadb`, `mysqldump`/`mariadb-dump`)
- PostgreSQL client tools (`psql`, `pg_dump`, `pg_dumpall`), run as `root` or `postgres`

## License

[MIT No Attribution (MIT-0)](LICENSE)
