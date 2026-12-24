# Hosted Habit Practice fixtures

Use [the local browser test](../../README.md#local-development) for synthetic rounds
and callbacks. Hosted fixtures run the working web app against a deployed Supabase
backend. They create disposable Auth users with real, separate decks.

`npm run test:hosted` signs in, seeds a card, grades it and clicks Finish when shown.
It checks both the grading receipt and the Saved screen. Options combine.

- `--watch` keeps Vite, Chromium and the session warm. Press Enter to rerun.
- `--pair` checks that two accounts can grade independently.
- `--scenario recall-learning` runs a [named check](../../apps/web/tests/hosted-scenarios/)
  on the first user, after the pair check if selected.

A [scenario](../../apps/web/tests/hosted-scenarios/reveal-answer.mjs) exports an async
function taking the signed-in worker. Its filename without `.mjs` is the name.
[The worker](../../apps/web/tests/hosted-worker.mjs) exposes the Playwright page,
`prepareRound` and `gradeRound`. Restart after changing the scenario module.

## Hosted target

The [backend](../../apps/web/src/apps/habit-practice/README.md#backend-changes)
needs enrollment and fixture migrations, email/password sign-in, `recall-grade`
and `provision-worker`. Public signups can stay disabled. The provisioner chooses
the ID and email. A generated address and `habit-practice-v1` marker authorize fixture
resets and [hourly expiry after 48 hours](expiry.sql). The database owner installs
that job.

`NECKARDT_APPS_FIXTURE_KEY` is a random secret of at least 32 characters shared
by the provisioner and runner. In [Cloud](https://learn.chatgpt.com/docs/environments/cloud-environments#configure-environment-variables-and-network-secrets)
scope the HTTP secret to the exact [project host](../../apps/backend/supabase/functions/_shared/public-config.json).
The target needs HTTPS GET, POST and OPTIONS. Chromium signs in with the disposable
password. Debug logs can expose it.

Alternate projects use matching `NECKARDT_APPS_FIXTURE_PROJECT_REF` on both sides
and the target's `NECKARDT_APPS_SUPABASE_URL` and `NECKARDT_APPS_SUPABASE_PUBLISHABLE_KEY`
on the runner. Existing installations also support the `HABIT_FIXTURE_KEY` and
`HABIT_FIXTURE_PROJECT_REF` pair.

Use Node 24.5+ and Chrome or set `CHROME_BIN` for Chromium. In Cloud, successful
provisioning followed by `net::ERR_CERT_AUTHORITY_INVALID` at sign-in can indicate
a read-only Chromium NSS trust store.
