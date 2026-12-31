-- Native trials have no published HTML screen. Record only an explicit submission,
-- using the same private outcome, retry identity and work delivery as screens.
create function public.muffly_prototype_feedback(p_owner uuid, p_request uuid, p_detail jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  contract constant uuid := '6083e299-39fa-431a-9595-deb945a090dd';
  fields constant text[] := array['decision','revision','build','action','variant','comment','comment_on','live'];
  delivered boolean;
begin
  perform muffly_private.check_owner(p_owner);
  if p_request is null or jsonb_typeof(p_detail) is distinct from 'object'
     or not (p_detail ?& fields) or p_detail - fields <> '{}'
     or octet_length(p_detail::text)>16384
     or not coalesce(
       p_detail->>'decision' in ('camera.review.second-round','camera.review.selection-marks')
       and jsonb_typeof(p_detail->'revision')='string' and p_detail->>'revision' ~ '^[a-z0-9-]{1,64}$'
       and jsonb_typeof(p_detail->'build')='string' and length(p_detail->>'build') between 1 and 40
       and jsonb_typeof(p_detail->'live')='boolean'
       and jsonb_typeof(p_detail->'comment')='string'
       and p_detail->'comment_on' in ('"A"', '"B"', 'null')
       and (case p_detail->>'action'
         when 'pick' then p_detail->>'variant' in ('A','B')
         when 'neither' then p_detail->'variant'='null'
         when 'comment' then p_detail->>'variant' in ('A','B')
           and p_detail->'comment_on'=p_detail->'variant' and btrim(p_detail->>'comment')<>''
         else false end), false)
  then raise exception using errcode='22023',message='Invalid prototype feedback'; end if;

  insert into muffly_private.outcomes(owner_id,id,app,revision,kind,detail)
    values(p_owner,p_request,'prototype-lab',contract,'prototype.feedback',p_detail)
    on conflict do nothing;
  if found then
    perform muffly_private.wake(p_owner,'experience.outcome',p_request);
  elsif not exists (select from muffly_private.outcomes where owner_id=p_owner and id=p_request
      and (app,revision,kind,detail)=('prototype-lab',contract,'prototype.feedback',p_detail)) then
    raise exception using errcode='PT409',message='Request changed';
  end if;

  select w.resolved_at is not null or exists (
    select from muffly_private.deliveries d where d.work_id=w.id and d.owner_id=p_owner
      and d.accepted_at is not null
  ) into strict delivered from muffly_private.work w
    where w.owner_id=p_owner and w.reference=p_request and w.kind='experience.outcome';
  return jsonb_build_object('id',p_request,'sent',delivered);
end $$;
revoke all on function public.muffly_prototype_feedback(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function public.muffly_prototype_feedback(uuid,uuid,jsonb) to authenticated;
notify pgrst,'reload schema';
