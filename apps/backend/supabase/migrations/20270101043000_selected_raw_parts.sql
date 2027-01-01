-- Only selected camera children may opt into multipart. A partial upload
-- never creates a legacy RAW object, even while older workers are running.
alter table photos.jobs add column raw_manifest jsonb;

create function photos.raw_ready(j photos.jobs) returns boolean
language plpgsql stable set search_path='' as $$
begin
  if j.raw_manifest is not null then return j.raw_manifest ? 'complete_at'; end if;
  return exists(select from storage.objects where bucket_id='photos' and name=photos.raw_path(j));
end $$;
revoke all on function photos.raw_ready(photos.jobs) from public,anon,authenticated,service_role;

-- The same call reserves the immutable manifest, resumes it, and seals it
-- under the job lock when every expected object has arrived. Zero-based parts.
create function public.photo_raw_parts(p_owner uuid,p_job uuid,p_bytes int,p_sha256 text,p_parts text[])
returns integer[] language plpgsql security definer set search_path='' as $$
declare
  actor uuid := neckardt_mcp.browser_owner();
  j photos.jobs; manifest jsonb; missing integer[] := '{}';
  chunk constant int := 33554432;
  actual bigint;
begin
  if actor is distinct from p_owner then raise exception 'Account changed'; end if;
  if p_bytes is null or p_bytes not between 52428801 and 134217728
      or p_sha256 is null or p_sha256 !~ '^[a-f0-9]{64}$'
      or cardinality(p_parts) is distinct from 1+(p_bytes-1)/chunk
      or array_ndims(p_parts)<>1 or array_lower(p_parts,1)<>1
      or exists(select from unnest(p_parts) h where h is null or h !~ '^[a-f0-9]{64}$')
    then raise exception 'Invalid RAW manifest'; end if;

  select * into j from photos.jobs where owner_id=actor and id=p_job and source_job is not null
    and frame is not null and pick=0 and formats[1] in ('arw','dng') for update;
  if not found then raise exception 'Selected RAW unavailable'; end if;
  manifest := jsonb_build_object('bytes',p_bytes,'sha256',p_sha256,'parts',p_parts);
  if j.raw_manifest is not null and j.raw_manifest-'complete_at' <> manifest
    then raise exception using errcode='PT422',message='RAW manifest changed'; end if;
  if j.raw_manifest ? 'complete_at' then return '{}'; end if;
  if j.stage<>'need_raw' or exists(select from storage.objects
      where bucket_id='photos' and name=photos.raw_path(j))
    then raise exception 'Selected RAW unavailable'; end if;
  for i in 0..cardinality(p_parts)-1 loop
    select (metadata->>'size')::bigint into actual from storage.objects
      where bucket_id='photos' and name=photos.raw_path(j)||'.part'||i;
    if not found then missing := array_append(missing,i);
    elsif actual is distinct from least(chunk,p_bytes-i*chunk) then
      raise exception using errcode='PT422',message='Invalid RAW part length';
    end if;
  end loop;
  if cardinality(missing)=0 then
    manifest := manifest||jsonb_build_object('complete_at',clock_timestamp());
  end if;
  if j.raw_manifest is distinct from manifest then
    update photos.jobs set raw_manifest=manifest where owner_id=actor and id=p_job;
  end if;
  return missing;
end $$;
revoke all on function public.photo_raw_parts(uuid,uuid,int,text,text[]) from public,anon,authenticated,service_role;
grant execute on function public.photo_raw_parts(uuid,uuid,int,text,text[]) to authenticated;

create function photos.raw_input(j photos.jobs, p_name text) returns boolean
language sql immutable set search_path='' as $$
  select case when j.raw_manifest is null then p_name=photos.raw_path(j)
    else exists(select from generate_series(0,jsonb_array_length(j.raw_manifest->'parts')-1) i
      where p_name=photos.raw_path(j)||'.part'||i) end
$$;
revoke all on function photos.raw_input(photos.jobs,text) from public,anon,authenticated,service_role;

