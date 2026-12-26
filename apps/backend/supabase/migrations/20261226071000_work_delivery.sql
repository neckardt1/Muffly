-- Each connection has its own challenge-verified destination. A work ID is
-- stable across retries; an attempt ID grants just one short-lived claim.
create table muffly_private.listeners (
  owner_id uuid references auth.users on delete cascade, client_id uuid references neckardt_mcp.clients on delete cascade,
  session_id uuid not null, consent_id uuid not null, id text not null, url text not null,
  secret text not null, expires_at timestamptz not null, primary key(owner_id,client_id)
);
create table muffly_private.deliveries (
  work_id uuid references muffly_private.work on delete cascade, owner_id uuid, client_id uuid,
  attempt uuid unique, claimed boolean not null default false, attempts integer not null default 0,
  retry_after timestamptz not null default now(), accepted_at timestamptz,
  primary key(work_id,client_id),
  foreign key(owner_id,client_id) references muffly_private.listeners on delete cascade
);
alter table muffly_private.listeners enable row level security;
alter table muffly_private.deliveries enable row level security;
revoke all on muffly_private.listeners,muffly_private.deliveries from public,anon,authenticated,service_role;

-- Called on insert and subscription. The slow retry also repairs an interrupted
-- dispatch. Missing Vault/pg_net must never roll back editorial work.
create function muffly_private.dispatch(p_owner uuid default null) returns void
language plpgsql set search_path='' as $$
declare dispatch_url text; dispatch_secret text; next_id uuid;
begin
  insert into muffly_private.deliveries(work_id,owner_id,client_id)
    select w.id,w.owner_id,l.client_id from muffly_private.work w join muffly_private.listeners l using(owner_id)
    where w.resolved_at is null and l.expires_at>now() and (p_owner is null or w.owner_id=p_owner)
    on conflict do nothing;
  for next_id in
    update muffly_private.deliveries d set attempt=gen_random_uuid(),claimed=false,attempts=d.attempts+1,
      retry_after=now()+case when d.attempts<2 then interval '1 minute' when d.attempts<4 then interval '30 minutes' else interval '3 hours' end
    from muffly_private.work w,muffly_private.listeners l
    where w.id=d.work_id and w.resolved_at is null and w.owner_id=d.owner_id and d.accepted_at is null
      and d.retry_after<=now() and (p_owner is null or d.owner_id=p_owner)
      and l.owner_id=d.owner_id and l.client_id=d.client_id and l.expires_at>now()
      and l.consent_id=photos.subscription_consent(l.owner_id,l.client_id,l.session_id)
    returning d.attempt
  loop
    if dispatch_url is null then
      select decrypted_secret into strict dispatch_url from vault.decrypted_secrets where name='habit_notify_dispatch_url';
      select decrypted_secret into strict dispatch_secret from vault.decrypted_secrets where name='habit_notify_dispatch_secret';
      if dispatch_url !~ '^https://[a-z0-9]+\.supabase\.co/functions/v1/neckardt-apps-mcp/deliver$'
        or coalesce(length(dispatch_secret),0)<32 then raise exception 'Invalid dispatch configuration'; end if;
    end if;
    perform net.http_post(url:=dispatch_url,body:=jsonb_build_object('work_delivery_id',next_id),
      headers:=jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||dispatch_secret),
      timeout_milliseconds:=15000);
  end loop;
exception when others then
  raise warning 'Muffly work remains in inbox after dispatch failure (%)',sqlstate;
end $$;
create function muffly_private.new_work() returns trigger language plpgsql security definer set search_path='' as $$
begin
  perform muffly_private.dispatch(new.owner_id);
  return new;
end $$;
create trigger dispatch after insert on muffly_private.work for each row execute function muffly_private.new_work();

create function public.muffly_notify(action text,payload jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := (payload->>'owner_id')::uuid; client uuid := (payload->>'client_id')::uuid;
  sid uuid := (payload->>'session_id')::uuid; consent uuid; claimed_row jsonb; previous muffly_private.listeners;
begin
  case action
  when 'subscribe' then
    consent := photos.subscription_consent(actor,client,sid);
    if consent is null then raise exception 'Inactive subscription session'; end if;
    select * into previous from muffly_private.listeners where owner_id=actor and client_id=client for update;
    insert into muffly_private.listeners(owner_id,client_id,session_id,consent_id,id,url,secret,expires_at)
      values(actor,client,sid,consent,payload->>'id',payload->>'url',payload->>'secret',
        least((payload->>'expires_at')::timestamptz,now()+interval '24 hours'))
    on conflict(owner_id,client_id) do update set id=excluded.id,session_id=sid,consent_id=consent,
      url=excluded.url,secret=excluded.secret,expires_at=excluded.expires_at;
    -- A new destination or session needs unresolved work, even when the
    -- previous endpoint accepted it. An ordinary renewal stays quiet.
    if previous.expires_at<=now() or (previous.id,previous.session_id,previous.consent_id,previous.url)
      is distinct from (payload->>'id',sid,consent,payload->>'url') then
      update muffly_private.deliveries d set retry_after=now(),accepted_at=null
        where d.owner_id=actor and d.client_id=client
          and exists(select from muffly_private.work w where w.id=d.work_id and w.resolved_at is null);
    end if;
    perform muffly_private.dispatch(actor);
  when 'unsubscribe' then
    delete from muffly_private.listeners where owner_id=actor and client_id=client and session_id=sid and id=payload->>'id';
  when 'claim' then
    update muffly_private.deliveries d set claimed=true
      from muffly_private.work w,muffly_private.listeners l
      where d.attempt=(payload->>'delivery_id')::uuid and not d.claimed and d.accepted_at is null
        and w.id=d.work_id and w.owner_id=d.owner_id and w.resolved_at is null
        and l.owner_id=d.owner_id and l.client_id=d.client_id and l.expires_at>now()
        and l.consent_id=photos.subscription_consent(l.owner_id,l.client_id,l.session_id)
      returning jsonb_build_object('url',l.url,'secret',l.secret,'subscription_id',l.id,
        'delivery_id',d.attempt,'work_id',w.id,'kind',w.kind,'reference',w.reference,'finished_at',w.created_at)
      into claimed_row;
    return claimed_row;
  when 'ack' then
    update muffly_private.deliveries set accepted_at=now() where attempt=(payload->>'delivery_id')::uuid
      and claimed and accepted_at is null and (payload->>'http_status')::int between 200 and 299;
  else raise exception 'Unknown notification action';
  end case;
  return 'true'::jsonb;
end $$;
revoke all on function muffly_private.dispatch(uuid),muffly_private.new_work(),public.muffly_notify(text,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function public.muffly_notify(text,jsonb) to service_role;
do $$
begin
  if exists(select from pg_extension where extname='pg_cron') then
    perform cron.schedule('muffly-retry-unsent','*/15 * * * *','select muffly_private.dispatch()');
  end if;
end $$;
notify pgrst,'reload schema';
