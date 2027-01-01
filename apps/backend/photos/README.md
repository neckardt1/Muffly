# Camera imports

Use the existing Supabase project, publishable key and the user's signed-in password session.
Each newly discovered card import has a private editorial ID. Keep the ordered local shot IDs, original
capture dates and a lowercase UUID on the phone. Send no names, paths or EXIF in the manifest.

## Optional video suggestions

**Ask Dot** creates one `muffly.work.ready` item of kind `video.previews.ready`. Use the verified work owner and its batch UUID reference. Only the trusted operator can read the contact sheets and reply. Fetch privately, keeping image data out of logs. The frames run left to right, top to bottom in up to four columns. Each clip has a base64 JPEG, frame times (`samples_ms`), duration in milliseconds, dimensions, frame rate and codec. No movies, audio, paths or original filenames are sent.

```sql
select clips from muffly_private.video_reviews
where owner_id = $1 and batch = $2 and clips is not null;

select muffly_private.video_suggest($1, $2, $3::jsonb);
```

Pass an array such as `[{"clip":2,"start_ms":1200,"end_ms":3700,"note":"The camera settles here."}]`. Clip numbers start at one. Use at most one in-bounds range per clip, with an exclusive end and a note of up to 240 characters. An empty array is valid. The phone leaves the selection to the user. Replying resolves the work and clears the JPEGs. The same reply can be retried. Withdrawing or finishing clears both images and suggestions, and a late upload cannot reopen a closed batch.

## Batch curation

New imports use `photo_begin_directed` with a job UUID, formats, a stable import UUID,
a zero-based part index and the part count. A batch contains either camera RAWs
(`arw`, `dng`) or supplied stills (`heic`, `heif`, `jpg`, `jpeg`). The existing
`need_raw` stage requests a shortlisted original in its actual format. Bursts carry files. A reconnected card retains
unfinished parts and starts a separate import for new shots. Skipping a part leaves holes
in the frame numbers. Older `photo_begin_batch` imports keep their original workflow.

The worker prepares stripped, numbered inspection images and contact sheets. It releases
its tickets before Dot chooses originals (`photo.previews.ready`) and again before Dot chooses
keepers from the edits (`photo.edits.ready`). These waits do not expire. Open work and
the private VPS inbox survive a missed wake. Current working catalogs remain available
until completion. The worker deletes old inspection images after seven days.

The first JSON line for a selected batch includes its optional owner-written
`focus_note` at both decisions. For example, “top three only” limits the final
selection to three even if several more clear the save threshold. A request
for everyone to be represented can guide the shortlist. Dot interprets the
note in context. The ordinary save preference applies to the resulting picks.
The private note stays with the batch, outside the work event and renderer.

Run `python3 -B apps/backend/photos/curate.py --owner EMAIL` on the VPS for the confirmed
account's inbox. Add `--batch UUID` for the current catalog ID, page counts, job IDs and
receipts. Add `--sheet previews` or `--sheet edits` with `--page N` or `--frame N` to
read a JPEG. Redirect to a private file with a restrictive umask. The catalog ID changes
after re-editing. Pass the ID you inspected with `--catalog UUID` and one of these commands.
Supply a JSON list on stdin. Retrying the same catalog, action and JSON returns the
current status without repeating the work. Conflicting retries fail.

- `--apply select` accepts e.g. `[{"frame":1,"ev":0.3},{"frame":4}]`.
  Only listed frames upload originals. A frame number alone uses a neutral darktable export for RAW
  or keeps the supplied phone still unchanged. `--batch` reports the formats and, after selection,
  each frame's `original_copy` flag.
  Optional controls are EV (-5 to 5), vibrance (0 to 100), and an explicit delegation
  to the local model for a proof pass.
- `--apply reedit` accepts the same shape for any subset of rendered frames. It reuses
  the uploaded originals and creates a fresh catalog for inspection.
- `--apply final` accepts e.g. `[{"frame":1,"decision":"save","score_tenths":87},{"frame":4,"decision":"review","score_tenths":84}]`.
  Omitted frames are rejected. The operator nominates keepers. At publication each
  burst can auto-save its highest-scored 'save' at or above the batch minimum
  (default 9.0, earlier frame breaks a tie). Other nominated keepers join review.
  A high review score never promotes a frame. A zero minimum means review everything.
  The phone freezes this setting before upload. Existing batches keep their policy.
  `--highlight 4` can still emphasize an undecided alternative.

