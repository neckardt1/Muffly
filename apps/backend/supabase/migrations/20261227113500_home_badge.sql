-- One unread item for a published Home, optionally promoted to a normal alert.
-- Ordinary notices (null home_day) and the app's own badge remain independent.
alter table muffly_private.notifications add column home_day date,
  add unique(owner_id,home_day),
  add check (home_day is null or (target is not null and test_binding is null));
alter table muffly_push.devices add column home_stamp text;

create function muffly_private.unread(at_time timestamptz)
returns setof muffly_private.notifications language sql stable set search_path='' as $$
  select n.* from muffly_private.notifications n where n.read_at is null and
    (n.home_day is null or (n.home_day=(at_time at time zone 'America/Los_Angeles')::date
      and n.at<=at_time and exists(select from muffly_private.apps a
        where a.owner_id=n.owner_id and a.home and a.id=n.target and a.tier is distinct from 'link')))
$$;

-- Both writes are private operator SQL. A delayed task must supply the day
-- it prepared, and retrying either step cannot revive a reviewed Home.
create function muffly_private.home_ready(p_owner uuid,p_target text,p_day date)
returns uuid language sql set search_path='' as $$
  insert into muffly_private.notifications(owner_id,target,title,home_day)
    select owner_id,id,'Today is ready',p_day from muffly_private.apps
    where owner_id=p_owner and id=p_target and home and tier is distinct from 'link'
      and p_day=(now() at time zone 'America/Los_Angeles')::date
    on conflict(owner_id,home_day) do nothing returning id
$$;
create function muffly_private.remind_home(p_owner uuid,p_target text,p_day date,p_title text,p_body text)
returns uuid language sql set search_path='' as $$
  update muffly_private.notifications n set alert=true,at=now(),title=p_title,body=p_body,
    push_title=p_title,push_body=nullif(p_body,'')
  where n.owner_id=p_owner and n.target=p_target and n.home_day=p_day
    and n.read_at is null and not n.alert
    and exists(select from muffly_private.unread(now()) u where u.id=n.id)
  returning n.id
$$;
revoke all on function muffly_private.home_ready(uuid,text,date),
  muffly_private.remind_home(uuid,text,date,text,text) from public,anon,authenticated,service_role;

