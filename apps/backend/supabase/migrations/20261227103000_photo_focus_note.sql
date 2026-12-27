-- Editorial direction belongs to one import. Keep it out of callbacks, tickets
-- and scores. A retry must agree with the first accepted part.
alter table photos.batches add column focus_note text
  check (length(focus_note) between 1 and 2000);

-- The optional last argument also accepts the original six-argument RPC.
drop function public.photo_begin_with_policy(uuid,text[],uuid,int,int,int);
create function public.photo_begin_with_policy(p_job uuid,p_formats text[],p_batch uuid,
    p_part int,p_count int,p_auto_save_tenths int,p_focus_note text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
        note text := nullif(btrim(p_focus_note,E' \t\n\r'),'');
begin
  if p_auto_save_tenths is null or (p_auto_save_tenths<>0 and p_auto_save_tenths not between 10 and 100)
    then raise exception 'Invalid save policy'; end if;
  if length(note)>2000 then raise exception 'Batch note too long'; end if;
  insert into photos.batches(owner_id,id,parts,directed,auto_save_tenths,focus_note)
    values(actor,p_batch,p_count,true,p_auto_save_tenths,note) on conflict do nothing;
  perform from photos.batches where owner_id=actor and id=p_batch and directed
    and auto_save_tenths=p_auto_save_tenths and focus_note is not distinct from note for update;
  if not found then raise exception 'Batch policy changed or note differs'; end if;
  return public.photo_begin_batch(p_job,p_formats,p_batch,p_part,p_count);
end $$;
revoke all on function public.photo_begin_with_policy(uuid,text[],uuid,int,int,int,text)
  from public,anon,authenticated,service_role;
grant execute on function public.photo_begin_with_policy(uuid,text[],uuid,int,int,int,text) to authenticated;
notify pgrst,'reload schema';
