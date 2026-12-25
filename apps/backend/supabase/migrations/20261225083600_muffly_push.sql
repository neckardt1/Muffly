create schema muffly_push;
revoke all on schema muffly_push from public,anon,authenticated,service_role;
create table muffly_push.devices (
  installation uuid primary key,
  owner_id uuid not null references auth.users on delete cascade,
  token text not null unique check (length(token) between 32 and 512 and token ~ '^[0-9a-f]+$'),
  sandbox boolean not null,
  seen timestamptz not null default now(),
  photo_ready timestamptz,
  reminded date
);
alter table muffly_push.devices enable row level security;
revoke all on muffly_push.devices from public,anon,authenticated,service_role;

-- Registration is write-only. Token rotation and account switches retire old bindings.
create function public.muffly_device(p_installation uuid,p_token text default null,p_sandbox boolean default false)
returns void language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  if actor is null then raise exception using errcode='42501',message='Sign in required'; end if;
  if p_token is null then
    delete from muffly_push.devices where installation=p_installation and owner_id=actor;
    return;
  end if;
  delete from muffly_push.devices where token=p_token and installation<>p_installation;
  insert into muffly_push.devices as d(installation,owner_id,token,sandbox)
    values (p_installation,actor,p_token,p_sandbox)
    on conflict(installation) do update set owner_id=actor,token=p_token,sandbox=p_sandbox,seen=now(),
      photo_ready=case when d.owner_id=actor then d.photo_ready end,
      reminded=case when d.owner_id=actor then d.reminded end;
end $$;
revoke all on function public.muffly_device(uuid,text,boolean) from public,anon,authenticated,service_role;
grant execute on function public.muffly_device(uuid,text,boolean) to authenticated;

create function muffly_push.ready() returns trigger language plpgsql security definer set search_path='' as $$
begin
  update muffly_push.devices set photo_ready=now() where owner_id=new.owner_id;
  return new;
end $$;
revoke all on function muffly_push.ready() from public,anon,authenticated,service_role;
create trigger photo_ready after update of stage on photos.jobs for each row
  when (new.stage='ready' and old.stage is distinct from new.stage) execute function muffly_push.ready();

-- One morning reminder per Pacific day. Read eligibility only, never open a set.
create function muffly_push.pending(at_time timestamptz default now())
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
    and not exists (select from flashcards_private.practice_rounds r where r.owner_id=d.owner_id
      and not r.independent and flashcards_private.study_day(r.finished_at)=t.today)
    and (exists(select from flashcards_private.practice_rounds r where r.owner_id=d.owner_id
            and not r.independent and r.finished_at is null)
      or exists(select from flashcards_private.cards c where c.owner_id=d.owner_id and c.active
        and c.due_at<=at_time and c.buried_on is distinct from t.today
        and ((c.kind in ('fact','habit-recall') and (c.last_review_at is not null or
          (select remaining from flashcards_private.new_card_budget(d.owner_id))>0))
          or (c.kind='habit-action' and flashcards_private.checkin_cue_ready(d.owner_id,c.cue_card_id,at_time)
            and not exists(select from flashcards_private.action_responses a where a.owner_id=d.owner_id
              and a.card_id=c.id and flashcards_private.study_day(a.answered_at)=t.today))))
    )
$$;
revoke all on function muffly_push.pending(timestamptz) from public,anon,authenticated,service_role;
