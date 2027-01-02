# Maintaining Muffly

Muffly is a personal app (Live Beta), not a production service. Most apps are prebuilt and may contain agent features; **Muffly is the inverse: an agent-controlled app that may contain stable features.** Its purpose is progress toward the owner's life goals, not app engagement or cleared tasks. The agent orchestrates the whole app: it should know what is happening, tune any experience, and insert or replace custom user-facing views with live data, real actions, and feedback or new work for the agent. Database records and algorithms inform its judgment rather than dictate it.

Camera import and the full task list remain dependable without the agent. For photo batches, Muffly should notify the agent and let it direct curation and editing, choosing whether to save photos or design a custom review experience. The agent should be able to replace the morning brief with a working exercise without a release or predesigned exercise card. Err toward agent control; as use reveals what needs to remain dependable across experiments, make those parts stable. Recording an event, waking the agent, and interrupting the user are distinct decisions.

The database is the working surface for the owner's agent. It can directly change or delete data, create or remove features and sites, and ship updates when useful. Prefer direct database access and existing domain logic over bespoke agent-facing interfaces; day-to-day changes in the owner's experience shouldn't require app releases. Removing unsuccessful or obsolete work is normal iteration: Git preserves removed code; soft deletes and recoverable backups can make data changes reversible.

Prioritize the primary owner's dogfooding first, household use through separate accounts second, and hypothetical future users a distant third. Generalize when easy; favor rapid iteration and simple changes, accepting downtime or breakage rather than designing for imaginary scale. Test the affected experience, ship it and verify the result.

During dogfooding, prioritize Nick’s iPhone 16 Pro Max, dark mode first; sanity-check light mode as relevant. The spare iPhone 14 Pro Max is the physical test proxy. For user-facing tasks, first run the unchanged experience on the appropriate surface and actually look at and interact with it before investigating product implementation. For account-dependent workflows, verify signed-in state and exercise the flow with an authorized disposable canary or equivalent isolated authenticated fixture. If unavailable, report the gap. A signed-out sample covers only the signed-out path. Wait for admission and for the baseline to run rather than switching to code-first investigation. Setup instructions and baseline preparation are fine. After changes, replay the relevant flow and inspect the rendered result, including unwanted layout shifts during loading, scrolling, keyboard and transitions where relevant. Passing tests or booting a simulator alone is not visual verification. Preserve useful before/after evidence. Use the browser for browser-only work when sufficient; non-UI work need not reserve a simulator. Broader accessibility and other screen sizes can wait until launch preparation.

Start with what the user wants to accomplish. Treat existing UI components and their defaults as options. Perform the whole task in the running app and judge whether each navigation change, interruption, inset, extra tap and visual element helps the user reach that goal.

On the Mac mini, use a separate worktree per development task and run `tests/lab enter` at task start (see `tests/README.md` for exact commands). The helper admits or queues work based on host pressure; wait until admitted. Once admitted, work normally in the assigned build directory and allocate a dedicated simulator or canary only as needed. Prefer CLI/XCTest targeting your simulator’s UDID; acquire the exclusive physical iPhone or shared GUI focus only when needed. Use Debug builds without an attached debugger by default; attach LLDB only for a specific investigation. Preserve evidence and run `tests/lab finish --discard-build` when local work ends, before removing your worktree; reacquire resources if retesting is necessary. For authorized shipping work, independently own review, rebase, conflict resolution, retest and merge. Verify the merged revision’s relevant CI, deployment and archive. For authorized internal iOS delivery, the merging author runs `ops/release submit <exact-merged-sha>` in the tested worktree before lab finish and owns recovery and TestFlight verification. Stop if superseded. Never resubmit a successfully delivered SHA. For [manual Cloud fallback](ops/internal-beta.md#manual-cloud-fallback), keep merges and other writers paused through Apple’s terminal status, even if the lock holder exits. Report the internal receipt or blocker. Release local resources rather than retaining them while cloud builds run.

Before releasing a visually verified simulator on the Mini, run [`tests/lab offer`](tests/README.md#offer-nick-a-turn) once. It offers Nick a turn by notification and chat when idle time is at most 10 minutes. Leave focus alone until Nick accepts in chat or clearly starts using that simulator. Then bring it and the owning thread forward under the GUI lease, stay available for tweaks and visually recheck changes. If skipped, declined or unanswered within five minutes, continue normal cleanup and release. Acceptance never grants merge approval.

The Mac mini and spare iPhone are a dedicated development lab. Use actual first-party Muffly subapps and approved test artifacts (including Nounly’s existing quiz package), not substitutes merely because setup is missing. Obtain missing artifacts through authorized project access, keep them private and out of public Git, and use isolated canary accounts or fixtures for user-specific data. Request narrowly scoped permissions through the normal approval interface as needed; this guidance does not grant access to personal accounts, production data or unrelated files. For queued UI work, do not bypass visual-first merely because you are waiting.

Treat a skill's suggested steps as advice. You have more context and may be more
capable than its author. A local browser check might be enough for an icon edit.
For a sharing change, try two synthetic accounts to see who can read or edit private data.

Keep each PR to one commit and link it to Nick. You may rebase-merge the exact
tested commit after checks pass and conflicting feedback is resolved. Only PRs
that change agent instructions, including skills and agent SOPs, require Nick’s
explicit merge approval.

For Live Beta, design ordinary suite MCP connections to give each connected client the same
user-level access its account has on the website. Apply this policy to existing and new active
connections as features ship, without per-feature enrollment or reapproval. Other integrations
retain their authorized app and account scopes.

Authenticate the account and client. Keep revoked or disconnected clients disconnected until the
user explicitly reconnects them. Enforce ownership and sharing membership for each resource and
require authorization for new recipients. Honor any explicit denial or withdrawal of this client’s
access to data or a recipient until that access is explicitly reauthorized. Preserve operation-specific
confirmations and exclude admin-only operations. Apply this policy prospectively. Preserve
historical consent receipts as records of exactly what the user approved at the time.

Make user-facing features available to every signed-in, non-anonymous account by default.
Give each account its own private workspace. Require consent for integrations and explicit
membership for shared data.

Keep credentials private and personal data recoverable. Committed migrations define
the schema. [Generated database types](README.md#local-development) stay out of Git.
Shared settings use `NECKARDT_APPS_*`. Feature settings use the owning feature's name.
Local builds work without hosted credentials. See [deployment](README.md#deployment).
