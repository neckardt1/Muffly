-- The camera import is the editorial unit. Bursts remain resumable transport units.
create table photos.batches (
  owner_id uuid references auth.users on delete cascade, id uuid, parts integer not null check(parts>0),
  created timestamptz not null default now(), ready_at timestamptz,
  phase text not null default 'previews' check (phase in ('previews','edits','ready')),
  ticket uuid unique, until_at timestamptz, focus uuid[], preview_set uuid, edit_set uuid, primary key(owner_id,id)
);
alter table photos.batches enable row level security;
revoke all on photos.batches from public,anon,authenticated,service_role;
alter table photos.jobs add column batch_id uuid, add column part integer,
  add column frame integer, add column rendered boolean not null default false,
  add foreign key(owner_id,batch_id) references photos.batches on delete cascade;
create unique index camera_batch_parts on photos.jobs(owner_id,batch_id,part) where part is not null;
create unique index camera_edit_frames on photos.jobs(owner_id,batch_id,frame) where frame is not null;
create index camera_batch_members on photos.jobs(owner_id,batch_id) where batch_id is not null;

create function public.photo_begin_batch(p_job uuid,p_formats text[],p_batch uuid,p_part int,p_count int)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  if p_part is null or p_part<0 or p_part>=p_count or p_count not between 1 and 10000
    or p_batch is null then raise exception 'Invalid batch'; end if;
  insert into photos.batches(owner_id,id,parts) values(actor,p_batch,p_count) on conflict do nothing;
  if not exists(select 1 from photos.batches where owner_id=actor and id=p_batch and parts=p_count for update)
    then raise exception 'Batch changed'; end if;
  if exists(select 1 from photos.jobs where owner_id=actor and id=p_job) then
    if not exists(select 1 from photos.jobs where owner_id=actor and id=p_job and batch_id=p_batch
        and part=p_part and formats=p_formats) then raise exception 'Batch changed'; end if;
  else
    perform public.photo_begin_shortlist(p_job,p_formats);
    update photos.jobs set batch_id=p_batch,part=p_part
      where owner_id=actor and id=p_job and stage='previews' and batch_id is null;
    if not found then raise exception 'Job conflict'; end if;
  end if;
  return public.photo_status(p_job);
end $$;

create function public.photo_batch_focus(p_batches uuid[]) returns jsonb
language sql stable security definer set search_path='' as $$
  select coalesce(jsonb_object_agg(b.id,b.focus),'{}'::jsonb)
  from photos.batches b where b.owner_id=(select neckardt_mcp.browser_owner())
    and b.id=any(p_batches) and b.focus is not null
$$;
revoke all on function public.photo_begin_batch(uuid,text[],uuid,int,int), public.photo_batch_focus(uuid[])
  from public,anon,authenticated,service_role;
grant execute on function public.photo_begin_batch(uuid,text[],uuid,int,int), public.photo_batch_focus(uuid[])
  to authenticated;

-- The worker sees per-job storage tickets. Publishing requires a live batch
-- lease and commits every surviving member in one transaction.
create function photos.finish_batch(lease uuid, picks jsonb) returns boolean
language plpgsql set search_path='' as $$
declare b photos.batches; j photos.jobs; item jsonb; chosen jsonb;
  edited int := 0; base int := 0; child uuid; decision text; score int;
begin
  select * into b from photos.batches where ticket=lease and until_at>clock_timestamp() for update;
  if not found then return false; end if;
  if b.phase='previews' then
    for j in select * from photos.jobs where owner_id=b.owner_id and batch_id=b.id and part is not null order by part for update loop
      if j.stage='selecting' then
        chosen := '[]'::jsonb;
        for item in select value from jsonb_array_elements(picks) where (value->>'frame')::int between base+1 and base+cardinality(j.formats) loop
          child := gen_random_uuid();
          chosen := chosen || jsonb_build_object('job',child,'pick',(item->>'frame')::int-base-1);
          insert into photos.jobs(owner_id,id,source_job,batch_id,frame,formats,stage,pick)
            values(b.owner_id,child,j.id,b.id,(item->>'frame')::int,
                   array[j.formats[(item->>'frame')::int-base]],'need_raw',0);
          edited := edited + 1;
        end loop;
        update photos.jobs set stage=case when chosen='[]'::jsonb then 'rejected' else 'ranked' end,
          choices=chosen,detail=null,ticket=null,until_at=null where owner_id=b.owner_id and id=j.id;
      end if;
      base := base + cardinality(j.formats);
    end loop;
  else
    for j in select * from photos.jobs where owner_id=b.owner_id and batch_id=b.id and rendered
      and stage='developing' for update loop
      select value into item from jsonb_array_elements(picks) where (value->>'frame')::int=j.frame;
      decision := item->>'decision';
      score := (item->>'score_tenths')::int;
      if item is not null and (decision not in ('save','review') or score not between 10 and 100
        or decision is null or score is null) then raise exception 'Invalid curation'; end if;
      update photos.jobs set stage=case when item is null then 'rejected' else 'ready' end,
        verdict=case when item is null then null else jsonb_build_object('decision',decision,
          'score',(score+5)/10,'score_tenths',score) end,detail=null,ticket=null,until_at=null
        where owner_id=b.owner_id and id=j.id;
    end loop;
  end if;
  update photos.batches set ticket=null,until_at=null,
    preview_set=case when b.phase='previews' then lease else preview_set end,
    edit_set=case when b.phase='edits' then lease else edit_set end,
    phase=case when edited>0 then 'edits' else 'ready' end,
    ready_at=case when edited=0 then clock_timestamp() end where owner_id=b.owner_id and id=b.id;
  return true;
