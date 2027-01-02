-- Inactive rehearsal. Apply after the committed migrations in a disposable DB only.
-- No backfill, sweep, camera operation or expiry.
begin;

create table photos.retained_batches (
  owner_id uuid references auth.users on delete cascade, batch_id uuid,
  manifest jsonb not null,
  lock_id uuid, revision uuid, decisions jsonb, locked_at timestamptz,
  primary key(owner_id,batch_id),
  foreign key(owner_id,batch_id) references photos.batches deferrable initially deferred,
  check(num_nonnulls(lock_id,revision,decisions,locked_at) in (0,4))
);

-- One occurrence per original, including every omission. A reprocess creates
-- another occurrence and must never replace a previous outcome.
create table photos.originals (
  owner_id uuid, batch_id uuid, frame int, parent uuid not null, slot int not null,
  format text not null check(format in ('arw','dng')),
  bytes int not null check(bytes between 1 and 134217728),
  sha256 text not null check(sha256 ~ '^[0-9a-f]{64}$'),
  edit uuid, edition int, result_sha256 text,
  decision text check(decision in ('save','reject')),
  primary key(owner_id,batch_id,frame),
  unique(owner_id,parent,slot), unique(owner_id,edit),
  foreign key(owner_id,batch_id) references photos.retained_batches on delete cascade,
  foreign key(owner_id,parent) references photos.jobs deferrable initially deferred,
  foreign key(owner_id,edit) references photos.jobs deferrable initially deferred
);
create index originals_digest on photos.originals(owner_id,sha256);

create table photos.write_attempts (
  owner_id uuid, attempt uuid, batch_id uuid not null, frame int not null,
  state text not null check(state in ('writing','uncertain','failed','saved')),
  receipt uuid, created_at timestamptz not null default clock_timestamp(), resolved_at timestamptz,
  primary key(owner_id,attempt), unique(owner_id,receipt),
  foreign key(owner_id,batch_id,frame) references photos.originals on delete cascade,
  check((state='saved')=(receipt is not null))
);
create index attempts_by_frame on photos.write_attempts(owner_id,batch_id,frame);
create unique index one_write on photos.write_attempts(owner_id,batch_id,frame) where state<>'failed';
alter table photos.retained_batches enable row level security;
alter table photos.originals enable row level security;
alter table photos.write_attempts enable row level security;
revoke all on photos.retained_batches, photos.originals, photos.write_attempts
  from public,anon,authenticated,service_role;

-- These two fields are worker-only. Existing imports have neither.
alter table photos.jobs add column custody jsonb,
  add column result_sha256 text check(result_sha256 ~ '^[0-9a-f]{64}$');

