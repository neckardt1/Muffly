with next as (
 select owner_id,id,stage in ('selecting','developing') as retry from photos.jobs j
 where (until_at is null or until_at<now()) and (
   (batch_id is null and stage='previews' and cardinality(photos.missing(j))=0)
   or (stage='need_raw' and photos.raw_ready(j))
   or (batch_id is null and stage='selecting') or (stage='developing' and not rendered)
   or ((stage in ('saved','cancelled','rejected','ranked')
        or (stage='ready' and available_at is not null)) and not cleaned))
 order by stage in ('ready','saved','cancelled','rejected','ranked'),created for update skip locked limit 1
), claimed as (
 update photos.jobs j set ticket=gen_random_uuid(),until_at=now()+interval '30 minutes',
   -- Preserve an already uploaded legacy result after a lost response.
   heic=case when j.stage in ('need_raw','developing') then
     not photos.original_copy(j) and (j.heic or (
       case when j.batch_id is not null then exists (
         select from photos.batches b where b.owner_id=j.owner_id and b.id=j.batch_id and b.accepts_heic)
       when j.source_job is not null then exists (
         select from photos.jobs p where p.owner_id=j.owner_id and p.id=j.source_job and p.accepts_heic)
       else j.accepts_heic end
       and not exists (select from storage.objects
                       where bucket_id='photos' and name=photos.export_path(j,'result'))))
     else j.heic end,
   stage=case stage when 'previews' then 'selecting' when 'need_raw' then 'developing' else stage end
 from next n where n.owner_id=j.owner_id and n.id=j.id
 returning j.ticket,j.stage,n.retry,j.owner_id owner,j.batch_id batch,j.frame,j.part,j.raw_manifest,
           -- Optional retained-import contract. Older schemas have no custody column.
           to_jsonb(j)->'custody' as custody,to_jsonb(j)->>'result_sha256' as result_sha256,
           (select extract(epoch from b.created) from photos.batches b where b.owner_id=j.owner_id
             and b.id=j.batch_id and b.directed and b.phase='edits' and b.waiting is null) directed_since,
           case when j.direction is not null and j.stage='developing' then exists (
             select from photos.jobs m where m.owner_id=j.owner_id and m.batch_id=j.batch_id
               and m.stage in ('need_raw','developing') and not m.rendered and m.raw_manifest is null
               and (m.formats[1] in ('arw','dng') or m.direction<>'{}'::jsonb)
             offset 11) end large_batch,
           j.batch_id is not null as batch_edit,extract(epoch from now()-j.created)::integer as age_s,
           photos.prefix(j) as prefix,photos.raw_path(j) as raw,j.direction,
           photos.export_path(j,'result') as result,photos.export_path(j,'review') as review,
           j.choices is not null as ranked,cardinality(j.formats) as count,
           coalesce((select p.shortlist from photos.jobs p
                     where p.owner_id=j.owner_id and p.id=j.source_job),j.shortlist) as shortlist
)
select row_to_json(c) from claimed c
