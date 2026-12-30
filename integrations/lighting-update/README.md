# Manual remote-v3 Lighting Mini update profile

**Exact owner authorization required before this release workflow is merged or enabled.**
The remote/QR baseline is reviewed and merged; the combined host adapter is not
installed by a code merge. The first genuine signed release must pass the pinned
public verifier before the one-time Mini administrator command. Actual physical
control requires separate local consent.

## Scope and trust

The installed predecessor remains Manual `e62a719a463a3b49bda1bd11028a8c70e936c841`; the target is actual merged 778b1e309c45023eb844092b802ad3c00bc5926f. The proposed profile targets the reviewed remote+QR service on Apple silicon with Node 24.22.3. It rejects a legacy release receipt or payload. The canonical signed layer may replace exactly `observations.js` and `scheduler.js` together. Its size limit is 512 KiB total and 96 KiB per file. Packages contain no executable installer, paths, links or permissions.

The packer pins the launcher, device adapter, command definitions, schedule rules, checkpoint and recovery code, authorization, enrollment, transport, dependencies and native inputs. It rejects new runtime files and changes to pinned modules. The publisher verifies the fixed JS and package files again while staging. The local manager, consent job, controlled entry point, service accounts, verifier and boot policy are outside every release. Changes to these or the storage contract require independent offline review.

The two replaceable modules execute with full Lighting UID authority: controller/fabric keys, peer grants and actual device access. A malicious approved module could read or misuse that material or invoke Matter outside the cooperative check. Source pins cannot confine that code or prevent incompatible writes. The proposed owner-authorized exact tested green main is trusted for service-UID code behavior and compatibility; it is not independent human/App review or JS confinement. Never run a service-supplied script with administrator privileges.

## Review and release authority

The one-time owner trust decision is explicit: exact same-repo main
PRs with matching rebased tree, tested CI merge, green exact release run and
verified hosted OIDC artifact proof may ship compatibility-scoped code under
the existing restricted Lighting UID. No separate signing secret or fabricated
review identity. The immutable verifier policy and workflow must be independently
reviewed and sealed once, and any policy/profile changes still require separate
administrator authorization. The disposable hosted system-domain rehearsal passed. Do not merge the signing workflow until the owner explicitly approves this trust boundary. The workflow is active on the approved merge; the local service remains unchanged.

An alternative independent GitHub App or formally approving reviewer identities
can be pinned for stricter separation; this is not the proposed personal-app
operational model. Do not represent green CI or agent deliberation as a formal
independent GitHub review.

