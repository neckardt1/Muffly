# Directed camera evidence trial

This is an inactive integration for synthetic imports. The SQL lives outside migrations. The app has no release code for the exchange and injects no trial by default. No storage policy, notification, Photos permission, selection, render route or deletion changes. The [benchmark](../../../../tests/photo-quality/README.md) supports asking for more information on close calls. It provides no basis for an automatic rejection rule.

## What Dot can ask

Start with the numbered private catalog and look for the story, timing and expression. Keep the usual path through `curate.py` available at every step. During a directed `previews_ready` handoff, the proposed private `evidence_trial.py` accepts the same confirmed `--owner`, `--batch` and `--catalog` scope. It prints a request UUID. A new request replaces the previous page. Read the result before requesting another page.

| Request | JSON on stdin | Evidence |
| --- | --- | --- |
| `--ask overview` | `[{"frame":2},{"frame":5}]` | 1–20 frames. Original sizes, optional Apple aesthetics, single-face capture quality and recent confirmed upload rate |
| `--ask eye` | `[{"frame":2,"x":4550,"y":3900},{"frame":5,"x":4800,"y":4000}]` | 2–6 frames. The same hints plus source dimensions, location and optional local edge strength |
| Add `--crops` to a point request | Same points | Also a stripped upright 192 × 192 JPEG per frame, at most 64 KiB each |
| `--read REQUEST` | None | Pending, unknown or available, with the page cost and no JPEG bytes |
| `--read REQUEST --frame 2` | None | A single crop through the existing isolated decoder. Use a private directory and restrictive umask for any redirection |

Choose `eye`, `face` or `texture`. Follow the same subject on each upright single-frame preview. Supply integer coordinates from 0 to 10000 starting at the top left. The request binds that intent and each point. Only the operator can judge whether they really show the same subject at comparable scale. Embedded JPEG dimensions describe decoded pixels. They cannot establish sensor sharpness. Face quality can penalize a great expression. Preserve intentionally soft, low-light and uncertain candidates. When in doubt request the RAW.

## Trial consent lifecycle

The proposed authenticated `photo_evidence_consent_v1` call is only wired to synthetic tests. It uses the existing owner session and one directed batch. The app has no live consent UI or automatic enrollment.

1. After a batch exists and before the worker claims it, `prepareEvidence` creates a pending nonce for two minutes. A pending nonce gives no access to media. A new offer supersedes an older pending offer.
2. Only an explicit affirmative decision should call `approveEvidence`. Approval consumes the nonce and returns a new grant ID for ten minutes. Deny stale offers and stop if the import has already advanced. Continue ordinary curation when the window is missed. Never extend a grant to finish a long transfer.
3. The scoped worker binds the current unexpired catalog lease. The phone sends the grant ID with each poll and reply. Other sessions cannot read a page with only the batch number. A grant does not authorize selection, deletion or changing the render route.
4. Local withdrawal retires the inspector and discards cached evidence before networking. The account-change callback, pipeline replacement and a monotonic expiry timer also disconnect the old inspector. A remote withdrawal prevents further access and removes the server copy. A disconnected phone can learn about a remote withdrawal only on the next poll, local invalidation or deadline. A network failure after dispatch leaves remote state uncertain. Retry withdrawal by batch, never automatically replay an approval.

## Scope and failure

