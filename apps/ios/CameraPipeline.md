# Photos pipeline contract for the prototypes

This describes the camera RAW path. A phone-picker still, video, companion JPEG and camera RAW have different lifecycles. These are data and action boundaries. The layout is open.

## What to expose

| Observation | Next safe action |
| --- | --- |
| Camera absent, nothing needs its bytes | Connect a card at any time. Existing queued batches may continue. |
| Discovering, comparing, reading or missing verified frames | Leave the camera connected. Show copied / planned for this connection, known duplicates separately. A missing source needs the matching card. |
| All reads and preview fallbacks finished and the copy queue committed | Disconnect when the importer reports `safeToUnplug`. Account for the iOS foreground constraint separately with `canBackground`. Neither implies a backup or permission to erase. |
| Previews, shortlist, selected RAWs, rendered edits and phone delivery | Show stage-specific denominators by batch. Count multipart as one original. A rendered result may be waiting for the other edits. Report whether the wait is for the worker, network, curator or owner. |
| Paused, offline, Wi-Fi policy, storage, access, stale progress or a failed job | Show the blocker, last **change** of durable state and relevant action. Resume, restore access, reconnect or retry eligible work. A successful poll or retry request is not progress. Keep failed jobs visible alongside successful ones. |
| Interrupted add-only Photos write | Ask for a Photos check before any second write. Record manual verification separately. A lost server reply only needs acknowledgement replay. |
| Ready for selection | Account for every original including omissions. Allow inspection and revisions. Explain the exact keep, reject and unresolved counts before an explicit full-batch commitment. No implicit reject by absence. |
| Locked, pending export | Download or resume only the chosen edits in the proposed workflow. Show saved / kept and pending acknowledgements separately. Retain every unresolved file. |
| Camera reconnected | Compare bytes. Separate known, unrelated new, interrupted, held, recovery and completed outcomes. Show conflicts when a rerun or duplicate is unresolved. No automatic camera operation. |

## Identity and evidence

- Within an owner's local store, use batch + original parent job + slot for an occurrence. The selected child points back to that slot. Match card contents with SHA-256 over the full original. Renames and transport changes can share a digest. A rerun owns another occurrence. Neither filename, time, size, `seen`, an empty job queue nor a server terminal flag proves disposal is safe.
- `ImportHistory.cameraInventory(batch)` joins the saved import list with slot, source, digest, local presence, curation, child, result edition and actual export time. `local` is a size and regular-file check. Verify bytes again before relying on them. An old or incomplete batch can have fewer rows than planned. Never infer a missing outcome. The existing store is local to this account and install in Application Support, excluded from backup. Deleting the app can lose the journal.
- Join current jobs, issues, suggestions and pending review receipts by job ID. Retry in groups of eligible jobs. Persist pending before dispatch and reconcile ambiguous sends through status. A retry may leave the worker failed. Diagnostics expire and cannot substitute for receipts. Progress and account scope must survive a view change.
- The client still downloads results and may auto-save under the existing import policy. Curation, Skip, auto-save, a review Dismiss and a web choice are **not** a final lock. The journal retains RAWs in all of these cases. Their storage use accumulates. Camera/card deletion, pruning and historical backfill are disabled.

## Draft selection protocol

The test fixture exercises one immutable owner/batch snapshot containing every slot, source digest, edit and edition. Apply a complete explicit keep/reject map atomically. Reject stale revisions, unknown or missing frames, mismatched bytes and cross-owner requests. Exact replay is idempotent. Resolve a keep only with the matching successful Photos callback checkpoint. A write in progress, user verification alone, preview-only sample, failed write or remote acknowledgement cannot supply that proof. A reject requires an explicit locked decision. Both outcomes are informational. A missing or conflicting identity always takes priority and stays on hold.

The lock is **test only**. Shipping choice-before-download requires an agreed owner confirmation and edit revision contract plus server retention until the phone has acknowledged the durable result. Today the worker can remove server inputs on ready, and results after terminal receipts. Protecting the phone copy is essential. No server or camera cleanup change is part of this work.

## Reference workflows

[Photo Mechanic incremental ingest](https://camerabits.freshdesk.com/support/solutions/articles/48001252560--legacy-ingesting-photos) distinguishes prior ingest history from a new copy. [Lightroom flags](https://helpx.adobe.com/lightroom-classic/desktop/organize-photos-in-lightroom-classic/flag-label-rate-photos.html) support provisional picks and rejects. [Apple Photos import](https://support.apple.com/en-ie/guide/photos/pht6c803201/12.0/mac/27) separates copying from the decision to remove camera items.
