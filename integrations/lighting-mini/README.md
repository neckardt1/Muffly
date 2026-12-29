# Muffly Lighting · Mac mini

Muffly can save daily routines, set a value or start a timed sunrise or sunset directly on a Mini. Once saved, the phone can disconnect. The Mini evaluates the schedule while the service runs. The local fixture simulates four lights. The Matter entry point in this build **cannot activate a routine**. It accepts disabled drafts only. No service installation, OS account, firewall change or external API is required for the fixture.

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
3. Select the simulated lights, time zone, start times and durations. Enable a routine and save. Reopen to read it back. Disable both routines and save to cancel scheduled fades. Cancel manual ramps separately. A stale revision requires reloading. No control command can address physical devices in this fixture.
4. Type `cancel` on the Mini to withdraw an open window, `open` to replace it, or `quit` to stop. After pairing the fixture keeps serving schedules until quit or its 30-minute lifetime ends. A new process starts with a fresh identity, empty allowlist and disabled schedule. Forget this disposable Mini in the test app before starting over.

Both launchers unset `MINI_CONTROLLER` and use only the fake renderer. The pairing fixture uses a unique, owner-only temporary state directory and deletes it on normal exit. Its Bonjour advertisement is restricted to lo0. This cannot pair a physical phone. The fixture has no relay or public discovery, and never loads the Matter adapter. The same OS user still has file system access to lab credentials. See the deployment steps below.

For automated tests only, spawn `./pair-fixture --fixture-pipe` with private stdin and stdout pipes. The first line and each subsequent `open` yield one JSON object containing ticket, endpointId, code, expiresAt and pid. Send newline-terminated commands. Keep the process alive for schedule RPCs. Never log the line, put it in a file, supply it as an argument or run the fixture under a recording terminal. The interface accepts pipe or socket descriptors. The caller is responsible for using private pipes. No equivalent mode exists on the hardware service.

[PROTOCOL.md](PROTOCOL.md) specifies the pairing transcript, confirmation, failure handling, discovery, deadlines, test profile and schedule RPCs. The code is a prototype pending independent review. No 0-RTT or remote enrollment method is enabled on the service.

## Approve a known iPhone by public key

For a trusted person (for example, a household member), you can exchange Iroh
public endpoint IDs directly. Open Lighting → Connect with public keys. The
iPhone shows its public key as a QR code and as shareable text. Obtain that
exact key over an already-trusted channel (or verify it in person).

As the authorized local Mini operator, use the controller's already-selected
private directory. The following command must be run in a private interactive
terminal. Compare the full key displayed before typing `APPROVE`.

```sh
node serve.js approve PHONE_PUBLIC_ID
```

The command stores the same allowlist entry as successful SPAKE2+ and prints
only the Mini's public key (it creates an identity only for a fresh controller).
Do not paste a phone key obtained from an unknown sender. The user can then
paste the returned Mini public key in Lighting → Connect with public keys, read
the remote discovery disclosure, and explicitly choose Enable remote access and
connect. The app saves the Mini and remote-access preference only after an
authenticated getState request succeeds, using the existing phone private key.
Raw public-key lookup requires both the Mini owner and this iPhone to opt in to
Iroh public discovery and encrypted relay fallback. On a direct-only Mini, use
an operator-supplied native Iroh ticket with private LAN addresses instead; this
does not enable public discovery. The older code-based local setup stays available. No remote enrollment, reusable invitation,
password, secret exchange, or account sync is involved. Existing paired
devices do not have to re-pair. Each iPhone/Muffly account has its own local
Keychain identity; revoke that exact public key if access should stop.

The installed root-managed Mini service requires a newly reviewed host
profile that exposes this exact local operator command. This source change
does not modify installed code, the privileged manager, or the live service.
Do not edit the protected controller directory or share its private identity
file. Keep the previous SPAKE2+ enrollment flow available.

## Verify on macOS

```sh
node --test --test-concurrency=1 test/*.test.js
python3 test/bonjour.py
python3 test/terminal.py
build=$(mktemp -d)
bash test/build-swift.sh "$build" /absolute/path/to/Muffly/apps/ios/Muffly/Lighting
node test/enroll-swift.js "$build/swift-probe"
```

