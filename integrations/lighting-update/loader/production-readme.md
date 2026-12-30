# Fixed host adapter draft — not authorized or installed

The currently deployed Manual service does not support ordinary unattended
updates. This changes neither it nor the release workflow. The fixed host
adapter is staged alongside the offline bootstrap as code for independent review.
There is no signed production artifact or privileged system-domain rehearsal yet.

After a separately reviewed one-time installation, the **only** local operator
entry is the root-owned existing manager path. `start` establishes a locked
generation; `enable` reuses the original private local approval ceremony;
`stop` durably vetoes the generation before stopping the supervisor and service,
and `status` reports the committed SHA, trial/hold, poll status and whether a
release verifier is configured. The supervisor polls every 30 minutes and
monitors consent independently while update verification and restart run.

The privileged publisher is fixed to the root-owned updater version store.
The separate fixed verifier checks signed immutable bytes and review policy
under its own restricted UID. **Root trusts that verifier principal's output.**
The root publisher checks shape, bounds, expected ABI, content pins and
immutable staging; it does not independently redo every cryptographic and
GitHub provenance check. A compromised verifier could supply arbitrary
syntax-valid modules in that scope. Treat the verifier, approved signing
workflow and owner-authorized exact tested green main as part of the service-code trust boundary.
The dedicated verifier runs unprivileged with no administrator, Lighting or
unknown/direct extra memberships. Recognized intrinsic host-daemon Darwin
groups are distinguished from actual subprocess privileges; the verifier
checks its real/effective UID/GID and the unversioned kernel group list before fetching. No configured verifier means no release fetch. Independently
signed bytes produce a root-owned expected module digest *before* staging;
the selected module inventory, fixed dependency links, version and consent
generation are checked by the fixed loader. Publisher recovery never writes
controller data. A missing or corrupt job cannot authorize any fresh work.

## What remains before deployment

- The proposed exact tested green-main trust and keyless release workflow need
  explicit one-time owner acceptance and independently reviewed configuration.
  No signing authorization is assumed here; no signing secret is needed.
- Rehearse the **complete** offline installer and existing consent migration in
  an isolated macOS VM with actual system-domain launchd, fake renderer and
  synthetic grants. Exact launchctl output, process context, service identity,
  the supervisor process itself and the private service-UID helper all need
  runtime validation. The prior user-domain launchd error 5 proved nothing.
- Under the threat model, the fixed loader verifies the immutable selected
  module digest before import and reports its PID/nonce/target; root independently
  checks the exact launch entry, process UID/PID, expected artifact pin and
  live endpoint identity. A candidate executing with the same service UID can
  fabricate its own status; this is not a hardware sandbox or attestation of
  arbitrary malicious JS. In particular, approved replaceable JavaScript runs
  with the complete restricted Lighting UID: it can read fabric/phone private
  storage, write the service-owned checkpoint or allowlist, import the
  Matter adapter directly, or attempt network/device operations outside
  the cooperative guard. The scope of named modules and release signatures
  do not sandbox their behavior. This is deliberately **not** a grant of
  root: immutable root-owned launcher/updater/verifier, no root execution
  of service JS and no administrator group membership remain separate.
  A genuine hard boundary would require a separate fixed broker to own
  Matter keys, grants, controller state and authorized commands, and move
  dynamic scheduling to a different UID with narrow validated IPC. The
  current service modules share those responsibilities and state; merely
  adding another Unix user or service ACL would break ordinary operation,
  while a Node flag or ad hoc macOS sandbox is not a verified isolation
  design. That redesign is outside this profile. Do not activate until the
  owner accepts this exact service-UID trust and the approved fixed
  release path is actually provisioned.
- Test abrupt supervisor loss while the worker remains open, emergency stop,
  consent loss while a worker is hung, launchd backoff, interrupted install,
  reboot with pending journal, and accepted writes on a rolled-back trial.
  A durable veto must prevent a new enabled generation until both old jobs and
  all fixed service workers are demonstrably absent. Do not claim that a
  synthetic launch API test proves those transitions on macOS.
- Ordinary compatible releases need no administrator prompt after the one-time
  authorization. An incompatible schema, new authority, privileged updater
  or baseline/digest change still requires separately reviewed offline work.

The safe current operator action is to keep the existing Manual installation
unchanged; do not run any privileged staging or install command against that
host solely on the basis of these unit tests.

## Local automated evidence

Run `python3 -ISB test_production.py` and `python3 -ISB test_bootstrap.py`.
The former checks strict stopped/backoff/running classification, verified
process identity, bounded helper output, denied unconfigured verifier, and
stop-time recovery with a missing consent plist or failed bootstrap. All
synthetic tests use ordinary-user temporary state. The loader's existing
`test_installed.py`, `test_supervisor.py` and `test_guarded.mjs` remain relevant
for independent transition testing.

## Integration note: remote relay and QR grants

The newly authorized public Iroh discovery/relay and QR grant work changes
pinned transport, pairing and possibly consent/entry code. It is **not** an
ordinary layer accepted by the current Manual v2 channel. Rebaseline the
profile only after independently reviewing that exact merged implementation,
its scope of network authority, same private Mini identity and grants,
checkpoint compatibility and offline recovery. Update the bootstrap and
loader pins together. Never update binaries or relax the old profile merely
to make a new feature fit this channel.

The local stop path attempts generation veto, durable stop admission, supervisor bootout, worker unload, and absence verification even if an earlier operation fails. Fault-injection tests exercise each boundary and a real temporary synthetic stop-fence publication after a simulated revoke/fsync failure. A failure never reports successful withdrawal.

## Fixed direct Apple interpreter

The one-time bootstrap pins and copies the Apple-anchored protected CLT
Python 3.9.6 version directory into immutable root-owned updater python
storage. Supervisor, restricted verifier and fixed selector invoke only
that exact direct path. No xcrun or developer-writable /Applications
ancestor. Source is verified before stopping the old service and before/after
copy. Installed inventory is independently pinned; Apple CLT changes do not
automatically replace it. Review relevant runtime security updates separately
and refresh with a reviewed administrator profile change, never a routine
JS pack. Restricted subprocess timeout handling uses a tracked owned
session, and any unknown remaining verifier process prevents a new fetch.
