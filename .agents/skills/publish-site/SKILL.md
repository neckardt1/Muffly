---
name: publish-site
description: Create, update, share, or link private static sites on Neckardt Apps through the connected Supabase SQL tool.
---

The viewer supplies navigation. Use static HTML, inline CSS and embedded images.
Avoid scripts, forms, external requests and in-page navigation. Keep real
HTML, IDs, JSON and SQL private and out of Git.

The [SQL helper](publish.mjs) takes JSON with the verified requester's `owner_id`
and a global `slug`. Viewing a site confers no ownership. Verify the [project](../../../apps/backend/supabase/functions/_shared/public-config.json)
and intended viewer's account before sharing. Slugs and path segments use lowercase
letters, digits and internal hyphens.

| Operation | Additional fields | Effect |
| --- | --- | --- |
| create | title, html | Create the site and homepage atomically. A duplicate slug fails. |
| publish | path, title, html | Add or replace one page. An empty path addresses the homepage. |
| share / unshare | viewer_id | Grant or remove site-wide read access. |
| link | target_slug | List another site in navigation for people with access to both. |

`node .agents/skills/publish-site/publish.mjs OPERATION < input.json` emits Supabase SQL.
A missing receipt leaves the outcome uncertain. Check existing state before retrying.
A slug collision needs a different slug. Return `https://apps.neckardt.com/sites/{slug}/{path}`.
