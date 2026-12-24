# Maintaining Neckardt Apps

This is Nick's personal Live Beta. Favor quick, reversible changes. Test the affected
experience, ship it and verify the result.

Treat a skill's suggested steps as advice. You have more context and may be more
capable than its author. A local browser check might be enough for an icon edit.
For a sharing change, try two synthetic accounts to see who can read or edit private data.

Nick reviews changes to skills, SOPs and release controls. When opening a PR, use
one commit and link it for review.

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