* The worker requires both a matching `MUFFLY_TRIAL_CATALOG` owner UUID and batch UUID and an approved `photos.evidence_scope` row for that exact batch. The private binder requires the current catalog lease. No sidecars are created or scanned. A successful worker write binds SHA-256 of each stripped preview once, conditioned on the original consent epoch. Original fingerprints stay on the phone.
* The existing authenticated client polls `photo_evidence_v1` alongside normal status polling. The database validates the session owner, current preview catalog and ordered parent, slot and frame mapping including cancelled gaps. The reply must echo the exact page including its nonce, subject, crop permission, preview hashes and points. Only identical replay succeeds. Authenticated clients cannot initiate requests or query the private table directly.
* The Debug importer needs an explicitly injected current owner and batch authorization. It checks foreground, cancellation, low-power mode, thermal pressure and available memory. One page runs at a time. It checks the original fingerprint and preview digest. A 6 MiB in-memory cache keys upright previews by owner, batch, URL, file identity, change time and both digests. It rechecks the inventory, identity and original bytes after token acquisition, yielding and checking pressure before each frame. The page budget is 256 MiB of originals over two hash passes with a five-second cooperative deadline. Individual native decodes are synchronous. Optional work yields to active imports and does not cap the RAW shortlist. A different companion, missing image or incompatible dimensions can produce an empty page. Treat any timeout or missing value as unknown.
* A private grant expires in ten minutes. All page operations verify the live epoch. Replacement clears the prior result. Leaving the catalog or `photos.revoke_evidence` atomically removes the grant, proofs and result. Unsetting the worker variable alone cannot revoke consent. Expiry denies access before cleanup. `purge.sql` proposes a one-minute database schedule independent of worker availability. The synthetic test captures the schedule with a stub and runs the real purge query. Keep replies and preview proofs out of logs, push, analytics and shared URLs.

## Choosing originals

Use the actual sizes of all plausible contenders across pages, counting each frame once. Keep multiple alternatives per moment before the single existing `photos.direct` selection. `secondsAtConfirmedRate` uses the existing route-specific acknowledged payload meter from #273. It can be absent on a fresh or changed route and can differ from sustained multipart throughput. Prefer measured recent RAW transfers on the same route when available. Allow the owner to request more candidates or defer the transfer. Keep every original on device pending explicit complete owner selection and verified receipts.

At 25 MiB each, 10 / 30 / 100 files need 0.24 / 0.73 / 2.44 GiB and ideally 1m45 / 5m15 / 17m29 at 20 Mbps. At 1 Gbps they need 2.1 / 6.3 / 21 seconds. No LAN Mini broker is available. Count retries, edit output, queue depth and HEIC render cost separately. Each selected RAW may trigger an edit. Files over 50 MiB use the existing verified 32 MiB parts through 128 MiB. Unsupported originals stay local. Further expansion after selection requires a separate reviewed protocol.

## Verification and release gates

Run `node --test apps/backend/tests/photo-evidence.test.mjs apps/backend/tests/photos.test.mjs` after the usual dependency install. The test loads migrations and the trial SQL in PGlite, captures the real operator queries with synthetic transport and exercises normal selection during a pending request. No hosted credentials are used.

Through the [device lab](../../../../tests/README.md), run the Debug `PhotoEvidenceTrialTests` suite. The test stages synthetic TIFF containers in the import journal and uses an intercepted URL session. Export its synthetic attachments with `xcrun xcresulttool export attachments --path "$RESULT" --output-path "$WIRE"`. Set `MUFFLY_SYNTHETIC_REPLY_DIR="$WIRE"` for the Node test to replay all four phone replies, substituting the synthetic database’s grant, catalog and request UUIDs.

On the spare iPhone 14 Pro Max, two 1920 × 1280 fixtures produced 849 bytes for overview, 1,039 for points, 14,377 for crops and 706 for abstention. These are request body counts excluding HTTP overhead. The mock rate is injected. With synthetic TIFFs padded as sparse files, 20 × 12 MiB produced an overview in 2.73 s. Two 128 MiB inputs produced crops in 0.34 s. A 20 × 128 MiB page abstained before measurement. Timings exclude staging and do not model sustained real media I/O. The synthetic primary plane generated ImageIO warnings while the embedded JPEG decoded successfully.

Before activation, review the exact SQL, privileges, consent issuance and revocation. Verify the purge schedule while the worker is offline. The JPEG path rejects unexpected scan structure and strips metadata. Only the Linux sandbox can attest the decoded dimensions before operator output. Its process boundary was mocked on macOS. Test real sandbox decoding and failure modes, authenticated transport and normal old-client fallback in an isolated synthetic canary. Verify controlled Sony files, orientation, sustained memory and transfer timing on the intended hardware. Broaden independent blinded judging before interpreting quality scores. Only then consider an explicitly authorized foreground client and a separately reviewed migration. Disable client injection and revoke the active scopes to roll back. No change to the owner’s retained RAWs is required.
