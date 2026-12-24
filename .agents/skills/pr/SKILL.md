---
name: pr
description: Open, review, merge and deploy a NeckardtApps change.
---

1. Open a ready PR unless Nick asked for a draft. Keep one commit and link its exact SHA in the PR. Inspect the full diff against the target, including both sides of moves and changes in behavior. Apply the release rules from approved main when reviewing a proposal to change those rules.
2. Route reviews using the table below. All matching rows apply. Give each triggered subagent the base and head SHAs, the user's requested behavior and the relevant reviewer skill. Record its conclusion and disposition against the reviewed SHA. Recheck the diff on each revision and renew affected reviews.

| Change | Required review |
| --- | --- |
| Skills, SOPs, agent instructions, release or reviewer policy, CI/deployment controls, or scripts enforcing those policies (including backup retention) | Obtain formal approval or explicit written merge instruction from verified GitHub user NickEckardt on the exact current head. This also covers moving, deleting or bypassing a control. |
| Auth, grants, RLS, privileged SQL, secrets, deploy permissions, new access to live data, disclosure or export paths, data loss risks or changes to release checks | Dispatch the [security reviewer](../security-review/SKILL.md). Resolve concrete unintended access or data loss paths before merge. |

Use the [scope reviewer](../scope-review/SKILL.md) when a second opinion would help.

3. Before merging SQL, [check runner compatibility](../../../ops/README.md#before-merge) from the last verified database release. Keep backend-dependent UI compatible until its backend ships. Obtain explicit approval for destructive changes and a fresh verified backup covering destructive or bulk writes. Stop if recovery coverage is uncertain.
4. Verify **Typecheck, test, and build** passed for this revision against current main. Refresh stale checks. Respect holds, narrower instructions, pending checks and unresolved findings. Once clear, rebase-merge using the expected head SHA. Ship routine UI and Edge changes without another approval.
5. Own the release through verification. Check the resulting main SHA's Pages run and follow the [Supabase deploy skill](../supabase-deploy/SKILL.md) for affected backend components. Smoke-test changed behavior on Live Beta. Update the private VPS `live-beta.txt` for each verified deployment, preserving untouched entries. Report SHA, target, result and any remaining work. On failure inspect what shipped before retrying. Revert a broken UI or redeploy a known compatible function. Database recovery requires a separate decision.
