# Parallel development on the Mini

Use one linked Git worktree per task, including Codex-managed worktrees.
Start from a checkout of the intended base that contains this helper.
Choose a unique branch and directory. In an existing linked worktree, run
only the last command from its root.

```sh
git worktree add -b codex/album ../Muffly-album HEAD
cd ../Muffly-album
tests/lab enter
```

Run `enter` once at task startup. Wait for it to return the session ID and
isolated build directory in JSON. A retry in the same worktree returns the
same admission. Pressure gates only the initial admission. Subsequent boots,
builds and tests run on request. For an older branch without `tests/lab`,
invoke the helper by absolute path from a checkout containing it, with your
working directory still in the task worktree.

### Waiting for admission

Once `enter` runs, it writes the reason, number ahead and elapsed seconds to
stderr when the queue changes and about once a minute while it stays the same.
Keep that invocation open. `fifo` means another ticket is ahead, `settling`
means the previous start was recent, and the other reasons describe host
pressure. Only the session JSON on stdout confirms admission. If the OS denies
a required measurement or the tool is missing, admission fails and releases
the ticket. No simulator or build starts.

The separate `probe` diagnostic is optional. Skip it in the normal workflow.
Before requesting an optional check, note what passed, where the evidence is
and what remains. If a check is declined, leave it undone and continue
independent work. If it was required, report what is blocked and why.

A pending Codex approval can precede execution. The lab cannot time it out or
answer it. A coordinator can check the worker's runtime status for
`waitingOnApproval` or `waitingOnUserInput` and continue other work while
the request is pending. Silence alone doesn't identify the cause.

## Native loop

Use Xcode 27.3 with iOS 27.3 and the iPhone 16 Pro Max simulator type installed.
Keep simulator signing enabled for Keychain tests. From the worktree root,
build and launch the unchanged app before investigating a UI issue. The first
`sim` creates this task's private device. Use its exact UDID even if only one
simulator appears booted. Run the following in the same shell.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
UDID=$(tests/lab sim)
DD=$(tests/lab info | python3 -c 'import sys,json; print(json.load(sys.stdin)["build"])')
xcodebuild -project apps/ios/Muffly.xcodeproj -scheme Muffly \
  -configuration Debug -destination "platform=iOS Simulator,id=$UDID" \
  -derivedDataPath "$DD" build
xcrun simctl bootstatus "$UDID" -b
xcrun simctl ui "$UDID" appearance dark
xcrun simctl install "$UDID" "$DD/Build/Products/Debug-iphonesimulator/Muffly.app"
xcrun simctl launch --terminate-running-process "$UDID" com.neckardt.Muffly
```

Stop on errors and diagnose setup before continuing. This launches without
LLDB. Wait for the first-launch intro to finish. Use XCTest on that UDID or
the GUI lease below to interact with the affected screen. For a signed-out
Photos check, open **Photos → Try sample import → Review 2 suggestions**.
For a direct [sample review](../apps/ios/README.md#test-without-a-camera)
launch, use the following instead of the last launch command.

```sh
xcrun simctl launch --terminate-running-process "$UDID" com.neckardt.Muffly \
  -hasSeenMuffinArmageddon YES -SamplePreview -SampleReview
```

Once the target screen is visible, save and inspect a baseline capture.
After editing, repeat the build, install, launch and interaction. Capture
`after.png` separately and compare the transitions. Keep evidence outside
DerivedData so it survives cleanup.

```sh
xcrun simctl io "$UDID" screenshot "$(dirname "$DD")/before.png"
```

Run relevant unit tests separately. These reuse the same device and build
directory. Visual verification still requires inspecting the running app.

```sh
tests/lab test LinkTests PhotoAccountTests
tests/lab test                     # entire Muffly scheme
```

For a desktop click sequence or a physical-device check, hold the separate
advisory lock for the full interaction. For example, use these foreground
shells one at a time, and exit each when the interaction is finished.

```sh
tests/lab gui -- /bin/zsh -i
tests/lab phone -- /bin/zsh -i
```

These commands reserve a resource among cooperating clients. They never select
a window or touch the phone. Check the exact window before sending input.
Use the locally signed Debug app on the spare 14 Pro Max as a proxy, and
`xcrun devicectl device process launch --device "$DEVICE_ID" com.neckardt.Muffly`
with its explicit identifier. Verify signed-out state before handoff. Avoid
nested lab commands within the foreground shell, which holds the worktree lock.

## Web and backend

Run local tests in the worktree first. See [local setup](../README.md#local-development).
When authorized for a [hosted Habit Practice canary](hosted/README.md), use
Node 24.5+, Chrome, `npm ci` and the runner's host-scoped fixture credential.

```sh
tests/lab canary -- --pair --watch
```

This invokes the existing hosted runner. Each invocation creates fresh disposable
users, verifies browser identity and keeps the round warm until EOF. Hosted
accounts are real writes. The configured database expiry job handles marked
users after 48 hours. Verify expiry on the target before relying on it.
The helper neither copies secrets nor signs the native app into a hosted account.

## Cleanup and diagnostics

```sh
tests/lab finish --discard-build
```

Finish before removing the worktree. This deletes only its named session
simulator and optionally its DerivedData. It leaves source changes, result
bundles and timing traces in place. If interrupted, return to that worktree
and retry `info` or `finish`. Inspect ownership mismatches manually. A killed
waiter releases its file lock and its ticket is reaped on the next admission.
No automatic timeout takes resources from a running task.

`~/Library/Application Support/MufflyLab/<id>/` holds session.json, trace.jsonl
(Unix seconds), results and the build directory. Keep results private.
`tests/lab probe` shows the current macOS readings without joining the queue.

Only the FIFO head samples the host for admission. Starts are spaced at least
four seconds apart. A short CPU sample, kernel VM pressure, compressed physical
pages, compression rate and swap I/O inform the decision. Elevated pressure
or a large stable compressor raises the idle CPU requirement and lowers the
activity thresholds. Critical pressure or a compressor occupying 45% of RAM
stops admission. These are initial tuning choices. Tasks admitted while idle
can still peak together later.

Run `python3 -B tests/test_lab.py` for local synthetic queue and cleanup checks.