Reprocessing starts a fresh directed batch in review mode unless explicitly changed.
The local import index stores source identities and save times. It contains no Photos
asset identifiers. Older imports may have counts only. Use the original card and same
connection method to select previously seen RAWs, or explicitly supply the original
iPhone stills again. The picker can deliver edited versions. Keep the source and
check the new copies in Photos before any manual cleanup.

For `original_copy: true` in `photo_status`, the importing phone saves a separate copy
of the exact staged still. The server JPEG is for comparison. An explicit edit uses
the full-size file in darktable and saves a full-resolution 10-bit HEIC. An edit can lose metadata,
HDR or depth. A shared still may lack Live Photo motion or other burst frames.
Receipts cover the delivered files only. They cannot verify an album or authorize deletion.

Review screens bind to the batch. `photo_reviews(p_owner,p_batch)` lists review jobs
with status, choice, edition, frame, score and `original_copy`. Only authenticated owners can fetch a
stripped `review.jpg` (`review-N.jpg` for edition N) in that job's private directory.
`photo_choice(p_owner,p_job,p_choice)` queues keep or dismiss by stable job ID. Replays
of the same decision are safe. A cached result gets an `available` receipt. Only
`saved` after PhotoKit success or `dismissed` after the durable dismissal confirms a
choice. The importing phone applies web requests on sync or when delivering a new edit.
Setting `photos.batches.wake_on_completion` on that private batch before the final
receipts requests one `photo.receipts.complete` event when all recommended saves and
review choices have device confirmation. Ordinary directed batches produce no fixed
user alert. Their review remains available in Photos and in any published review.

## Existing independent imports

Earlier clients start with `photo_begin_shortlist`. A ranked parent with `shortlist: true` returns only
`pick` and `job` for each frame worth editing. Empty shortlists are rejected. Queue all those
children locally, call `photo_keep` for each original pick index and send only the requested
RAWs. The child has pick 0. Each ticket still grants access to that job alone.

After exporting, Codex judges a stripped image made from the final export. A rejected edit
goes directly to cleanup. A ready child carries a `verdict` such as
`{"decision":"review","score":9,"score_tenths":87}` (8.7/10). Display and sort by
`score_tenths` when present. Older edits use the integer `score` out of ten. The
rounded integer remains for installed clients that cannot decode decimal scores.
Codex's decision is independent of the score. New clients elect at most one worthy automatic
keeper per burst from the finished scores. Other worthwhile edits become optional. A selected
automatic keeper requires a successful Photos write, while optional edits require a durable local cache.
Earlier clients retain their existing individual delivery behavior.
For `review`, persist the full edit, display image and account-local suggestion before
acknowledging delivery with `photo_action` and `saved`. Both paths checkpoint before the
receipt. The importing phone can alert when the batch has reviewable edits. Keep and Dismiss run locally.

## Earlier ranked bursts

Existing installs use `photo_begin_ranked` with the same arguments, preview uploads and
`photo_status` polling described below. Existing installs using `photo_begin` keep their
single-pick behavior. Decode one additional stage, `ranked`, and optional field `choices`.

```json
{"stage":"ranked","pick":null,"missing":[],"raw":null,"result":null,"detail":null,
 "choices":[{"pick":2,"score":9,"auto":true,"job":"063a1340-a900-41a0-9819-192704081ab3"},
            {"pick":0,"score":8,"auto":false,"job":"335bd662-c20e-4470-a551-a47b56cfe774"}]}
```

- Array order is rank, best first. Each unique zero-based `pick` indexes the original burst.
  Display `score` out of ten. Use Codex's `auto` decision directly, independent of score.
  No choices means `rejected`.
- Persist choices and local review previews per account. The ranked parent is finished.
  Its remote previews clean up immediately and its choices remain queryable. Send no
  parent acknowledgement. Queue auto choices first. Review choices can be ignored or
  dismissed locally without a request, transfer or wait.
- For each auto or explicitly chosen frame, persist a single-shot job with the supplied
  `job` UUID and original capture date. Start it with `photo_keep` and
  `{"p_job":"<parent-uuid>","p_pick":2}` instead of begin. Repeating this returns that
  same child's current status. The child starts at `need_raw` with **pick 0**,
  `<user-uuid>/<child-uuid>/raw/0.<format>`. Poll, download `result.jpg` and acknowledge
  `saved` using the **child UUID** as below. Process sequentially. Checkpoint saves by
  child UUID and record the burst reviewed only after persisting queued work.
  A later optional choice may require reconnecting the card.

## Single-pick protocol and shared stages

