---
name: add-cards
description: Preview and add approved facts and paired habits to Nick’s Habit Practice deck in NeckardtApps.
---

Preview the full batch privately in Dot. Use one numbered list with bold fronts and
indented blockquoted backs, preserving Markdown, links and blank lines. Omit titles
and side labels. A fact has one checkable answer. A habit pairs recall of one small
action at a cue with a check-in about a real occasion.

1. **When I close my laptop for the evening, what do I do?**
   > Put tomorrow's notebook on the desk.

2. **After I closed my laptop, did I put tomorrow's notebook on the desk?**
   > Yes if the notebook was on the desk before I walked away.

Nick approves exact wording. After edits, show the full revised batch for fresh approval.
Save only approved items, keeping each habit pair together.

## Save to Habit Practice

[MCP `create_cards`](../../../apps/backend/supabase/functions/neckardt-apps-mcp/README.md)
saves and reads back the connected owner's approved items in one transaction when
available. Keep real batches and generated SQL private and out of Git.

For the private SQL path, check the [project](../../../apps/backend/supabase/functions/_shared/public-config.json)
and enrolled deck owner. The [helper](add-cards.mjs) accepts this batch shape.

```json
{"owner_id":"OWNER_UUID","items":[
  {"kind":"fact","card":{"id":"FACT_UUID","front":"…","back":"…"}},
  {"kind":"habit","cue":{"id":"CUE_UUID","front":"…","back":"…"},
   "action":{"id":"ACTION_UUID","front":"…","back":"…"}}
]}
```

`node .agents/skills/add-cards/add-cards.mjs insert < batch.json` emits one atomic
statement for Supabase SQL. With `verify` it emits the readback query. Compare IDs,
owner, kinds, exact wording, pair links and new cards' active and due state before
reporting the count. If uncertain, verify first. Reuse the same IDs and wording on
retry to preserve schedules. Report any conflicting IDs.
