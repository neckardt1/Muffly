# Lighting client for the Mini

One local command makes one authenticated request over loopback to the installed Lighting service. It uses the [existing protocol](../lighting-mini/PROTOCOL.md), including the same all-room read **and** control grant as the phone. There is no read-only grant. The client has no updater or administrator commands.

Use Node 24.22+ with the locked dependencies installed in the adjacent lighting-mini checkout. From this folder, run `node --test client.test.mjs` for disposable peers and simulated lights.

## Enrollment

1. As the dedicated unprivileged client user, run `node client.mjs identity`. This prints only the public ID. The separate key stays in the user's private Library/Application Support/MufflyLightingAgent directory. Other code running as this user can use it.
2. The owner reviews the exact public ID and scope. Only after approval, the owner runs the installed manager's `approve PUBLIC_ID` in a private interactive terminal. It calls the client an iPhone. Compare the entire ID before typing `APPROVE`.
3. Give the returned Mini public ID to the client using a trusted channel. Run `node client.mjs pin MINI_PUBLIC_ID` as the client user. This verifies an authenticated read before saving the pin and refuses a different existing pin. No pairing code or secret is exchanged.
4. The owner can use the same manager's `revoke PUBLIC_ID` with the **client** ID to block further requests. This leaves already accepted commands and schedules in place.

## Commands

- `node client.mjs status` reads the schedule, revision, control lock, recovery and each lamp's last measurement and action. The response adds a receipt timestamp in milliseconds and a per-light `current` flag evaluated at receipt. Read again after 15 seconds. A failed read can retain historical values. A completed action can still lack a confirmed reading.
- `node client.mjs apply < command.json` accepts one complete v1 command from the protocol. Use a unique request ID and the revision just read. Supported operations are setLights, startRamp, cancelRamp and setSchedule (full replacement). No automatic retries. Check status after any failure, especially a lost reply. Never replay an explicit unknown outcome.

This client uses no relay or public discovery. The existing manager's separate owner-only status command reports updater health. An unavailable Lighting endpoint alone cannot diagnose an update.
