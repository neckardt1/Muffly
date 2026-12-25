# Muffly

Personal tools for iPhone and the [web](https://apps.neckardt.com/).

- [iOS](apps/ios/) contains the SwiftUI camera importer. Open
  [Muffly.xcodeproj](apps/ios/Muffly.xcodeproj) in Xcode and run the Muffly scheme.
- [Photography worker](apps/backend/photos/) selects previews with Codex and develops the chosen RAW with darktable.
- [Web](apps/web/) contains the React/Vite launcher, [Habit Practice](apps/web/src/apps/habit-practice/README.md)
  at `/recall/`, and the separate [OAuth consent page](apps/web/src/oauth/README.md).
- [Private sites](/apps/web/src/apps/sites/Sites.tsx) at `/sites` displays HTML to its owner and permitted viewers. Use `upload_private_site` to create a site. Owners share by login email and give the recipient the link. Shares to missing or unconfirmed logins stay pending until the recipient signs in with the confirmed address. Manage viewers in Account → Settings → Sharing. The [publishing skill](.agents/skills/publish-site/SKILL.md) also supports updating and linking sites.
- [Audiobooks](apps/web/src/apps/audiobooks/) at `/audiobooks/` accepts one MP3, M4A or M4B per book. Add or download a book online before listening offline. Sharing includes the book’s recent listening log and each person’s resume point. Revoking access blocks future downloads. Offline copies can persist until the device reconnects. Keep the original audio as Storage files are outside SQL backups.
- [Tasks](apps/web/src/apps/tasks/) at `/tasks/` uses the existing Account sign-in. Each regular account gets a private list. Household is visible to its existing members. Focus choices belong to each account.
- [Backend](apps/backend/supabase/) contains the SQL migrations and Supabase Edge Functions.
  Generate types with `npm run db:types` at the root before checking or deploying an Edge
  Function. Run Supabase CLI commands from `apps/backend/`.

See the [MCP tools and events](apps/backend/supabase/functions/neckardt-apps-mcp/README.md) for the suite’s ChatGPT interface.

## Local development

From the repo root with Node.js 24:

```sh
npm ci
npm run dev
```

Vite generates database types at startup and after migration edits. To regenerate them
on their own, run `npm run db:types`. The generator applies the migrations to a fresh
in-memory PostgreSQL database (PGlite) and uses Supabase typegen. Both workspaces
consume the result. No hosted credentials or Docker daemon are required.

Run focused tests while editing. PR CI runs `npm run check` to generate types, check both
workspaces and run their tests, including builds of the Pages site in temporary directories.
`npm run build` produces a deployable site in `_site/`. Pass a fresh output directory
with `npm run build -- <directory>` to keep earlier builds.

`CHROME_BIN=/usr/bin/chromium node --test apps/web/tests/pages.test.mjs` exercises
the built app, including a Habit Practice round and local test callback, without live
data. For deployed services there are [hosted fixtures](tests/hosted/README.md).

### Rehearse Tasks with two accounts

Task lists use `America/Los_Angeles`. A planned time can appear in Today that morning.
Show after gates Today independently of the plan and deadline. Manual Focus carries
forward until changed or completed. Deprioritizing suppresses a suggestion for the
rest of the Pacific day. The database operator's backups cover every task list.

Use a disposable local Auth, PostgREST and PostgreSQL stack with the committed migrations.
Create two confirmed password users in local Auth. As the local database operator, bind their Auth
IDs as `$1` and `$2` to make them members of the local Household fixture. Their private lists already exist.

```sql
begin;
insert into tasks_private.lists(slot) values (0);
update tasks_private.lists set slot = 1 where owner_id = $1::uuid;
update tasks_private.lists set slot = 2 where owner_id = $2::uuid;
commit;
```

Prepare a JSON fixture outside Git with the loopback gateway `url` (such as
`http://127.0.0.1:54321`), a synthetic `publicOrigin` such as
`https://taskslocalfixtureabc.supabase.co`, the local gateway's `publishableKey`,
and `users` containing two objects with `id`, `email` and `password`. Run
`CHROME_BIN=/usr/bin/chromium node apps/web/tests/tasks-local-browser.mjs /path/to/fixture.json`.
The test builds Pages, signs in through Home in separate desktop and phone browser
contexts, and forwards the synthetic origin to loopback. It creates synthetic tasks.

## Deployment

**Live Beta** has real accounts and persistent data. GitHub's last successful Pages
deployment identifies the live site. [Supabase releases](.agents/skills/supabase-deploy/SKILL.md)
are separate.

Pages builds from `main`. It reuses a passing PR check only for the exact tested tree.
Unverified pushes run the full suite. Unrelated changes can skip publication after a
successful Pages run. Manual dispatch always checks and rebuilds, including for config changes.

The launcher and Habit Practice share a React Router entry. The Pages fallback
supports direct links on the custom domain and at either project base, `/Muffly/` or `/NeckardtApps/`.
OAuth consent has its own HTML entry and sign-in session.

The [shared public config](apps/backend/supabase/functions/_shared/public-config.json) holds the
Supabase URL and publishable key for the web app and the default hosted test target. Set
`NECKARDT_APPS_SUPABASE_URL` and `NECKARDT_APPS_SUPABASE_PUBLISHABLE_KEY` together to override
them. Builds also accept the older `RECALL_SUPABASE_*` pair when both new
settings are empty. Database migrations and Edge Functions deploy separately.
