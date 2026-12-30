# Disposable hosted Lighting updater system-domain rehearsal

This is a test-only workflow and synthetic fixture for reviewing the Lighting
updater, not a product release or a privileged installer. Its initial reviewed merge triggers one hosted test via a main push restricted to this workflow file;
explicit controlled reruns remain available. Both are restricted to Muffly's main branch and repository ID and a GitHub-hosted
ARM64 Apple virtual Mac. It is not triggered by PRs, schedules, other branch pushes, or ordinary product/fixture-only updates. No
private or production paths, Matter devices, credentials, release tokens,
signing authority or uploaded runtime archive. It requests only contents-read
permission. GitHub standard hosted runners are free on public repositories:
https://docs.github.com/en/actions/reference/runners/github-hosted-runners.

The workflow verifies exact Node distribution and lockfile, reconstructs a
synthetic loopback-only fake renderer runtime under its ordinary runner user,
and pins the exact driver before using root *only inside the disposable hosted
VM*. The root driver refuses the real Mini and any guest with production
sentinels; it verifies the immutable source pins, temporary package structure
and exact Node binary, provisions a uniquely scoped disabled-login synthetic
UID, executes the fixture system launchd job, and checks cleanup. It uses
fixture-specific callbacks with shared fixed Supervisor/Publisher/guard/gate
logic to test actual system-domain commit with fresh PID and stable identity,
failed trial measured identity/rollback, and explicit withdrawal/bootout.
No real service paths or controller inputs.

The dynamic generated packet hash checks transit integrity, not independent
approval of a generated package. The root driver's independently reviewed
module fingerprints and exact Node/runtime source pins are authoritative, and
all dynamic third-party dependency code executes only at the synthetic UID
in the disposable guest. Fake renderer replaces the actual Matter adapter.

**This is not yet evidence that system launchd has run successfully.** Review
the exact workflow and fixture before merge or dispatch, and read the actual
results. Even if green, this tests shared transitions with a synthetic port;
it does not by itself prove the final production-shaped supervisor/manager,
crash/reboot and queued RPC cases or authorize any actual Mini installation.
The independent combined operator bootstrap remains separately reviewed and
hard-disabled. No release-signing workflow or production settings are part of
this PR.

The first hosted run reached the root fixture but failed prior to worker
bootstrap because Darwin supplies intrinsic groups even for a disabled
account. The narrow policy now accepts only recognized inherited groups also
present for the stock daemon, rejects admin/wheel/staff/Lighting or direct
extra memberships, and proves the actual restricted child real/effective
UID/GID and dropped kernel supplementary groups using Darwin's unversioned
libc getgroups(2), not Python's directory-membership view. A synthetic root-owned
fixture confirms own-group read succeeds and wheel-only read is denied. Any mismatch still fails
closed. This tests only a disposable hosted identity, not a live Mini.

The second hosted attempt passed VM and pinned fixture assembly but the
restricted synthetic child invoking Apple's developer-tool shim
/usr/bin/python3 timed out, with unconfirmed surviving UID process cleanup.
The updated driver uses the exact root-protected direct CLT binary when
available, otherwise snapshots the root-started Apple Python framework
into the sealed disposable fixture **only if its own source ancestry is
root-protected**. Both paths verify binary/core signatures against the
explicit Apple anchor and source/copy inventory and ACLs. The hosted macOS
26 ARM64 image includes Command Line Tools; unexpected absence or unsafe
ancestry fails closed instead of copying from an admin-writable app parent. The credential and worker selector
children invoke only this fixed direct binary, never xcrun. The timeout
path uses a new tracked child session and signals its group only when
the actual UID/PGID/SID and still-owned process are confirmed; unknown
cleanup preserves fixture and account for disposable guest destruction.
Ordinary-user copied framework execution with empty HOME passed on a
Mac; a guest run is required to confirm the actual restricted-UID fix.

Hosted attempt #3 proved the direct protected Apple runtime, genuine
restricted kernel UID/GID/groups and fake own-group read/wheel denial; the
actual fresh synthetic directory account had the expected inherited Darwin
groups. System launchd bootstrap returned success and a running PID, but the
strict separate ps observation did not match before acknowledgment. This
does not establish a working worker or rollback. The updated fixture matches
the complete UID and argv with only normal column whitespace, rechecks
launchd on a mismatched observation, and retries only if the PID was
confirmed gone/changed. Stable unknown process identity still fails closed.
On failures only, bounded same-synthetic-UID argv and fixed fake stderr are
recorded; no arbitrary process environment or private files are read.

The same disposable job now runs the exact independently pinned
production-shaped fixture **only after** core commit/rollback/withdrawal
passes. A fresh direct interpreter avoids the first fixture's synthetic
module cache. It tests mapped actual manager/RootHost, separate root
supervisor and restricted worker, inherited worker credentials, supervisor
restart, durable pending recovery, accepted OPEN mutation positive control
and queued-frame fencing, and explicit withdrawal. It still uses synthetic
paths/UIDs and fake hardware; no production root installer, actual signer,
or real-device authority. Cleanup invokes the exact pinned extension
guard, checking the original label, both shape labels and all real/effective
fixture UID processes before scratch/account deletion; unconfirmed cleanup
leaves them for disposable VM destruction.
