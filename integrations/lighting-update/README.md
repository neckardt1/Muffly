# Manual v2 update profile for the Lighting Mini

**Inactive, code-only review.** The release template lives outside GitHub's workflow directory. Neither reviewer authority is configured. The publisher refuses root execution. There is no installer, account provisioning, production launch adapter or service activation command in this profile. The real Manual installation and its local consent remain independent.

## Scope and trust

The profile targets the Manual service from `e62a719a463a3b49bda1bd11028a8c70e936c841` on Apple silicon with Node 24.22.3. It rejects a legacy release receipt or payload. The canonical signed layer may replace exactly `observations.js` and `scheduler.js` together. Its size limit is 512 KiB total and 96 KiB per file. Packages contain no executable installer, paths, links or permissions.

The packer pins the launcher, device adapter, command definitions, schedule rules, checkpoint and recovery code, authorization, enrollment, transport, dependencies and native inputs. It rejects new runtime files and changes to pinned modules. The publisher verifies the fixed JS and package files again while staging. The local manager, consent job, controlled entry point, service accounts, verifier and boot policy are outside every release. Changes to these or the storage contract require independent offline review.

The two replaceable modules still execute as the Lighting service and have its device and fabric access. Source pins alone cannot prevent malicious approved JavaScript from using that authority or writing incompatible state. Require independent review of behavior, data compatibility and privileges on the submitted commit. Never run a service-supplied script with administrator privileges.

## Review and release authority

Choose one independently administered source of evidence before any publication.

1. For unattended releases, operate a dedicated GitHub App outside the service repo and developer account. Give it Checks write on this repo and just the read access required to review changes. The App must perform or verify an independent review before posting a successful [check run](https://docs.github.com/en/rest/checks/runs) named `Lighting independent review` on the exact PR head. Pin its numeric ID in `verify.REVIEW_APP`. The shared Actions App is ineligible.
2. Alternatively pin the numeric IDs of independent reviewers in `verify.REVIEW_USERS`. A non-author must formally [approve the exact head](https://docs.github.com/en/rest/pulls/reviews) for each release. A new push needs a new approval. Neither path requires the owner to approve each ordinary release personally.

Both defaults deny. Local reports, the merger's identity and passing CI alone do not establish independent approval. Pin the same trust policy in the signing template and verifier, refresh the digests and independently review each trust change. Keep signing and repository write rights separate from the reviewer.

The dormant `release.yml` is designed for a separately approved governance change. It requires a same-repository merged PR, matching reviewed and merged trees, successful tested merge and parents, and Apple silicon checks. A separate hosted job rebuilds the bounded payload using a pinned recipe and publishes [GitHub provenance](https://docs.github.com/en/actions/concepts/security/artifact-attestations) with a new `lighting-v2-` serial. Signing requires OIDC and attestations write permissions. Release publishing requires contents write. Check hosted runner eligibility and cost before approval. Keep `LIGHTING_RELEASES` unset.

The intended dedicated verifier has no access to controller state. It checks the public artifact through [offline GitHub CLI verification](https://cli.github.com/manual/gh_attestation_verify) with pinned Sigstore roots, repository ID 1466945344, source digest, hosted workflow identity, main push and exact run attempt. It checks the frozen recipes again, the successful release run, ancestry and PR evidence. The newest serial among the last 30 public releases is considered. API errors, missing evidence, root rotation or unrelated tags can delay updates.

## Transaction behavior

The test runtime uses its own version directory and a single-writer lock. Poll only a confirmed running service. A loaded job backing off is distinct from a stopped job. The adapter must fence new work and recheck readiness before switching. Reject a stale PID, changed consent, unknown job or unexpected version. The Manual preflight uses the stable readers and a read-only SQLite snapshot. It defers unfinished work, uncertain receipts and active or imminent daily windows. A partial, mixed or legacy checkpoint, unresolved intent or mismatched commit token requires local review. Offline migration remains separate.

The publisher flushes immutable code and a pending receipt before atomically selecting a version. The journal tracks the highest attempted serial, committed target, predecessor and pending trial. The future loader must select the committed version unless the publisher holds the trial lock both before and after reading the pending journal. If the lock becomes available it rereads the committed receipt under a shared lock. A publisher that exits after the final check can leave a running trial until recovery. Restore only compatible v2 code, keep the attempted serial consumed, and verify the old version twice or hold for investigation. Never restore controller snapshots, replay commands or reinstate withdrawn consent.

The operator policy serializes changes with updates. Stop and status remain available during recovery. A lock can delay them during network verification and restart. The simulated restart has a 75-second polling window per attempt. The local status summary reports only the committed SHA, pending and hold flags, and the most recent poll time and result. Poll records are mode 0600, best effort and separate from recovery. The Iroh probe verifies service identity and checkpoint readiness without an approved phone RPC. A separate loopback test uses a synthetic phone grant.

## Remaining host work before activation

The offline Manual operator validates the complete installed code inventory, checks for a separate updater and binds enabled consent to an exact root-owned launch plist and the canonical `app/controlled.mjs` path. Replacing that path with a symlink or rewriting the plist for an updater would invalidate these checks. Keep the original manager and job untouched. The fixture's app link belongs solely to its disposable runtime.

- Independently review a v2-specific administrator bootstrap and manager that preserve the fixed consent entry points and authenticate an isolated version store outside the original inventory. The manager must recognize the updater only after that review. The bootstrap must verify the final installed inventory, keep private state untouched, share the operator lock and leave a stopped service stopped. Only the original local authorization flow may enable hardware.
- Implement a fixed service loader, a maintenance barrier that drains concurrent commands and closes new admission while checking the last durable state, and a host adapter that proves the actual loaded version and mode across restarts. A plist path or link cannot prove the loaded version. The current test doubles supply these signals. No real adapter is enabled.
- Verify isolated real launchd start, restart, crash, stop, revocation, consent withdrawal and rollback with an approved synthetic client. Check that the intended hardware consent survives ordinary restarts and is removed by an operator stop. Confirm rollback compatibility after new writes. Keep authority changes, real-device tests and live deployment separate.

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
