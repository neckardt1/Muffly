with next as (
  select b.* from photos.batches b
  where phase<>'ready' and waiting is null and (until_at is null or until_at<now()) and
    case when phase='previews' then
      (select count(*) from photos.jobs j where j.owner_id=b.owner_id and j.batch_id=b.id
       and j.part is not null and (j.stage='cancelled' or j.stage in ('previews','selecting')
        and cardinality(photos.missing(j))=0))=b.parts
    else not exists(select 1 from photos.jobs j where j.owner_id=b.owner_id and j.batch_id=b.id
      and j.frame is not null and not j.rendered and j.stage<>'cancelled') end
  order by created for update skip locked limit 1
), claimed as (
  update photos.batches b set ticket=gen_random_uuid(),until_at=now()+interval '30 minutes'
  from next n where b.owner_id=n.owner_id and b.id=n.id returning b.*,n.ticket is not null as retry
), members as (
  update photos.jobs j set stage=case when b.phase='previews' then 'selecting' else 'developing' end,
    ticket=gen_random_uuid(),until_at=b.until_at,detail=case when b.directed then 'Preparing contact sheets' else 'Comparing the whole import' end
  from claimed b where j.owner_id=b.owner_id and j.batch_id=b.id and
    ((b.phase='previews' and j.part is not null and j.stage in ('previews','selecting'))
      or (b.phase='edits' and j.rendered and j.stage='developing'))
  returning j.id,j.ticket,photos.prefix(j) as prefix,photos.export_path(j,'result') as result
), ordered as (
  select j.frame,j.part,cardinality(j.formats) as count,m.ticket,m.prefix,m.result
  from claimed b join photos.jobs j on j.owner_id=b.owner_id and j.batch_id=b.id
  left join members m on m.id=j.id
  where (b.phase='previews')=(j.part is not null) order by j.part,j.frame
)
select json_build_object('owner',owner_id,'batch',id,'ticket',ticket,'phase',phase,'directed',directed,
  'retry',retry,'age_s',extract(epoch from now()-created)::integer,'members',(select json_agg(o) from ordered o))
from claimed
