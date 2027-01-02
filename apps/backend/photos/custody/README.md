# Retained camera imports · server rehearsal

This contract is inactive. The SQL lives outside the migration directory and there is no live caller, history backfill, expiry or deletion path. The worker accepts both the current schema and the additional fields. This directory does not change the behavior of the installed iOS client. Its owner lock is still local and its review still downloads full edits.

## What survives

Registration records fingerprints and import occurrences. A server fingerprint cannot restore an unuploaded file. Keep the card and the local RAWs. A phone that vanishes before registration leaves no server evidence. Legacy imports are never inferred from file names, times or old job IDs.

| Event | Durable state | Next safe action |
| --- | --- | --- |
| Register before uploading | Owner, batch, parent and slot, ordered frame, format, length and SHA-256 | Upload previews. Recover a missing local original from the card. |
| Dot requests a broad set of candidates | Selected children have a RAW upload path. Every omitted original remains undecided. | Send requested RAWs. Optional local evidence has its own grant and expiry. |
| Worker publishes or revises | Verify the original, checkpoint the result hash before uploading, clear the current hash on a new edition | Use the bounded review JPEG or original preview. Keep earlier editions. |
| Owner locks the entire reviewed import | One immutable revision and explicit Save or Reject per occurrence | Fetch only the locked saves. Reject leaves the source and any result in place. |
| Start a write | One active attempt for the locked occurrence | Only a fresh response with `dispatch=true` permits a single PhotoKit call. |
| Confirmed failure | Failed attempt is retained | Retry deliberately with a fresh attempt ID. |
| Interrupted write or lost start response | Writing or uncertain, with no positive receipt | Reconcile on the originating phone. Never repeat a write by timeout. |
| Successful PhotoKit callback | Checkpoint locally, then send one durable receipt ID for that attempt | Replay a missing network acknowledgement with the identical ID. |
| Reinstall or reconnect | Current authenticated owner can enumerate every registered occurrence and receipt | Recover by size and full digest. Preserve conflicting, missing and uncertain items. |

## Client contract

Use a signed-in browser or native owner session. The five retained RPCs and the protected read gate require the signed JWT expiry to be in the future at statement start, even if the gateway allows a clock difference. A rejected request leaves its existing attempt and local callback journal intact. Reauthenticate as the same owner before replaying it. Pass the expected `p_owner` on every call, bind all local state to that owner and discard late callbacks after an account change. UUIDs inside JSON use canonical lowercase strings. RPCs use the existing private Photos bucket and existing directed upload and curation flow.

1. `photo_begin_retained_v1(p_owner,p_batch,p_parts,p_focus_note?)` atomically registers an entire new camera batch with auto-save off. Each ordered part contains a client-generated `job` UUID and 1–20 `frames`. Each frame contains only `format` (`arw` or `dng`), `bytes` and lowercase hex `sha256`. Up to 10,000 originals, 128 MiB each. An exact replay returns the same batch. No file names, paths, real asset IDs or EXIF belong in the ledger. Start a new batch and new parent IDs for intentional reprocessing.
2. `photo_history_v1(p_owner,p_sha256?,p_after?)` enumerates up to 50 batches after a UUID cursor, optionally filtered by 1–256 hashes. Read all pages. Repeat from the start after concurrent imports. Request `photo_retained_v1(p_owner,p_batch)` for the current manifest, stages, decisions, output hashes, attempt states and receipts. Match each occurrence separately, including repeated bytes. Treat unknown history as unresolved. An omission or agent stage of `rejected` does not imply an owner rejection.
3. `source` reports `card_only` for unrequested originals, `upload` while a requested original is pending, `stored` when all expected object lengths exist, or `recovery` on a discrepancy. Restore an uploaded original using `raw`. When `parts` is present, append `.part0`, `.part1`, etc. Verify each part and the full digest locally before use. A stored length cannot establish byte integrity. A damaged immutable upload needs separate recovery. Do not overwrite it.
4. Wait for a non-null final `revision`. Show the original `preview` for every frame and the bounded `review` for each saveable edit. `photo_lock_v1(p_owner,p_batch,p_revision,p_decisions)` requires one object per frame in order. Echo exactly `parent, slot, bytes, sha256, edit, edition, result_sha256` including nulls, plus an explicit `decision` of `save` or `reject`. Part and slot are zero-based. Frame is one-based. The response is the immutable lock UUID. A changed plan or stale catalog fails. A new re-edit requires a new review before lock. The owner may leave the entire batch pending.
5. Only after lock, fetch each approved `result`. Verify its SHA-256 and revalidate the retained RAW and exact owner locally. Persist a new attempt UUID before calling `photo_export_v1(p_owner,p_batch,p_lock,p_frame,p_identity,p_attempt,p_action,p_receipt?)`. Identity is the seven echoed fields without the decision. Use `start`, then dispatch at most once from an immutable verified snapshot. Keep the local pre-write checkpoint and callback outbox across launch. Send `saved` only after the actual PhotoKit success callback and a durable local receipt UUID, unique per owner. Send `failed` only on definitive failure. Use `uncertain` for ambiguous delivery. An uncertain attempt can only advance with recovered callback proof. Manual verification cannot create a success receipt.

