# Lighting on iPhone

Choose **Apps → Lighting**. If an account has a custom app directory, check **More**. The native client uses the [official Iroh Swift package](https://github.com/n0-computer/iroh-ffi/releases/tag/v2.0.0) and the existing Muffly iOS 18 deployment target.

## Pairing

1. Open a pairing window on your Mac mini. The Mini displays a 10-letter one-time code in two groups of five for three minutes. Keep the service running.
2. On your iPhone, grant Local Network access and choose the advertised Mini under **Nearby**. Use the same private IPv4 network as the Mini’s selected interface. A simulator fixture can use loopback. If Bonjour is unavailable, **Use a Mini ticket** lets you enter a direct address from the Mini.
3. Enter the code, using A–Z except I and O, in either case, with optional spaces or a hyphen, and tap **Pair Mini**. The code never travels over the network. If pairing expires, open a new window on the Mini. After a failed attempt, wait a few seconds before trying again.
4. Check the Mini’s status before editing. **Simulated lights** means the fixture. A locked Mini accepts only schedules with both fades off.

Bonjour and tickets locate an unverified endpoint. [Botan SPAKE2+](../LightingPAKE/README.md) authenticates both Iroh public IDs over a fresh connection using the pairing ALPN "muffin-lighting-pair/2". Only after the Mini confirms approval does the iPhone save the Mini ticket in the device-only Keychain. Each Muffly account and the signed-out workspace have separate identities. New pairing accepts direct private addresses only. Lighting opens a separate encrypted Iroh connection to the pinned Mini under "muffin-lighting/1". No Muffly web service is involved.

**Forget Mini** deletes the ticket on the iPhone and rotates its identity. The schedule and approval on the Mini remain intact. Remove the old iPhone ID on the Mini to revoke access. Before sending the final proof, the app stores a pending flag alongside its iPhone ID. If pairing is canceled or interrupted at this point, the Mini may already have approved this phone. The app shows **Check approval on your Mini** even after relaunch. Compare the displayed iPhone ID with the approved phones on the Mini and revoke it there if present. Then tap **I’ve checked the Mini** to replace the local iPhone ID and pair again. The flag stores no code or ticket and is cleared atomically when the confirmed ticket is saved. If the Mini changes addresses, enable **Remote access** under Paired devices (also offered after a local sync failure) to locate the same pinned ID, without re-pairing. This is off by default, including for existing phones. The Iroh N0 preset may publish your iPhone’s endpoint ID and network addresses while connecting; relay and discovery providers can see connection metadata but do not read lighting traffic. The Mini must separately enable remote access. Toggle it off to return to local-only connection attempts; a Mini paired by ID alone then has no direct route. If the Mini changes identity, use **Forget Mini** and pair again.

## Scheduling

Both fades start disabled on a new Mini. Select lights for both fades, choose start times in the Mini’s displayed time zone, and set durations from 1 to 180 minutes. The Mini handles daylight saving transitions. Enabled fades cannot overlap, including across midnight. **Save** replaces the shared schedule starting with the next future occurrence. To stop scheduled fades, turn both off and save.

The Mini runs saved schedules with the iPhone closed or offline. Lighting refreshes while visible. A failed save may have reached the Mini, so reconnect to check its current state before making another change. If another controller saved a different revision, reload it before editing.

If the Mini cannot confirm storage, the iPhone checks the current state once without repeating the save. **Check the Mini** means the schedule may have been written. Review the pending change locally on the Mini. All schedule edits, including disabled drafts, stay blocked until recovery. Refresh to read the recovered schedule.

Protocol v1 reports current activity and progress. The client labels the last transition it saw while Lighting was open. It cannot confirm a completed run while disconnected.

## Manual control

Lighting opens on **Schedule**. On a Mini that reports individual lights, choose **Manual** for an immediate change. An older Mini shows the daily editor and an update notice. A locked Mini allows disabled daily drafts and blocks manual commands.

Choose **All lights** or one lamp. **Last readings** shows what the Mini actually measured. Failed readings can show a historical value. Set a brightness from 0% (off) to 100%, optionally choose a supported color temperature and tap **Set now**. Acceptance and measured output appear separately.

**Sunrise now** and **Sunset now** start a fade from each selected lamp’s measured state over the chosen duration. The Mini skips the matching daily start for those lamps today. Stopping or replacing a fade keeps that exception. Tomorrow’s regular schedule remains intact. Switching tabs preserves unsaved schedule edits.

If the reply is missing, reconnect to review readings. **Retry same command** reuses the original request ID and only appears when the revision is unchanged. A storage warning requires local review on the Mini. Never repeat an uncertain write as a fresh command.

## Verification

Run "tests/lab test LightingTests LightingControlTests LightingEnrollmentTests ShellCatalogTests LinkTests" in an admitted worktree. For an end-to-end check, pair the simulator to a private loopback fixture. Try an incorrect code, cancel, then use the correct code. Verify direct sync and reconnect after relaunch. Verify that a withdrawn window no longer pairs and forgetting removes the local pin. Change both fades, save, and reopen Lighting through Apps to confirm the selected rooms and times. Stop only the disposable fixture, check that saving is blocked, then restart it with the same key and addresses and choose **Reconnect**. Leave both simulated fades off. Never use real lighting hardware for this test.
