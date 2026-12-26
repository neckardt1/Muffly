-- Trusted publication happens through private SQL. Browser and iPhone sessions
-- can use only their own published screens, with no general SQL or HTML write.
create schema muffly_private;
revoke all on schema muffly_private from public, anon, authenticated, service_role;

create table muffly_private.apps (
  owner_id uuid references auth.users on delete cascade,
  id text check (id ~ '^[a-z][a-z0-9-]{0,62}$'),
  title text not null check (length(trim(title)) between 1 and 80),
  position integer,
  replaces text check (replaces in ('tasks','recall','photos','alarm','audiobooks','nounly','sites')),
  unique(owner_id,replaces),
  badge integer not null default 0 check (badge between 0 and 9999),
  home boolean not null default false,
  html text check (length(html) between 1 and 1000000),
  capabilities text[] not null default '{}',
  photo_batch uuid,
  wake_on text[] not null default '{}',
  revision uuid not null default gen_random_uuid(),
  primary key (owner_id,id),
  check ((id in ('tasks','recall','photos','alarm','audiobooks','nounly','sites')) = (html is null)),
  check (html is not null or (replaces is null and not home and capabilities='{}' and photo_batch is null))
);
create unique index one_home on muffly_private.apps(owner_id) where home;

create function muffly_private.revise() returns trigger language plpgsql set search_path='' as $$
begin
  if (old.id,old.owner_id,old.title,old.html,old.capabilities,old.photo_batch,old.wake_on)
      is distinct from (new.id,new.owner_id,new.title,new.html,new.capabilities,new.photo_batch,new.wake_on)
  then new.revision := gen_random_uuid(); end if;
  return new;
end $$;
create trigger revise before update on muffly_private.apps for each row execute function muffly_private.revise();

-- Stable per-owner identity across replacements, even through unregister/re-register.
create table muffly_private.state (
  owner_id uuid references auth.users on delete cascade, app text,
  value jsonb not null check (jsonb_typeof(value)='object' and octet_length(value::text)<=1048576),
  primary key (owner_id,app)
);
create table muffly_private.outcomes (
  owner_id uuid references auth.users on delete cascade, id uuid,
  app text not null, revision uuid not null, kind text not null, detail jsonb not null,
  created_at timestamptz not null default now(), primary key(owner_id,id)
);
create table muffly_private.notifications (
  owner_id uuid not null references auth.users on delete cascade, id uuid primary key default gen_random_uuid(),
  title text not null check (length(title) between 1 and 120), body text not null default '' check (length(body)<=1000),
  target text check (target ~ '^[a-z][a-z0-9-]{0,62}$'), at timestamptz not null default now(),
  alert boolean not null default false, read_at timestamptz
);
create index unread on muffly_private.notifications(owner_id,at) where read_at is null;

create function muffly_private.check_owner(p_owner uuid) returns void language plpgsql stable set search_path='' as $$
begin
  if p_owner is distinct from neckardt_mcp.browser_owner() then
    raise exception using errcode='42501',message='Account changed';
  end if;
