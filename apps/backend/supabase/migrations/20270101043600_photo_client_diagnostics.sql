-- Diagnostic evidence only. No client report can advance a job or establish a save.
create table photos.client_events (
  owner_id uuid references auth.users on delete cascade,
  id uuid, job uuid not null, batch uuid, local boolean not null,
  stage text not null, code text not null, attempt int not null, bytes bigint, http smallint,
  occurred timestamptz not null, recorded timestamptz not null default clock_timestamp(),
  primary key(owner_id,id)
);
create index client_events_limit on photos.client_events(owner_id,recorded desc,id desc);
alter table photos.client_events enable row level security;
revoke all on photos.client_events from public,anon,authenticated,service_role;

create function public.photo_record_diagnostics(p_owner uuid,p_events jsonb)
returns text[] language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
  outcomes text[] := array[]::text[];
  e jsonb; item uuid; card uuid; stamp timestamptz; pre boolean;
begin
  if actor is null or actor is distinct from p_owner then
    raise exception 'Invalid owner' using errcode='42501';
  end if;
  if jsonb_typeof(p_events) is distinct from 'array' or jsonb_array_length(p_events) not between 1 and 32
      or octet_length(p_events::text)>16384 then raise exception 'Invalid diagnostic page'; end if;
  perform pg_advisory_xact_lock(hashtextextended('photo-diagnostics:'||actor::text,0));
  for e in select value from jsonb_array_elements(p_events) loop
    begin
      if jsonb_typeof(e)<>'object' or e->>'id' is null or e->>'job' is null
         or (e ? 'batch' and jsonb_typeof(e->'batch')<>'string')
         or e - array['id','job','batch','local','stage','code','occurred','attempt','bytes','http'] <> '{}'
         or not (e ?& array['id','job','local','stage','code','occurred','attempt'])
         or jsonb_typeof(e->'local')<>'boolean' or jsonb_typeof(e->'occurred')<>'number'
         or jsonb_typeof(e->'attempt')<>'number' or (e->>'attempt')::int not between 1 and 10000000
         or (e ? 'http' and (jsonb_typeof(e->'http')<>'number' or (e->>'http')::int not between 100 and 599))
         or (e ? 'bytes' and (jsonb_typeof(e->'bytes')<>'number' or (e->>'bytes')::bigint not between 0 and 1099511627776))
         or coalesce(e->>'stage','') not in ('source','copy','queue','manifest','preview','original','partPlan','partUpload','status','retry',
              'worker','download','cache','access','save','checkpoint','receipt')
         or coalesce(e->>'code','') not in ('started','ok','waitingWifi','backoff','queued','paused','resumed','tap','blocked',
              'localRetry','workerRetry','missing','oversized','invalid','storage','offline','timeout','cancelled',
              'permission','foreground','http','failed','interrupted','processing','verified','noEligible','processed')
        then raise exception 'Invalid diagnostic' using errcode='22023'; end if;
      item := (e->>'job')::uuid;
      card := (e->>'batch')::uuid;
      pre := (e->>'local')::boolean;
      stamp := to_timestamp((e->>'occurred')::double precision / 1000);
      if pre then
        -- These opaque correlations can exist before the first RPC. They carry no server authority.
        if e->>'stage' not in ('source','copy','queue','manifest','retry') then
          raise exception 'Invalid diagnostic' using errcode='22023'; end if;
      elsif not exists(select from photos.jobs j where j.owner_id=actor and j.id=item
                          and j.batch_id is not distinct from card) then
        raise exception 'Invalid diagnostic' using errcode='22023';
      end if;
      -- A delayed offline page may straddle expiry. Discard expired events without blocking newer ones.
      if stamp between now()-interval '7 days' and now()+interval '5 minutes' then
        insert into photos.client_events(owner_id,id,job,batch,local,stage,code,attempt,bytes,http,occurred)
          values(actor,(e->>'id')::uuid,item,card,pre,e->>'stage',e->>'code',(e->>'attempt')::int,
                 (e->>'bytes')::bigint,(e->>'http')::smallint,stamp)
          on conflict(owner_id,id) do nothing;
        outcomes := array_append(outcomes,'accepted');
      else
        outcomes := array_append(outcomes,'expired');
      end if;
    exception when data_exception then
      -- Missing and foreign jobs have identical outcomes. Authentication and
      -- unexpected database failures still abort the whole request.
      outcomes := array_append(outcomes,'rejected');
    end;
  end loop;
  delete from photos.client_events where owner_id=actor and
    (occurred<now()-interval '7 days' or id in (select id from photos.client_events
      where owner_id=actor order by recorded desc,id desc offset 4096));
  return outcomes;
end $$;
revoke all on function public.photo_record_diagnostics(uuid,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.photo_record_diagnostics(uuid,jsonb) to authenticated;

-- Same operator boundary as the existing batch report. Also works for a batch that never reached photo_begin.
create function photos.client_report(p_owner uuid,p_batch uuid)
returns table(job uuid,phone_only boolean,part int,frame int,server_stage text,receipt text,confirmed timestamptz,
              occurred timestamptz,recorded timestamptz,stage text,code text,attempt int,bytes bigint,http smallint)
language sql stable set search_path='' as $$
  select e.job,e.local,j.part::int,j.frame::int,j.stage::text,j.receipt::text,j.confirmed_at,
         e.occurred,e.recorded,e.stage,e.code,e.attempt,e.bytes,e.http
  from photos.client_events e left join photos.jobs j on not e.local and j.owner_id=e.owner_id and j.id=e.job
    and j.batch_id is not distinct from e.batch
  where e.owner_id=p_owner and e.batch is not distinct from p_batch
    and least(e.occurred,e.recorded)>=now()-interval '7 days'
  order by e.occurred,e.recorded,e.id
$$;
revoke all on function photos.client_report(uuid,uuid) from public,anon,authenticated,service_role;

do $$ begin
  if exists(select from pg_extension where extname='pg_cron') then
    perform cron.schedule('muffly-purge-photo-diagnostics','17 * * * *',
      $purge$delete from photos.client_events where least(occurred,recorded)<now()-interval '7 days'$purge$);
  end if;
end $$;
