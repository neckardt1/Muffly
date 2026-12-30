# Author-run internal TestFlight pilot

`ops/release submit <merged-sha>` runs in the merging author’s clean, admitted
PR worktree. The author owns failures and verification. Mini delivery
requires explicit private host approval. A missing configuration stops
before staging. With signing configured and delivery unset, the command
stages a verified IPA and exits 5. There is no
background worker, automatic retry of an upload, or push trigger.

## Run and inspect

```sh
python3 -B ops/test-internal-beta.py -v
python3 -B ops/test-release.py -v
tests/lab enter
ops/release submit "$MERGED_SHA"
# Inspect the exit status and private evidence before releasing the worktree.
tests/lab finish --discard-build
```

Pass the full exact main SHA from the successful one-commit rebase merge.
Keep HEAD on the tested PR branch. The command fetches main without changing
the checkout. It checks GitHub’s merged PR, the author’s head, the required
latest PR validation job and matching Git trees. Incomplete check history blocks release. It checks again before handoff.
A later merge stops this submission. The newer author submits their own SHA.
The caller remains responsible for review, native test evidence and release
authorization. GitHub’s check alone cannot establish those.

The command takes the Mini’s Muffly release lock before checking the lab.
It holds the worktree lock used by `tests/lab` while building, so a simultaneous
finish waits. It reuses the existing admission and DerivedData directory
without acquiring any simulator, physical phone, canary or GUI lease.
An author must finish the lease after the command returns.

The lock also covers read-only Apple checks, number reservation and stage
verification. Active Apple builds or uploads block staging. The floor is the
maximum across Cloud run numbers, uploaded builds, upload records and the
Mini’s last reservation. Use only with integer Cloud numbering. Local patch
numbers keep the next integer available. Resubmitting the same SHA reuses its
reservation or verified IPA while both floors hold. If either floor advances
before any attempt, the next submit preserves the old evidence under
`retired/<number>` and rebuilds with a fresh number. A regression or change
of audience stops the release. Never delete an uncertain upload's journal.

| Exit | Meaning | Author action |
| --- | --- | --- |
| 0 | Confirmed internal receipt | Report evidence. This confirms group access, not installation. |
| 1 | Tool failure | Inspect the failed stage and correct the cause. |
| 2 | Input or verification failure | Check worktree, PR, identifiers and evidence. |
| 3 | Superseded | Stop. Let the newer author submit separately. |
| 4 | Unresolved release or Apple state | Repeat the same SHA for read-only recovery after an attempt. |
| 5 | Verified local IPA only | Hold for independent review and approval. |
| 6 | Attempt retired without delivery | Keep the evidence. Only a new merge can proceed. |
| 7 | Manual hold ended with Apple idle | Check the run result and any internal distribution separately. |

## Host configuration and evidence

Keep `~/Library/Application Support/MufflyInternal` owner-only (0700).
The local `release.json` holds only public identifiers. Required keys are
`team`, `profile` (UUID), `profile_name`, `certificate` (SHA-1 fingerprint),
`group` (approved automatic internal group ID), and `key_id` (individual key ID).
Do not put private material in that file. Use the Mini’s private
`~/.appstoreconnect/private_keys/ApiKey_<key_id>.p8` (0600 in 0700).
Keep the host file 0600. The group must be the only group for Muffly and
must have automatic internal distribution enabled.

## Rollout and recovery

This candidate sets `LIVE_DELIVERY = True`. Keep the private gate unset
until Nick approves the exact revision and the reviewed merge is verified.
A send also requires the private host configuration to contain
`delivery` with the exact approved `app`, `group` and `audience` fields.
These must match Muffly’s Apple ID, the configured group ID, and
`INTERNAL_ONLY`. The command has no flag or environment override.

The Mini records the SHA, build, signed IPA SHA-256, group, start time
and attempt ID before the one altool invocation. Repeating an attempted
SHA only reads Apple state, even after a timeout or process crash. Another
submission cannot pass an unresolved attempt. A crash before actual
transmission may require manual investigation. Keep the journal intact.

- `accepted` means altool returned success. A lost response stays
  `attempted` until Apple supplies evidence.
- `processing` identifies the unique matching Apple upload. The lookup
  checks app, iOS version, build, attempt window and any returned delivery
  ID. It verifies the uploaded IPA size and Apple’s MD5 file checksum against
  the immutable artifact. Local integrity uses SHA-256.
- `awaiting-group` means a valid internal-only build links back to the
  matched upload in both directions. The command polls read-only up to
  12 times, 15 seconds apart, before returning unresolved.
- `available` requires active internal testing and exactly the approved
  group. The saved receipt is historical, not a fresh availability check.

The printed evidence directory under `com.neckardt.Muffly/<sha>` retains
the submission, journal, timings, export settings, read-only IPA and
filtered receipt outside the lab. If Apple returns a conflicting ID,
multiple matching uploads or a mismatched asset, stop for review.
The Mini lock cannot prevent a simultaneous change by another host or
Apple after the final checks.

## Retire a failed attempt

Only an operator with independent evidence may close an unresolved attempt.
Use the exact SHA and attempt ID in the private submission. Inspect the
Apple record, local journal and evidence first. A timeout or an empty
Apple listing alone is insufficient.

```sh
ops/release burn "$MERGED_SHA" --attempt "$ATTEMPT" --failed-upload "$UPLOAD_ID"
# Alternative only after independently proving no transmission
ops/release burn "$MERGED_SHA" --attempt "$ATTEMPT" --confirmed-no-upload
```