1. POST `/rest/v1/rpc/photo_begin` with `{"p_job":"<uuid>","p_formats":["arw","dng"]}`.
   Use 1–20 RAW shots, lowercase formats, pairing any companion JPEG with its RAW.
   Reusing a job ID with the same manifest returns current state.
2. Upload an upright, metadata-stripped JPEG for each index in `missing`, ideally 1024 px
   on the long side and at most 2 MiB. Use the private `photos` bucket and object name
   `<user-uuid>/<job-uuid>/preview/<index>.jpg`. Indices start at zero. No upsert.
3. Poll `POST /rest/v1/rpc/photo_status` with `{"p_job":"<uuid>"}` every few seconds
   while active. All three RPCs return the same JSON shape. For example, after selection

   ```json
   {"stage":"need_raw","pick":1,"missing":[],"raw":"<user-uuid>/<job-uuid>/raw/1.dng","result":null,"detail":null}
   ```

   | Stage | Phone behavior |
   | --- | --- |
   | previews | Send only missing indices. Empty means queued. |
   | selecting | Wait for Codex. |
   | rejected | No keeper. Record the reviewed burst. |
   | need_raw | Upload only the picked original when `raw` is non-null. Use parts for camera RAWs over 50 MiB. Null means received. |
   | developing | Show `detail` for proof, review and export progress. |
   | ready | Authenticated download of `result` from the same bucket. Save the returned HEIC or legacy JPEG via PhotoKit with the local capture date. |
   | failed | Show `detail`. Retry transient errors, or cancel and start a new job for corrupt input. |
   | saved, cancelled | Terminal. The worker removes all remote files. |

4. POST `/rest/v1/rpc/photo_action` with `{"p_job":"<uuid>","p_action":"saved"}` **after**
   PhotoKit and local history confirm success. Other actions are `retry` and `cancelled`.
   Rejected bursts also clean up automatically. Unacknowledged jobs retain their files.

Persist the queue under the signed-in user. On reconnect or a lost upload response, fetch
status again before sending any bytes. A missing original needs the card reconnected.
An interrupted write stays unresolved until the user checks Photos. An explicit
“Already in Photos” sends `verified` without a second write. A skipped delivery
is terminal with receipt `skipped`. The private operator report distinguishes
both from a device-confirmed `saved` receipt and a manual `dismissed` decision.
Never mark a failed save as imported. No local development fallback.

## Worker

The VPS user timer runs `python3 -B apps/backend/photos/worker.py` from the trusted checkout
with the existing private SQL connection, Codex CLI login, bubblewrap, ImageMagick and
darktable 5.4. Both image tools need HEIC decoding for phone stills (`libheif-plugin-libde265` on Ubuntu 26.04).
Install `libheif-examples`, `libheif-plugin-x265` and `libimage-exiftool-perl` for exports.
Release the additive migration through the trusted runner. Keep the existing worker
until the HEIC-capable iOS build is available and installed. Let active batches
finish before swapping workers. Verify synthetic JPEG and HEIC deliveries.

The client advertises `X-Muffly-Photo-Result: heic` only on import creation.
The first successful insert fixes the capability for the entire batch or unbatched
source job, including child edits and retries. Existing imports and clients without
that exact header retain full-size JPEG 95 on the local worker. A failed HEIC
export never downgrades to JPEG.

