# Database releases

## Before merge

For a migration, fetch `origin/main` and run this Git-only check with the approved runner
and the last verified **SQL** SHA from the private VPS `live-beta.txt`.

```sh
ops/db-release.py preflight <deployed-sql-sha> <candidate-sha>
```

Check that the listed migrations are exactly the intended changes. Resolve unsupported diffs,
unrelated SQL or missing old-schema compatibility before merging. For mixed releases plan the
[Edge verification and hold](#sql-with-previously-deployed-edge-functions) below. Preflight
reads no operator state or hosted data. Live ledger checks, backup and rehearsal still run at deploy.

## Deployment

**One-time setup.** Through a pinned SSH connection to the dedicated release VPS, use the existing VPS owner login (`ubuntu`) and a mode-0700 state directory outside every worktree. Install the trusted runner, Python 3.11+, Git, PostgreSQL 17 clients and Supabase CLI 2.75.0. Prepare the local digest-pinned PostgreSQL 17 rehearsal image, database settings and two read-only checks described below. Pass disposable verification on the same setup before exporting hosted data.

Fetch trusted `origin/main`, confirm the exact reviewed main tip and deployed base, and serialize database deployment writers. Verify backup coverage and the required CI, reviews and approvals under the [PR skill](../.agents/skills/pr/SKILL.md). Run from the trusted operator checkout:

```sh
ops/db-release.py deploy <deployed-sha> <reviewed-main-sha> --apply
```

1. Check the source ledger and dry-run plan, then dump PostgreSQL to a private VPS-local archive and verify its checksum.
2. Restore the archive into a fresh local PostgreSQL instance with networking disabled.
3. Check the restored baseline and apply the exact appended migration locally.
4. Verify the local ledger and smoke check.
5. Recheck the Live Beta ledger and plan, apply the same migration, then verify the live ledger and smoke check.

The runner stops if any step fails. If Live Beta was touched, inspect the ledger and affected objects before retrying. A source restore requires a separate operator decision. After a host crash, check for leftover `neckardt-rehearsal-*` containers. Supabase config and historical migration edits stop before backup.

## SQL with previously deployed Edge Functions

For the exact fetched Live Beta main tip, `rehearse` and `deploy` can accept one appended migration alongside edits to existing regular `.ts` sources in deployed function directories. Shared files, dependency manifests, file additions, deletions, renames and mode changes under the functions directory stop the run. Pre-merge candidate rehearsal remains SQL-only.

Coordinate a hold with the writers who can deploy the affected functions. During the hold, read back their active deployments from the verified project. Compare each deployed source and its dependencies to the release, check the version and bundle digest, and pass an old-schema smoke with synthetic fixtures. Verify the JWT settings against the release’s `config.toml`. Live Beta also requires the existing gateway JWT check for `recall-grade`. If the Edge deployment came from an earlier merge, confirm its function sources still match the current reviewed main tip. Keep the detailed evidence in private operator state.

Create an operator-owned mode-0600 `<release-sha>.edge.json` in the state directory. Set `project` to the verified Live Beta project ref, `base` to the deployed database SHA, `release` to the full reviewed main SHA, `migration` to the single pending filename and `apply_before` to the latest authorized time to start the SQL write in Unix seconds. Key `functions` by exactly the affected slugs. Each record contains the following evidence.

- `tree` from `git rev-parse <release-sha>:apps/backend/supabase/functions/<slug>` after comparing the deployed sources.
- `version`, `ezbr_sha256` and `verify_jwt` from the active hosted deployment.
- `passed_smoke` identifying the passing old-schema smoke evidence.

The runner checks the fetched main tip and receipt before backup and again immediately before live apply. The operator attests to hosted state. Withdraw the receipt if an affected deployment changes or the hold breaks. Keep the writers on hold until the operator has verified the SQL ledger, smoke and affected deployments, or inspected the outcome of a failure. Release the hold explicitly and remove the receipt. A retry needs fresh verification. All five database steps above still apply.

## Setup reference

- Set `NECKARDT_APPS_RUNNER_DIR` to the private state directory. Store `root.crt` (the verified CA) and `config.json` there. Configure `host`, `port`, `database`, `user`, `passfile` (absolute path) and `image` (local PostgreSQL image digest). Use the verified session endpoint and point `passfile` at the owner’s existing VPS-local mode-0600 `~/.pgpass`. The runner verifies the TLS certificate and hostname.
- Use the operator's rootless Docker engine with `export DOCKER_HOST="unix:///run/user/$(id -u)/docker.sock"`. An existing restricted system Docker installation can use the default socket. Limit release access to the authorized VPS owner session. Keep the socket, credentials and backups private to that login and out of public PR jobs. The rehearsal image must support the PostgreSQL 17 entrypoint, PostgreSQL as PID 1, and the source roles, locale and extensions. For Live Beta, use the official Supabase PostgreSQL 17.12 image by local digest and set `"supabase_rehearsal": true` in `config.json`.
- Put operator-reviewed queries in `checks/<base-sha>.restore.sql` and `checks/<release-sha>.smoke.sql`. Each must return exactly one boolean. Keep customer values out of query text.
- Keep mode-0600 dumps on the VPS in the mode-0700 state directory. For this dedicated VPS, host-local storage with operator-only access is sufficient. Schedule operator-owned daily cleanup of runner dumps older than seven days under `runner.lock`. Backups cover ordinary database rows, including Auth rows, definitions, ACLs, ownership, sequences and large objects. Check extension-managed data separately. Role definitions, tablespaces, platform secrets, external files and Storage object bytes require separate recovery arrangements.

Run `ops/test-db-release.sh postgres:17` to test with a disposable TLS source and isolated restore. Pass the pending SQL file as a second argument to also verify that the pinned CLI plans that file alone against the pinned baseline. For diagnostics, `backup <deployed-sha>` makes only a backup and `rehearse <deployed-sha> <candidate-sha>` stops after local verification.

Before merge, the deploy operator can run `ops/db-release.py rehearse-candidate <deployed-sha> <candidate-sha>` from the trusted checkout. After exact review and explicit authorization for the selected archive, create a mode-0600 `<candidate-sha>.rehearsal.json` in private state with `base`, `migration` (one SQL filename), `archive` (existing runner archive basename) and `sha256` (verified archive digest). The runner needs the same read-only checks and fetched main. It reads candidate SQL from Git without checking it out and uses the existing archive in isolation.
