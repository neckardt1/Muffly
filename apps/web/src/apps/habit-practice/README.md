# Habit Practice

The app lives at `/recall/`. Postgres stores review rounds and responses.
The [shared shell](../../shell/) owns navigation and sign-in.

## Private decks

Each non-anonymous account gets an empty private deck automatically.
Cards and review history belong to that account. When adding cards, use the
intended account's UUID for `cards.owner_id`.

## Paired habits

A cue card (`habit-recall`) and its action card (`habit-action`) have independent FSRS schedules.
Grade recall normally. Answer Yes or No about one specific occasion to grade the action card Good
or Again. No opportunity closes that occasion. Skip defers it until the next Seattle calendar day.
Neither changes the action card's schedule.

The deck administrator links the action's `cue_card_id` to its owner's cue card. The migration
copies known card kinds from the optional import archive. Confirm the pair before linking imported
cards. Card text alone does not identify which two cards belong together.

A paired check-in unlocks at the next Seattle midnight after you first grade its cue, including **Again**.
Once both cards are active and the action is due, the set uses a logged occasion if one is available.
Otherwise it asks about today, at most once per Seattle day after an answer. Opening the library only
previews the question. Starting a set reserves it, and **No opportunity** leaves the FSRS schedule intact.

Explicit occasions still use one UUID per real occurrence. When annotating an occurrence already answered
in a scheduled check-in, reuse its opportunity ID. Reuse that same ID on retry.
To enter a check-in, bind the following SQL parameters.
`$1` is the occasion UUID, `$2` the deck owner, `$3` the action card and `$4` the time of
the occasion. Set `$5` to the last time an answer would still describe that occasion.

```sql
insert into flashcards_private.action_opportunities
  (opportunity_id, owner_id, card_id, available_at, expires_at, prompt, cue)
select $1, action.owner_id, action.id, $4, $5, action.front, cue.front
from flashcards_private.cards action
join flashcards_private.cards cue
  on cue.owner_id = action.owner_id and cue.id = action.cue_card_id
where action.owner_id = $2 and action.id = $3
  and action.kind = 'habit-action' and action.active and cue.active
on conflict (opportunity_id) do nothing;
```

## Saved rounds and recovery

Habits home opens on the study library. Each category shows its recall-card count and progress. New means there is no recorded review.
A long-interval card has at least 21 days between its last review and next due date. The other
reviewed cards are learning. Habit check-ins and today's answers have separate counts.

The default study set combines all categories. Select a category or open **Choose a set** to include cards that match
any selected category. The card and its FSRS schedule are shared across those categories. To assign
categories, expand a card in **Browse all cards** and select **Edit categories**. Existing cards
appear under Uncategorized until the owner assigns a label.

New study sets start with up to 15 prompts by default, including eligible check-ins.
Due memory reviews take priority over new cards. The separate **New cards per Pacific day**
setting defaults to five across all sets and categories. An open set reserves its ungraded new cards.
Changing the limit applies to future sets. A limit of zero gives those sets only existing reviews and eligible check-ins.

A fact or habit cue can return in the same set when FSRS schedules a short learning or relearning
step. Other cards provide spacing. When only a short step remains, **Review now** accepts a repeat
up to 20 minutes early. **Finish** closes the set and keeps the card's scheduled due time.
Progress counts each distinct graded card once and each effective grade as one attempt.

**Set aside until tomorrow** skips one memory card through the end of the Pacific day and preserves
its schedule. **Undo last grade** restores the previous schedule and gives the card a fresh attempt
in the open set. A later grade of that card takes precedence. Check-ins use their own occasion controls.

Habits home shows first-attempt retention for the last 30 Pacific dates. The first grade for each
previously studied card each day counts once. First exposures are excluded. A card missed on three
distinct days in that window appears under **Flagged for rewriting** in Browse and stays active.

An authorized suite connection with Habit Practice access can read the same learning progress,
identify which cards need rewriting, adjust the daily limit, or apply a requested set correction.
Use the app to reveal and grade a memory card.

A new set draws from the remaining prompts. **Habits home** bookmarks the round. **End this set** releases its unanswered
prompts and keeps its recorded answers. In the daily guide, **Skip for today** also releases the
remaining prompts, returns to suite Home, and dismisses that device’s reminder for the Pacific day.
A device that was offline can still send an answer it recorded before the set ended, using its
original event ID. If the card revision has changed, the browser keeps the event for reconciliation.

Browse all cards searches both sides across the entire deck. Each row shows recall timing or
check-in eligibility. Expand a card to see its partner or pause it individually. To pause a group,
filter the list, choose **Select cards**, select the results, then choose **Pause**. Filter by
**Paused** to resume them. Both cards in a pair must be active for check-ins. The cue can still
appear for recall while its action is paused. Pausing and resuming keep due dates and review history.

Finish records a memory set's completion after the server acknowledges its responses. Check-in-only
sets finish automatically after the final response.
If the tab closes during a save, Continue round restores the outstanding work. Starting a new round checks for newly due cards. An active automatic Dot subscription receives new completed rounds
through the existing notification service.

The browser holds queued responses until the server acknowledges them. Reopen the original
browser after going offline so it can send its outstanding answers. Before a rollout, finish or
reconcile old pending rounds on the devices that created them. If an old round reports a
permanent conflict, preserve its owner-scoped `recall.round.v2` browser record privately and
match the original event ID with its database receipt before deciding how to resolve that answer.

## Backend changes

GitHub Pages deploys the web app. Until the round RPCs are installed, a new browser continues
to use the existing review flow. In the [backend workspace](../../../../backend/supabase/),
apply the paired-habit and round migrations in order, generate database types, and deploy
`recall-grade`. Verify a synthetic paired check-in and round before linking real cards.
For the same-session learning release, deploy and verify the compatible `recall-grade` function
and the updated `neckardt-apps-mcp` against the previous schema first. Then run the reviewed SQL migration through the release gates.
Its RPC enables the learning controls on compatible web clients. Run the `recall-learning`
fixture on the migrated target. After SQL activation, a card restored by Undo can still require the compatible grader.
Keep it deployed during a web rollback.
Check the live migration ledger before applying a migration with an older equivalent.

A frontend rollback does not roll back the database or revoke already-open
tabs. Preserve additive schema changes and browser data; check compatibility
before resuming reviews. Never commit live cards, review history, or credentials.

The canary consent page has its own [OAuth setup](../../oauth/README.md).
