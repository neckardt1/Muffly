-- Dot's daily presentation is not a second task store. Publish one dated
-- selection of existing domain records, and resolve those records at read time.
create schema muffly_daily;
revoke all on schema muffly_daily from public, anon, authenticated, service_role;
create table muffly_daily.days (
  owner_id uuid not null references auth.users on delete cascade,
  day date not null,
  quiet boolean not null default false,
  prepared_at timestamptz not null default now(),
  primary key(owner_id,day)
);
create table muffly_daily.actions (
  owner_id uuid not null,
  day date not null,
  id uuid not null default gen_random_uuid(),
  position integer not null default 0,
  kind text not null check(kind in ('task','practice','site','book')),
  target text not null check(
    (kind in ('task','practice') and target ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$')
    or (kind in ('site','book') and target ~ '^[a-z0-9]+(-[a-z0-9]+)*$')),
  title text check(title is null or trim(title)<>''),
  context text,
  created_at timestamptz not null default now(),
  feedback text check(feedback in ('later','not_useful','done')),
  feedback_at timestamptz,
  primary key(owner_id,day,id),
  foreign key(owner_id,day) references muffly_daily.days on delete cascade,
  unique(owner_id,day,kind,target)
);
create table muffly_daily.practice_skips (
  owner_id uuid not null references auth.users on delete cascade,
  day date not null,
  skipped_at timestamptz not null default now(),
  primary key(owner_id,day)
);
alter table muffly_daily.days enable row level security;
alter table muffly_daily.actions enable row level security;
alter table muffly_daily.practice_skips enable row level security;
revoke all on all tables in schema muffly_daily from public,anon,authenticated,service_role;

-- A deliberate future-date punt hides a persistent pin until its plan date.
-- Moving to top again overrides it. Undo removes the original action from
-- this calculation; we don't need another mutable flag on the focus record.
create function tasks_private.pin_punted(actor uuid, task uuid) returns boolean
language sql stable set search_path='' as $$
  select exists (
    select from tasks_private.activity a
    where a.actor_id=actor and a.task_id=task and a.after_plan is not null and a.undo_of is null
      and not exists(select from tasks_private.activity u where u.undo_of=a.id)
      and a.ordinal > coalesce((
        select max(p.ordinal) from tasks_private.activity p
        where p.actor_id=actor and p.task_id=task and p.action='promoted' and p.undo_of is null
          and not exists(select from tasks_private.activity u where u.undo_of=p.id)
      ),0)
  )
$$;
revoke all on function tasks_private.pin_punted(uuid,uuid) from public,anon,authenticated,service_role;
alter function tasks_private.tasks_read(uuid) rename to tasks_read_base;
create function tasks_private.tasks_read(p_actor uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  with snapshot as (select tasks_private.tasks_read_base(p_actor) data)
  select jsonb_set(data,'{focus}',coalesce((
    select jsonb_agg(
      case when f.value->>'state'='promoted'
        and exists(select from tasks_private.items i where i.id=(f.value->>'taskId')::uuid
          and i.planned_date > flashcards_private.study_day(now()))
        and tasks_private.pin_punted(p_actor,(f.value->>'taskId')::uuid)
      then f.value || '{"punted":true}'::jsonb else f.value end order by f.ordinal)
    from jsonb_array_elements(data->'focus') with ordinality f(value,ordinal)
  ),'[]'::jsonb)) from snapshot
$$;
revoke all on function tasks_private.tasks_read(uuid) from public,anon,authenticated,service_role;

-- User feedback is bound to the displayed account/day and original action.
-- 'Done' for a task or study set comes from the domain, never this flag.
create function public.daily_action_feedback(p_owner uuid,p_day date,p_id uuid,p_feedback text)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform tasks_private.require_browser_actor(p_owner);
  if p_day is distinct from flashcards_private.study_day(now())
    or p_feedback is null or p_feedback not in ('later','not_useful','done','reset') then
    raise exception using errcode='PT422',message='Refresh today’s plan.';
  end if;
  update muffly_daily.actions set
    feedback=case when p_feedback='reset' then null else p_feedback end,
    feedback_at=case when p_feedback='reset' then null else now() end
  where owner_id=p_owner and day=p_day and id=p_id
    and (p_feedback<>'done' or kind in ('site','book'));
  if not found then raise exception using errcode='PT404',message='Action unavailable.'; end if;
end $$;
create function public.daily_practice_skip(p_owner uuid,p_day date)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform tasks_private.require_browser_actor(p_owner);
  if p_day is distinct from flashcards_private.study_day(now()) then
    raise exception using errcode='PT422',message='Refresh today’s plan.';
  end if;
  insert into muffly_daily.practice_skips(owner_id,day) values(p_owner,p_day) on conflict do nothing;
end $$;
revoke all on function public.daily_action_feedback(uuid,date,uuid,text),public.daily_practice_skip(uuid,date)
  from public,anon,authenticated,service_role;
grant execute on function public.daily_action_feedback(uuid,date,uuid,text),public.daily_practice_skip(uuid,date)
  to authenticated;

create function public.daily_home(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare
  today date := flashcards_private.study_day(now());
  plan muffly_daily.days;
  skipped boolean;
  task_data jsonb;
  practice_data jsonb;
  ongoing jsonb;
  practice_status text;
  selected jsonb;
  urgent jsonb;
  fallback jsonb;
begin
  perform tasks_private.require_browser_actor(p_owner);
  select * into plan from muffly_daily.days where owner_id=p_owner and day=today;
  skipped := exists(select from muffly_daily.practice_skips where owner_id=p_owner and day=today);
  task_data := tasks_private.tasks_read(p_owner);
  if exists(select from flashcards_private.app_owner where owner_id=p_owner) then
    practice_data := flashcards_private.study_home(p_owner,null);
  else
    practice_data := '{"rounds":[],"recalls":0,"actions":0}'::jsonb;
  end if;
  select r.value into ongoing from jsonb_array_elements(practice_data->'rounds') with ordinality r(value,ordinal)
    order by (r.value->>'independent')::boolean,r.ordinal limit 1;
  practice_status := case
    when skipped then 'skipped'
    when ongoing is not null then 'resume'
    when flashcards_private.study_day((practice_data->>'guided_finished_at')::timestamptz)=today then 'done'
    when (practice_data->>'recalls')::int+(practice_data->>'actions')::int>0 then 'start'
    else 'empty' end;

  -- Join only owner-visible domain rows; stale or revoked references disappear.
  -- Retain a completed source status for the same action so the interface
  -- doesn't falsely declare an unacknowledged/dismissed action completed.
  with source as (
    select a.*,i.title source_title,
      case when i.completed_at is not null then 'done'
        when i.show_after_at>now() then 'hidden'
        when i.planned_date>today and coalesce(i.deadline_date,'infinity'::date)>today
          and exists(select from tasks_private.activity h where h.task_id=i.id
            and h.after_plan is not null and h.happened_at>=a.created_at and h.undo_of is null
            and not exists(select from tasks_private.activity u where u.undo_of=h.id)) then 'later'
        else 'ready' end source_status,
      null::int answered,null::int total,i.version source_version
    from muffly_daily.actions a join tasks_private.items i on i.id::text=a.target
    where a.owner_id=p_owner and a.day=today and a.kind='task'
      and i.list_id=any(tasks_private.visible_lists(p_owner))
    union all
    select a.*, 'Habit practice',
      case when r.finished_at is not null and not r.released then 'done'
        when r.released or skipped then 'later' else 'ready' end,
      (pr.value->>'answered')::int,(pr.value->>'total')::int,null::int
    from muffly_daily.actions a join flashcards_private.practice_rounds r
      on r.owner_id=a.owner_id and r.round_id::text=a.target
    left join lateral (
      select value from jsonb_array_elements(practice_data->'rounds') x(value)
      where value->>'id'=a.target
    ) pr on true
    where a.owner_id=p_owner and a.day=today and a.kind='practice'
    union all
    select a.*,s.title,'ready',null::int,null::int,null::int
    from muffly_daily.actions a join public.sites s on s.slug=a.target
    where a.owner_id=p_owner and a.day=today and a.kind in ('site','book')
      and public.can_view_private_site(s.slug)
      and (a.kind='site' or exists(select from audiobooks.books b where b.slug=s.slug))
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'id',id,'kind',kind,'target',target,'title',coalesce(title,source_title),'context',context,
    'status',case when source_status='ready' then coalesce(feedback,'ready') else source_status end,
    'answered',answered,'total',total,'version',source_version) order by position,id),'[]'::jsonb)
    into selected from source where source_status<>'hidden' and not coalesce(plan.quiet,false);

  -- Real deadlines are visible separately even if omitted from Dot's selection.
  -- Fallback is only existing manual picks, not hundreds of overdue reminders.
  select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'title',i.title,'deadline_date',i.deadline_date,'version',i.version)
      order by i.deadline_date,i.deadline_time nulls last,i.id),'[]'::jsonb)
    into urgent from tasks_private.items i
    where i.list_id=any(tasks_private.visible_lists(p_owner)) and i.completed_at is null
      and i.deadline_date<=today and (i.show_after_at is null or i.show_after_at<=now());
  select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'title',i.title,'deadline_date',i.deadline_date,'version',i.version)
      order by pin.ordinal),'[]'::jsonb)
    into fallback from jsonb_array_elements(task_data->'focus') with ordinality pin(choice,ordinal)
    join tasks_private.items i on i.id=(pin.choice->>'taskId')::uuid
    where pin.choice->>'state'='promoted' and pin.choice->>'punted' is distinct from 'true'
      and (i.show_after_at is null or i.show_after_at<=now());

  return jsonb_build_object('day',today,
    'state',case when plan.owner_id is null then 'unprepared' when plan.quiet then 'quiet' else 'prepared' end,
    'updated_at',plan.prepared_at,'actions',selected,'urgent_tasks',urgent,'fallback_tasks',fallback,
    'practice',jsonb_build_object('status',practice_status,'round_id',ongoing->>'id',
      'answered',(ongoing->>'answered')::int,'total',(ongoing->>'total')::int));