The Swift integration test needs the matching iOS worktree with LightingPeer, LightingSchedule, LightingEnrollment and the sibling LightingPAKE package. The test checks the Iroh 2.0.0 release XCFramework checksum and compiles one job at a time. It discovers the matching disposable ticket with Network.framework, pairs through the app’s actual Swift client and Botan wrapper, reconnects over Iroh and verifies schedule reads, edits and a stale revision. With the observation extension it also submits a manual value, checks the later observation and tests decoding an uncertain outcome. It uses ephemeral client state. Simulator UI and physical Keychain behavior are separate checks.

Remote discovery verification (opt-in; publishes only fresh synthetic endpoint IDs, never a household controller):
```sh
MUFFLY_LIGHTING_REMOTE_TEST=1 node --test test/remote.test.js
bash test/build-swift.sh /path/to/disposable/build /path/to/apps/ios/Muffly/Lighting remote
MUFFLY_LIGHTING_REMOTE_TEST=1 node test/remote-swift.js /path/to/disposable/build/swift-probe
```
The Node test uses a real N0 relay and looks up a key-only native ticket (no route supplied), verifies a real authenticated RPC, then rejects outsiders and a revoked peer on both existing and new connections. The Swift probe uses the actual app client against a fake-light server; it exercises a direct-only stored ticket, a stale route with the same key, and an address-less pin. Local CI skips public discovery by default. This proves native discovery/relay on disposable peers; control from a physical iPhone on another network is a separate live acceptance test.


### Legacy test compatibility

`./fixture` keeps the earlier two-hour fake-only harness for transport regression tests. Its private directory is `~/Developer/MufflyLightingFixture`. It writes a ticket in `endpoint.json` and reads a single public ID from owner-only `phone-id.txt`. It never grants access to the pairing fixture or hardware service. The automated probe creates an isolated temporary home so it can run alongside another fixture.

```sh
legacy=$(mktemp -d)
bash test/build-swift.sh "$legacy"
node test/swift-probe.js "$legacy/swift-probe"
```

## Set a value or start a ramp