end $$;
revoke all on function photos.finish_batch(uuid,jsonb) from public,anon,authenticated,service_role;
create or replace function public.photo_edit_queue(p_jobs uuid[]) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  return (select coalesce(jsonb_object_agg(j.id, case
    when (j.rendered and j.stage='developing') or j.stage in ('ready','saved','rejected') then 'edited'
    when j.stage='developing' then
      case when j.ticket is not null and j.until_at>now() then 'active' else 'queued' end
    when j.stage='need_raw' and exists (
      select 1 from storage.objects where bucket_id='photos' and name=photos.raw_path(j)
    ) then 'queued'
    when j.stage in ('failed','cancelled') then 'blocked'
    else 'waiting' end), '{}'::jsonb)
  from photos.jobs j
  where j.owner_id=(select neckardt_mcp.browser_owner()) and j.source_job is not null
    and j.id=any(p_jobs));
end
$$;
revoke all on function public.photo_edit_queue(uuid[]) from public,anon,authenticated,service_role;
grant execute on function public.photo_edit_queue(uuid[]) to authenticated;

-- One actionable retry per failed comparison. Other cards keep moving.
create function photos.fail_batch(lease uuid) returns void language plpgsql set search_path='' as $$
declare b photos.batches;
begin
  update photos.batches set ticket=null,until_at=null where ticket=lease and until_at>now() returning * into b;
  if not found then return; end if;
  update photos.jobs set stage='failed',ticket=null,until_at=null,rendered=false,
    detail='Batch comparison failed. Retry to compare the import again.'
  where owner_id=b.owner_id and id=(select id from photos.jobs
    where owner_id=b.owner_id and batch_id=b.id and stage in ('selecting','developing')
    order by part,frame limit 1);
  update photos.jobs set ticket=null,until_at=null,detail='Waiting for batch retry'
    where owner_id=b.owner_id and batch_id=b.id and stage in ('selecting','developing');
end $$;
revoke all on function photos.fail_batch(uuid) from public,anon,authenticated,service_role;