The first command takes the exact upload ID. A FAILED upload must have no
build. For a COMPLETE upload, the signed artifact size and checksum, app,
version, reciprocal links and unique matching Apple build must agree.
Both Apple views must show the same terminal INVALID or FAILED build.
The second requires a still unacknowledged attempt, no Apple upload,
and a separate owner-only `no-upload-<attempt>.json` under MufflyInternal.
Record the exact `attempt`, `sha`, `build`, `confirmed_no_upload` set to true
and a short `evidence_ref` pointing to the independent finding. Include no
secrets. The no-upload path also requires an empty build lookup. The terminal `burned` record preserves the evidence
and consumes the number permanently. Only a new approved merge can follow.

## Manual Cloud fallback

The CLI cannot start a Cloud run. Use the Mini first after rollout. If
fallback is explicitly approved, the operator pauses merges and all other
release writers, then runs this command from the admitted author worktree.

```sh
ops/release hold "$MERGED_SHA"
```

1. Wait for the lock-held message. The command takes the same app and lab
   locks as submit. It rejects unresolved attempts, a stale commit, active
   Apple work or a changed group. Leave the terminal open. An interrupted
   hold releases the OS lock. Keep the independent operator pause in force
   after any interruption, even if the CLI exits. Verify that Apple reached
   terminal status or independently establish that no run started before
   lifting the pause.
2. From the approved operator session, inspect the Muffly product, repository,
   enabled manual workflow, action and live main branch. Verify GitHub main
   is still the exact requested commit. For an authorized release use only
   Internal TestFlight Build with an internal-only archive and the approved
   audience. For a build-only number advance use Default with BUILD only.
3. The proven API route is one POST to `/v1/ciBuildRuns` with resource type
   `ciBuildRuns` and relationships `workflow` (ciWorkflows ID) and
   `sourceBranchOrTag` (main scmGitReferences ID). The earlier Default test
   established API acceptance only. Apple accepts no expected SHA field.
   Recheck main immediately after start, record the ID and compare the
   returned run's product, workflow, branch and source commit with the
   authorization. If the response is uncertain, look up the run. Never
   repeat a possibly accepted POST.
4. Wait through terminal status and Apple processing. Verify any internal
   build and group separately. For a wrong commit, failed run, rejected
   request or lost session, inspect the actual outcome and confirm no
   writer remains before resuming. Only then enter `DONE`. The command
   checks Apple is idle and main unchanged before returning 7. An error
   requires operator review before lifting the pause. Preserve the evidence
   with the exact merged SHA. Never resubmit a successfully delivered SHA
   through either route. The Mini cannot infer a manual Cloud delivery.

Cloud uses integers. Each integer allows 99 local patches from N.0.1
through N.0.99. At exhaustion obtain manual approval to run Default once
under this lock. Verify the next integer and terminal success, then
submit only a still-current, undelivered merge. Never advance the ledger by hand.

## Standalone local checks

The lower-level helper remains available for local verification. It checks
the remote tip and requires the merged commit to exist locally.

```sh
python3 -B ops/internal_beta.py "$MERGED_SHA"              # plan only
python3 -B ops/internal_beta.py "$MERGED_SHA" --benchmark  # unsigned Release archive
```

## Signed local trial after approval

1. A team administrator issues a dedicated Apple Distribution certificate
   from the Mini CSR and a Muffly-only App Store Connect profile tied to that
   certificate. Retain production push, Associated Domains, HomeKit and
   CarPlay Audio. Match the returned certificate's public key on the Mini.
   Import the pair into a restricted signing keychain with normal consent,
   limiting access to signing tools. Verify the identity and profile before
   removing any private staging copy. No team Apple login is needed on the host.
2. Confirm the highest build across App Store Connect and all active writers.
   Check Apple’s actual Cloud runs, build uploads and builds. Use only when
   Cloud uses increasing integers and no Apple run or competing upload is
   queued or active. A pending source-control check can start a run later.
   Recheck all three immediately before delivery and stop if anything changed.
   The Mini locks and reserves a patch above the last observed build, e.g.
   `45 → 45.0.1 → 45.0.2`, leaving `46` available to Cloud. The durable ledger
   lives in `~/Library/Application Support/MufflyInternal`. This lock cannot
   coordinate other machines. Stop on uncertainty, exhaustion or a changed
   build scheme. Verify Apple's acceptance on the first authorized trial.
3. Supply only public identifiers. Provide the exact installed profile name and UUID, and
   the certificate's 40-hex SHA-1 identifier.

```sh
python3 -B ops/internal_beta.py "$MERGED_SHA" --export --exclusive \
  --latest "$HIGHEST_BUILD" --team "$TEAM_ID" --profile "$PROFILE_UUID" \
  --profile-name "$PROFILE_NAME" --certificate "$CERTIFICATE_FINGERPRINT"
```

The export requests `testFlightInternalTestingOnly` with local destination
and disables build renumbering. The signed IPA must pass the exact revision's
cloud hook and emit its success marker. The pilot independently checks the
embedded profile, team, certificate, bundle and build. Preserve the IPA digest
with its revision and timings. Never infer tester access from local success.

## Authentication

Use the Developer user’s individual App Store Connect key. The tested
altool 27.30.2 arguments include `--api-key-subject user`, an explicit
empty `--api-issuer ''`, and `--p8-file-path`. Keep signing identifiers
and API key material out of Git. Never log the JWT or raw upload output.
The adapter does not change roles, tester groups or Cloud settings.
