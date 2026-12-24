---
name: supabase-deploy
description: Deploy NeckardtApps Edge Functions and database changes on Live Beta.
---

The release owner ships backend changes after green CI and merge. Pages can arrive first.
Live Beta keeps the gateway JWT check for `recall-grade` even though local config disables it.

For SQL, the [VPS runner](../../../ops/README.md) can flag an unsupported change before
merge. Its deploy command includes backup, isolated restore, rehearsal and live checks.
The private VPS `live-beta.txt` tracks verified SQL and Edge releases. The SQL entry
is the runner's baseline. A database restore is a separate decision.