-- While quiet, show readiness on the Home tile only. After promotion, count
-- the same item in the inbox instead. Its ID lets a visible frame acknowledge it.
create or replace function public.muffly_shell(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  perform muffly_private.check_owner(p_owner);
  return (with builtin(id,title,position) as (values
    ('tasks','Tasks',10),('recall','Habits',20),('photos','Photos',30),('audiobooks','Audiobooks',40),
    ('nounly','Nounly',50),('alarm','Alarm',60),('sites','Sites',70)
  ), unread as (
    select * from muffly_private.unread(now()) n where n.owner_id=p_owner and n.at<=now()+interval '7 days'
      and (n.test_binding is null or exists (select from muffly_push.devices d where d.owner_id=p_owner
        and d.binding=n.test_binding and d.dot_session=(current_setting('request.jwt.claims')::jsonb->>'session_id')::uuid))
  ), registry as (
    select a.id,a.title,coalesce(a.position,b.position,100) as position,
      a.badge + case when not n.alert then 1 else 0 end badge,n.id ready,a.home,a.html is null as builtin,
      a.capabilities,a.photo_batch,a.revision::text,a.replaces,
      coalesce(a.tier,case when a.html is null or a.replaces is not null or a.home then 'primary' else 'secondary' end) tier
    from muffly_private.apps a left join builtin b on b.id=coalesce(a.replaces,a.id)
    left join unread n on n.home_day is not null and n.target=a.id
    where a.owner_id=p_owner and not exists (
      select from muffly_private.apps x where x.owner_id=p_owner and x.replaces=a.id)
    union all
    select id,title,position,0,null,false,true,'{}',null,'builtin',null,'primary'
      from builtin b where not exists (select from muffly_private.apps a where a.owner_id=p_owner and b.id in (a.id,a.replaces))
  )
  select jsonb_build_object('home',(select id from registry where home),
    'apps',(select jsonb_agg(to_jsonb(r)-'position'-'home' order by position,id) from registry r),
    'notifications',coalesce((select jsonb_agg(jsonb_build_object(
        'id',id,'title',title,'body',body,'target',target,'at',at,'alert',alert) order by at,id)
      from unread where home_day is null or alert),'[]')));
end $$;

create function muffly_push.badge_count(p_owner uuid,p_binding uuid,at_time timestamptz)
returns bigint language sql stable set search_path='' as $$
  select (select count(*) from muffly_private.unread(at_time) u
      where u.owner_id=p_owner and u.at<=at_time and (u.test_binding is null or u.test_binding=p_binding))
    + coalesce((select sum(a.badge) from muffly_private.apps a where a.owner_id=p_owner
        and a.tier is distinct from 'link'
        and not exists(select from muffly_private.apps x where x.owner_id=a.owner_id and x.replaces=a.id)),0)
$$;

create or replace function muffly_push.dot_pending(at_time timestamptz default now())
returns table(installation uuid,token text,sandbox boolean,kind text,stamp text,seen timestamptz,badge bigint,binding uuid)
language plpgsql stable set search_path='' as $$
begin
  return query select d.installation,d.token,d.sandbox,'dot'::text,n.id::text,d.seen,
    muffly_push.badge_count(d.owner_id,d.binding,at_time),d.binding
  from muffly_push.devices d join muffly_private.unread(at_time) n on n.owner_id=d.owner_id
  join auth.sessions s on s.id=d.dot_session and s.user_id=d.owner_id and s.oauth_client_id is null
    and (s.not_after is null or s.not_after>at_time)
  where d.seen>at_time-interval '90 days' and n.at>=d.dot_since and n.alert
    and (n.test_binding is null or n.test_binding=d.binding)
    and n.at<=at_time and n.at>at_time-interval '24 hours'
    and not exists(select from muffly_push.dot_accepted r where r.installation=d.installation and r.notice=n.id);
end $$;

-- A receipt is specific to the current sign-in and distinct from accepting
-- the later alert. A read, unpublish or day rollover sends the remaining total.
create function muffly_push.badge_pending(at_time timestamptz default now())
returns table(installation uuid,token text,sandbox boolean,kind text,stamp text,seen timestamptz,badge bigint,binding uuid)
language plpgsql stable set search_path='' as $$
begin
  return query select d.installation,d.token,d.sandbox,'badge'::text,wanted.stamp,d.seen,
    muffly_push.badge_count(d.owner_id,d.binding,at_time),d.binding
  from muffly_push.devices d
  join auth.sessions s on s.id=d.dot_session and s.user_id=d.owner_id and s.oauth_client_id is null
    and (s.not_after is null or s.not_after>at_time)
  left join lateral (
    select r.id from muffly_private.notifications r where r.owner_id=d.owner_id
      and r.home_day<=(at_time at time zone 'America/Los_Angeles')::date and r.at between d.dot_since and at_time
    order by r.home_day desc limit 1
  ) last_home on true
  left join muffly_private.unread(at_time) n on n.id=last_home.id
  cross join lateral (select d.binding::text||':'||coalesce(last_home.id::text,'removed')
    ||case when n.id is null then ':clear' else '' end as stamp) wanted
  where d.dot_since is not null and d.seen>at_time-interval '90 days'
    and (last_home.id is not null or starts_with(d.home_stamp,d.binding::text||':'))
    and n.alert is not true and d.home_stamp is distinct from wanted.stamp;
end $$;
revoke all on function muffly_private.unread(timestamptz),muffly_push.badge_count(uuid,uuid,timestamptz),
  muffly_push.badge_pending(timestamptz) from public,anon,authenticated,service_role;

create trigger home_due after insert or update of read_at on muffly_private.notifications
  for each row when (new.home_day is not null) execute function muffly_push.signal_due();
