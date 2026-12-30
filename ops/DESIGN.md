# Internal iOS delivery

[Original author-run release proposal](https://github.com/neckardt1/Muffly/blob/d5f2db00d575e4932380da4fcc44779b6c2a69a1/ops/internal-beta.md#proposed-author-command-held-for-review)

The merging author owns the exact approved revision, including recovery
and confirmation of internal TestFlight access. A newer merge belongs to
its own author. The Mini is the primary route after approval.
[Manual Cloud fallback](internal-beta.md#manual-cloud-fallback) shares
the Mini release lock via `ops/release hold`. The operator pauses merges
and all other writers through completion. The CLI cannot start Cloud.

The source permits internal delivery. The private Mini gate stays unset
until the exact revision is approved and the merge verified.