The exact `release.yml` and `.github/workflows/lighting-release.yml` must be byte-identical and activated only by the owner-approved merge. It requires a same-repository merged PR, matching reviewed and merged trees, successful tested merge and parents, and Apple silicon checks. A separate hosted job rebuilds the bounded payload using a pinned recipe and publishes [GitHub provenance](https://docs.github.com/en/actions/concepts/security/artifact-attestations) with a new `lighting-v3-` serial. Signing requires OIDC and attestations write permissions. Release publishing requires contents write. The owner/repository Actions administrator may set `LIGHTING_RELEASES=disabled` to skip future signing runs, and cancel an already-running job. It is optional; no required variable or separate signing key. The workflow path itself triggers the initial signed artifact on the approved merge.

The intended dedicated verifier has no access to controller state. It checks the public artifact through [offline GitHub CLI verification](https://cli.github.com/manual/gh_attestation_verify) with pinned Sigstore roots, repository ID 1466945344, source digest, hosted workflow identity, main push and exact run attempt. It checks the frozen recipes again, the successful release run, ancestry and PR evidence. The newest serial among the last 30 public releases is considered. API errors, missing evidence, root rotation or unrelated tags can delay updates.

## Transaction behavior

The test runtime uses its own version directory and a single-writer lock. Poll only a confirmed running service. A loaded job backing off is distinct from a stopped job. The adapter must fence new work and recheck readiness before switching. Reject a stale PID, changed consent, unknown job or unexpected version. The Manual preflight uses the stable readers and a read-only SQLite snapshot. It defers unfinished work, uncertain receipts and active or imminent daily windows. A partial, mixed or legacy checkpoint, unresolved intent or mismatched commit token requires local review. Offline migration remains separate.

The publisher flushes immutable code and a pending receipt before atomically selecting a version. The journal tracks the highest attempted serial, committed target, predecessor and pending trial. The future loader must select the committed version unless the publisher holds the trial lock both before and after reading the pending journal. If the lock becomes available it rereads the committed receipt under a shared lock. A publisher that exits after the final check can leave a running trial until recovery. Restore only compatible v2 code, keep the attempted serial consumed, and verify the old version twice or hold for investigation. Never restore controller snapshots, replay commands or reinstate withdrawn consent.

The operator policy serializes changes with updates. Stop and status remain available during recovery. A lock can delay them during network verification and restart. The simulated restart has a 75-second polling window per attempt. The local status summary reports only the committed SHA, pending and hold flags, and the most recent poll time and result. Poll records are mode 0600, best effort and separate from recovery. The Iroh probe verifies service identity and checkpoint readiness without an approved phone RPC. A separate loopback test uses a synthetic phone grant.

## Installation and recovery gates

The fixed manager, loader, isolated version store and supervisor are implemented.
Actual disposable ARM64 system launchd run 52664255200 / job 163048093361 passed
commit, failed-trial rollback, withdrawal, actual mapped supervisor/worker restart,
durable pending checkpoint recovery, synthetic queued mutation fence and cleanup.
This is not a real Mini install, OS reboot proof, production signer or hardware test.

After the exact owner-authorized merge, verify the first real Muffly signed
release with the pinned public verifier. Its exact merged SHA and canonical
payload SHA-256 are required arguments to the normal local bootstrap. The
bootstrap repeats that verification under the separate restricted UID before
stopping the old service. It checks readiness before stopping and again after
stop, then takes one root-only FileVault local snapshot with the original
verified snapshot helper. No snapshot is ever restored automatically. Avoid
concurrent phone commands during installation; the old worker lacks the new
maintenance fence. Root publishes immutable code while stopped, never restores
controller data, and asks separate local physical consent. If a release is held
or pending, immediate stop and a local stopped-state peer revoke remain available;
no re-enable until journal recovery/review. Routine compatible releases need no
extra owner sudo.

## Isolated verification

From this directory, after preparing the [Mini test dependencies](../lighting-mini/README.md), run as an ordinary user on an Apple silicon Mac.

```sh
/usr/bin/python3 -ISB test_update.py
TOKIO_WORKER_THREADS=2 node test_health.mjs
node test_checkpoint.mjs
actionlint release.yml
```

The publisher test builds two complete layers from temporary source copies, starts their real scheduler modules in fresh processes with the fake renderer, accepts a command on the trial and forces rollback. It verifies unchanged receipts and grants, no second move, and preservation of simulated consent. It also exercises loss of consent. The production service and installed state are never used.

An independent reviewer can optionally check an offline migration review packet using `/usr/bin/python3 -ISB audit.py REVIEW_DIRECTORY EXPECTED_OPERATOR_SHA256`. Supply a separately verified digest. This reads the packet's code artifacts without extracting or executing them. It verifies consistency of the operator constants, archive, launch jobs, controlled entry point and reconstructed inventory. This check never grants authorization.

For review only, `/usr/bin/python3 -ISB prepare.py NEW_DIRECTORY /absolute/path/to/gh` assembles an unprivileged input manifest using the pinned [arm64 GitHub CLI v2.108.0](https://github.com/cli/cli/releases/tag/v2.108.0) and [trusted roots](https://cli.github.com/manual/gh_attestation_trusted-root). Independent verification of these inputs is required before any future bootstrap.
