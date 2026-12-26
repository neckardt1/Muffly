-- A lease protects mechanical work only. Dot's two editorial handoffs have
-- no deadline and are bound to the exact catalog the operator inspected.
alter table photos.batches
  add column directed boolean not null default false,
  add column waiting text check(waiting in ('previews_ready','edits_ready')),
  add column waiting_since timestamptz,
  add column wake_on_completion boolean not null default false,
  add column completed_at timestamptz;

-- A catalog is consumed once. Keep all editions so a disconnected caller
-- can retry even after a subsequent re-edit or final publication.
create table photos.commands (
  owner_id uuid, batch_id uuid, catalog_id uuid, operation text not null, frames jsonb not null,
  primary key (owner_id,batch_id,catalog_id),
  foreign key (owner_id,batch_id) references photos.batches on delete cascade
);
alter table photos.commands enable row level security;
revoke all on photos.commands from public,anon,authenticated,service_role;
alter table photos.jobs
  add column direction jsonb,
  add column edition integer not null default 0,
  add column available_at timestamptz,
  add column choice text check(choice in ('keep','dismiss')),
  add column receipt text check(receipt in ('saved','verified','dismissed','skipped')),
  add column confirmed_at timestamptz;

create function public.photo_begin_directed(p_job uuid,p_formats text[],p_batch uuid,p_part int,p_count int)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  -- Do not change the protocol of an earlier, partially uploaded card.
  insert into photos.batches(owner_id,id,parts,directed)
    values(neckardt_mcp.browser_owner(),p_batch,p_count,true) on conflict do nothing;
  return public.photo_begin_batch(p_job,p_formats,p_batch,p_part,p_count);
end $$;

create function photos.export_path(j photos.jobs, kind text) returns text
language sql immutable set search_path='' as $$
  select photos.prefix(j)||kind||case when j.edition=0 then '' else '-'||j.edition::text end||'.jpg'
$$;

create or replace function public.photo_worker_access(p_name text,p_op text) returns boolean
language sql stable security definer set search_path='' as $$
  select exists(select 1 from photos.jobs j where
    j.ticket::text=nullif(current_setting('request.headers',true),'')::jsonb->>'x-photo-ticket'
    and j.until_at>now() and starts_with(p_name,photos.prefix(j)) and (
      p_op='read' or (p_op='write' and j.stage='developing' and not j.rendered and
        (p_name=photos.export_path(j,'result') or j.direction is not null and p_name=photos.export_path(j,'review')))
      or (p_op='delete' and (j.stage in ('saved','cancelled','rejected','ranked') or
        j.stage='ready' and j.available_at is not null and
        p_name not in (photos.export_path(j,'review'),photos.export_path(j,'result'))))))
$$;

create or replace function public.photo_access(p_name text,p_write boolean) returns boolean
language plpgsql stable security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs;
begin
  select * into j from photos.jobs where owner_id=actor and id::text=split_part(p_name,'/',2);
  if not found then return false; end if;
  if not p_write then return j.stage='ready' and (p_name=photos.export_path(j,'result') or
    j.direction is not null and j.verdict->>'decision'='review' and p_name=photos.export_path(j,'review')); end if;
  return (j.stage='previews' and exists(select 1 from generate_series(0,cardinality(j.formats)-1) i
    where p_name=photos.prefix(j)||'preview/'||i||'.jpg'))
    or (j.stage='need_raw' and p_name=photos.raw_path(j));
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
    'directed',b.directed,'waiting',b.waiting,'choice',j.choice,'edition',j.edition,
    'raw',case when j.stage='need_raw' and not exists (
      select 1 from storage.objects where bucket_id='photos' and name=photos.raw_path(j)
    ) then photos.raw_path(j) end,
    'result',case when j.stage='ready' then photos.export_path(j,'result') end);
end $$;