create function photos.guard_retained() returns trigger
language plpgsql set search_path='' as $$
declare f photos.originals; declaration jsonb;
begin
  if tg_op='UPDATE' and old.batch_id is not null
      and (new.owner_id,new.batch_id,new.id,new.part,new.source_job,new.formats) is distinct from
          (old.owner_id,old.batch_id,old.id,old.part,old.source_job,old.formats)
      and exists(select from photos.retained_batches
        where (owner_id=old.owner_id and batch_id=old.batch_id)
           or (owner_id=new.owner_id and batch_id=new.batch_id)) then
    raise exception 'Retained member changed';
  end if;
  if new.batch_id is null or not exists(select from photos.retained_batches
      where owner_id=new.owner_id and batch_id=new.batch_id) then return new; end if;
  -- photo_begin_batch creates an unbound shortlist then attaches it in
  -- this transaction. Only that declared parent can enter via UPDATE.
  if tg_op='UPDATE' and old.batch_id is null and
      (new.source_job is not null or old.source_job is not null or old.stage<>'previews'
       or (old.owner_id,old.id,old.formats) is distinct from (new.owner_id,new.id,new.formats)) then
    raise exception 'Retained member changed';
  end if;
  if new.cleaned or new.available_at is not null or new.choice is not null or new.receipt is not null
      or new.confirmed_at is not null or new.stage in ('saved','cancelled') then
    raise exception 'Retained import requires owner lock and export receipt';
  end if;
  if new.source_job is null then
    -- The legacy begin RPC can replay a registered part. It must never
    -- introduce a different member, even before the part index is checked.
    if tg_op='INSERT' or old.batch_id is null then
      select manifest->new.part into declaration from photos.retained_batches
        where owner_id=new.owner_id and batch_id=new.batch_id;
      if new.part is null or new.part<0 or declaration->>'job' is distinct from new.id::text
          or new.formats is distinct from array(select v->>'format'
            from jsonb_array_elements(declaration->'frames') with ordinality e(v,n) order by n) then
        raise exception 'Undeclared retained part';
      end if;
    end if;
  else
    if tg_op='INSERT' then
      update photos.originals set edit=new.id where owner_id=new.owner_id and batch_id=new.batch_id
        and frame=new.frame and parent=new.source_job and edit is null and format=new.formats[1]
        returning * into f;
      if not found then raise exception 'Original unavailable'; end if;
      new.custody := jsonb_build_object('bytes',f.bytes,'sha256',f.sha256);
    elsif new.custody is distinct from old.custody or
        (new.source_job,new.frame,new.formats) is distinct from (old.source_job,old.frame,old.formats) then
      raise exception 'Original identity changed';
    end if;
    if new.custody is null or (new.raw_manifest is not null and not new.raw_manifest @> new.custody) then
      raise exception 'RAW manifest differs from original';
    end if;
    if tg_op='UPDATE' and new.edition<>old.edition then new.result_sha256 := null; end if;
    if new.rendered and (new.result_sha256 is null or new.result_sha256 is distinct from old.result_sha256)
        then raise exception 'Unverified render'; end if;
    if tg_op='UPDATE' and old.stage in ('ready','rejected') and
        (new.stage,new.edition,new.result_sha256,new.heic) is distinct from
        (old.stage,old.edition,old.result_sha256,old.heic) then
      raise exception 'Final edit changed';
    end if;
  end if;
  -- Existing claim.sql only leases expired rows. No ticket grants access.
  -- This fence also holds when an older worker polls after a rollout.
  if new.stage in ('ranked','rejected','ready') then
    new.ticket := null;
    new.until_at := 'infinity';
  end if;
  return new;
end $$;
revoke all on function photos.guard_retained() from public,anon,authenticated,service_role;
create trigger guard_retained before insert or update on photos.jobs
  for each row execute function photos.guard_retained();

-- PostgREST may allow clock skew on exp. This trial must use the signed
-- cutoff as well as browser_owner's live session, owner and client checks.
create function photos.check_retained_expiry() returns void
language plpgsql stable set search_path='' as $$
declare expiry jsonb := nullif(current_setting('request.jwt.claims',true),'')::jsonb->'exp';
begin
  if jsonb_typeof(expiry) is distinct from 'number'
      or (expiry::text)::numeric <= extract(epoch from statement_timestamp()) then
    raise exception using errcode='42501',message='Photos session expired. Sign in again.';
  end if;
end $$;
revoke all on function photos.check_retained_expiry() from public,anon,authenticated,service_role;

-- Register the complete ordered camera manifest atomically before any upload.
-- A legacy or partial batch may already have been cleaned. Never adopt it.
create function public.photo_begin_retained_v1(p_owner uuid,p_batch uuid,p_parts jsonb,p_focus_note text default null)
returns uuid language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); part jsonb; n int := 0; i int := 0;
  note text := nullif(btrim(p_focus_note,E' \t\n\r'),''); formats text[]; job uuid;
