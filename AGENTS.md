# Maintaining Muffly

Muffly is a personal app (Live Beta) directed by its owner's agent, not a production service. Its purpose is progress toward the owner's life goals, not app engagement or cleared tasks. The agent decides what to surface and how to help; the app provides the interface, actions and feedback. Database records and algorithms inform the agent's judgment rather than dictate it. The app remains usable without the agent. Recording an event, waking the agent, and interrupting the user are distinct decisions.

The database is the working surface for the owner's agent. It can directly change or delete data, create or remove features and sites, and ship updates when useful. Prefer direct database access and existing domain logic over bespoke agent interfaces; day-to-day changes in the owner's experience shouldn't require app releases. Removing unsuccessful or obsolete work is normal iteration: Git preserves removed code; soft deletes and recoverable backups can make data changes reversible.

Prioritize the primary owner's dogfooding first, household use through separate accounts second, and hypothetical future users a distant third. Generalize when easy; favor rapid iteration and simple changes, accepting downtime or breakage rather than designing for imaginary scale. Test the affected experience, ship it and verify the result.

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