Use a client with the manual controls from [the RPC contract](PROTOCOL.md#manual-controls). The same approved phone can operate on one light or on every explicitly listed light, even when the daily schedule is disabled. No lamp or routine is selected by default.

- **Set now** accepts 0–100 percent brightness. Zero turns the selected lights off. The optional Kelvin setting applies only when the lamp supports it and the brightness is above zero. Each lamp enforces its own limits. Setting a value overrides the current fade on those lights and leaves later daily starts alone.
- **Sunrise now** or **Sunset now** starts a 1–180 minute ramp from each selected light’s measured state. The matching daily start is skipped for those lights on the schedule’s local calendar day. Other lights and later opposite starts remain eligible. The Mini keeps the original deadline across midnight, clock changes, DST and restarts. The next day's schedules remain in place.
- **Cancel ramp** stops an active fade on the selected lights. A step already accepted by a lamp may finish. Cancellation and replacement retain any same-day skip already made. Issuing a new ramp takes fresh readings and replaces the previous action on the selected lights.
- A successful reply confirms that the Mini saved the request. The next one-second tick begins delivery. Read state again to check each lamp’s progress, latest reading and retry or failure message. A one-shot value expires after 30 seconds. An unreachable lamp cannot pause the others. Retrying the same request ID and revision cannot restart a fade.

Hardware control remains locked for every manual operation. The disposable fixture forgets all data on exit. Restart tests preserve a private synthetic state directory across scheduler instances.

## Timing and failure behavior

The Mini stores one revisioned schedule, the original per-light baseline and progress checkpoints by atomic replacement. Hardware mode flushes the file and parent directory. A local SQLite lease prevents duplicate service instances. Keep the older standalone reader stopped during a service session because it predates this lease.

- Start times use one IANA zone. The first occurrence wins in a repeated hour. Missing times advance by the DST gap. Durations are absolute minutes. If a DST change makes two otherwise valid routines overlap, the later start takes precedence. A daily save replaces scheduled work at the next future start and leaves manual work intact.
- The one-second clock derives progress from absolute elapsed time. The renderer requests roughly four-second transitions along a smooth curve. Sunrise starts warm and dim for an off bulb, or increases from its existing level. Sunset starts from the observed level, skips bulbs already off and ends at zero. Temperature moves only when the endpoint reports support and physical bounds.
- Restarts during a window resume at the current point with the original baseline. The scheduler skips expired windows. It never loops over missed frames. Each failed light retries independently after 2, 4, 8, 16 and then 30 seconds while the window remains open. A late read rechecks the current window. Cancellation aborts queued and in-flight work. A transition already accepted by a lamp may finish its short step.
- The response reports revision, mode, lock, selected rooms, phase, progress and retry or incomplete status. The status describes the scheduler. Read each bulb’s observation and timestamp for measured brightness and temperature. Authenticated state requests refresh idle lamps, including while actuation is locked. Each poll waits up to 2.5 seconds for independent parallel reads and reuses results for five seconds. Failed reads retain any previous value as history. Changes made in Apple Home appear on a subsequent successful read. No background polling runs when idle without requests.
- An accepted command and an observed lamp state are separate. The Mini reads after a move and checks again when its transition settles unless a new move takes over. Readback failure cannot cause a duplicate command. If the process exits during delivery, a persisted one-shot in flight is marked uncertain and stopped on restart.

A receipt prevents a duplicate submission from creating a second job. Delivery to a physical lamp has no exactly-once guarantee. If delivery times out, a bounded retry can send the same absolute target again before the deadline.

## Checkpoint compatibility and offline recovery

This source change does not upgrade the installed Mini. **Do not deploy it through the locked v1 updater from #230.** The phone can continue to use daily schedules with that Mini. A future service upgrade needs a separately reviewed migration and recovery procedure.

1. Before switching versions, stop all writers. Make an encrypted, access-controlled offline backup of the entire private state directory, including the matching schedule and intent journal. Verify restoration in isolation with hardware locked.
2. The daily format requires an explicit `run` field, including `null` for an idle schedule. The first manual-capable write replaces it with `jobs`, `skips`, `cutoffs` and `receipts`. Mixed or incomplete checkpoints stop startup. The daily-only binary from #229 rejects the new format. Switching just the executable back cannot roll back this migration.
3. On failure, stop the service and preserve the latest complete state and journal separately. If no writes were accepted after the backup, restore the verified matching version and backup together. Otherwise keep the service offline and use a compatible corrected build or a reviewed migration that preserves accepted revisions, receipts, overrides and authorization changes. Never overwrite newer state with an old snapshot or replay requests to reconstruct it. Resolve any outstanding intent before resuming.

## Recover a storage interruption

Keep `schedule.json` and `schedule-intent.sqlite` together. Back up the entire private directory while the service is stopped. The journal records intent before replacing a snapshot. After syncing the file and its directory, the Mini commits the matching snapshot token and clears the intent. A missing or mismatched journal for a tokenized snapshot prevents startup. Restore a matching pair from a consistent backup before proceeding. Earlier unmarked schedules upgrade on their first write. The legacy permission-restricted fixture tests atomic replacement only.

If a write fails before publication, the previous checkpoint remains authoritative. A failure after rename or a crash with an outstanding intent pauses all work across restarts. An `unknown` response can mean a command already reached a lamp. Do not submit the command again. Refresh the state, review each timestamp and check the lamps. A recovery ID names the affected request or internal scheduler checkpoint.

After stopping the service, use a private local terminal with `MINI_CONTROLLER` pointing to the intended controller. Both commands take the exclusive lease without opening a network listener or loading the Matter adapter.

```sh
node serve.js review-storage
node serve.js discard-write REQUEST_ID REVISION
```

Use the exact ID and revision shown by review only after deciding to abandon outstanding work. Discard stops all pending actions, disables both daily routines, retains the visible settings as a draft, advances the revision and keeps the old request from running. It cannot undo delivery. If there is no outstanding intent, skip discard. For an interrupted one-shot, verify the failed lamp separately. After restarting, refresh observations and deliberately choose any new action or daily routine. Hardware remains locked in this build.

## Deployment proposal for review

No deployment or hardware activation is part of this build.

1. With Nick's approval, provision a dedicated non-admin service identity with no interactive access. Deploy a reviewed read-only copy of the code and pinned dependencies. Use a private local state directory outside worktrees, agent-accessible developer storage and cloud sync. Require owner-only directories (0700), files (0600), and an encrypted, access-controlled recovery backup. Do not give the development user service credentials, sudo access or a writable service executable. A privileged lab agent could still reach data on the same host. A separate host is the stronger boundary.
2. Stop all old readers before moving the existing controller. Preserve its exact `storage/mini-lamp` fabric, peer data and `rooms.json` mapping. Do not run duplicate copies of the same fabric. Have the service owner verify four distinct peers and Apple Home registration via read-only inspection, then retire accessible lab copies under a separately approved migration. No re-pair, fabric removal or Apple Home changes are needed by this code. If lab exposure is suspected, plan a separate credential rotation with Nick.
3. As the service owner, set `MINI_CONTROLLER` to the private controller directory. `node inspect.js` performs fresh reads. The isolated server stores identity, public ID allowlist, schedule and lease under `$MINI_CONTROLLER/lighting`. Never copy a fixture identity or allowlist. Do not run a separate reader while the service is running.
4. For future approved enrollment, stop the normal service and run `node serve.js enroll enN` in a private interactive terminal, replacing enN with the selected private LAN interface. Type `open` to display a fresh code. The Mini accepts direct connections from that subnet only. The phone needs Local Network access and Bonjour visibility. An Ethernet Mini and a Wi-Fi phone can share this LAN. Type `cancel` to withdraw or `quit` to stop. Pairing never runs in the background by default. The Mini limits each window to five attempts and one successful enrollment.
5. Start the operational service after enrollment. The default `node serve.js serve` remains local-only; explicit `node serve.js serve --relay` uses the Iroh N0 preset with DNS/Pkarr endpoint discovery and encrypted relay rendezvous, followed by native direct-path promotion when possible. It uses the **same** persisted Mini key, enrolled phone keys, grants and UDP port 47581. The runtime service remains hardware-locked through this developer CLI; use the reviewed Manual host installation for real controls. Enrollment continues to use minimal, direct private-LAN binding and never publishes a public pairing endpoint.
   - The iPhone first tries the saved direct address for two seconds without public discovery. Only if the current Keychain identity has explicitly enabled Remote access does it then resolve the pinned Mini ID using the native N0 preset. Consent is off by default for existing and new LAN pairings. The pinned FFI does not expose a resolver-only discovery configuration. Old LAN-only tickets and key-only pins work without changing their identity. A relay or a stale route never grants authorization. Do not re-pair just because the address changed.
   - Opting into remote access publishes reachability information for the Mini's cryptographic endpoint ID through N0, and an explicitly opted-in away-phone likewise uses N0 for rendezvous, which may publish its own ID and coordinates. The providers and peers may observe IP/relay metadata; never publish household labels, light state, pairing codes, or private keys. Relayed application traffic is encrypted and authenticated end to end. Unknown/revoked IDs still get no application response.
   - The installed Manual package currently hardcodes `relay: false` in its administrator-approved `controlled.mjs`; its pinned launch and health checks require no relay. This code change alone cannot enable remote real lights. The operator package/profile must be separately reviewed against the exact new baseline, preserving keys, grants, schedules and restricted service identity. Check the operational listener and authenticated read-only phone connection across different networks, without enabling remote enrollment. Keep local control available during a relay/DNS outage. Do not weaken the existing updater trust or write unreviewed files into the installed tree. Keep schedules running under the service owner.
6. For a lost phone, incomplete acknowledgement or failed Keychain write, use `node serve.js list` in a private terminal to review the approved public IDs. Use `node serve.js revoke PHONE_PUBLIC_ID` for the affected grant. Revocation blocks further requests on existing connections and new connections. Review any saved schedules separately. If the correct grant is uncertain, stop the server, revoke all uncertain grants individually and re-enroll intentionally. Local public-key approval requires the reviewed operator command above; there is no remote administrator RPC.
7. The server always constructs `hardware(root, false)`. No RPC or environment flag can unlock it. Require independent protocol and implementation review, physical iPhone and LAN checks, and separate approval for a controlled hardware test. Before an activation change, check a disabled schedule and empty room selection. Verify stop and recovery, then let the owner explicitly choose rooms, times and durations. Recheck real power, transitions, color limits and Apple Home coexistence before unattended use.
