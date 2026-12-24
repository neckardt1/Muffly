# Database releases

## Before merge

The Git-only preflight shows the migration set and any required Edge evidence
before merge. It compares the candidate against the last verified **SQL** SHA in
the private VPS `live-beta.txt` and uses the fetched `origin/main`.

```sh
ops/db-release.py preflight <deployed-sql-sha> <candidate-sha>
```

## Deployment

From the trusted VPS checkout with [operator setup](#setup-reference), one command
backs up, rehearses and applies the release.

```sh
ops/db-release.py deploy <deployed-sql-sha> <reviewed-main-sha> --apply
```

The runner checks the live ledger and plan, makes a private backup with a checksum,
restores it without networking and tests the migration there. It rechecks the live
plan before applying and verifies the ledger and smoke query afterward. Without
`--apply` it stops after rehearsal.

A failed apply may leave partial changes. Inspect the affected objects and ledger
before retrying. A source restore is a separate decision. A host crash can leave
`neckardt-rehearsal-*` containers behind.

## SQL with previously deployed Edge Functions

For the exact fetched Live Beta main tip, `rehearse` and `deploy` can accept one appended migration alongside edits to existing regular `.ts` sources in deployed function directories. Shared files, dependency manifests, file additions, deletions, renames and mode changes under the functions directory stop the run. Pre-merge candidate rehearsal remains SQL-only.

The operator verifies deployed function state. Hold affected deployments steady
until SQL verification or failure inspection is complete.
Compare active code and dependencies with the release, including earlier Edge merges.
Smoke-test against the old schema with synthetic data. Live Beta keeps the gateway
JWT check on `recall-grade` in addition to function-level authentication.

Create an operator-owned mode-0600 `<release-sha>.edge.json` in the state directory. Set `project` to the verified Live Beta project ref, `base` to the deployed database SHA, `release` to the full reviewed main SHA, `migration` to the single pending filename and `apply_before` to the latest authorized time to start the SQL write in Unix seconds. Key `functions` by exactly the affected slugs. Each record contains the following evidence.

- `tree` from `git rev-parse <release-sha>:apps/backend/supabase/functions/<slug>` after comparing the deployed sources.
- `version`, `ezbr_sha256` and `verify_jwt` from the active hosted deployment.
- `passed_smoke` identifying the passing old-schema smoke evidence.

The runner checks the fetched tip and receipt before backup and again before apply.
Withdraw the receipt if a deployment changes. Release the hold and remove the
receipt afterward. A retry needs current evidence.

## Setup reference

The dedicated VPS uses pinned SSH, the existing `ubuntu` login, a trusted checkout,
Python 3.11+, PostgreSQL 17 clients and Supabase CLI 2.75.0. Verify the setup with
disposable data before handling live backups.

- Set `NECKARDT_APPS_RUNNER_DIR` to the operator’s mode-0700 state directory outside all worktrees. Store `root.crt` (the verified CA) and `config.json` there. Configure `host`, `port`, `database`, `user`, `passfile` (absolute path) and `image` (local PostgreSQL image digest). Use the verified session endpoint and point `passfile` at the owner’s existing VPS-local mode-0600 `~/.pgpass`. The runner verifies the TLS certificate and hostname.
- Use the operator's rootless Docker engine with `export DOCKER_HOST="unix:///run/user/$(id -u)/docker.sock"`. An existing restricted system Docker installation can use the default socket. Limit release access to the authorized VPS owner session. Keep the socket, credentials and backups private to that login and out of public PR jobs. The rehearsal image must support the PostgreSQL 17 entrypoint, PostgreSQL as PID 1, and the source roles, locale and extensions. For Live Beta, use the official Supabase PostgreSQL 17.12 image by local digest and set `"supabase_rehearsal": true` in `config.json`.
- Put operator-reviewed queries in `checks/<base-sha>.restore.sql` and `checks/<release-sha>.smoke.sql`. Each must return exactly one boolean. Keep customer values out of query text.
- Keep mode-0600 dumps on the VPS in the mode-0700 state directory. For this dedicated VPS, host-local storage with operator-only access is sufficient. Schedule operator-owned daily cleanup of runner dumps older than seven days under `runner.lock`. Backups cover ordinary database rows, including Auth rows, definitions, ACLs, ownership, sequences and large objects. Check extension-managed data separately. Role definitions, tablespaces, platform secrets, external files and Storage object bytes require separate recovery arrangements.

Run `ops/test-db-release.sh postgres:17` to test with a disposable TLS source and isolated restore. Pass the pending SQL file as a second argument to also verify that the pinned CLI plans that file alone against the pinned baseline. For diagnostics, `backup <deployed-sha>` makes only a backup and `rehearse <deployed-sha> <candidate-sha>` stops after local verification.

Before merge, the deploy operator can run `ops/db-release.py rehearse-candidate <deployed-sha> <candidate-sha>` from the trusted checkout. After exact review and explicit authorization for the selected archive, create a mode-0600 `<candidate-sha>.rehearsal.json` in private state with `base`, `migration` (one SQL filename), `archive` (existing runner archive basename) and `sha256` (verified archive digest). The runner needs the same read-only checks and fetched main. It reads candidate SQL from Git without checking it out and uses the existing archive in isolation.
