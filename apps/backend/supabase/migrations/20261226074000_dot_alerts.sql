-- Keep the verified session private. The provider sees only a random binding
-- that stays stable when the same registration refreshes during a POST.
alter table muffly_push.devices add column dot_since timestamptz,
  add column dot_session uuid, add column binding uuid not null default gen_random_uuid();

-- Replace the signature instead of overloading the defaulted arguments.
drop function public.muffly_device(uuid,text,boolean);
create function public.muffly_device(p_installation uuid,p_token text default null,
  p_sandbox boolean default false,p_dot_alerts boolean default false)
returns void language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
  sid uuid := (current_setting('request.jwt.claims')::jsonb->>'session_id')::uuid;
begin
  if actor is null then raise exception using errcode='42501',message='Sign in required'; end if;
  if p_token is null then
    delete from muffly_push.devices where installation=p_installation and owner_id=actor;
    return;
  end if;
  delete from muffly_push.devices where token=p_token and installation<>p_installation;
  insert into muffly_push.devices as d(installation,owner_id,token,sandbox,seen,dot_since,dot_session)
    values (p_installation,actor,p_token,p_sandbox,clock_timestamp(),case when p_dot_alerts then now() end,sid)
    on conflict(installation) do update set owner_id=actor,token=p_token,sandbox=p_sandbox,dot_session=sid,
      seen=greatest(clock_timestamp(),d.seen+interval '1 microsecond'),
      binding=case when (d.owner_id,d.token,d.sandbox,d.dot_session)=(actor,p_token,p_sandbox,sid)
        then d.binding else excluded.binding end,
      photo_ready=case when d.owner_id=actor then d.photo_ready end,
      reminded=case when d.owner_id=actor then d.reminded end,
      dot_since=case when p_dot_alerts and d.owner_id=actor and d.dot_session=sid
        then coalesce(d.dot_since,now()) else excluded.dot_since end;
end $$;

create function public.muffly_alerts(p_installation uuid,p_enabled boolean)
returns void language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
  sid uuid := (current_setting('request.jwt.claims')::jsonb->>'session_id')::uuid;
begin
  update muffly_push.devices set dot_session=sid,
    binding=case when dot_session=sid then binding else gen_random_uuid() end,
    dot_since=case when p_enabled and dot_session=sid then coalesce(dot_since,now()) when p_enabled then now() end,
    seen=greatest(clock_timestamp(),seen+interval '1 microsecond')
    where installation=p_installation and owner_id=actor and seen>now()-interval '90 days';
  if not found then raise exception using errcode='42501',message='No active device for this account'; end if;
end $$;
revoke all on function public.muffly_device(uuid,text,boolean,boolean),public.muffly_alerts(uuid,boolean)
  from public,anon,authenticated,service_role;
grant execute on function public.muffly_device(uuid,text,boolean,boolean),public.muffly_alerts(uuid,boolean)
  to authenticated;

-- APNs acceptance is per installation, not a read receipt. Retain it through
-- device registration changes, and discard it when the notice is removed.
create table muffly_push.dot_accepted (
  installation uuid, notice uuid references muffly_private.notifications(id) on delete cascade,
  primary key(installation,notice)
);
alter table muffly_push.dot_accepted enable row level security;
revoke all on muffly_push.dot_accepted from public,anon,authenticated,service_role;

-- Keep the legacy provider's pending() stream unchanged during rollout.
create function muffly_push.dot_pending(at_time timestamptz default now())
returns table(installation uuid,token text,sandbox boolean,kind text,stamp text,seen timestamptz,badge bigint,binding uuid)
language plpgsql stable set search_path='' as $$
begin
  return query select d.installation,d.token,d.sandbox,'dot'::text,n.id::text,d.seen,
    (select count(*) from muffly_private.notifications u
        where u.owner_id=d.owner_id and u.read_at is null and u.at<=at_time)
    + coalesce((select sum(a.badge) from muffly_private.apps a where a.owner_id=d.owner_id
        and not exists(select from muffly_private.apps x where x.owner_id=a.owner_id and x.replaces=a.id)),0),d.binding
  from muffly_push.devices d join muffly_private.notifications n on n.owner_id=d.owner_id
  join auth.sessions s on s.id=d.dot_session and s.user_id=d.owner_id and s.oauth_client_id is null
    and (s.not_after is null or s.not_after>at_time)
  where d.seen>at_time-interval '90 days' and n.at>=d.dot_since and n.alert and n.read_at is null
    and n.at<=at_time and n.at>at_time-interval '24 hours'
    and not exists(select from muffly_push.dot_accepted r where r.installation=d.installation and r.notice=n.id);
end $$;
revoke all on function muffly_push.dot_pending(timestamptz) from public,anon,authenticated,service_role;
