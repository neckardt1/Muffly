# Private ChatGPT connector

Use the project’s [Supabase discovery document](https://jjgepkhpvslqwzkquqaf.supabase.co/auth/v1/.well-known/openid-configuration) for the OAuth issuer and endpoints. The connection uses a manually registered public client, authorization code with S256 PKCE, and no client secret. The `openid` scope identifies the signed-in user. An automatic completion subscription is a separate choice made in the destination chat.

The template needs the suite MCP server’s verified HTTPS URL and its own Supabase OAuth client ID. For the registration, allow only the exact OAuth redirect URI shown by ChatGPT for this connector. The website’s `/oauth/consent/` is the consent screen. The Recall canary has a different client and resource.

Once those values exist, substitute them in `mcp.json.template`, save the result as `mcp.json`, and package it with `plugin.json` for a private installation. The token hook denies a new registration until it has an explicit authorization policy. Verify the suite audience and permission on both issue and refresh before asking for consent to share real summaries.

## Habit Practice completions

`habit.practice.round.completed` binds a new round to the owner's active subscription
when the round opens. Finish closes a memory set after saving. Check-in-only sets
finish on the last response. A previously open set won't test a new subscription.

[The server](../../apps/backend/supabase/functions/neckardt-apps-mcp/apps/habit-practice/events.ts)
accepts `{"automatic":true}` for counts. A new empty-argument subscription uses
per-round sharing. If the installed connector offers only `{}`, it cannot request
automatic mode. The link alone says nothing about delivery.

Detailed results include card text, answers, grades and due dates. They require
explicit `{"automatic":true,"share_items":true}` consent for that destination.
Changing modes requires unsubscribing the old registration. Unsubscribing revokes
unclaimed deliveries too.

The [local browser test](../../apps/web/tests/automatic-rounds-browser.mjs) covers
saving, retries, duplicate delivery and revocation with synthetic data. A live
integration works when one new completion produces one reply in the intended chat.
A successful callback alone confirms transport. A delivery can be claimed once.

The notification migrations and matching Edge Function use pg_net and Vault.
`habit_notify_dispatch_url` points to the suite function's HTTPS `/deliver` route.
Vault's `habit_notify_dispatch_secret` and Edge's `HABIT_NOTIFY_DISPATCH_SECRET`
share a random secret of at least 32 bytes. Keep it out of history and logs.
