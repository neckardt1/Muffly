-- Only new imports opt in. Existing ranked and single-pick jobs keep their original contract.
alter table photos.jobs
  add column shortlist boolean not null default false,
  add column verdict jsonb;

create or replace function public.photo_status(p_job uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs; missing integer[] := '{}';
begin
  select * into j from photos.jobs where owner_id=actor and id=p_job;
  if not found then raise exception using errcode='42501',message='Job unavailable'; end if;
  if j.stage='previews' then missing:=photos.missing(j); end if;
  return jsonb_build_object('stage',j.stage,'pick',j.pick,'detail',j.detail,'missing',missing,
    'choices',j.choices,'shortlist',j.shortlist,'verdict',j.verdict,
    'raw',case when j.stage='need_raw' and not exists (
      select 1 from storage.objects where bucket_id='photos' and name=photos.raw_path(j)
    ) then photos.raw_path(j) end,
    'result',case when j.stage='ready' then photos.prefix(j)||'result.jpg' end);
end $$;

create function public.photo_begin_shortlist(p_job uuid,p_formats text[]) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  perform public.photo_begin(p_job,p_formats);
  update photos.jobs set choices='[]', shortlist=true where owner_id=actor and id=p_job
    and stage='previews' and choices is null;
  return public.photo_status(p_job);
end $$;

revoke all on function public.photo_begin_shortlist(uuid,text[]) from public,anon,authenticated,service_role;
grant execute on function public.photo_begin_shortlist(uuid,text[]) to authenticated;

-- For new batches only the importing phone knows when review files are safely local.
create or replace function muffly_push.ready() returns trigger language plpgsql security definer set search_path='' as $$
begin
  if new.verdict is null then
    update muffly_push.devices set photo_ready=now() where owner_id=new.owner_id;
  end if;
  return new;
end $$;