The server trusts the signed-in client's callback record. Apple does not attest the write to this server. An interrupted attempt with no surviving proof remains on hold. Network failures, permission denial and an unavailable service must preserve every pending local original. No fallback to legacy delivery is safe for registered imports.

## Inactive iPhone integration

Debug `RetainedCameraClient` accepts only a session with the synthetic URL interceptor, no background transfers and the matching owner journal. Requests use an invalid host. There is no registration from the normal import loop. The private rehearsal uses `CameraImport.run(copyOnly:)` with review required, verifies every local occurrence and sends the ordered manifest. Review uses bounded JPEGs. A complete selection unlocks full downloads for approved editions only. The client hashes the actual download and rechecks original custody immediately before handing a private snapshot to Photos.

A per-owner SQLite record protects the attempt and callback across a restart. A late successful callback is written to that owner's journal even if the session changed. Only the matching signed-in session may replay it. On an explicit reconnect the client hashes each candidate once, queries up to 256 digests per page, reads each matching batch once and returns every occurrence. Unrecognized bytes are left unmatched. A new installation can recover the registered decisions and receipts.

### Reinstall and recovery

Call `reconnect` once on the explicit mount. To recover an import missing from the local queue, pass its UUID, the card files and these matches to `restore`. The client reads a fresh authenticated manifest and reserves the immutable ordered original identities in the owner's SQLite journal. It refuses to adopt an existing local import. The database trigger likewise refuses to move a legacy member into a retained batch. Only the declared initial attachment of an unbound shortlist can enter during registration.

Only an explicit restore copies files. It checks the required and available bytes, verifies the downloaded copy against the original length and digest, then publishes to an append-only recovery directory. A crash before publication leaves the slot missing. On restart, the verified copy is discoverable without another pointer update. A corrupt copy is preserved. This queue never enters the ordinary upload or auto-save loop. The recovered copy has no assumed capture date or location.

For a missing slot with `source = stored`, explicitly invoke `restoreStored(batch, frame:)` in the foreground. This fetches only that slot through the intercepted private Storage route. It checks the canonical owner and child path, MIME type, exact byte count, each part digest and the registered whole-file digest. Each synced part stays in the owner’s private staging directory. Backgrounding cancels the request. A new explicit call after relaunch revalidates complete parts and checks free space against the remaining bytes. A torn or damaged copy stays untouched. A fresh authenticated manifest must still match before publication. An unuploaded original still needs the card.

Read `recoveryQueue` for each occurrence's decision, verified local presence and next action. Before lock every original must be present. After lock each outstanding save needs its own verified original and approved edit. An already saved or rejected occurrence can still have missing local bytes. Neither outcome releases an original. A surviving local callback can be acknowledged again without repeating the write. A missing callback on an outstanding attempt requires reconciliation. The phone checks surviving local evidence in the same SQLite transaction that records observed lock and receipt facts. A stale response cannot erase those facts. An unobserved server rollback on an installation with no surviving proof cannot be detected locally.

