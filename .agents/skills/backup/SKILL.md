---
name: backup
description: Export a private Drive row snapshot when requested. Live Beta uses the VPS runner.
---

[The VPS runner](../../../ops/README.md) handles scheduled backups and SQL releases.
This separate Drive export contains every local table outside system schemas,
including Auth credentials and Storage metadata. Recovery needs matching definitions.
The file excludes catalogs, views, sequence state, roles and stored object bytes.

Only the authorized private backup operator handles credentials, snapshots or retention.
Use the verified project and the owner's verified private My Drive destination.
Keep payloads and temporary files out of Git, logs and chat. Share only safe status.

## Row snapshot

[Snapshot helper](snapshot.mjs) commands run with Node. For this export, the commit
identifies the most recent successful Pages deployment.

- `inventory` emits catalog SQL. Feed its complete ordered result to `sql <deployed-sha>`.
- The emitted SQL captures and checks the catalog and rows in one snapshot.
  No row means rediscover the inventory. Restricted, foreign or incomplete results fail.
- `save <private-directory>` accepts the single result object with the original payload
  string and checksum. It returns the verified filename and SHA-256.

Verify the private destination before upload and the owner, permissions and
downloaded checksum afterward.
Reuse only identical files. Rehearse recovery in a disposable database with matching
schemas, types, dependencies and triggers. Compare restored rows in both directions,
including duplicates. A live restore requires its own decision.

## Optional Drive retention

[Retention](retention.mjs) prints a plan for the dedicated folder only. It takes the
newly verified file ID and the complete list of non-trashed `[{id,name}]` entries on stdin.
It keeps the newest snapshot and progressively coarser historical checkpoints.

Pruning depends on a verified round trip, successful recovery rehearsal and exclusive
folder access. Check each proposed file's ID, parent, private owner, filename, format,
header and downloaded checksum against the plan. Use Drive Trash, preserve uncertain
files and verify the retained copies. Other folders are outside scope.
