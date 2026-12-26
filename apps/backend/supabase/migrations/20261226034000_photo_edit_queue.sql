-- One snapshot for this phone's outstanding edits. A claimed job can be
-- reclaimed after its lease expires. A RAW path alone does not imply arrival.
create function public.photo_edit_queue(p_jobs uuid[]) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  return (select coalesce(jsonb_object_agg(j.id, case
    when j.stage in ('ready','saved','rejected') then 'edited'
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