A rebuilt queue returns `confirmSave` when a locked keep has no recorded attempt. Check Photos with the owner before passing the reviewed snapshot as `confirmingMissingReceipt` for that frame. The default call holds the write. Confirmation cannot override a reservation, uncertain delivery, conflicting receipt or stale edition. A manual check cannot create a saved receipt. A known definitive failure still needs explicit retry.

The intercepted client accepts only canonical owner and job paths. It limits JPEG previews and review images to 2 MiB, with edges up to 1,024 and 1,200 pixels respectively. It blocks redirects and limits full edits to 50 MiB. Before decoding, it requires one 8-bit JPEG or 10-bit HEIC, at most 16,384 pixels per side and 67,108,864 pixels in total. A working-memory check budgets eight bytes per pixel plus 64 MiB. This is a conservative admission estimate. The client serializes RAW recovery and edit export, verifies the MIME type, digest and image structure, and bounds declared and actual response lengths. Snapshot replies have a 16 MiB cap and other RPC replies have a 64 KiB cap.

This rehearsal requires an online owner snapshot and synthetic transport. There is no live registration, unattended restore or background URLSession for recovery. The production transfer session is unchanged.

A preview omission has no edit job. An edit Dot declines after rendering has an edition and output hash but no saveable result. Both still require explicit owner rejection to finalize. In the current directed protocol `batch.sql` waits for every selected non-cancelled render. Protected jobs forbid cancellation. An unrendered failure therefore has no final catalog, blocks lock and needs recovery or retry. Never turn a failure into an owner rejection.

## Boundaries

- The server denies legacy choice, cancellation and delivery acknowledgements for protected jobs. Existing status RPCs may still name a path. Storage enforces download access. A protected terminal job has a null ticket and a nonexpiring hold so even older cleanup workers cannot claim it. A restrictive delete policy independently blocks cleanup with a worker ticket. The existing worker checks the selected RAW and any recovered result bytes, with local rendering for protected jobs.
- `registered_complete` is a per-owner, per-digest prerequisite across all registered occurrences. Every occurrence must be explicitly rejected or have a saved receipt. Conflicting lengths or missing retained media block it. Another import may change it. It excludes unknown, offline and legacy history, and cannot authorize cleanup. `can_delete` always returns false. There is no card write, sweep, background discard or release RPC.
- Retaining sources, all editions and receipts consumes storage. Before activation, review capacity, owner disclosure of persistent hashes and compatibility with legacy review surfaces. Rehearse real Auth, Storage, PostgREST and the native callback outbox together using authorized canaries. A reviewed fail-closed client rollout must precede any live registration. Keep the hold and read gate in place when disabling new registrations.

## Reproduce locally

From the repository root with dependencies installed, run

```sh
node --test apps/backend/tests/photo-custody.test.mjs
python3 -B apps/backend/tests/photo-custody-postgres.py /path/to/postgresql/bin
```

The first test uses PGlite with every committed migration and the optional evidence trial. The second creates a temporary socket-only PostgreSQL cluster with synthetic auth and Storage rows. It runs actual worker claims and processing with fixture bytes and a stub decoder, forces competing sessions to wait on row locks, then crashes and restarts only its own test cluster. Neither test needs hosted credentials, phone media or a paid renderer.

Use the [native lab](../../../../tests/README.md) for `tests/lab test RetainedCameraTests`. On the private simulator only, an opt-in copy of the Debug test run with `MufflyTests.EnvironmentVariables.MUFFLY_SYNTHETIC_CUSTODY_PHOTOS` set to `1` also checks add-only denial or an actual PhotoKit callback with a generated JPEG. The physical test target uses a synthetic destination. Export XCTest attachments to a private folder with `xcrun xcresulttool export attachments`. Run `node apps/backend/tests/photo-custody-wire.mjs <folder>` to replay the synthetic requests in PGlite. Only the fresh server-issued child and lock UUIDs are substituted. This tests the wire fields and decisions. It does not exercise hosted auth or a live camera.
