# Database releases

## Deployment

From the trusted VPS checkout with [operator setup](#setup-reference), use the last
verified SQL commit in the private VPS `live-beta.txt` and the fetched main tip.

```sh
ops/db-release.py deploy <deployed-sql-sha> <reviewed-main-sha> --apply
```

The runner checks the migration ledger and plan, takes a private backup with a
checksum, restores it without networking and rehearses the SQL. It rechecks the
source before applying and verifies the ledger afterward. Omit `--apply` to stop
after rehearsal.

Only committed migrations run. The runner cannot tell whether deployed Edge
Functions work with the new schema. Check compatibility separately when they
depend on each other.

For optional data checks, the private state directory accepts either or both of
these files. Each runs read-only and must return a single true value.

- `checks/<base-sha>.restore.sql` runs on the restored copy before migration.
- `checks/<release-sha>.smoke.sql` runs after rehearsal and again after live apply.
  A failure after apply does not roll back the migration.

A failed apply may leave partial changes. Inspect the affected objects and ledger
before retrying. A source restore is a separate decision. A host crash can leave
`neckardt-rehearsal-*` containers behind.

## Before merge

Git-only preflight lists pending migrations against the same SQL baseline and
checks their history using the fetched `origin/main`. It needs no operator state.

```sh
ops/db-release.py preflight <deployed-sql-sha> <candidate-sha>
```

## Setup reference

The dedicated VPS uses pinned SSH, the existing `ubuntu` login, a trusted checkout,
Python 3.11+, PostgreSQL 17 clients and Supabase CLI 2.75.0. Verify the setup with
disposable data before handling live backups.

- Set `NECKARDT_APPS_RUNNER_DIR` to the operator’s mode-0700 state directory outside all worktrees. Store `root.crt` (the verified CA) and `config.json` there. Configure `host`, `port`, `database`, `user`, `passfile` (absolute path) and `image` (local PostgreSQL image digest). Use the verified session endpoint and point `passfile` at the owner’s existing VPS-local mode-0600 `~/.pgpass`. The runner verifies the TLS certificate and hostname.
- Use the operator's rootless Docker engine with `export DOCKER_HOST="unix:///run/user/$(id -u)/docker.sock"`. An existing restricted system Docker installation can use the default socket. Limit release access to the authorized VPS owner session. Keep the socket, credentials and backups private to that login and out of public PR jobs. The rehearsal image must support the PostgreSQL 17 entrypoint, PostgreSQL as PID 1, and the source roles, locale and extensions. For Live Beta, use the official Supabase PostgreSQL 17.12 image by local digest and set `"supabase_rehearsal": true` in `config.json`.
- Keep mode-0600 dumps on the VPS in the mode-0700 state directory. For this dedicated VPS, host-local storage with operator-only access is sufficient. Schedule operator-owned daily cleanup of runner dumps older than seven days under `runner.lock`. Backups cover ordinary database rows, including Auth rows, definitions, ACLs, ownership, sequences and large objects. Check extension-managed data separately. Role definitions, tablespaces, platform secrets, external files and Storage object bytes require separate recovery arrangements.

Run `ops/test-db-release.sh postgres:17` to test with a disposable TLS source and isolated restore. Pass the pending SQL file as a second argument to also verify that the pinned CLI plans that file alone against the pinned baseline. For diagnostics, `backup <deployed-sha>` makes only a backup and `rehearse <deployed-sha> <candidate-sha>` stops after local verification.

Before merge, the deploy operator can run `ops/db-release.py rehearse-candidate <deployed-sha> <candidate-sha>` from the trusted checkout. After exact review and explicit authorization for the selected archive, create a mode-0600 `<candidate-sha>.rehearsal.json` in private state with `base`, `migration` (one SQL filename), `archive` (existing runner archive basename) and `sha256` (verified archive digest). The runner uses a checkout of fetched main. It reads candidate SQL from Git without checking it out and uses the existing archive in isolation.
