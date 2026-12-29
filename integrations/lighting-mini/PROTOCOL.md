# Muffly Lighting · Pairing v2 and schedules v1

Both peers use [Iroh FFI 2.0.0](https://github.com/n0-computer/iroh-ffi/releases/tag/v2.0.0). SwiftPM pins IrohLib 2.0.0 and Node pins @number0/iroh 2.0.0. A phone generates a persistent Iroh key in its own Keychain entry. The Mini keeps its identity and trusted public IDs in separate owner-only files. The endpoint keys used for enrollment also authenticate each future QUIC connection. Use fresh handshakes with no 0-RTT.

## Pairing and discovery

The operator opens a 180-second window. The Mini draws 10 independent letters uniformly from the ASCII alphabet `ABCDEFGHJKLMNPQRSTUVWXYZ` with Node’s cryptographic randomInt. This gives 24¹⁰ possible codes, about 45.85 bits. It also generates a random 16-byte salt and an independent random 16-byte window ID. The private terminal shows two groups of five letters separated by a hyphen. The test pipe supplies the canonical ten uppercase letters. A fresh opening invalidates the previous window. Closure, expiry, success, five attempts or process restart also invalidate it. Neither the password nor the verifier is persisted. Allow one exchange at a time, 30 seconds from connection acceptance, with a two-second cooldown after an unsuccessful attempt. A valid begin that takes the verifier slot consumes an attempt.

Both peers use exactly ten uppercase ASCII bytes as the password. Accept lowercase ASCII by mapping a–z to A–Z. Ignore only ASCII hyphen (2D), space (20) and whitespace bytes 09–0D anywhere. Reject all other input, including I, O, digits, Unicode and incorrect lengths. No Unicode case or normalization rules apply. The public example `abcde-Fghjk` becomes `ABCDEFGHJK`. The native helper accepts only canonical bytes. No numeric fallback is available. Previously approved Iroh IDs and schedule access are unchanged.

The app sends `begin` immediately after connecting. The Mini allows two seconds to receive that first complete request. A silent or malformed start triggers a one-second cooldown for that peer only, with at most 64 entries per window. A single peer may have one outstanding start. At most four established enrollment connections may wait, exchange or send receipts concurrently. These limits keep the verifier available during a stalled start and leave room in the shared 16-job transport for schedules. They do not prevent network or handshake saturation.

Every response, including busy, rejection and the final receipt, has a single two-second budget across write, finish and acknowledgement, shortened by the remaining session or window deadline. Closing the window aborts all pairing sessions. On success or the last rejection, the Mini may finish just that bounded receipt after disabling new enrollment. A new opening, shutdown or explicit cancellation also interrupts the receipt.

The Mini advertises Bonjour service `_muffin-pair._udp.` in `local.` only for this window. TXT has `v=2`, decimal chunk count `n` from 1 to 16, then `t0`, `t1` and so on. Concatenate in numeric order. Each part contains 1–200 ASCII bytes of an Iroh EndpointTicket. There is no password, verifier, private key or grant in discovery. Use a single user-selected Mini. Reject relay hints for enrollment. Discovery or a manually supplied ticket can tell the app where to dial. Only the completed exchange can authorize a new pin. The operator selects one private IPv4 subnet, and enrollment rejects remote addresses outside it. The simulator fixture uses loopback only.

### Cryptographic profile

Use [Botan 3.14.1 SPAKE2+](https://github.com/randombit/botan/blob/3.14.1/doc/api_ref/spake2p.rst) on both sides. Select `SystemParameters::rfc9383_p256_sha256()` for P-256, SHA-256, HKDF-SHA256 and HMAC-SHA256 as specified by [RFC 9383](https://www.rfc-editor.org/rfc/rfc9383.html). Use Botan's `ProverSecret::from_password` and `RegistrationRecord::from_password`, including its Argon2id password derivation with 65536 KiB, three iterations and four lanes. Prover ID is UTF-8 `phone` and verifier ID is UTF-8 `mini` in both password derivation and session initialization. Use the following exact 119-byte context.

```text
UTF8("muffin-lighting-pair/2") || 0x00 || window[16] || salt[16] || phone[32] || mini[32]
```

All suffixes are raw bytes. Use the local endpoint ID and the actual peer ID from the established Iroh connection, ordered phone then Mini, irrespective of which side constructs the context. Never take IDs from JSON. The phone checks that the connected Mini matches the selected ticket. Botan performs both confirmations. Discard the PAKE shared secret after confirmation. Iroh encrypts subsequent sessions.

### Enrollment frames

The Mini enables ALPN `muffin-lighting-pair/2` only during pairing. Open one fresh connection per attempt, with three sequential bidirectional streams. Each direction on each stream carries one UTF-8 JSON object without a prefix, up to 4096 bytes. Use writeAll, finish and readToEnd. Binary fields are padded standard Base64 per RFC 4648. No optional request fields. Times are integer Unix seconds.

```text
→ {"v":2,"op":"begin"}
← {"v":2,"ok":true,"window":"<16 bytes>","salt":"<16 bytes>","expiresAt":1798520000}
→ {"v":2,"op":"prove","share":"<65-byte shareP>"}
← {"v":2,"ok":true,"response":"<97-byte shareV || confirmV>"}
→ {"v":2,"op":"confirm","confirmation":"<32-byte confirmP>"}
← {"v":2,"ok":true,"paired":true}
```

Failures can close the connection or return `{"v":2,"ok":false,"error":"rejected"}`. A concurrent attempt or cooldown returns `busy`. Never send confirmP unless Botan verifies confirmV. Require a fresh connection and fresh prover for retry.

After verifying confirmP and the current deadline, the Mini consumes the window and atomically adds the connection's remote ID to its allowlist before acknowledging. After receiving success, the phone atomically saves the selected ticket with the authenticated Mini ID in Keychain. Open a fresh schedule connection. Require explicit owner action to replace an existing pin. Two independent stores cannot commit together. A lost acknowledgement or a failed Keychain write may leave a grant on the Mini. Review the approved IDs locally, revoke any incomplete grant and open a new window. Forgetting the Mini on the phone does not revoke the phone on the Mini.

### Interoperability checks

Run the first P256-SHA256 known answer in [RFC 9383 Appendix C](https://www.rfc-editor.org/rfc/rfc9383.html#appendix-C) using the vector bundled with the pinned Botan source. The separate public profile check uses synthetic password `ABCDEFGHJK`, salt bytes 00 through 0f, window 10 through 1f, phone 20 through 3f and Mini 40 through 5f, all counting upward in hex. SHA-256 of the serialized Botan registration record is `a6d4b87da1d88d74e54c5ebb85fb8ef6a5cad1451b5da55c771b13bf91347a39`. Only salt, password, role IDs and profile enter registration. The window and public keys enter the session context. These inputs are for tests only.

## Remote operational discovery

Enrollment stays local and never uses N0 discovery or a relay. A successful enrollment pins the Mini's Iroh endpoint ID; its saved addresses are only reachability hints. Operational sessions try the direct hint using the minimal preset, then resolve the same pinned ID via native N0 discovery and relays. An ID-only native EndpointTicket is also a valid operational pin, never an enrollment route. No address, discovered relay or claimed JSON ID can replace the trusted key. N0 rendezvous authenticates both endpoint identities and carries encrypted QUIC, preferring a direct path when available. Remote lookup failure is a transport error, not a reason to unpair or trust a new identity. The existing Mini grant allowlist applies to every request, including over relays. The remote listener does not advertise the pairing ALPN, and fallback occurs only before sending a request (never automatically retry a write). Production remote enablement requires the reviewed host profile.

## Schedule connection

ALPN is `muffin-lighting/1`. The Mini verifies the remote Iroh ID at connection time and again after receiving each request. A revoked or unknown ID gets no state. Each request and response uses a new bidirectional stream on a fresh or reused connection, framed as above with a 65536-byte limit per direction. Close the connection on timeout. Allow 15 seconds for dialing and 10 seconds per RPC.

### Requests

```json
{"v":1,"id":"r1","op":"getState"}
{"v":1,"id":"r2","op":"setSchedule","revision":0,"schedule":{"zone":"America/Los_Angeles","roomIds":["bedroom-1","bedroom-2"],"sunrise":{"enabled":true,"start":"07:30","durationMin":30},"sunset":{"enabled":false,"start":"22:00","durationMin":30}}}
```

ID is 1–64 ASCII letters, digits, period, hyphen or underscore (UUID fine). Set replaces entire schedule with compare-and-swap on integer revision. Success increments revision. After timeout or conflict fetch again before another save. See the manual operations below for immediate control.

### Responses

```json
{"v":1,"id":"r1","ok":true,"state":{"revision":0,"mode":"fixture","controlEnabled":true,"rooms":[{"id":"bedroom-1","name":"Bedroom 1"},{"id":"bedroom-2","name":"Bedroom 2"},{"id":"living-room","name":"Living room"},{"id":"office","name":"Office"}],"schedule":{"zone":"America/Los_Angeles","roomIds":[],"sunrise":{"enabled":false,"start":"07:30","durationMin":30},"sunset":{"enabled":false,"start":"22:00","durationMin":30}},"status":{"phase":"idle","progress":0,"message":"No routines enabled"}}}
{"v":1,"id":"r2","ok":false,"error":{"code":"conflict","message":"Reload the latest schedule."}}
```

All successes return the full state. The daily-only example omits the optional manual extension. Error codes are invalid, conflict, locked, internal and unknown. Empty ID on malformed input. Ignore extra response keys. Mode fixture or matter. Fixture uses the same IDs, **synthetic lights only**. When controlEnabled=false, manual actions and enabled schedules are locked. Disabled drafts are allowed only outside storage recovery. Status phase idle/scheduled/sunrise/sunset/retrying/error, progress 0…1, message string. Refetch for status. No credentials or phone identity in requests.

One IANA zone, one unique set of explicit rooms shared by both events. Start local 24h HH:mm daily, duration integer 1–180 minutes. Both initially off and no selection. Require a room when either enabled. Reject overlapping intervals including overnight. First occurrence for repeated wall time, advance through DST gap by its size, duration measured in absolute minutes. A daily save starts with the next future occurrence. Disabling a routine cancels its scheduled action. Manual actions are independent. Sunrise fades from low warm light to full daylight. Sunset fades from current level to warm, then off. Only selected lights in enabled routines are scheduled. No stale catch-up commands.

## Manual controls

Use the approved Iroh connection with ALPN `muffin-lighting/1` and RPC version 1. Use the same JSON response envelope and errors as setSchedule. Use UUID request IDs. Send one or more distinct IDs from state.rooms. All means the explicit current list of room IDs. Never send a wildcard.

```json
{"v":1,"id":"m1","op":"setLights","revision":0,"roomIds":["office"],"brightness":70,"kelvin":3000}
{"v":1,"id":"m2","op":"startRamp","revision":1,"roomIds":["office","bedroom-2"],"phase":"sunset","durationMin":45}
{"v":1,"id":"m3","op":"cancelRamp","revision":2,"roomIds":["office"]}
```

Brightness is integer 0…100, zero means off. Optional integer kelvin 1500…9000 is clamped per bulb, skipped for off and unsupported endpoints. Omit to leave color alone. A ramp phase is sunrise or sunset, durationMin integer 1…180. Starting a new action replaces any active action on those lights. cancelRamp stops active manual or daily fades in place. It leaves scheduled future events alone. No control when controlEnabled is false. These three writes and setSchedule use one shared revision. Successful manual commands increment it and atomically persist before responding, then execute on the next tick. After a transport failure without a reply, refresh state first. If recovery is clear, a manual request may be retried with the exact same ID, payload and revision. Never retry an explicit unknown response. The Mini keeps the last 64 manual receipts. Identical replays of confirmed receipts in that set return current state without executing again. After eviction the old revision still prevents repeating the command. Reusing an ID for a different manual request conflicts. Reload getState after conflicts and to poll progress. State changes caused by the clock do not increment revision.

State adds lights, an array of objects keyed by id, matching state.rooms in order. Treat the entire array as optional for earlier servers. Every item has id and skipped. Readings and action can be absent. Numeric timestamps are integer Unix milliseconds. An example of a single light follows.

```json
{"id":"office","brightness":68,"kelvin":3000,"temperatureSupported":true,"minKelvin":2000,"maxKelvin":6535,"observedAt":1798520000000,"attemptedAt":1798520000000,"observation":"fresh","skipped":[{"phase":"sunset","date":"2026-12-28","zone":"America/Los_Angeles"}],"action":{"id":"m2","source":"manual","kind":"sunset","status":"running","progress":0.3,"startedAt":1798520000000,"endAt":1798522700000,"message":"Fading"}}
```

Readings are last observed values, never inferred from a submitted command. Action fields above are required when action exists. Optional action.brightness and action.kelvin describe a requested setLights target. Source is manual or schedule. Kind is set, sunrise or sunset. Status is pending, running, retrying, completed, cancelled or failed. Progress is 0…1. Do not show a pending write as confirmation. Use the per-light message for capability limits and offline failures. Each light has at most one current or most recent action. Existing state.status phase values stay unchanged. A room’s scheduled membership does not restrict manual targeting. An immediate command expires after 30 seconds if delivery fails. For such commands endAt means the delivery deadline. A ramp ends at endAt. Completed means the adapter accepted the command or the requested lamp was already off for sunset. Confirm the actual level from a recent reading.

The Mini saves a manual ramp from current readings toward the same daily endpoints, based on absolute elapsed time. Only its matching scheduled start on the acceptance day in schedule.zone is skipped for those lights. This exception survives restart, cancellation and later replacements. Opposite phases and other lights continue normally. An immediate value cancels only a conflicting active action and creates no new daily exception. Later eligible starts take priority. An event that already started never restarts halfway through its window. The next calendar day resumes normally. For a ramp crossing midnight, elapsed minutes remain absolute through DST. A skipped event is identified by its start inside the original calendar-day interval, so an overnight fade cannot start late after midnight. A time-zone edit leaves that interval unchanged. The next eligible start takes priority over any ramp already in progress. Changing the daily schedule does not cancel manual actions. No catch-up replay after expiry. Use fixture lights only.

### Observations and uncertain writes

Authenticated `getState` refreshes idle lamps in parallel. Concurrent callers share reads. The Mini reuses each result for five seconds and limits each refresh to 2.5 seconds. A busy lamp may return its last observation while an action is in progress. Real moves acknowledge delivery separately from the immediate read and a follow-up after the transition. A newer move supersedes outstanding observations. Failure to read back never resends a command.

- `observation` is `fresh`, `pending`, `stale` or `unavailable`. Older clients and servers may omit this extension. Show a value as current only with a fresh observation and an `observedAt` timestamp. A successful reading becomes stale after 15 seconds or if the clock moved behind it. Poll to refresh.
- `attemptedAt` gives the latest read or confirmation attempt in Unix milliseconds. `observedAt` dates only the last successful measurement. Both fields are optional. `observationError` is optional per lamp. Retained values during a pending or failed refresh are historical. An unavailable lamp can have no reading at all. Show requested action fields separately.
- `error.code=unknown` means that the Mini cannot confirm the outcome. Stop automatic retries and refresh. A saved snapshot can be visible before durable publication finishes. In this case the Mini returns `state.recovery` with `id`, `revision` and `message`, sets `controlEnabled=false` and `status.phase=error`, and refuses all changes. The recovery revision identifies the attempted write and can differ from the visible state revision. An interrupted one-shot can also have an uncertain receipt individually. Review the actual lamp state before choosing a new action.
- Only the local Mini operator can discard pending work. There is no recovery RPC. A discarded request cannot execute on replay. A verified pre-publication failure returns `internal` without replacing the previous schedule.
