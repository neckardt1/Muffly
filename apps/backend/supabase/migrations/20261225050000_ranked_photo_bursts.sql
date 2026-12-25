-- Null choices preserves the single-pick protocol for existing installs.
alter table photos.jobs
  add column choices jsonb,
  add column source_job uuid,
  drop constraint jobs_stage_check,
  add constraint jobs_stage_check check (stage in
    ('previews','selecting','ranked','need_raw','developing','ready','rejected','failed','saved','cancelled'));

create or replace function public.photo_status(p_job uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs; missing integer[] := '{}';
begin
  select * into j from photos.jobs where owner_id=actor and id=p_job;
  if not found then raise exception using errcode='42501',message='Job unavailable'; end if;
  if j.stage='previews' then missing:=photos.missing(j); end if;
  return jsonb_build_object('stage',j.stage,'pick',j.pick,'detail',j.detail,'missing',missing,
    'choices',j.choices,
    'raw',case when j.stage='need_raw' and not exists (
      select 1 from storage.objects where bucket_id='photos' and name=photos.raw_path(j)
    ) then photos.raw_path(j) end,
    'result',case when j.stage='ready' then photos.prefix(j)||'result.jpg' end);
end $$;

create function public.photo_begin_ranked(p_job uuid,p_formats text[]) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  perform public.photo_begin(p_job,p_formats);
  update photos.jobs set choices='[]' where owner_id=actor and id=p_job
    and stage='previews' and choices is null;
  return public.photo_status(p_job);
end $$;

-- Materialize just one approved frame. A lost response returns the same child,
-- including its current stage, without a second upload or development.
create function public.photo_keep(p_job uuid,p_pick integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs; child uuid;
begin
  select * into j from photos.jobs where owner_id=actor and id=p_job and stage='ranked' for update;
  select (item->>'job')::uuid into child from jsonb_array_elements(j.choices) item
    where (item->>'pick')::integer=p_pick;
  if child is null then raise exception using errcode='42501',message='Choice unavailable'; end if;
  insert into photos.jobs(owner_id,id,source_job,formats,stage,pick)
    values(actor,child,p_job,array[j.formats[p_pick+1]],'need_raw',0) on conflict do nothing;
  if not exists(select 1 from photos.jobs where owner_id=actor and id=child and source_job=p_job)
    then raise exception 'Job conflict'; end if;
  return public.photo_status(child);
end $$;

revoke all on function public.photo_begin_ranked(uuid,text[]),public.photo_keep(uuid,integer)
  from public,anon,authenticated,service_role;
grant execute on function public.photo_begin_ranked(uuid,text[]),public.photo_keep(uuid,integer)
  to authenticated;

create or replace function public.photo_worker_access(p_name text,p_op text) returns boolean
language sql stable security definer set search_path='' as $$
  select exists(select 1 from photos.jobs j where
    j.ticket::text=nullif(current_setting('request.headers',true),'')::jsonb->>'x-photo-ticket'
    and j.until_at>now() and starts_with(p_name,photos.prefix(j)) and (
      p_op='read' or (p_op='write' and j.stage='developing' and p_name=photos.prefix(j)||'result.jpg')
      or (p_op='delete' and j.stage in ('saved','cancelled','rejected','ranked'))))
$$;
