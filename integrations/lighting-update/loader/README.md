# Manual remote-v3 loader

**Exact owner authorization required before the signing workflow merge or local
installation.** See integrated-review.md and bootstrap-readme.md. The existing
Manual manager rejects an updater directory and enforces its original inventory.
Never copy this directory onto a running Mini. A matching manager, supervisor
and inventory are installed together by the verified stopped-state bootstrap
after actual signed artifact proof. Physical enable remains a separate local
decision.

## Fixed inputs

The original installed predecessor is the Manual service from `e62a719`, with code inventory SHA-256 `c6762964994887a146895d618d4777a0a77641bb61123921d255147127751bdd` and original operator SHA-256 `d860c94061abe0bb23fa24b8d0f091547415d8ba0b1e48945045345d143dee49`. The two exact job and entry hashes are in `authority.mjs` and `supervisor.py`. The loader keeps the existing consent rules. Local start is locked. Only the original local approval ceremony can enable controls. Stop invalidates the generation and removes consent. Enrollment remains on the locked baseline.

| Future administrator-owned destination | Reviewed input |
| --- | --- |
| `/Library/Application Support/MufflyLighting/app/run.js` | `entry.mjs` |
| Same app directory | `authority.mjs` and `guarded.mjs` |
| `/Library/Application Support/MufflyLighting/checkpoint.mjs` | The fixed parent profile's `checkpoint.mjs` |
| `/Library/Application Support/MufflyLightingUpdater` | Fixed `selector.py`, `supervisor.py`, `installed.py`, parent Python policy modules, sealed original `manual-operator.py`, immutable `runtime` and `versions` trees |
| `/private/var/db/muffly-lighting/manage.py` | Separately approved revised operator with a new inventory and bootstrap digests |

Keep the original `serve.js`, `controlled.mjs`, Node binary, launchd label, service account and both launch configurations. The new runtime tree includes the original baseline run module. Never deploy the tests, the disposable launcher or `fixture.mjs`. Verify dependencies, helper binaries, directories, ACLs and links from a sealed administrator inventory. No release may replace these inputs.

## Service and supervisor

The service verifies the operator binding, process context, root-owned admission file and exact launch bytes at startup. Its read-only selector checks the publisher's live trial lock. The selected module digest and fixed-module digest must both match before the loader imports a scheduler. When serving, the guard checks authorization at RPC dispatch, on ticks and at each Matter command callback. Lost consent closes admission and stops the worker. An external supervisor must independently terminate an unresponsive worker.

The supervisor first checks for idle state. It fences a running worker with a fresh nonce, closes its streams, drains renderer work and checks the final SQLite-backed snapshot. Trial and recovery workers accept no client commands. A new worker opens only after durable commit or verified rollback. A fenced process cannot reopen. A successful nonce acknowledgment alone is insufficient. The supervisor requires the separately verified process, selected target, consent generation and two identity probes. The service account still has fabric access. These controls do not isolate malicious approved JavaScript from that account.

## Required bootstrap interface

`InstalledPort` requires the exact installed path, isolated system Python and a separately pinned `Bootstrap`. It has no command-line entry. The separately reviewed RootHost and new manager implement the following narrow hooks. They are not present in the old installed operator until migration.

- Verify the full installation and actual loaded job through `installation_verified`. Supply a fresh 128-bit lowercase hexadecimal generation from `authorized_generation` only after the corresponding local approval. Derive `approved_artifact_pin` from independent signed release verification. Never adopt a digest from the proposed installation as authority.
- Use `generation_lock` for short atomic publications and vetoes. Run `Supervisor.monitor` independently of the update lock for the whole job lifetime. Serialize `Supervisor.poll` and normal operator changes. Give emergency stop priority. The merged profile's test publisher refuses root. The fixed RootPublisher owns privileged staging and receipt commits; no release-provided code runs as root.
- Obtain `managed_pid` independently and distinguish absent, loaded without a process and running. Read only the bounded, validated `loader-status.json` acknowledgment through a service-UID helper in `worker_ack`. Check the immutable job, process and version independently. Implement `worker_idle` and `verified_identity` through bounded service-UID probes. Keep identity validation independent of the busy-state preflight so legitimate activity can defer an upgrade.
- Scope `retire_managed_worker`, `revoke_generation`, `unload_and_terminate_managed_worker` and `job_absent_and_worker_gone` to the one verified job and generation. Never act on a service-supplied PID. Veto first, disable relaunch, terminate the identified process and confirm absence of both job and worker. An unconfirmed stop raises `UnsafeStop` and requires immediate local inspection. Do not start another generation until the old one is gone.

## Reproducible checks

On Apple silicon with the [Mini dependencies](../../lighting-mini/README.md) installed, run from this directory as an ordinary user.

```sh
node --test --test-concurrency=1 --test-timeout=17000 test_guarded.mjs
/usr/bin/python3 -ISB test_installed.py
/usr/bin/python3 -ISB test_supervisor.py
```

These use real Node processes, the Manual scheduler, loopback Iroh and fake renderers. They test production policy code against synthetic jobs and a disposable operator. They do not exercise the actual system manager or privileged entry.

## Separate launchd validation

Use a clean disposable macOS user in an isolated test VM with no device fabrics, production grants or access to the home LAN. The opt-in command is `/usr/bin/python3 -ISB disposable_launch.py --temporary-user-job`. It creates one temporary user-domain label with a random suffix and KeepAlive disabled, launches a closed loopback fixture, withdraws synthetic consent, requires shutdown and removes the label. It never writes LaunchAgents or LaunchDaemons. Do not elevate this test on failure.

Actual hosted disposable system-domain rehearsal 52664255200 / 163048093361 passed the core and mapped production-shaped fixtures. A future full production-install/reboot rehearsal would require a separately approved fresh VM snapshot. Use synthetic grants, a fake renderer, independently reviewed test pins and a disposable label. Never transplant production credentials or substitute test pins into a live profile.

1. Confirm both job and service process absent. Install in the stopped state. Verify hashes, ownership, ACLs and refusal of modified jobs. Start locked, then explicitly approve the synthetic enabled mode in the VM.
2. Open an authenticated stream, withhold its final frame, fence the worker and finish the frame. Require zero new fake moves and a matching quiet acknowledgment. Repeat with an in-flight renderer and active routine. Require deferral or a fully drained worker before selection.
3. Deliver two independently verified fixture builds. Force the second to return a different identity. Require the old version to recover closed and then open in a fresh process. Verify the same grants and action receipts without replay.
4. Interrupt the publisher after pending publication and again after selection. Reboot each time. Require the committed build or closed recovery only. During trial, withdraw consent and then repeat with a stalled child. Require a durable veto, no loaded job, no surviving process and no relaunch after reboot.
5. Record versions, pass/fail, sanitized process observations and controller-state comparisons. Destroy the VM. Any unverified transition blocks activation.