-- The previous ready notification is for the legacy editorial workflow.
drop trigger photo_ready on photos.jobs;
create trigger photo_ready after update of stage on photos.jobs for each row
  when (new.direction is null and new.stage='ready' and old.stage is distinct from new.stage)
  execute function muffly_push.ready();
drop trigger photos_ready on photos.batches;
create trigger photos_ready before update of ready_at on photos.batches for each row
  when (not new.directed and old.ready_at is null and new.ready_at is not null) execute function photos.notify_ready();

-- Keep installed clients' batch and single-shot protocols. A late worker
-- cannot bypass a directed handoff by publishing its own decisions.
alter function photos.finish_batch(uuid,jsonb) rename to apply_batch;
create function photos.finish_batch(lease uuid,picks jsonb) returns boolean
language sql set search_path='' as $$
  select case when exists(select 1 from photos.batches where ticket=lease and not directed)
    then photos.apply_batch(lease,picks) else false end
$$;

create function photos.catalog_ready(lease uuid) returns boolean
language plpgsql set search_path='' as $$
declare b photos.batches;
begin
  select * into b from photos.batches where ticket=lease and until_at>clock_timestamp()
    and directed and waiting is null for update;
  if not found then return false; end if;
  update photos.jobs set ticket=null,until_at=null,
    detail=case when b.phase='previews' then 'Waiting for Dot’s shortlist' else 'Waiting for Dot’s final picks' end
    where owner_id=b.owner_id and batch_id=b.id and stage in ('selecting','developing');
  if not found then
    -- Every member was explicitly skipped, so there is nothing to curate.
    return photos.apply_batch(lease,'[]'::jsonb);
  end if;
  update photos.batches set ticket=null,until_at=null,waiting=b.phase||'_ready',waiting_since=now(),
    preview_set=case when b.phase='previews' then lease else preview_set end,
    edit_set=case when b.phase='edits' then lease else edit_set end
    where owner_id=b.owner_id and id=b.id;
  perform muffly_private.wake(b.owner_id,'photo.'||b.phase||'.ready',b.id);
  return true;
end $$;

-- Sparse lists of frames. No model, score threshold or per-burst election
-- changes the operator's choices. The catalog token prevents stale replays.
create function photos.direct(actor uuid,card uuid,catalog uuid,action text,picks jsonb) returns void
language plpgsql set search_path='' as $$
declare b photos.batches; item jsonb; n int; used int[]:='{}'; edits boolean;
begin
  select * into b from photos.batches where owner_id=actor and id=card and directed for update;
  if not found then raise exception 'Batch or catalog unavailable'; end if;
  if exists(select from photos.commands where owner_id=actor and batch_id=card
     and catalog_id=catalog and operation=action and frames=picks) then return; end if;
  if ((b.waiting='previews_ready' and action='select' and b.preview_set=catalog) or
      (b.waiting='edits_ready' and action in ('reedit','final') and b.edit_set=catalog)) is not true
    then raise exception 'Batch or catalog unavailable'; end if;
  perform 1 from photos.jobs where owner_id=actor and batch_id=card for update;
  edits := action<>'final';
  if jsonb_typeof(picks) is distinct from 'array' or (action='reedit' and picks='[]'::jsonb)
    then raise exception 'Expected frames'; end if;
  for item in select value from jsonb_array_elements(picks) loop
    n := (item->>'frame')::int;
    if n is null or n=any(used) or jsonb_typeof(item->'frame')<>'number' then raise exception 'Invalid frame'; end if;
    used := array_append(used,n);
    if edits and (
      (item-array['frame','ev','vibrance','delegate'])<>'{}'::jsonb or
      (item ? 'ev' and (jsonb_typeof(item->'ev')<>'number' or (item->>'ev')::numeric not between -5 and 5)) or
      (item ? 'vibrance' and (jsonb_typeof(item->'vibrance')<>'number' or (item->>'vibrance')::numeric not between 0 and 100)) or
      (item ? 'delegate' and (jsonb_typeof(item->'delegate')<>'string' or length(trim(item->>'delegate')) not between 1 and 2000))
    ) then raise exception 'Invalid edit direction'; end if;
    if action='select' then
      if not exists(select 1 from (
        select stage,cardinality(formats) length,sum(cardinality(formats)) over(order by part) last_frame
        from photos.jobs where owner_id=actor and batch_id=card and part is not null
      ) p where stage='selecting' and n between last_frame-length+1 and last_frame)
        then raise exception 'Frame unavailable'; end if;
    elsif not exists(select 1 from photos.jobs where owner_id=actor and batch_id=card
      and frame=n and stage='developing' and rendered) then raise exception 'Edit unavailable';
    end if;
    if action='final' and (item-array['frame','decision','score_tenths'])<>'{}'::jsonb
      then raise exception 'Invalid final choice'; end if;
  end loop;
  insert into photos.commands(owner_id,batch_id,catalog_id,operation,frames)
    values(actor,card,catalog,action,picks);
  perform muffly_private.resolve(actor,'photo.'||b.phase||'.ready',card);
  update photos.batches set waiting=null,waiting_since=null where owner_id=actor and id=card;
  if action<>'reedit' then
    -- Reuse the atomic parent/child publication path, within this transaction.
    update photos.batches set ticket=catalog,until_at=clock_timestamp()+interval '30 minutes'
      where owner_id=actor and id=card;
    if not photos.apply_batch(catalog,picks) then raise exception 'Batch changed'; end if;
  end if;
  if edits then
    update photos.jobs j set direction=spec.value-'frame',rendered=false,detail=null,
      edition=case when action='reedit' then j.edition+1 else j.edition end
    from jsonb_array_elements(picks) as spec(value)
    where j.owner_id=actor and j.batch_id=card and j.frame=(spec.value->>'frame')::integer;
  end if;