-- Limit active renders to declared RAWs. Preserve terminal prefix cleanup
-- even when a legacy object no longer matches the job's current pick.
create or replace function public.photo_worker_access(p_name text,p_op text) returns boolean
language sql stable security definer set search_path='' as $$
  select exists(select 1 from photos.jobs j where
    j.ticket::text=nullif(current_setting('request.headers',true),'')::jsonb->>'x-photo-ticket'
    and j.until_at>now() and starts_with(p_name,photos.prefix(j))
    and (j.stage<>'developing' or not starts_with(p_name,photos.prefix(j)||'raw/')
         or photos.raw_input(j,p_name))
    and (p_op='read' or (p_op='write' and j.stage='developing' and not j.rendered and
        (p_name=photos.export_path(j,'result') or j.direction is not null and p_name=photos.export_path(j,'review')))
      or (p_op='delete' and (j.stage in ('saved','cancelled','rejected','ranked') or
        j.stage='ready' and j.available_at is not null and
        p_name not in (photos.export_path(j,'review'),photos.export_path(j,'result'))))))
$$;

create or replace function public.photo_access(p_name text,p_write boolean) returns boolean
language plpgsql volatile security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs;
begin
  if p_write then
    -- Serialize an insert against manifest registration and cancellation.
    select * into j from photos.jobs where owner_id=actor and id::text=split_part(p_name,'/',2) for share;
  else
    select * into j from photos.jobs where owner_id=actor and id::text=split_part(p_name,'/',2);
  end if;
  if not found then return false; end if;
  if not p_write then return j.stage='ready' and (p_name=photos.export_path(j,'result') or
    j.direction is not null and j.verdict->>'decision'='review' and p_name=photos.export_path(j,'review')); end if;
  return (j.stage='previews' and exists(select 1 from generate_series(0,cardinality(j.formats)-1) i
    where p_name=photos.prefix(j)||'preview/'||i||'.jpg'))
    or (j.stage='need_raw' and (j.raw_manifest is null or not (j.raw_manifest ? 'complete_at'))
        and photos.raw_input(j,p_name));
end $$;

-- Storage may preflight writes before it knows the length. Cap each actual
-- part at insert and require the exact length again before sealing.
do $$
begin
  if exists(select from information_schema.columns where table_schema='storage'
      and table_name='objects' and column_name='metadata') then
    create policy photo_part_length on storage.objects as restrictive for insert to authenticated
      with check(case when bucket_id='photos' and name like '%.part_' and metadata->>'size' is not null
        then (metadata->>'size')::bigint between 1 and 33554432 else true end);
  end if;
end $$;

create or replace function public.photo_status(p_job uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs; missing integer[] := '{}'; b photos.batches;
begin
  select * into j from photos.jobs where owner_id=actor and id=p_job;
  if not found then raise exception using errcode='42501',message='Job unavailable'; end if;
  if j.stage='previews' then missing:=photos.missing(j); end if;
  select * into b from photos.batches where owner_id=actor and id=j.batch_id;
  return jsonb_build_object('stage',j.stage,'pick',j.pick,'detail',j.detail,'missing',missing,
    'choices',j.choices,'shortlist',j.shortlist,'verdict',j.verdict,
    'original_copy',photos.original_copy(j),'directed',b.directed,'waiting',b.waiting,'choice',j.choice,'edition',j.edition,
    'raw',case when j.stage='need_raw' and not photos.raw_ready(j) then photos.raw_path(j) end,
    'result',case when j.stage='ready' then photos.export_path(j,'result') end);
end $$;

create or replace function public.photo_edit_queue(p_jobs uuid[]) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  return (select coalesce(jsonb_object_agg(j.id, case
    when (j.rendered and j.stage='developing') or j.stage in ('ready','saved','rejected') then 'edited'
    when j.stage='developing' then
      case when j.ticket is not null and j.until_at>now() then 'active' else 'queued' end
    when j.stage='need_raw' and photos.raw_ready(j) then 'queued'
    when j.stage in ('failed','cancelled') then 'blocked'
    else 'waiting' end), '{}'::jsonb)
  from photos.jobs j
  where j.owner_id=(select neckardt_mcp.browser_owner()) and j.source_job is not null
    and j.id=any(p_jobs));
end
$$;

create or replace function photos.missing_originals(actor uuid, card uuid) returns integer
language plpgsql stable strict set search_path='' as $$
begin
  return (select count(*)::int from photos.jobs j
    where j.owner_id=actor and j.batch_id=card and j.frame is not null and j.stage='need_raw'
      and not photos.raw_ready(j));
end $$;

notify pgrst,'reload schema';
