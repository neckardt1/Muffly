# Muffly Lighting · Mac mini

Muffly can save daily sunrise and sunset routines directly on a Mini. Once saved, the phone can disconnect. The Mini evaluates the schedule while the service runs. The local fixture simulates four lights. The Matter entry point in this build **cannot activate a routine**. It accepts disabled drafts only. No service installation, OS account, firewall change or external API is required for the fixture.

## Pair a disposable fixture

On an Apple silicon Mac, use standalone Node 24 with native addon support, pnpm 11, current Xcode command line tools, Python 3, curl and shasum. Run from this package directory in a private, unrecorded terminal. The build downloads [Botan 3.14.1](https://botan.randombit.net/releases/), checks the pinned SHA-256, builds a minimal amalgamation in a temporary folder, and installs its license, local helpers and test data under ignored `.local/`. No global install is needed. Rebuild native helpers when upgrading to alphabetic pairing. The new profile uses worker-v2 and bonjour-v2, with no fallback to the older executables.

```sh
pnpm install --frozen-lockfile --ignore-scripts
export TOKIO_WORKER_THREADS=2
bash native/build.sh
./pair-fixture
```

1. The command explicitly opens one three-minute window on loopback. It displays a one-time, ten-letter code in two groups of five on the terminal’s alternate screen. Do not paste the code into a shell, logs, screenshots or support messages.
2. In Muffly on the same Mac’s simulator, open Lighting, select the nearby Mini and enter the letters. Uppercase and lowercase work. The hyphen is optional. The code never includes I or O. Pair only with the intended Mini. Discovery supplies a local address. The app and the Mini verify the code and each other’s Iroh identity via SPAKE2+ before saving the connection.
3. Select the simulated lights, time zone, start times and durations. Enable a routine and save. Reopen to read it back. Disable both routines and save to cancel. A stale revision requires reloading. No control command can address physical devices in this fixture.
4. Type `cancel` on the Mini to withdraw an open window, `open` to replace it, or `quit` to stop. After pairing the fixture keeps serving schedules until quit or its 30-minute lifetime ends. A new process starts with a fresh identity, empty allowlist and disabled schedule. Forget this disposable Mini in the test app before starting over.

Both launchers unset `MINI_CONTROLLER` and use only the fake renderer. The pairing fixture uses a unique, owner-only temporary state directory and deletes it on normal exit. Its Bonjour advertisement is restricted to lo0. This cannot pair a physical phone. The fixture has no relay or public discovery, and never loads the Matter adapter. The same OS user still has file system access to lab credentials. See the deployment steps below.

For automated tests only, spawn `./pair-fixture --fixture-pipe` with private stdin and stdout pipes. The first line and each subsequent `open` yield one JSON object containing ticket, endpointId, code, expiresAt and pid. Send newline-terminated commands. Keep the process alive for schedule RPCs. Never log the line, put it in a file, supply it as an argument or run the fixture under a recording terminal. The interface accepts pipe or socket descriptors. The caller is responsible for using private pipes. No equivalent mode exists on the hardware service.

[PROTOCOL.md](PROTOCOL.md) specifies the pairing transcript, confirmation, failure handling, discovery, deadlines, test profile and schedule RPCs. The code is a prototype pending independent review. No 0-RTT or alternate enrollment method is enabled on the service.

## Verify on macOS

```sh
node --test --test-concurrency=1 test/*.test.js
python3 test/bonjour.py
python3 test/terminal.py
build=$(mktemp -d)
bash test/build-swift.sh "$build" /absolute/path/to/Muffly/apps/ios/Muffly/Lighting
node test/enroll-swift.js "$build/swift-probe"
```

The Swift integration test needs the matching iOS worktree with LightingPeer, LightingSchedule, LightingEnrollment and the sibling LightingPAKE package. The test checks the Iroh 2.0.0 release XCFramework checksum and compiles one job at a time. It discovers the matching disposable ticket with Network.framework, pairs through the app’s actual Swift client and Botan wrapper, reconnects over Iroh and verifies schedule reads, edits and a stale revision. It uses ephemeral client state. Simulator UI and physical Keychain behavior are separate checks.

### Legacy test compatibility

`./fixture` keeps the earlier two-hour fake-only harness for transport regression tests. Its private directory is `~/Developer/MufflyLightingFixture`. It writes a ticket in `endpoint.json` and reads a single public ID from owner-only `phone-id.txt`. It never grants access to the pairing fixture or hardware service. The automated probe creates an isolated temporary home so it can run alongside another fixture.

```sh
legacy=$(mktemp -d)
bash test/build-swift.sh "$legacy"
node test/swift-probe.js "$legacy/swift-probe"
```

## Timing and failure behavior

The Mini stores one revisioned schedule, the original per-light baseline and progress checkpoints by atomic replacement. Hardware mode flushes the file and parent directory. A local SQLite lease prevents duplicate service instances. Keep the older standalone reader stopped during a service session because it predates this lease.

- Start times use one IANA zone. The first occurrence wins in a repeated hour. Missing times advance by the DST gap. Durations are absolute minutes. If a DST change makes two otherwise valid routines overlap, the later start takes precedence. A save cancels the old plan and takes effect at the next future start.
- The one-second clock derives progress from absolute elapsed time. The renderer requests roughly four-second transitions along a smooth curve. Sunrise starts warm and dim for an off bulb, or increases from its existing level. Sunset starts from the observed level, skips bulbs already off and ends at zero. Temperature moves only when the endpoint reports support and physical bounds.
- Restarts during a window resume at the current point with the original baseline. The scheduler skips expired windows. It never loops over missed frames. Each failed light retries independently after 2, 4, 8, 16 and then 30 seconds while the window remains open. A late read rechecks the current window. Cancellation aborts queued and in-flight work. A transition already accepted by a lamp may finish its short step.
- The response reports revision, mode, lock, selected rooms, phase, progress and retry or incomplete status. The status describes the scheduler. It does not confirm each bulb’s actual brightness. Optional live read-only inspection is separate.

## Recover an uncertain schedule

Back up the private controller directory while the service is stopped. Keep `schedule.json` and `schedule-intent.sqlite` together. The Mini records an intent before replacing a checkpoint and clears it only after publication and sync. A missing or mismatched journal for a marked snapshot blocks startup. Restore a matching pair from a consistent backup. Never delete a journal to clear a warning.

If the app shows an uncertain save, refresh the state. An outstanding intent stops the scheduler across restarts and blocks even disabled drafts. Stop the service, check storage and use the correct private `MINI_CONTROLLER` in a local terminal.

```sh
node serve.js review-storage
node serve.js discard-write REQUEST_ID REVISION
```

Only run discard to abandon the pending write, using the exact ID and revision reported by review. Both commands take the controller lease without starting the network or Matter. Discard clears the run, retains the visible draft with both routines disabled and advances its revision. It cannot reverse a transition already sent. Restart, refresh and review the disabled draft before saving again. Hardware stays locked.

## Deployment proposal for review

No deployment or hardware activation is part of this build.

1. With Nick's approval, provision a dedicated non-admin service identity with no interactive access. Deploy a reviewed read-only copy of the code and pinned dependencies. Use a private local state directory outside worktrees, agent-accessible developer storage and cloud sync. Require owner-only directories (0700), files (0600), and an encrypted, access-controlled recovery backup. Do not give the development user service credentials, sudo access or a writable service executable. A privileged lab agent could still reach data on the same host. A separate host is the stronger boundary.
2. Stop all old readers before moving the existing controller. Preserve its exact `storage/mini-lamp` fabric, peer data and `rooms.json` mapping. Do not run duplicate copies of the same fabric. Have the service owner verify four distinct peers and Apple Home registration via read-only inspection, then retire accessible lab copies under a separately approved migration. No re-pair, fabric removal or Apple Home changes are needed by this code. If lab exposure is suspected, plan a separate credential rotation with Nick.
3. As the service owner, set `MINI_CONTROLLER` to the private controller directory. `node inspect.js` performs fresh reads. The isolated server stores identity, public ID allowlist, schedule and lease under `$MINI_CONTROLLER/lighting`. Never copy a fixture identity or allowlist. Do not run a separate reader while the service is running.
4. For future approved enrollment, stop the normal service and run `node serve.js enroll enN` in a private interactive terminal, replacing enN with the selected private LAN interface. Type `open` to display a fresh code. The Mini accepts direct connections from that subnet only. The phone needs Local Network access and Bonjour visibility. An Ethernet Mini and a Wi-Fi phone can share this LAN. Type `cancel` to withdraw or `quit` to stop. Pairing never runs in the background by default. The Mini limits each window to five attempts and one successful enrollment.
5. Start `node serve.js serve` after enrollment. It uses the same key and UDP port 47581. Reserve the Mini’s address for repeat connections. If its address changes, recheck the saved route and refresh enrollment locally. The optional `--relay` on this command is for separate review only. Enrollment is always direct and supplies a direct-only ticket. No automatic phone relay failover is configured. A future launchd job should run the reviewed build as the service owner, restart on failure and avoid logging keys, tickets or request bodies. Keep the machine awake for schedules.
6. For a lost phone, incomplete acknowledgement or failed Keychain write, use `node serve.js list` in a private terminal to review the approved public IDs. Use `node serve.js revoke PHONE_PUBLIC_ID` for the affected grant. Revocation blocks further requests on existing connections and new connections. Review any saved schedules separately. If the correct grant is uncertain, stop the server, revoke all uncertain grants individually and re-enroll intentionally. There is no local trust-by-ID command and no remote administrator RPC.
7. The server always constructs `hardware(root, false)`. No RPC or environment flag can unlock it. Require independent protocol and implementation review, physical iPhone and LAN checks, and separate approval for a controlled hardware test. Before an activation change, check a disabled schedule and empty room selection. Verify stop and recovery, then let the owner explicitly choose rooms, times and durations. Recheck real power, transitions, color limits and Apple Home coexistence before unattended use.