Edits for capable clients use `result.heic` (`result-N.heic` for edition N), MIME `image/heic`.
Both renderers export upright 16-bit sRGB PNG from darktable, then use
[heif-enc](https://github.com/strukturag/libheif/wiki/heif%E2%80%90enc-Command-Line-Tool)
with x265, quality 82, 10-bit 4:2:0. This is a high-quality SDR setting specific to
that encoder. The worker checks dimensions, profile, orientation, bit depth and
size before publishing. It copies capture and camera information and available
GPS tags. If the tagged HEIC exceeds 50 MiB, the local worker encodes from
the same full-resolution PNG at quality 76, then 70 if needed. It records
each oversized attempt as `heic_oversize`. Remote exports retain one attempt
and the existing local fallback. A still-oversized file (`HeicSizeError`) or
an invalid render fails before upload. Existing JPEG paths and
unchanged stills remain valid. Proofs, previews, review images and catalogs stay JPEG.

The worker runs up to three independent jobs, each in its own temporary folder.
Each burst can fetch two previews at a time. Up to two Codex calls can overlap with one
two-thread darktable render. The 1120-pixel proofs use early downsampling. The full export
keeps the full developed dimensions. A stage update renews the active
30-minute ticket. This includes each five minutes spent waiting for the shared render
slot, acquiring the slot and starting each local HEIC encode. Cancelled, expired and
replaced tickets cannot renew. Codex receives stripped previews and rendered proofs. It returns ranked choices, a legacy
frame index or bounded edit values. Local RAW decoding and rendering run in bubblewrap.

### Local Sony compatibility

The VPS tries its normal decoder first. Only ARWs rejected as an unsupported
camera or Sony compression 32766 get one local retry with darktable 5.8.0
(including LibRaw 0.23 snapshot 202611). The original, sidecar, render slot,
bubblewrap boundary and output format stay the same. The worker uses private
disk-backed temporary folders for ARW edits when this bundle is present.
The fallback gets a unique 2650 MiB, 180-second user scope. On failure the
worker stops that scope before yielding the slot. Check the `arw_compat` timing
and the normal export and review receipts before assuming success.

To provision the x86-64 VPS, download the official
[5.8.0 AppImage](https://github.com/darktable-org/darktable/releases/tag/release-5.8.0)
into a fresh private folder. Verify `Darktable-5.8.0-x86_64.AppImage` SHA-256
`62dd003880061ca3840ec5087bfbf0a3873afffde55fedbd992a3a91d9607346`
before executing it with `--appimage-extract`. Stage the extracted
`squashfs-root` as `~/.local/share/muffly/darktable-5.8.0` with owner-only
access at an idle worker boundary. The decoder sees it read-only.
Moving this folder aside disables compatibility without altering the host
installation. Smoke-test an isolated worker with public CC0
[ILCE-7M5](https://rawdb.dnglab.org/api/sets/Sony/ILCE-7M5) and
[ILCE-7RM6](https://rawdb.dnglab.org/api/sets/Sony/ILCE-7RM6) fixtures
and disposable storage. Check both lossless and compressed ARW6, full
dimensions, the sRGB profile, 10-bit HEIC and stripped review JPEG.

### Optional GPU exports

Only the VPS operator can enable this for one confirmed account. Place its UUID in
`~/.config/runpod/photo-owner` and the restricted Runpod key in `~/.config/runpod/api-key`
(both mode 0600). The owner file's modification time excludes existing batches.
Removing it returns new worker runs to the VPS. Verify the current lease is gone
before retiring the API key. The key stays on the VPS.

For a directed batch with at least 12 outstanding darktable edits, the worker can
start one Secure Cloud RTX A5000. Local exports continue during startup, roughly
the time of ten local exports. Small batches, unchanged phone copies, delegated
proofs, unrelated accounts and any unavailable GPU stay local. For a remote export
an encrypted SSH stream to a pinned host carries the original bytes (including
embedded metadata) and numeric sidecar. Up to three streams overlap one OpenCL
render at a time. A forced command processes each file in a temporary directory.
The worker sends no database tickets, account IDs or editorial notes.

One private reservation directory per batch prevents a second lease on retries or
re-edits. The renderer requires at least $1 in prepaid credits and a quoted rate up
to $0.30/hour. The 75-minute lease with disk and shutdown padding budgets under
$0.42. The worker retires the disposable pod before the next editorial decision,
on failure, after 45 seconds idle or at the deadline. Runpod's stop time, an
independent systemd timer and startup reconciliation cover crashes. Cleanup
matches the unique recorded worker, confirms absence and leaves no attached volume.
The journal distinguishes verified release from pending cleanup. The existing
report splits GPU time from queue and transfer time.

Run `node --test apps/backend/tests/photos.test.mjs` for isolation and protocol tests.

On the VPS, `python3 -B apps/backend/photos/report.py --minutes 15` summarizes the live queue,
CPU and memory, completed edits per minute, stage times, slot waits, transfer volumes and failures.
The rate counts worker decisions over the requested window. The phone reports decisions it observed
over the last minute. Journal events use a fresh random tag per attempt and omit image content,
filenames, credentials, account identifiers, prompts and answers.

For local HEIC failures, read the error on `darktable_export` or `edit`. Explicit
decoder errors appear as `RawDecodeError` or `UnsupportedCameraError`. An
unclassified darktable failure stays `DarktableError`. Later failures distinguish
`PngExportError` (16-bit intermediate), `HeicEncodeError`, `HeicMetadataError`,
`HeicProfileError` and `HeicValidationError`. Subprocess output stays private.

For one private import, run `python3 -B apps/backend/photos/report.py --owner EMAIL --batch UUID --minutes 60`.
Both selectors are required in this mode. The first line shows current server state,
including curation waits, missing previews, stored originals and results, and phone
receipts. Missing objects after cleanup do not imply missing uploads. A pending
original with no object gives no evidence of file size or a particular phone error.

`accepts_heic` is frozen at batch creation. A frame's `codec` describes the
worker's result target, not successful encoding. It can be null before the
first claim. A stored original survives a processing retry. A changed
`row_marker` between snapshots shows a row rewrite, which can have other
causes than Retry. The journal's boolean `retry` marks an expired lease
reclaim only. Neither marker proves a tap on the phone.

Remaining lines show attempts in the requested journal window (up to 24 hours),
using Unix seconds and a random attempt tag. Match frame or part within the import.
A per-import digest of the owner and batch UUIDs scopes worker events without
writing either UUID into the journal. Rotation and older untagged attempts can
leave gaps. No attempt is inferred from similar file sizes or timing.

### Large selected originals

Ordinary originals through 50 MiB keep their single object. Only selected
ARW/DNG children can use parts, up to 128 MiB. The importing phone computes
SHA-256 over the staged file and each consecutive 32 MiB part (last may be
shorter). It posts `photo_raw_parts(p_owner, p_job, p_bytes, p_sha256, p_parts)`
with lowercase hex digests in order. The first call freezes those values.
The reply lists missing zero-based indices. Upload only those bytes to
`<raw>.part0` through `<raw>.part3` without upsert, then repeat the call.
An empty list confirms the manifest was sealed under the job lock. On lost
responses, check job status and repeat with the same staged bytes.

Each part uses the existing background transfer policy. iOS can suspend the
app between parts or before the final call. Reopen Muffly to continue.
If the original was already staged and blocked by the former limit, use Retry
on that item after upgrading. Keep the camera original.

The worker checks each part and the reconstructed bytes before local development.
A missing or corrupt part stops the edit. Retry resumes an interrupted transfer
but cannot repair immutable bytes after a digest mismatch. Keep the staged
original until the card copy is verified. Only then use Skip (releases the
staged copy), then Reprocess photos from the card for a fresh job. If the
card is unavailable leave the issue pending. No digest or source name appears in
the report. The existing ticket and cleanup rules cover the entire job prefix.
Apply the additive migration first, then the idle worker, then the client.
For rollback, pause new multipart submissions first. Keep a compatible worker
through any active multipart edits. A legacy worker sees no single RAW for
these jobs and cannot drain them. Preserve the manifest, parts and staged file.

For the same authorized import, add `--client` to the private report command
after deploying the diagnostic migration. This reads the seven-day phone
timeline instead of the worker journal. For an import that never registered,
use the owner's opaque batch ID from `photos.client_events` for the authorized
time window. The private SQL reader `photos.client_report(owner_uuid, batch_uuid)`
also accepts null for legacy unbatched rows. Never infer the owner from a job ID.

- Read by device `occurred`, checking server `recorded` for late sync. Correlation
  numbers group one job within this output. Attempts count operations per job
  and stage in the retained phone history, independent of worker attempts.
- `phone_only` marks a local observation before a verified job. For a retry,
  follow `retry/tap` through the issue reason, `blocked`, status failure,
  `localRetry` or `workerRetry`. Only the last path requests another worker run.
  `original/missing` or `oversized` without HTTP stopped locally. An HTTP
  rejection includes its actual status. Preview bytes cover the group. On
  multipart clients, check the plan and individual part requests separately
  from the original byte total (`partPlan` and `partUpload`).
- Match part/frame to the ordinary report for worker failures. Server fields
  are current snapshots. Check download, cache, Photos access/write failure,
  local checkpoint and remote receipt separately. An available review is
  distinct from a save. Never repeat an uncertain Photos write from a trace.
- Evidence is best effort. The per-account phone outbox keeps the newest 1,024
  events and prunes on use. Replays reuse event IDs. Hosted storage keeps 4,096
  per owner and hides expired rows immediately. Verify the hourly pg_cron purge
  before client rollout. Sample imports stay local. A missing event cannot
  prove that an action did not occur.

The local SQLite `photo_diagnostics.delivery` column distinguishes pending,
accepted, rejected and expired events until pruning. A stale or malformed row
cannot reject its neighbors. Missing and foreign jobs give the same rejection.
An authentication failure, changed owner or incomplete response leaves the
page pending. The sender retries with bounded backoff and resumes on a later
event or foreground entry. Inspect only the authorized owner's database.