-- Parents may finish while the phone is offline. Skipping such a part must
-- also release its unclaimed children, or this card can wait forever.
create or replace function public.photo_action(p_job uuid,p_action text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  update photos.jobs set stage=case
    when p_action='retry' then case when pick is null then 'previews' else 'need_raw' end
    else p_action end,detail=null,ticket=null,until_at=null
  where owner_id=actor and id=p_job and (
    (p_action='saved' and stage='ready') or (p_action='retry' and stage='failed')
    or (p_action='cancelled' and stage not in ('saved','rejected','cancelled')));
  if found and p_action='cancelled' then
    update photos.jobs set stage='cancelled',ticket=null,until_at=null
    where owner_id=actor and source_job=p_job and batch_id is not null and stage='need_raw';
  end if;
  return public.photo_status(p_job);
end $$;

-- Subscribe a verified session to counts only. The private inbox remains
-- available independently of the callback and the phone's download receipts.
create table photos.listeners (
  owner_id uuid references auth.users on delete cascade, client_id uuid references neckardt_mcp.clients on delete cascade,
  session_id uuid not null, consent_id uuid not null, registration uuid unique default gen_random_uuid(),
  id text not null, url text not null, secret text not null, expires_at timestamptz not null,
  primary key(owner_id,client_id)
);
alter table photos.listeners enable row level security;
revoke all on photos.listeners from public,anon,authenticated,service_role;
alter table photos.batches add column registration uuid, add column delivery_id uuid unique, add column delivery text;

create function photos.subscription_consent(actor uuid,client uuid,sid uuid) returns uuid
language plpgsql stable set search_path='' as $$
begin
  return (select g.id from neckardt_mcp.clients c
    join auth.oauth_clients ac on ac.id=c.client_id and ac.deleted_at is null and ac.redirect_uris=c.callback_url
      and ac.registration_type='manual' and ac.client_type='public' and ac.token_endpoint_auth_method='none'
    join auth.oauth_consents g on g.user_id=actor and g.client_id=c.client_id and g.revoked_at is null
    join auth.sessions s on s.user_id=actor and s.oauth_client_id=c.client_id and s.id=sid
    where c.client_id=client and c.subscriptions and (c.owner_id is null or c.owner_id=actor)
      and (s.not_after is null or s.not_after>now()));
end $$;

create function public.photo_notify(action text,payload jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := (payload->>'owner_id')::uuid; client uuid := (payload->>'client_id')::uuid;
  sid uuid := (payload->>'session_id')::uuid; consent uuid; b photos.batches; l photos.listeners;
begin
  case action
  when 'subscribe' then
    consent := photos.subscription_consent(actor,client,sid);
    if consent is null then raise exception 'Inactive subscription session'; end if;
    insert into photos.listeners(owner_id,client_id,session_id,consent_id,id,url,secret,expires_at)
      values(actor,client,sid,consent,payload->>'id',payload->>'url',payload->>'secret',
        least((payload->>'expires_at')::timestamptz,now()+interval '24 hours'))
    on conflict(owner_id,client_id) do update set id=excluded.id,session_id=sid,consent_id=consent,
      url=excluded.url,secret=excluded.secret,expires_at=excluded.expires_at,
      registration=case when photos.listeners.id=excluded.id and photos.listeners.session_id=sid
        and photos.listeners.consent_id=consent then photos.listeners.registration else gen_random_uuid() end;
  when 'unsubscribe' then
    delete from photos.listeners where owner_id=actor and client_id=client and id=payload->>'id';
  when 'claim' then
    update photos.batches set delivery='claimed' where delivery_id=(payload->>'delivery_id')::uuid
      and delivery='pending' returning * into b;
    if not found then return null; end if;
    select * into l from photos.listeners where registration=b.registration and owner_id=b.owner_id
      and expires_at>now() and consent_id=photos.subscription_consent(owner_id,client_id,session_id);
    if not found then return null; end if;
    return (select jsonb_build_object('url',l.url,'secret',l.secret,'subscription_id',l.id,
      'delivery_id',b.delivery_id,'batch_id',b.id,'finished_at',b.ready_at,
      'shortlisted',count(*),'keepers',count(*) filter(where verdict->>'decision'='save'),
      'alternatives',count(*) filter(where verdict->>'decision'='review'))
      from photos.jobs where owner_id=b.owner_id and batch_id=b.id and frame is not null and stage<>'cancelled');
  when 'ack' then
    update photos.batches set delivery=case when (payload->>'http_status')::int between 200 and 299
      then 'accepted' else 'failed' end where delivery_id=(payload->>'delivery_id')::uuid and delivery='claimed';
  else raise exception 'Unknown notification action';
  end case;
  return 'true'::jsonb;
end $$;

create function photos.notify_ready() returns trigger language plpgsql security definer set search_path='' as $$
declare dispatch_url text; dispatch_secret text;
begin
  select registration into new.registration from photos.listeners
    where owner_id=new.owner_id and expires_at>now() order by expires_at desc limit 1;
  if new.registration is null then return new; end if;
  new.delivery_id := gen_random_uuid();
  new.delivery := 'pending';
  select decrypted_secret into strict dispatch_url from vault.decrypted_secrets where name='habit_notify_dispatch_url';
  select decrypted_secret into strict dispatch_secret from vault.decrypted_secrets where name='habit_notify_dispatch_secret';
  if dispatch_url !~ '^https://[a-z0-9]+\.supabase\.co/functions/v1/neckardt-apps-mcp/deliver$'
     or coalesce(length(dispatch_secret),0)<32 then raise exception 'Invalid dispatch configuration'; end if;
  perform net.http_post(url:=dispatch_url,body:=jsonb_build_object('photo_delivery_id',new.delivery_id),
    headers:=jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||dispatch_secret),
    timeout_milliseconds:=15000);
  return new;
exception when others then
  new.delivery := 'failed';
  return new;
end $$;
create trigger photos_ready before update of ready_at on photos.batches for each row
  when (old.ready_at is null and new.ready_at is not null) execute function photos.notify_ready();

revoke all on function photos.subscription_consent(uuid,uuid,uuid),photos.notify_ready(),public.photo_notify(text,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function public.photo_notify(text,jsonb) to service_role;
notify pgrst,'reload schema';
