# Maintaining Neckardt Apps

Follow the [PR skill](.agents/skills/pr/SKILL.md) for every change. Nick reviews changes to skills, SOPs and the controls that implement them. The agent handling a PR owns reviewer dispatch, merge and deployment through verification.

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
membership for shared data. For new features and access changes, test with two synthetic accounts
and verify that one cannot read or change the other’s private data.

Favor fast development over perfection: accept small, reversible failures and prefer actionable logging and easy recovery to defensive code for every edge case. Preserve baseline auth and data integrity.

Treat the committed SQL migrations as the source of truth for the database schema. Generate TypeScript database types locally and keep them out of Git. A clean build must work without hosted Supabase credentials.

Use `NECKARDT_APPS_*` for configuration shared across apps. Name feature settings for the feature
that owns them.

Test the changed behavior through the user's entry point. A local browser check suffices for
cosmetic UI edits. Use [hosted Habit Practice fixtures](tests/hosted/README.md) when behavior
depends on the deployed backend, with `--scenario <name>` for the feature or `--pair` for isolation.
Exercise candidate migrations locally. Use a separate target for hosted backend rehearsal.
