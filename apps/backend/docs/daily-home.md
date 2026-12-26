# Daily Home

A daily plan is a dated, private selection of references. Tasks, existing study sets,
sites, and books still own their records and completion behavior. Dot writes the
existing Postgres database directly. No new agent endpoint or application release
is needed to prepare another day.

Using a parameterized SQL transaction with the intended owner UUID and Pacific
calendar date:

```sql
insert into muffly_daily.days(owner_id,day,quiet)
values ($1,$2,false)
on conflict(owner_id,day) do update set quiet=false,prepared_at=now();

insert into muffly_daily.actions(owner_id,day,position,kind,target,context)
values ($1,$2,0,'task',$3,'One small résumé improvement')
on conflict(owner_id,day,kind,target) do update
  set position=excluded.position,context=excluded.context;

-- Reference an existing owner-bound recall round (not a count of due cards).
insert into muffly_daily.actions(owner_id,day,position,kind,target,title,context)
values ($1,$2,1,'practice',$4,'Before improv','A few useful prompts')
on conflict(owner_id,day,kind,target) do update
  set position=excluded.position,title=excluded.title,context=excluded.context;
```

Here $3 is the actual eligible task UUID as text; $4 is the existing practice
round UUID as text. The practice manifest may be explicitly selected from
current card snapshots; retain the original card revisions and scheduler state.
A site or book uses the actual accessible slug as `target`. The optional title
and context describe a particular action; source titles remain the default.

An explicit `quiet=true` day differs from no plan row. Completed, postponed,
inaccessible, and dismissed items are resolved against their actual source on
each read; urgent deadlines remain separate from curated actions. A user can
still open Tasks or Study Library independently. User feedback is represented
by `feedback` and `feedback_at`; revising the plan need not erase that history.
Intentional practice skips are recorded in `muffly_daily.practice_skips` and
leave unfinished practice bookmarks intact.

Morning reminder eligibility requires a still-open practice action in today's
prepared plan, not a total due-card count. The user can still use Habit Practice
without a plan. Database reads are owner-bound through the existing first-party
session and membership checks.

For a deliberately selected memory set, the existing manifest format also
supports cards that aren't currently due. Example in a transaction, with
$1 = owner, $2 = new round UUID, $3 = ordered UUID array of chosen memory cards:

```sql
-- Serialize with normal set creation.
select 1 from flashcards_private.app_owner where owner_id=$1 for update;
insert into flashcards_private.practice_rounds(owner_id,round_id,independent)
values ($1,$2,true);

insert into flashcards_private.round_items(owner_id,round_id,"position",
  item_kind,card_id,revision,front,back,due_at,paired_action)
select $1,$2,(row_number() over(order by chosen.ordinal)-1)::int,
  'review',c.id,c.revision,c.front,c.back,c.due_at,false
from unnest($3::uuid[]) with ordinality chosen(id,ordinal)
join flashcards_private.cards c on c.owner_id=$1 and c.id=chosen.id
where c.active and c.kind in ('fact','habit-recall')
  and c.buried_on is distinct from flashcards_private.study_day(now())
  and flashcards_private.recall_card_supported(c.owner_id,c.id)
  and not exists (
    select from flashcards_private.practice_rounds r
    join flashcards_private.round_items i using(owner_id,round_id)
    where r.owner_id=$1 and r.finished_at is null and i.card_id=c.id
  );
```

Verify at least one prompt was inserted before publishing the round reference.
Grading uses the same existing FSRS receipt path; selecting a card early does
not rewrite its due date in preparation. A quiet day is simply:

```sql
insert into muffly_daily.days(owner_id,day,quiet) values ($1,$2,true)
on conflict(owner_id,day) do update set quiet=true,prepared_at=now();
```