end $$;
create function public.muffly_shell(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  perform muffly_private.check_owner(p_owner);
  return (with builtin(id,title,position) as (values
    ('tasks','Tasks',10),('recall','Habits',20),('photos','Photos',30),('audiobooks','Audiobooks',40),
    ('nounly','Nounly',50),('alarm','Alarm',60),('sites','Sites',70)
  ), registry as (
    select a.id,a.title,coalesce(a.position,b.position,0) as position,a.badge,a.home,a.html is null as builtin,
      a.capabilities,a.photo_batch,a.revision::text,a.replaces
    from muffly_private.apps a left join builtin b on b.id=coalesce(a.replaces,a.id)
    where a.owner_id=p_owner and not exists (
      select from muffly_private.apps x where x.owner_id=p_owner and x.replaces=a.id)
    union all
    select id,title,position,0,false,true,'{}',null,'builtin',null
      from builtin b where not exists (select from muffly_private.apps a where a.owner_id=p_owner and b.id in (a.id,a.replaces))
  )
  select jsonb_build_object('home',(select id from registry where home),
    'apps',(select jsonb_agg(to_jsonb(r)-'position'-'home' order by position,id) from registry r),
    'notifications',coalesce((select jsonb_agg(jsonb_build_object(
        'id',id,'title',title,'body',body,'target',target,'at',at,'alert',alert) order by at,id)
      from muffly_private.notifications where owner_id=p_owner and read_at is null and at<=now()+interval '7 days'),'[]')));
end $$;
create function public.muffly_read(p_owner uuid,p_id uuid) returns void
language plpgsql security definer set search_path='' as $$
begin
  perform muffly_private.check_owner(p_owner);
  update muffly_private.notifications set read_at=now() where owner_id=p_owner and id=p_id and read_at is null and at<=now();
end $$;
create function public.muffly_screen(p_owner uuid,p_id text) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  perform muffly_private.check_owner(p_owner);
  return (select jsonb_build_object('id',id,'title',title,'revision',revision,'html',html,
      'capabilities',capabilities,'photo_batch',photo_batch,'state',coalesce(s.value,'{}'))
    from muffly_private.apps a left join muffly_private.state s on s.owner_id=a.owner_id and s.app=a.id
    where a.owner_id=p_owner and a.id=p_id and a.html is not null);
end $$;

-- Work outlives both the view and the webhook. A later re-edit can ask
-- for a new decision on the same batch once the old one is resolved.
create table muffly_private.work (
  id uuid primary key default gen_random_uuid(), owner_id uuid not null references auth.users on delete cascade,
  kind text not null check (kind ~ '^[a-z][a-z0-9_.-]{0,62}$'), reference uuid not null,
  created_at timestamptz not null default now(), resolved_at timestamptz
);
create unique index open_work on muffly_private.work(owner_id,kind,reference) where resolved_at is null;
create function muffly_private.wake(p_owner uuid,p_kind text,p_reference uuid) returns void
language sql set search_path='' as $$
  insert into muffly_private.work(owner_id,kind,reference) values(p_owner,p_kind,p_reference) on conflict do nothing
$$;
create function muffly_private.resolve(p_owner uuid,p_kind text,p_reference uuid) returns void
language sql set search_path='' as $$
  update muffly_private.work set resolved_at=now()
    where owner_id=p_owner and kind=p_kind and reference=p_reference and resolved_at is null
$$;

-- Record an idempotent intervention or state patch in the same transaction.
create function muffly_private.record(p_owner uuid,p_id text,p_revision uuid,p_kind text,p_detail jsonb,p_request uuid)
returns boolean language plpgsql set search_path='' as $$
declare screen muffly_private.apps;
begin
  perform muffly_private.check_owner(p_owner);
  if jsonb_typeof(p_detail) is distinct from 'object' or octet_length(p_detail::text)>262144 or p_request is null
    then raise exception using errcode='22023',message='Invalid request'; end if;
  -- Resolve a lost response first. A novel stale write rolls back below.
  insert into muffly_private.outcomes(owner_id,id,app,revision,kind,detail)
    values(p_owner,p_request,p_id,p_revision,p_kind,p_detail) on conflict do nothing;
  if not found then
    if not exists (select from muffly_private.outcomes where owner_id=p_owner and id=p_request
      and (app,revision,kind,detail)=(p_id,p_revision,p_kind,p_detail))
      then raise exception using errcode='PT409',message='Request changed'; end if;
    return false;
  end if;
  select * into screen from muffly_private.apps where owner_id=p_owner and id=p_id
    and revision=p_revision and html is not null for share;
  if not found then raise exception using errcode='PT409',message='Reload this screen'; end if;
  if p_kind<>'_patch' and p_kind=any(screen.wake_on) then
    perform muffly_private.wake(p_owner,'experience.outcome',p_request);
  end if;
  return true;
end $$;
create function public.muffly_save(p_owner uuid,p_id text,p_revision uuid,p_patch jsonb,p_request uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if muffly_private.record(p_owner,p_id,p_revision,'_patch',p_patch,p_request) then
    insert into muffly_private.state as s(owner_id,app,value) values(p_owner,p_id,p_patch)
      on conflict (owner_id,app) do update set value=s.value||excluded.value;
  elsif not exists (select from muffly_private.apps where owner_id=p_owner and id=p_id and revision=p_revision) then
    -- A replaced screen can recover its own receipt, never the new screen's state.
    return p_patch;
  end if;
  return (select value from muffly_private.state where owner_id=p_owner and app=p_id);
end $$;
create function public.muffly_outcome(p_owner uuid,p_id text,p_revision uuid,p_kind text,p_detail jsonb,p_request uuid)
returns uuid language plpgsql security definer set search_path='' as $$
begin
  if p_kind is null or p_kind !~ '^[a-z][a-z0-9_.-]{0,62}$' then raise exception 'Invalid outcome'; end if;
  perform muffly_private.record(p_owner,p_id,p_revision,p_kind,p_detail,p_request);
  return p_request;
end $$;

alter table muffly_private.apps enable row level security;
alter table muffly_private.state enable row level security;
alter table muffly_private.outcomes enable row level security;
alter table muffly_private.notifications enable row level security;
alter table muffly_private.work enable row level security;
revoke all on all tables in schema muffly_private from public,anon,authenticated,service_role;
revoke all on all functions in schema muffly_private from public,anon,authenticated,service_role;
revoke all on function public.muffly_shell(uuid),public.muffly_read(uuid,uuid),public.muffly_screen(uuid,text),
  public.muffly_save(uuid,text,uuid,jsonb,uuid),public.muffly_outcome(uuid,text,uuid,text,jsonb,uuid)
  from public,anon,authenticated,service_role;
grant execute on function public.muffly_shell(uuid),public.muffly_read(uuid,uuid),public.muffly_screen(uuid,text),
  public.muffly_save(uuid,text,uuid,jsonb,uuid),public.muffly_outcome(uuid,text,uuid,text,jsonb,uuid) to authenticated;
notify pgrst,'reload schema';
