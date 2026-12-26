alter table muffly_private.apps add column tier text check(tier in ('primary','secondary','link'));
alter table muffly_private.notifications add column test_binding uuid;

-- Placement is independent of URL access. Keep all entries in the authenticated directory.
create or replace function public.muffly_shell(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  perform muffly_private.check_owner(p_owner);
  return (with builtin(id,title,position) as (values
    ('tasks','Tasks',10),('recall','Habits',20),('photos','Photos',30),('audiobooks','Audiobooks',40),
    ('nounly','Nounly',50),('alarm','Alarm',60),('sites','Sites',70)
  ), registry as (
    select a.id,a.title,coalesce(a.position,b.position,100) as position,a.badge,a.home,a.html is null as builtin,
      a.capabilities,a.photo_batch,a.revision::text,a.replaces,
      coalesce(a.tier,case when a.html is null or a.replaces is not null or a.home then 'primary' else 'secondary' end) tier
    from muffly_private.apps a left join builtin b on b.id=coalesce(a.replaces,a.id)
    where a.owner_id=p_owner and not exists (
      select from muffly_private.apps x where x.owner_id=p_owner and x.replaces=a.id)
    union all
    select id,title,position,0,false,true,'{}',null,'builtin',null,'primary'
      from builtin b where not exists (select from muffly_private.apps a where a.owner_id=p_owner and b.id in (a.id,a.replaces))
  )
  select jsonb_build_object('home',(select id from registry where home),
    'apps',(select jsonb_agg(to_jsonb(r)-'position'-'home' order by position,id) from registry r),
    'notifications',coalesce((select jsonb_agg(jsonb_build_object(
        'id',id,'title',title,'body',body,'target',target,'at',at,'alert',alert) order by at,id)
      from muffly_private.notifications n where n.owner_id=p_owner and n.read_at is null and n.at<=now()+interval '7 days'
        and (n.test_binding is null or exists (select from muffly_push.devices d where d.owner_id=p_owner
          and d.binding=n.test_binding and d.dot_session=(current_setting('request.jwt.claims')::jsonb->>'session_id')::uuid))),'[]')));
end $$;

-- A diagnostic push is bound to this installation and sign-in. Retrying a
-- request within one minute returns its notice, even after acknowledgement.
create function public.muffly_test_alert(p_owner uuid,p_installation uuid) returns uuid
language plpgsql security definer set search_path='' as $$
declare binding_id uuid; result uuid;
begin
  perform muffly_private.check_owner(p_owner);
  select d.binding into binding_id from muffly_push.devices d
    where d.owner_id=p_owner and d.installation=p_installation
      and d.dot_session=(current_setting('request.jwt.claims')::jsonb->>'session_id')::uuid
      and not d.sandbox and d.dot_since is not null and d.seen>now()-interval '90 days'
    for update;
  if not found then
    raise exception using errcode='42501',message='Enable alerts on this signed-in iPhone first';
  end if;
  select n.id into result from muffly_private.notifications n
    where n.owner_id=p_owner and n.test_binding=binding_id and n.at>now()-interval '1 minute'
    order by n.at desc limit 1;
  if result is null then
    insert into muffly_private.notifications(owner_id,title,body,alert,test_binding)
      values(p_owner,'Push test','You requested a test push from Muffly.',true,binding_id)
      returning id into result;
  end if;
  return result;
end $$;
revoke all on function public.muffly_test_alert(uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function public.muffly_test_alert(uuid,uuid) to authenticated;

create or replace function muffly_push.dot_pending(at_time timestamptz default now())
returns table(installation uuid,token text,sandbox boolean,kind text,stamp text,seen timestamptz,badge bigint,binding uuid)
language plpgsql stable set search_path='' as $$
begin
  return query select d.installation,d.token,d.sandbox,'dot'::text,n.id::text,d.seen,
    (select count(*) from muffly_private.notifications u
        where u.owner_id=d.owner_id and u.read_at is null and u.at<=at_time
          and (u.test_binding is null or u.test_binding=d.binding))
    + coalesce((select sum(a.badge) from muffly_private.apps a where a.owner_id=d.owner_id
        and a.tier is distinct from 'link'
        and not exists(select from muffly_private.apps x where x.owner_id=a.owner_id and x.replaces=a.id)),0),d.binding
  from muffly_push.devices d join muffly_private.notifications n on n.owner_id=d.owner_id
  join auth.sessions s on s.id=d.dot_session and s.user_id=d.owner_id and s.oauth_client_id is null
    and (s.not_after is null or s.not_after>at_time)
  where d.seen>at_time-interval '90 days' and n.at>=d.dot_since and n.alert and n.read_at is null
    and (n.test_binding is null or n.test_binding=d.binding)
    and n.at<=at_time and n.at>at_time-interval '24 hours'
    and not exists(select from muffly_push.dot_accepted r where r.installation=d.installation and r.notice=n.id);
end $$;
revoke all on function muffly_push.dot_pending(timestamptz) from public,anon,authenticated,service_role;

-- A payload-free hint after commit. The queue remains authoritative for
-- devices, preferences, future dates and recovery after a missed signal.
create function muffly_push.signal_due() returns trigger language plpgsql set search_path='' as $$
begin
  perform pg_notify('muffly_push_due','');
  return null;
end $$;
revoke all on function muffly_push.signal_due() from public,anon,authenticated,service_role;
create trigger signal_due after insert or update of at,alert,read_at on muffly_private.notifications
  for each row when (new.alert and new.read_at is null and new.at<=clock_timestamp())
  execute function muffly_push.signal_due();

notify pgrst,'reload schema';