end $$;
revoke all on function public.daily_home(uuid) from public,anon,authenticated,service_role;
grant execute on function public.daily_home(uuid) to authenticated;

-- Photo-ready delivery stays independent. Habit nudges are now driven by
-- Dot's chosen, still-open practice action, not the underlying count of due cards.
create or replace function muffly_push.pending(at_time timestamptz default now())
returns table(installation uuid, token text, sandbox boolean, kind text, stamp text, seen timestamptz)
language sql stable set search_path='' as $$
  with clock as (select flashcards_private.study_day(at_time) today,
      (at_time at time zone 'America/Los_Angeles')::time local_time),
  live as (select d.* from muffly_push.devices d where d.seen > at_time - interval '90 days')
  select d.installation,d.token,d.sandbox,'photos',d.photo_ready::text,d.seen from live d
    where d.photo_ready > at_time - interval '6 hours'
  union all
  select d.installation,d.token,d.sandbox,'habits',t.today::text,d.seen from live d cross join clock t
    where t.local_time >= time '08:00' and t.local_time < time '10:00' and d.reminded is distinct from t.today
      and not exists(select from muffly_daily.practice_skips s where s.owner_id=d.owner_id and s.day=t.today)
      and exists(select from muffly_daily.days day join muffly_daily.actions a using(owner_id,day)
        join flashcards_private.practice_rounds r on r.owner_id=a.owner_id and r.round_id::text=a.target
        where day.owner_id=d.owner_id and day.day=t.today and not day.quiet
          and a.kind='practice' and a.feedback is null and r.finished_at is null)
$$;