begin
  if actor is distinct from p_owner then raise exception 'Account changed'; end if;
  perform photos.check_retained_expiry();
  if p_batch is null or jsonb_typeof(p_parts) is distinct from 'array'
      or jsonb_array_length(p_parts) not between 1 and 10000 or length(note)>2000 then
    raise exception 'Invalid original manifest';
  end if;
  insert into photos.batches(owner_id,id,parts,directed,auto_save_tenths,focus_note)
    values(actor,p_batch,jsonb_array_length(p_parts),true,0,note) on conflict do nothing;
  if not found then
    perform from photos.retained_batches r join photos.batches b on b.owner_id=r.owner_id and b.id=r.batch_id
      where r.owner_id=actor and r.batch_id=p_batch and r.manifest=p_parts and b.focus_note is not distinct from note;
    if not found then raise exception 'Import already exists or manifest changed'; end if;
    return p_batch;
  end if;
  insert into photos.retained_batches(owner_id,batch_id,manifest) values(actor,p_batch,p_parts);
  for part in select value from jsonb_array_elements(p_parts) loop
    job := (part->>'job')::uuid;
    if job is null or part is distinct from jsonb_build_object('job',job,'frames',part->'frames')
        or jsonb_typeof(part->'frames') is distinct from 'array'
        or jsonb_array_length(part->'frames') not between 1 and 20
        or exists(select from jsonb_array_elements(part->'frames') x where x is distinct from
          jsonb_build_object('format',x->>'format','bytes',(x->>'bytes')::int,'sha256',x->>'sha256')) then
      raise exception 'Invalid original manifest';
    end if;
    select array_agg(value->>'format' order by ord) into formats
      from jsonb_array_elements(part->'frames') with ordinality v(value,ord);
    perform public.photo_begin_with_policy(job,formats,p_batch,i,jsonb_array_length(p_parts),0,note);
    insert into photos.originals(owner_id,batch_id,frame,parent,slot,format,bytes,sha256)
      select actor,p_batch,n+ord,job,ord-1,value->>'format',(value->>'bytes')::int,value->>'sha256'
        from jsonb_array_elements(part->'frames') with ordinality v(value,ord);
    n := n + cardinality(formats);
    i := i + 1;
    if n>10000 then raise exception 'Too many originals'; end if;
  end loop;
  return p_batch;
end $$;

-- A completed multipart manifest alone cannot prove that all objects still
-- exist. Recheck lengths on current storage rows. Only the worker and the
-- restoring device verify actual file hashes.
create function photos.retained_raw_present(j photos.jobs) returns boolean
language sql stable set search_path='' as $$
  select case when j.custody is null then false
    when j.raw_manifest is null then exists(select from storage.objects
      where bucket_id='photos' and name=photos.raw_path(j) and metadata->>'size'=j.custody->>'bytes')
    else j.raw_manifest ? 'complete_at' and not exists(
      select from generate_series(0,jsonb_array_length(j.raw_manifest->'parts')-1) i
      where not exists(select from storage.objects where bucket_id='photos'
        and name=photos.raw_path(j)||'.part'||i
        and metadata->>'size'=least(33554432,(j.custody->>'bytes')::int-33554432*i)::text))
    end
$$;
revoke all on function photos.retained_raw_present(photos.jobs) from public,anon,authenticated,service_role;

-- Keep the existing bucket policies for legacy jobs. NULL delegates to those
-- policies. A retained owner gets previews, their uploaded RAW and review JPEG.
-- The full edit needs a committed Save for the exact verified edition.
create function public.photo_retained_path_v1(p_name text) returns boolean
language plpgsql stable security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs;
begin
  if split_part(p_name,'/',1)<>actor::text then return false; end if;
  select * into j from photos.jobs where owner_id=actor and id::text=split_part(p_name,'/',2);
  if not found or not exists(select from photos.retained_batches where owner_id=actor and batch_id=j.batch_id)
     then return null; end if;
  perform photos.check_retained_expiry();
  if j.part is not null then
    return exists(select from photos.originals where owner_id=actor and parent=j.id
      and p_name=photos.prefix(j)||'preview/'||slot||'.jpg');
  end if;
  if photos.raw_input(j,p_name) then return true; end if;
  if j.stage<>'ready' or j.direction is null or (j.verdict->>'decision') is distinct from 'review'
    then return false; end if;
  return p_name=photos.export_path(j,'review') or (p_name=photos.export_path(j,'result') and
    photos.retained_raw_present(j) and
    exists(select from photos.originals f join photos.retained_batches r using(owner_id,batch_id)
      where f.owner_id=actor and f.batch_id=j.batch_id and f.edit=j.id and f.decision='save'
        and f.edition=j.edition and f.result_sha256=j.result_sha256 and r.lock_id is not null));
end $$;
create policy retained_media on storage.objects for select to authenticated
  using(case when bucket_id='photos' then public.photo_retained_path_v1(name) is true else false end);
create policy retained_gate on storage.objects as restrictive for select to authenticated
  using(case when bucket_id='photos' then public.photo_retained_path_v1(name) is not false else true end);

