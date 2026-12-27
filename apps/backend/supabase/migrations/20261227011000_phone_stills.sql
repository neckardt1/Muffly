-- Reuse directed batches, per-frame storage tickets and receipt handling.
-- A phone import cannot become part of a card import or a legacy worker job.
create or replace function public.photo_begin_batch(p_job uuid,p_formats text[],p_batch uuid,p_part int,p_count int)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); directed_batch boolean;
  stills constant text[] := array['jpg','jpeg','heic','heif'];
  phone boolean := p_formats <@ stills;
begin
  if p_part is null or p_part<0 or p_part>=p_count or p_count not between 1 and 10000
    or p_batch is null or p_count is null then raise exception 'Invalid batch'; end if;
  insert into photos.batches(owner_id,id,parts) values(actor,p_batch,p_count) on conflict do nothing;
  select directed into directed_batch from photos.batches
    where owner_id=actor and id=p_batch and parts=p_count for update;
  if not found then raise exception 'Batch changed'; end if;
  if exists(select 1 from photos.jobs where owner_id=actor and id=p_job) then
    if not exists(select 1 from photos.jobs where owner_id=actor and id=p_job and batch_id=p_batch
        and part=p_part and formats=p_formats) then raise exception 'Batch changed'; end if;
  else
    if exists(select 1 from photos.jobs where owner_id=actor and batch_id=p_batch and part is not null
        and (formats[1]=any(stills))<>phone) then raise exception 'Batch source changed'; end if;
    if phone then
      if not directed_batch or p_job is null or cardinality(p_formats) not between 1 and 20
        or array_ndims(p_formats)<>1 or array_lower(p_formats,1)<>1 or array_position(p_formats,null) is not null
        then raise exception 'Expected 1–20 directed stills'; end if;
      insert into photos.jobs(owner_id,id,formats,choices,shortlist,batch_id,part)
        values(actor,p_job,p_formats,'[]',true,p_batch,p_part);
    else
      perform public.photo_begin_shortlist(p_job,p_formats);
      update photos.jobs set batch_id=p_batch,part=p_part
        where owner_id=actor and id=p_job and stage='previews' and batch_id is null;
      if not found then raise exception 'Job conflict'; end if;
    end if;
  end if;
  return public.photo_status(p_job);
end $$;

-- A frame without an edit direction keeps its supplied still bytes on the
-- importing device. RAWs always need development, even with neutral settings.
create function photos.original_copy(j photos.jobs) returns boolean
language sql immutable set search_path='' as $$
  select coalesce(j.direction='{}'::jsonb and j.formats[1] in ('jpg','jpeg','heic','heif'),false)
$$;
revoke all on function photos.original_copy(photos.jobs) from public,anon,authenticated,service_role;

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
    'raw',case when j.stage='need_raw' and not exists (
      select 1 from storage.objects where bucket_id='photos' and name=photos.raw_path(j)
    ) then photos.raw_path(j) end,
    'result',case when j.stage='ready' then photos.export_path(j,'result') end);
end $$;

create or replace function public.photo_reviews(p_owner uuid,p_batch uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select coalesce(jsonb_agg(jsonb_build_object('job',id,'batch',batch_id,'frame',frame,
    'original_copy',photos.original_copy(jobs),
    'score',(verdict->>'score_tenths')::numeric/10,'edition',edition,'choice',choice,
    'status',case when receipt='skipped' then 'skipped'
                  when confirmed_at is not null then case choice when 'keep' then 'saved' else 'dismissed' end
                  when choice is not null then 'pending' else 'available' end)
    order by (verdict->>'score_tenths')::int desc,frame),'[]'::jsonb)
  from photos.jobs where owner_id=(select neckardt_mcp.browser_owner()) and owner_id=p_owner and batch_id=p_batch
    and direction is not null and verdict->>'decision'='review' and (stage='ready' or confirmed_at is not null)
$$;

notify pgrst,'reload schema';
