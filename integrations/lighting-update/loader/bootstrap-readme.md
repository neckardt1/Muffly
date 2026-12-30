# Owner-authorized remote + QR bootstrap review and stopped installation

The host adapter is **not deployed by merging code**. The signing workflow
starts only on the separately informed owner-approved exact activation merge.
The genuine Muffly artifact must then pass the exact pinned verifier before
any normal local installation. The existing Manual install and physical
consent are independent. This bootstrap migrates exact old e62a719 to the
reviewed merged remote/QR 778b1e309c45023eb844092b802ad3c00bc5926f baseline
together with the fixed updater, in one administrator invocation.
A provisional profile still rejects every administrator path; changing that
flag alone is not authorization. Never run a mutable checkout as root.

## Assemble (no administrator)

From the approved checkout, with the host adapter and fixed scripts present:

```sh
/usr/bin/python3 -ISB integrations/lighting-update/loader/bootstrap.py assemble /absolute/path/NEW-review /absolute/path/reviewed-overlay
```

The first directory must not already exist. The overlay directory must contain
exactly these independently reviewed data files, with no extra paths:

| Packet file | Staged code destination |
|---|---|
| remote-transport.js | app/transport.js |
| remote-authorize.js | app/authorize.js |
| remote-known-key.js | app/known-key.js (new, must not exist in old tree) |
| remote-serve.js | app/serve.js |
| remote-controlled.mjs | app/controlled.mjs |
| remote-locked.plist | com.muffly.lighting.plist |
| remote-revision | REVISION (exact merged Git SHA and newline) |
| remote-README.md | app/README.md |
| remote-PROTOCOL.md | app/PROTOCOL.md |

The locked plist must preserve all old fields, service UID and executable
paths; only its args become `serve --relay`. The controlled entry and
operational relay behavior are independent review inputs. The pinned release
recipe must contain an exact literal matching revision and the
`macos-arm64/node24.22.3/manual-remote-v3` ABI; bootstrap parses these
values as data, never imports or executes the recipe as root.

This emits a packet hash and the bootstrap source hash. If an independently approved, already verified ARM64
GitHub CLI binary and trust-root file exist, they may be included by supplying
their two absolute paths after the explicit overlay directory. Do not supply credentials.
The pinned public roots and verifier must match reviewed hashes. The final owner-authorized green-tested-main profile is not formal independent per-release human/App review. Normal install-and-enable provisions only the dedicated disabled verifier UID after explicit local authorization, runs bounded isolated system smoke and repeats exact public signed-release verification under that UID before checking old service readiness and stopping.

An independent reviewer must inspect the complete packet and source, and record
both exact SHA-256 digests somewhere not writable by the development account.
Do not take the assembler's output or a manifest alongside mutable source as
its own authority.

## Advanced stopped stage command (not the normal installation path)

**Do not run these advanced stopped-state primitives as an alternative to the normal
owner-authorized first signed-release gate.** They are for separately authorized
local recovery/review only. Stop Lighting using its original
local manager, close enrollment, and confirm that neither Lighting nor its
supervisor job is loaded. The stage refuses if either job or a process owned by
the restricted service account exists.

One local, in-memory digest-checked invocation performs the stage. Replace the
two hash placeholders with the *independent* reviewed values and provide the
actual packet and script absolute paths. The script's bytes are read once,
verified, and executed in the same isolated Python process; running a mutable
shell wrapper or checkout script directly as administrator is not equivalent.

```sh
/usr/bin/sudo -k -- /Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/bin/python3.9 -ISB -c 'import hashlib,sys
source=sys.stdin.buffer.read(524289)
if len(source)>524288 or hashlib.sha256(source).hexdigest()!="REVIEWED_BOOTSTRAP_SHA256":
    raise SystemExit("Changed bootstrap; stop")
exec(compile(source,"reviewed bootstrap","exec"))' stage "/absolute/path/NEW-review" "REVIEWED_MANIFEST_SHA256" < "/absolute/path/bootstrap.py"
```

This only creates the root-private review directory
`/Library/Application Support/MufflyLightingUpdater.review`. It verifies
the exact original Manual code, operator, locked job and both entry-point pins;
refuses unsafe ownership, ACLs, symlinks and writable files; reads the one
approved packet as data; constructs a disposable sealed code copy, applies
only the mandatory remote + QR overlay to that copy, copies the reviewed
remote runtime and only then inserts the loader into the staged code. The
runtime retains the real reviewed run module rather than the fixed loader.
The overlay bytes themselves remain pinned administrator audit data. The original live code, manager, state and
LaunchDaemons are unchanged. It does not inspect the controller or use a signed
release payload. It preserves the existing code inventory by checking the
source before and after copying.