-- Even a stale cleanup ticket must not authorize removal. Never reveal
-- whether an arbitrary prefix is protected to a caller without a valid ticket.
create function public.photo_legacy_cleanup_v1(p_name text) returns boolean
language sql stable security definer set search_path='' as $$
  select public.photo_worker_access(p_name,'delete') and exists(
    select from photos.jobs j where j.ticket::text=nullif(current_setting('request.headers',true),'')::jsonb->>'x-photo-ticket'
      and starts_with(p_name,photos.prefix(j)) and not exists(select from photos.retained_batches r
        where r.owner_id=j.owner_id and r.batch_id=j.batch_id))
$$;
create policy retained_cleanup_guard on storage.objects as restrictive for delete to anon
  using(case when bucket_id='photos' then public.photo_legacy_cleanup_v1(name) else true end);

create function photos.selection_identity(f photos.originals,j photos.jobs) returns jsonb
language sql immutable set search_path='' as $$
  select jsonb_build_object('parent',f.parent,'slot',f.slot,'bytes',f.bytes,'sha256',f.sha256,
    'edit',f.edit,'edition',j.edition,'result_sha256',j.result_sha256)
$$;
revoke all on function photos.selection_identity(photos.originals,photos.jobs)
  from public,anon,authenticated,service_role;

-- Fresh installs can enumerate imports, or look up exact digests in bounded
-- pages. UUID order is a cursor, never recency or implicit conflict resolution.
create function public.photo_history_v1(p_owner uuid,p_sha256 text[] default null,p_after uuid default null)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  if actor is distinct from p_owner then raise exception 'Account changed'; end if;
  perform photos.check_retained_expiry();
  if p_sha256 is not null and (cardinality(p_sha256) not between 1 and 256 or array_ndims(p_sha256)<>1
      or exists(select from unnest(p_sha256) d where d is null or d !~ '^[0-9a-f]{64}$')) then
    raise exception 'Invalid history query';
  end if;
  return (select coalesce(jsonb_agg(page order by page.batch),'[]') from (
    select r.batch_id batch,b.created,b.phase,r.lock_id,r.locked_at
    from photos.retained_batches r join photos.batches b on b.owner_id=actor and b.id=r.batch_id
    where r.owner_id=actor and (p_after is null or r.batch_id>p_after) and (p_sha256 is null or
      exists(select from photos.originals f where f.owner_id=actor and f.batch_id=r.batch_id and f.sha256=any(p_sha256)))
    order by r.batch_id limit 50) page);
end $$;

create function public.photo_retained_v1(p_owner uuid,p_batch uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); snapshot jsonb;
begin
  if actor is distinct from p_owner then raise exception 'Account changed'; end if;
  perform photos.check_retained_expiry();
  select jsonb_build_object('owner',actor,'batch',b.id,'phase',b.phase,'waiting',b.waiting,
    'revision',case when b.phase='ready' then coalesce(b.edit_set,b.preview_set) end,
    'lock',r.lock_id,'locked_at',r.locked_at,'can_delete',false,'frames',(
      select jsonb_agg(photos.selection_identity(f,j)||jsonb_build_object(
        'frame',f.frame,'part',p.part,'format',f.format,'stage',coalesce(j.stage,p.stage),
        'preview',photos.prefix(p)||'preview/'||f.slot||'.jpg',
        'review',case when j.stage='ready' then photos.export_path(j,'review') end,
        'result',case when f.decision='save' and photos.retained_raw_present(j)
           and exists(select from storage.objects where bucket_id='photos' and name=photos.export_path(j,'result'))
          then photos.export_path(j,'result') end,
        'raw',case when photos.retained_raw_present(j) then photos.raw_path(j) end,
        'source',case when j.id is null then 'card_only'
          when photos.retained_raw_present(j) then 'stored'
          when j.stage='need_raw' and not photos.raw_ready(j) then 'upload'
          else 'recovery' end,
        'parts',j.raw_manifest->'parts','decision',f.decision,
        'attempt',a.attempt,'write',a.state,'receipt',a.receipt,
        -- Staged eligibility only over registered occurrences, never a delete instruction.
        'registered_complete',not exists(
          select from photos.originals x left join photos.jobs source on source.owner_id=actor and source.id=x.edit
          left join photos.write_attempts w
            on w.owner_id=x.owner_id and w.batch_id=x.batch_id and w.frame=x.frame and w.state='saved'
          where x.owner_id=actor and x.sha256=f.sha256 and
            (x.bytes<>f.bytes or x.decision is null or (x.decision='save' and w.receipt is null)
              or (x.edit is not null and not photos.retained_raw_present(source))))
        ) order by f.frame)
      from photos.originals f join photos.jobs p on p.owner_id=actor and p.id=f.parent
      left join photos.jobs j on j.owner_id=actor and j.id=f.edit
      left join lateral (
        select * from photos.write_attempts w where w.owner_id=actor and w.batch_id=f.batch_id and w.frame=f.frame
        order by (w.state<>'failed') desc,w.created_at desc,w.attempt limit 1
      ) a on true
      where f.owner_id=actor and f.batch_id=b.id))
    into snapshot from photos.batches b join photos.retained_batches r on r.owner_id=b.owner_id and r.batch_id=b.id
    where b.owner_id=actor and b.id=p_batch;
  if snapshot is null then raise exception 'Retained import unavailable'; end if;
  return snapshot;
