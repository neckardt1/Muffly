-- NULL preserves the contract of old manifests. Zero means review every keeper.
alter table photos.batches add column auto_save_tenths smallint
  check (auto_save_tenths=0 or auto_save_tenths between 10 and 100);
-- Older clients registering a brand new directed import get the same default.
-- Setting the default separately leaves existing batches unchanged.
alter table photos.batches alter column auto_save_tenths set default 90;

create function public.photo_begin_with_policy(p_job uuid,p_formats text[],p_batch uuid,
    p_part int,p_count int,p_auto_save_tenths int)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  if p_auto_save_tenths is null or (p_auto_save_tenths<>0 and p_auto_save_tenths not between 10 and 100)
    then raise exception 'Invalid save policy'; end if;
  insert into photos.batches(owner_id,id,parts,directed,auto_save_tenths)
    values(actor,p_batch,p_count,true,p_auto_save_tenths) on conflict do nothing;
  perform from photos.batches where owner_id=actor and id=p_batch and directed
    and auto_save_tenths=p_auto_save_tenths for update;
  if not found then raise exception 'Batch policy changed'; end if;
  return public.photo_begin_batch(p_job,p_formats,p_batch,p_part,p_count);
end $$;
revoke all on function public.photo_begin_with_policy(uuid,text[],uuid,int,int,int)
  from public,anon,authenticated,service_role;
grant execute on function public.photo_begin_with_policy(uuid,text[],uuid,int,int,int) to authenticated;

-- Publish the effective decisions in the same transaction as Dot's final picks.
-- Retain the original command for replay. Never promote a review or a reject.
create function photos.apply_save_policy() returns trigger language plpgsql set search_path='' as $$
begin
  with eligible as (
    select id,(verdict->>'score_tenths')::int score,
      row_number() over(partition by source_job order by (verdict->>'score_tenths')::int desc,frame) place
    from photos.jobs where owner_id=new.owner_id and batch_id=new.id and stage='ready'
      and verdict->>'decision'='save'
  )
  update photos.jobs j set verdict=jsonb_set(j.verdict,'{decision}','"review"')
    from eligible e where j.owner_id=new.owner_id and j.id=e.id
    and (new.auto_save_tenths=0 or e.score<new.auto_save_tenths or e.place>1);
  return new;
end $$;
revoke all on function photos.apply_save_policy() from public,anon,authenticated,service_role;
create trigger apply_save_policy after update of phase on photos.batches
  for each row when (old.phase='edits' and new.phase='ready' and new.directed and new.auto_save_tenths is not null)
  execute function photos.apply_save_policy();
notify pgrst,'reload schema';
