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

## Foreground and storage

Only a visible, active Photos page preparing local copies or preview evidence should request the idle timer. The owner can disable this in Camera setup. Stop the request on cover, exit, scene inactivity, pause, failure or completion. The accessory reader stops on background. Reconnect to resume the missing slots. Background URLSession uploads and remote waiting run independently of the display setting. A force quit can cancel transfers and prevent iOS from relaunching the app. On next open, reconcile remote status and preserve uncertain writes for manual verification.

Compare known outstanding original bytes with available important-use capacity before admission. Preview, scratch and database bytes also need headroom. If the disk fills during staging, report remaining bytes and available space when measurable. Preserve prior copies, keep missing slots pending and leave every camera file alone.

## Candidate upload is independent of final selection

1. Supply the agent with low-bandwidth previews, local Vision evidence, subject sharpness and relevant crops. Preserve uncertain and close alternatives. The agent decides when to inspect another crop or request full RAWs, including several in a single burst. There is no automatic exclusion by score, ratio or burst. A final target of three keeps can justify many more than three candidates.
2. Before submitting, check the whole proposed list against staged file sizes, measured payload rate to the actual endpoint, remaining storage and a render budget. Show the proposed count, bytes, estimate, renders and unresolved frames. A slow or unmeasured path calls for a smaller prioritized proposal or a pause. A verified faster path can support a wider one. Allow an explicit byte override without bypassing storage or render limits. Never silently trim, discard, switch routes or infer speed from Wi-Fi. There is no home Mini broker today.
3. The directed server accepts one preview selection per catalog. Resolve constraints before publication. Re-edit uses already requested frames. Expanding after publication currently needs reprocessing or a new server contract. A worker omission never grants disposal rights. Final curation and an explicit owner lock are separate from the request for evidence.

`CameraInventory.candidateCost` is a Debug-only preflight for the prototype. Resolve the agent’s numbered frames against the current catalog. Bind each to the owner, batch, original parent and slot, as with the local `BurstEvidence` scope. Reject duplicate, stale or foreign requests. A request does not start a transfer or alter curation. Use the service’s confirmed bytes/s. Only successful photo storage responses at the original destination qualify. A multipart acknowledgement counts that part alone. An RPC, failed attempt, partial progress or status reconciliation counts zero. Overlapping requests share elapsed time. The latest 128 responses within 60 seconds provide a bounded estimate. Intervals below half a second, path changes, a fresh service and stale samples give an unknown rate. Path observations only invalidate a rate. Pass storage remaining **after** reserving previews, outputs, temporary files and other work. An owner-specified transfer ceiling replaces the time estimate only. No new automatic dispatch is enabled. The direct object limit is 50 MiB, followed by sequential 32 MiB parts through 128 MiB. Three concurrent RAW uploads may each need one scratch part. Reserve additional space for interrupted background attempts. Three worker jobs share one local render slot. Use observed render throughput and queue depth separately from the transfer estimate.

As an illustration, 100 candidates of 50 MiB each take about 35 minutes at 20 Mbps or 42 seconds at 1 Gbps before overhead. Both rates are examples. The budget is evaluated against the actual proposed originals and actual endpoint measurements, independent of how many photos will eventually be kept.

## Identity and evidence

- Within an owner's local store, use batch + original parent job + slot for an occurrence. The selected child points back to that slot. Match card contents with SHA-256 over the full original. Renames and transport changes can share a digest. A rerun owns another occurrence. Neither filename, time, size, `seen`, an empty job queue nor a server terminal flag proves disposal is safe.
- `ImportHistory.cameraInventory(batch)` joins the saved import list with slot, source, digest, local presence, curation, child, result edition and actual export time. `local` checks regular-file status and length, plus a full digest when a binding exists. A metadata-only legacy row carries no content proof. An old or incomplete batch can have fewer rows than planned. Never infer a missing outcome. The existing store is local to this account and install in Application Support, excluded from backup. Deleting the app can lose the journal.
- On an ordinary authenticated reconnect, reuse the camera digest comparison to check **every matching occurrence** under that account. Revalidate local bytes on each detected connection. If missing or damaged, fetch into private scratch and check the complete digest again before publishing an append-only repair beside the slot. Existing and damaged bytes remain untouched. A crash before publication can retry, and a crash after publication rediscovers the verified file. A bad copy, insufficient capacity, owner change or missing proof never creates a save receipt or clears a decision. Reprocess remains a separate deliberate import. Avoid uninstalling Muffly and keep the original card.
- Join current jobs, issues, suggestions and pending review receipts by job ID. Retry in groups of eligible jobs. Persist pending before dispatch and reconcile ambiguous sends through status. A retry may leave the worker failed. Diagnostics expire and cannot substitute for receipts. Progress and account scope must survive a view change.
- The client still downloads results and may auto-save under the existing import policy. Curation, Skip, auto-save, a review Dismiss and a web choice are **not** a final lock. The journal retains RAWs in all of these cases. Their storage use accumulates. Camera/card deletion, pruning and historical backfill are disabled.

## Draft selection protocol

The test fixture exercises one immutable owner/batch snapshot containing every slot, source digest, edit and edition. Apply a complete explicit keep/reject map atomically. Reject stale revisions, unknown or missing frames, mismatched bytes and cross-owner requests. Exact replay is idempotent. Resolve a keep only with the matching successful Photos callback checkpoint. A write in progress, user verification alone, preview-only sample, failed write or remote acknowledgement cannot supply that proof. A reject requires an explicit locked decision. Both outcomes are informational. A missing or conflicting identity always takes priority and stays on hold.

The lock is **test only**. Shipping choice-before-download requires an agreed owner confirmation and edit revision contract plus server retention until the phone has acknowledged the durable result. Today the worker can remove server inputs on ready, and results after terminal receipts. Protecting the phone copy is essential. No server or camera cleanup change is part of this work.

## Reference workflows

[Photo Mechanic incremental ingest](https://camerabits.freshdesk.com/support/solutions/articles/48001252560--legacy-ingesting-photos) distinguishes prior ingest history from a new copy. [Lightroom flags](https://helpx.adobe.com/lightroom-classic/desktop/organize-photos-in-lightroom-classic/flag-label-rate-photos.html) support provisional picks and rejects. [Apple Photos import](https://support.apple.com/en-ie/guide/photos/pht6c803201/12.0/mac/27) separates copying from the decision to remove camera items.