end $$;

-- Each ordinal must explicitly echo the exact reviewed occurrence, including
-- omissions. A competing lock serializes on the same row as photos.direct.
create function public.photo_lock_v1(p_owner uuid,p_batch uuid,p_revision uuid,p_decisions jsonb)
returns uuid language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); b photos.batches; r photos.retained_batches; token uuid;
begin
  if actor is distinct from p_owner then raise exception 'Account changed'; end if;
  perform photos.check_retained_expiry();
  select * into b from photos.batches where owner_id=actor and id=p_batch for update;
  select * into r from photos.retained_batches where owner_id=actor and batch_id=p_batch for update;
  if not found or not b.directed or b.phase<>'ready' or b.waiting is not null or b.auto_save_tenths is distinct from 0
      or p_revision is null or p_revision is distinct from coalesce(b.edit_set,b.preview_set) then
    raise exception 'Review unavailable or changed';
  end if;
  if r.lock_id is not null then
    if r.decisions is distinct from p_decisions then raise exception 'Selection already locked'; end if;
    return r.lock_id;
  end if;
  perform from photos.jobs where owner_id=actor and batch_id=p_batch order by id for update;
  if b.parts<>jsonb_array_length(r.manifest) or b.parts<>(select count(*) from photos.jobs
      where owner_id=actor and batch_id=p_batch and part is not null)
      or jsonb_typeof(p_decisions) is distinct from 'array'
      or jsonb_array_length(p_decisions)<>(select sum(jsonb_array_length(value->'frames')) from jsonb_array_elements(r.manifest))
      or jsonb_array_length(p_decisions) <>
      (select count(*) from photos.originals where owner_id=actor and batch_id=p_batch) then
    raise exception 'Expected one explicit decision per original';
  end if;
  if exists(
    select from photos.originals f join photos.jobs p on p.owner_id=actor and p.id=f.parent
    left join photos.jobs j on j.owner_id=actor and j.id=f.edit
    join jsonb_array_elements(p_decisions) with ordinality d(item,ord) on ord=f.frame
    where f.owner_id=actor and f.batch_id=p_batch and (
      (item->>'decision' in ('save','reject')) is not true or
      item is distinct from (photos.selection_identity(f,j)||jsonb_build_object('decision',item->>'decision'))
      or p.stage not in ('ranked','rejected') or p.batch_id is distinct from p_batch
      or not exists(select from storage.objects where bucket_id='photos' and name=photos.prefix(p)||'preview/'||f.slot||'.jpg')
      or (item->>'decision'='save' and (j.stage is distinct from 'ready' or j.direction is null
            or j.verdict->>'decision' is distinct from 'review'))
      or (f.edit is not null and (j.id is null or j.batch_id is distinct from p_batch or j.source_job is distinct from p.id
        or j.frame is distinct from f.frame or j.stage not in ('ready','rejected') or not j.rendered or j.result_sha256 is null
        or not p.choices @> jsonb_build_array(jsonb_build_object('pick',f.slot,'job',j.id))
        or not photos.retained_raw_present(j)
        or not exists(select from storage.objects where bucket_id='photos' and name=photos.export_path(j,'result'))
        or not exists(select from storage.objects where bucket_id='photos' and name=photos.export_path(j,'review'))))
    )) then raise exception 'Incomplete or stale review'; end if;
  update photos.originals f set decision=d.item->>'decision', edition=(d.item->>'edition')::int,
    result_sha256=d.item->>'result_sha256' from jsonb_array_elements(p_decisions) with ordinality d(item,ord)
    where f.owner_id=actor and f.batch_id=p_batch and f.frame=d.ord;
  update photos.retained_batches set lock_id=gen_random_uuid(),revision=p_revision,decisions=p_decisions,
    locked_at=clock_timestamp() where owner_id=actor and batch_id=p_batch returning lock_id into token;
  return token;