The staged `admin` tree starts with no generation, an explicit closed admission
record, a remote-profile baseline release journal and distinct root-owned locks. It has no
verifier config unless the approved trust files and an existing distinct,
restricted verifier account both pass validation. A staged supervisor plist is
review material, not an installed launch job.

## Future stopped publication and pre-exposure rollback

The same in-memory digest-checked administrator invocation supports `install` (stage then publish within one local administrator invocation),
`publish` or `rollback` in place of `stage`. **Do not run any of these on the Mini yet.**
Publication requires the exact reviewed packet again, the unchanged original
code and manager, the verified staged inventory, both jobs absent and no service
process. It requires typing `INSTALL UPDATER KEEP STOPPED` in the local
terminal. It retains the original code and manager under the private review
directory and writes durable phase receipts around five same-filesystem atomic
renames. It leaves Lighting stopped; no LaunchDaemon is installed.

If publication is interrupted before first exposure, the separate `rollback`
action requires `ROLL BACK UPDATER KEEP STOPPED`, the stopped-state condition,
matching transaction and manifest, original verified predecessor, and no
generation, exposure marker, poll, version selection or changed initial
journal. It restores code only. It never restores older controller data.
The new manager must write a persistent exposure marker before it can admit
a first generation or perform enrollment; the marker must survive stop.
Once exposed, ordinary release rollback must preserve current private state
and this installation rollback is no longer permitted.

## Activation gates and backup boundary

Actual disposable ARM64 system launchd run 52664255200 / job 163048093361 passed
core commit/rollback/withdrawal and actual mapped manager/worker/supervisor,
inherited credentials, KeepAlive restart, durable pending checkpoint recovery,
queued synthetic mutation fence and cleanup. It does not claim actual old-to-new
Mini administrator transaction, a full OS reboot, genuine Muffly OIDC artifact
or physical lamp proof. A singleton exact owner-approved merge activates the
pinned push-only signer workflow; first authentic release must be verified
before the normal install-and-enable invocation. The root bootstrap repeats
the exact verifier under its separate restricted UID and validates both the
approved merged commit SHA and raw payload SHA-256 before stopping Lighting.

A root-owned private pre-updater snapshot on the FileVault volume uses the
verified predecessor's snapshot helper after confirmed idle and stop, compares
file bytes and inventory and fsyncs directories. It is local only, never
exported or displayed, and never automatically restored. A manual future
restore would require separate review because stale controller state can
resurrect revoked grants or replay accepted actions. Code rollback always
retains current private state. Pairing/fabric key backup should be treated
as sensitive root-only data.

## Evidence

```sh
cd integrations/lighting-update/loader
/usr/bin/python3 -ISB test_bootstrap.py
```

Fifteen synthetic tests pass: exact baseline preservation, closed initial
generation, expected lock and file modes, internal-link and executable copying,
manifest/changed payload rejection, external-link rejection, original code
mismatch rejection, and refusal of verifier setup without approved trust
inputs; complete stopped-state publication/rollback, interruption after each
of five renames before its next receipt, and rejection of rollback after a
persistent exposure mark. Additionally, they verify remote + QR staging
preserves original bytes, rejects mismatched reviewed revision, mutated
overlay, unexpected preexisting QR module, changed service principal or job
environment, and disallows administrator action for provisional profiles.
Synthetic tests emulate root directory rename
permission on disposable directories only; no actual privilege exercised. No real state, privileges, launchd or device actions were involved.

## Normal single local command — only after exact owner approval and signed proof

After independent exact review and informed owner approval, merge the exact
workflow, verify the actual first signed Muffly artifact with the fixed
public verifier, and obtain the independently verified merged source SHA
and canonical layer SHA-256. Only then the checked in-memory invocation
uses `install-and-enable PACKET MANIFEST_SHA RELEASE_SHA LAYER_SHA256`.
It independently repeats the artifact proof with the restricted verifier
before old service stop. Both release pins are required; a missing, changed
or unverifiable artifact leaves the old worker unchanged. After live idle
preflight, stop, second idle check and protected local snapshot, publish code
while stopped. Then separate local physical remote enable consent. Avoid
concurrent phone commands because the old worker lacks a drain fence.
Cancellation/failure never silently enables commands. No routine compatible
release needs owner sudo. The earlier stage/publish/rollback primitives are
not normal installation substitutes.