end $$;

-- Verdict and delivery are different facts. Keep pending work on the server
-- until the importing phone acknowledges a real local save or dismissal.
create function public.photo_reviews(p_owner uuid,p_batch uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select coalesce(jsonb_agg(jsonb_build_object('job',id,'batch',batch_id,'frame',frame,
    'score',(verdict->>'score_tenths')::numeric/10,'edition',edition,'choice',choice,
    'status',case when receipt='skipped' then 'skipped'
                  when confirmed_at is not null then case choice when 'keep' then 'saved' else 'dismissed' end
                  when choice is not null then 'pending' else 'available' end)
    order by (verdict->>'score_tenths')::int desc,frame),'[]'::jsonb)
  from photos.jobs where owner_id=(select neckardt_mcp.browser_owner()) and owner_id=p_owner and batch_id=p_batch
    and direction is not null and verdict->>'decision'='review' and (stage='ready' or confirmed_at is not null)
$$;

create function public.photo_choice(p_owner uuid,p_job uuid,p_choice text,p_batch uuid default null) returns text
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs;
begin
  if p_owner is distinct from actor then raise exception using errcode='42501',message='Account changed'; end if;
  if p_choice is null or p_choice not in ('keep','dismiss') then
    raise exception 'Invalid photo choice'; end if;
  select * into j from photos.jobs where owner_id=actor and id=p_job and (p_batch is null or batch_id=p_batch) and direction is not null
    and verdict->>'decision'='review' and (stage='ready' or confirmed_at is not null) for update;
  if not found or j.receipt='skipped' then raise exception 'Review unavailable'; end if;
  -- An offline Keep may already be in Photos. Let it supersede a pending
  -- dismissal, never a confirmed receipt. A Dismiss cannot discard a Keep.
  if j.choice is not null and j.choice<>p_choice and (j.confirmed_at is not null or p_choice<>'keep')
    then raise exception 'Choice already recorded'; end if;
  if j.confirmed_at is not null then return case p_choice when 'keep' then 'saved' else 'dismissed' end; end if;
  if j.choice is distinct from p_choice then update photos.jobs set choice=p_choice where owner_id=actor and id=p_job; end if;
  return 'pending';
end $$;

create function public.photo_pending(p_jobs uuid[]) returns jsonb
language sql stable security definer set search_path='' as $$
  select coalesce(jsonb_object_agg(id,choice),'{}'::jsonb) from photos.jobs
  where owner_id=(select neckardt_mcp.browser_owner()) and id=any(p_jobs)
    and stage='ready' and choice is not null and confirmed_at is null
$$;

alter function public.photo_action(uuid,text) rename to photo_legacy_action;
revoke all on function public.photo_legacy_action(uuid,text) from public,anon,authenticated,service_role;
create function public.photo_action(p_job uuid,p_action text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs; b photos.batches;
begin
  if p_action in ('cancelled','saved','verified','dismissed') then
    select * into b from photos.batches where owner_id=actor and directed and id=(
      select batch_id from photos.jobs where owner_id=actor and id=p_job) for update;
  end if;
  select * into j from photos.jobs where owner_id=actor and id=p_job for update;
  if j.direction is not null and j.stage='ready' then
    if p_action='available' and j.verdict->>'decision'='review' then
      update photos.jobs set available_at=coalesce(available_at,clock_timestamp()) where owner_id=actor and id=p_job;
    elsif (p_action in ('saved','verified') and (j.verdict->>'decision'='save' or j.choice='keep'))
       or (p_action='dismissed' and j.choice='dismiss')
       or (p_action='cancelled' and j.choice is null) then
      update photos.jobs set stage=case when p_action in ('saved','verified') then 'saved' else 'cancelled' end,
        choice=case when p_action in ('saved','verified') then 'keep' else j.choice end,
        receipt=case p_action when 'cancelled' then 'skipped' else p_action end,confirmed_at=clock_timestamp(),
        cleaned=false,ticket=null,until_at=null where owner_id=actor and id=p_job;
      -- The batch lock above serializes concurrent receipts, including
      -- skips. Only an actual write or explicit user verification is saved.
      if not exists(select from photos.jobs where owner_id=actor and batch_id=j.batch_id
          and verdict is not null and confirmed_at is null) then
        update photos.batches set completed_at=clock_timestamp()
          where owner_id=actor and id=j.batch_id and completed_at is null returning * into b;
        if b.wake_on_completion then
          perform muffly_private.wake(actor,'photo.receipts.complete',j.batch_id);
        end if;
      end if;
    else raise exception 'Photo receipt does not match choice'; end if;
    return public.photo_status(p_job);
  end if;
  perform public.photo_legacy_action(p_job,p_action);
  if p_action='cancelled' and b.waiting is not null and not exists(select 1 from photos.jobs where owner_id=actor
    and batch_id=b.id and stage in ('selecting','developing')) then
    perform muffly_private.resolve(actor,'photo.'||b.phase||'.ready',b.id);
    update photos.batches set phase='ready',ready_at=now(),waiting=null,waiting_since=null
      where owner_id=actor and id=b.id;
  end if;
  return public.photo_status(p_job);
end $$;

revoke all on function photos.export_path(photos.jobs,text),photos.catalog_ready(uuid),
  photos.finish_batch(uuid,jsonb),photos.direct(uuid,uuid,uuid,text,jsonb),
  public.photo_begin_directed(uuid,text[],uuid,int,int),public.photo_action(uuid,text),
  public.photo_reviews(uuid,uuid),public.photo_choice(uuid,uuid,text,uuid),public.photo_pending(uuid[])
  from public,anon,authenticated,service_role;
grant execute on function public.photo_begin_directed(uuid,text[],uuid,int,int),
  public.photo_action(uuid,text),public.photo_reviews(uuid,uuid),public.photo_choice(uuid,uuid,text,uuid),
  public.photo_pending(uuid[]) to authenticated;
notify pgrst,'reload schema';