end $$;

-- The first committed start alone can dispatch. Replaying a lost response
-- never grants permission to write again. No timer turns ambiguity into success.
create function public.photo_export_v1(p_owner uuid,p_batch uuid,p_lock uuid,p_frame int,p_identity jsonb,
    p_attempt uuid,p_action text,p_receipt uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); a photos.write_attempts; dispatch boolean := false; path text; source_present boolean;
begin
  if actor is distinct from p_owner then raise exception 'Account changed'; end if;
  perform photos.check_retained_expiry();
  if p_attempt is null or (p_action in ('start','uncertain','saved','failed')) is not true
      or (p_action='saved')<>(p_receipt is not null) then raise exception 'Invalid export event'; end if;
  select photos.export_path(j,'result'),photos.retained_raw_present(j) into path,source_present
    from photos.originals f
    join photos.retained_batches r using(owner_id,batch_id)
    join photos.jobs j on j.owner_id=actor and j.id=f.edit and j.edition=f.edition and j.result_sha256=f.result_sha256
    where f.owner_id=actor and f.batch_id=p_batch and r.lock_id=p_lock and f.frame=p_frame
      and f.decision='save' and j.stage='ready' and p_identity=photos.selection_identity(f,j) for update of f;
  if not found then raise exception 'Export not authorized'; end if;
  select * into a from photos.write_attempts where owner_id=actor and attempt=p_attempt for update;
  if not found then
    if p_action<>'start' or not source_present or not exists(select from storage.objects where bucket_id='photos' and name=path)
        or exists(select from photos.write_attempts where owner_id=actor and batch_id=p_batch
                   and frame=p_frame and state<>'failed') then raise exception 'Export unavailable or pending'; end if;
    insert into photos.write_attempts(owner_id,batch_id,frame,attempt,state)
      values(actor,p_batch,p_frame,p_attempt,'writing') returning * into a;
    dispatch := true;
  elsif a.batch_id<>p_batch or a.frame<>p_frame then raise exception 'Export attempt changed';
  elsif p_action<>'start' and (p_action,a.receipt) is distinct from (a.state,p_receipt) then
    if a.state<>'writing' and not (a.state='uncertain' and p_action='saved') then
      raise exception 'Conflicting export receipt';
    end if;
    update photos.write_attempts set state=p_action,receipt=p_receipt,
      resolved_at=case when p_action in ('failed','saved') then clock_timestamp() end
      where owner_id=actor and attempt=p_attempt returning * into a;
  end if;
  return jsonb_build_object('dispatch',dispatch,'attempt',a.attempt,'state',a.state,'receipt',a.receipt);
end $$;

revoke all on function public.photo_legacy_cleanup_v1(text),public.photo_retained_path_v1(text),
  public.photo_begin_retained_v1(uuid,uuid,jsonb,text),public.photo_history_v1(uuid,text[],uuid),
  public.photo_retained_v1(uuid,uuid),public.photo_lock_v1(uuid,uuid,uuid,jsonb),
  public.photo_export_v1(uuid,uuid,uuid,int,jsonb,uuid,text,uuid) from public,anon,authenticated,service_role;
grant execute on function public.photo_legacy_cleanup_v1(text) to anon;
grant execute on function public.photo_retained_path_v1(text),public.photo_begin_retained_v1(uuid,uuid,jsonb,text),
  public.photo_history_v1(uuid,text[],uuid),public.photo_retained_v1(uuid,uuid),
  public.photo_lock_v1(uuid,uuid,uuid,jsonb),public.photo_export_v1(uuid,uuid,uuid,int,jsonb,uuid,text,uuid)
  to authenticated;
commit;
