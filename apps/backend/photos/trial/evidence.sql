-- Review artifact. Apply only to the synthetic database, never via migrations.
-- The authenticated consent exchange below is exercised only on synthetic sessions.
create table photos.evidence_scope (
  owner_id uuid, batch_id uuid, catalog uuid, epoch uuid not null default gen_random_uuid(),
  offer_id uuid not null default gen_random_uuid(), approved boolean not null default false,
  expires timestamptz not null default clock_timestamp()+interval '10 minutes',
  previews jsonb,
  primary key(owner_id,batch_id),
  unique(owner_id,batch_id,catalog,epoch),
  foreign key(owner_id,batch_id) references photos.batches on delete cascade
);
alter table photos.evidence_scope enable row level security;
revoke all on photos.evidence_scope from public,anon,authenticated,service_role;

-- The Data API may allow clock skew after a signed JWT expires. Use the
-- verified claims and wall time after waiting for the batch lock. The
-- ordinary connection check already rejects foreign and non-browser users.
create function photos.check_evidence_session(actor uuid) returns void
language plpgsql set search_path='' as $$
declare claims jsonb:=nullif(current_setting('request.jwt.claims',true),'')::jsonb;
begin
  if jsonb_typeof(claims->'exp') is distinct from 'number'
    or (claims->>'exp')::numeric <= extract(epoch from clock_timestamp())
    or not exists (select 1 from auth.sessions s where s.id=(claims->>'session_id')::uuid
      and s.user_id=actor and s.oauth_client_id is null
      and (s.not_after is null or s.not_after>clock_timestamp()))
  then raise exception 'Expired evidence session' using errcode='PT401'; end if;
end $$;
revoke all on function photos.check_evidence_session(uuid) from public,anon,authenticated,service_role;

-- Preparing a nonce cannot authorize media. An explicit approval consumes
-- that pending nonce, before the catalog worker has claimed this batch.
create function public.photo_evidence_consent_v1(p_owner uuid,p_batch uuid,p_action text,p_nonce uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=neckardt_mcp.browser_owner(); b photos.batches; token uuid;
begin
  if actor is null or actor is distinct from p_owner then raise exception 'Invalid owner' using errcode='42501'; end if;
  select * into b from photos.batches where owner_id=actor and id=p_batch for update;
  perform photos.check_evidence_session(actor);
  if p_action='revoke' then
    -- A deleted batch already cascaded every scope. Acknowledge the
    -- owner-bound retry without revealing whether that batch ever existed.
    -- The immutable offer also identifies an approval whose response was
    -- lost. A delayed retry cannot withdraw a later decision for this batch.
    if p_nonce is null then raise exception 'Missing offer'; end if;
    delete from photos.evidence_scope where owner_id=actor and batch_id=p_batch and offer_id=p_nonce;
    return '{"revoked":true}';
  end if;
  if b.id is null or not b.directed then raise exception 'Batch unavailable'; end if;
  if b.phase<>'previews' or b.ticket is not null or b.waiting is not null then
    raise exception 'Grant window closed';
  end if;
  if p_action='prepare' and p_nonce is null then
    delete from photos.evidence_scope where owner_id=actor and batch_id=p_batch
      and (not approved or expires<=clock_timestamp());
    insert into photos.evidence_scope(owner_id,batch_id,expires)
      values(actor,p_batch,clock_timestamp()+interval '2 minutes')
      on conflict do nothing returning offer_id into token;
    if token is not null then return jsonb_build_object('nonce',token); end if;
  elsif p_action='approve' and p_nonce is not null then
    update photos.evidence_scope set epoch=gen_random_uuid(),approved=true,expires=clock_timestamp()+interval '10 minutes'
      where owner_id=actor and batch_id=p_batch and offer_id=p_nonce and not approved and expires>clock_timestamp()
      returning epoch into token;
    if token is not null then return jsonb_build_object('epoch',token,'ttl',600); end if;
  end if;
  raise exception 'Stale or invalid consent';
end $$;

-- Private catalog worker. Bind only the current unexpired lease, once.
create function photos.bind_evidence(actor uuid,card uuid,revision uuid)
returns uuid language plpgsql set search_path='' as $$
declare token uuid;
begin
  perform 1 from photos.batches where owner_id=actor and id=card and directed and phase='previews'
    and waiting is null and ticket=revision and until_at>clock_timestamp() for update;
  if not found then return null; end if;
  update photos.evidence_scope set catalog=revision where owner_id=actor and batch_id=card
    and approved and expires>clock_timestamp() and previews is null and (catalog is null or catalog=revision)
    returning epoch into token;
  return token;
end $$;

-- One bounded page per batch. No claims, selections, receipts or storage grants.
create table photos.evidence_page (
  owner_id uuid, batch_id uuid, catalog uuid not null, epoch uuid not null, page jsonb not null,
  answer jsonb, expires timestamptz not null,
  primary key(owner_id,batch_id),
  foreign key(owner_id,batch_id,catalog,epoch) references photos.evidence_scope(owner_id,batch_id,catalog,epoch) on delete cascade
);
alter table photos.evidence_page enable row level security;
revoke all on photos.evidence_page from public,anon,authenticated,service_role;

-- Called under the same private SQL authority as photos.direct. Preserve holes
-- in frame numbering. Every target is resolved again on submit and read.
create function photos.evidence_targets(actor uuid,card uuid,subject text,targets jsonb,proofs jsonb)
returns jsonb language plpgsql stable set search_path='' as $$
declare item jsonb; ids integer[]:='{}'; n integer; binding jsonb; result jsonb:='[]';
begin
  if subject is null or subject not in ('overview','eye','face','texture')
    or jsonb_typeof(targets) is distinct from 'array'
    or (case when subject='overview' then jsonb_array_length(targets) between 1 and 20
             else jsonb_array_length(targets) between 2 and 6 end) is not true
  then raise exception 'Invalid evidence request'; end if;
  for item in select value from jsonb_array_elements(targets) loop
    n := (item->>'frame')::int;
    if n is null or n=any(ids) or (proofs->>(n::text) ~ '^[a-f0-9]{64}$') is not true
        or jsonb_typeof(item->'frame') is distinct from 'number'
        or (subject='overview' and item ?| array['x','y'])
        or (subject<>'overview' and (
          jsonb_typeof(item->'x') is distinct from 'number' or jsonb_typeof(item->'y') is distinct from 'number'
          or (item->>'x')::int not between 0 and 10000 or (item->>'y')::int not between 0 and 10000))
    then raise exception 'Invalid evidence target'; end if;
    ids := array_append(ids,n);
    select jsonb_build_object('frame',n,'parent',id,'slot',n-first_frame,'preview',proofs->>(n::text))
      into binding from (
        select j.id,j.stage,j.formats,
          1+sum(cardinality(j.formats)) over(order by j.part)-cardinality(j.formats) first_frame
          from photos.jobs j where j.owner_id=actor and j.batch_id=card and j.part is not null
      ) p where stage='selecting' and n between first_frame and first_frame+cardinality(formats)-1
          and formats[n-first_frame+1] in ('arw','dng');
    if binding is null then raise exception 'Evidence target unavailable'; end if;
    if subject<>'overview' then
      binding := binding || jsonb_build_object('x',item->'x','y',item->'y');
    end if;
    result := result || jsonb_build_array(binding);
  end loop;
  return result;
end $$;

create function photos.ask_evidence(actor uuid,card uuid,revision uuid,subject text,targets jsonb,
                                    include_crops boolean default false)
returns jsonb language plpgsql set search_path='' as $$
declare page jsonb; permit photos.evidence_scope;
begin
  perform 1 from photos.batches where owner_id=actor and id=card and directed
    and phase='previews' and waiting='previews_ready' and preview_set=revision for update;
  if not found then raise exception 'Catalog unavailable'; end if;
  select * into permit from photos.evidence_scope where owner_id=actor and batch_id=card and catalog=revision
    and approved and expires>clock_timestamp() and previews is not null for share;
  if not found then raise exception 'Inactive grant'; end if;
  if include_crops is null or (include_crops and subject='overview') then raise exception 'Invalid crop request'; end if;
  page := jsonb_build_object('version',1,'crops',include_crops,'batch',card,'catalog',revision,'request',gen_random_uuid(),
    'subject',subject,'targets',photos.evidence_targets(actor,card,subject,targets,permit.previews));
  insert into photos.evidence_page values(actor,card,revision,permit.epoch,page,null,permit.expires)
  on conflict(owner_id,batch_id) do update set catalog=excluded.catalog,epoch=excluded.epoch,page=excluded.page,
    answer=null,expires=excluded.expires;
  return page;
end $$;

create function photos.current_evidence(actor uuid,card uuid)
returns photos.evidence_page language plpgsql set search_path='' as $$
declare p photos.evidence_page; permit photos.evidence_scope;
begin
  select * into permit from photos.evidence_scope where owner_id=actor and batch_id=card
    and approved and expires>clock_timestamp() and previews is not null for share;
  if not found then return null; end if;
  select e.* into p from photos.evidence_page e join photos.batches b
    on (b.owner_id,b.id,b.preview_set)=(e.owner_id,e.batch_id,e.catalog)
    where e.owner_id=actor and e.batch_id=card and e.epoch=permit.epoch and e.catalog=permit.catalog and e.expires>clock_timestamp()
      and b.directed and b.phase='previews' and b.waiting='previews_ready';
  if not found then return null; end if;
  if photos.evidence_targets(actor,card,p.page->>'subject',p.page->'targets',permit.previews) is distinct from p.page->'targets'
    then raise exception 'Evidence changed'; end if;
  return p;
end $$;

create function public.photo_evidence_v1(p_owner uuid,p_batch uuid,p_reply jsonb default null,p_epoch uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=neckardt_mcp.browser_owner(); p photos.evidence_page;
  item jsonb; target jsonb; n int:=0; patch bytea; key text; detail boolean; crops boolean; dims jsonb;
begin
  if actor is null or actor is distinct from p_owner then raise exception 'Invalid owner' using errcode='42501'; end if;
  -- Serialize with selection and any replacement request, without holding a
  -- lease or waiting on a phone in the transaction.
  perform 1 from photos.batches where owner_id=actor and id=p_batch for update;
  perform photos.check_evidence_session(actor);
  if p_reply is null and p_epoch is not null then
    perform 1 from photos.evidence_scope where owner_id=actor and batch_id=p_batch
      and approved and epoch=p_epoch and expires>clock_timestamp() for share;
    if not found then
      perform photos.check_evidence_session(actor);
      return '{"inactive":true}';
    end if;
  end if;
  p := photos.current_evidence(actor,p_batch);
  perform photos.check_evidence_session(actor);
  if p.page is not null and p.epoch is distinct from p_epoch then
    raise exception 'Stale evidence grant' using errcode='42501';
  end if;
  if p_reply is null then
    if p.page is null or p.answer is not null then return '{}'; end if;
    if p.expires<=clock_timestamp() then return '{"inactive":true}'; end if;
    perform photos.check_evidence_session(actor);
    return jsonb_build_object('page',p.page);
  end if;
  if p.page is null or p_reply->'page' is distinct from p.page or octet_length(p_reply::text)>560000
      or p_reply - array['page','items'] <> '{}' or jsonb_typeof(p_reply->'items') is distinct from 'array'
      or jsonb_array_length(p_reply->'items') not in (0,jsonb_array_length(p.page->'targets'))
      or (p.answer is not null and p.answer is distinct from p_reply->'items')
    then raise exception 'Stale or invalid evidence'; end if;
  detail := p.page->>'subject'<>'overview';
  crops := (p.page->>'crops')::boolean;
  -- Empty is an explicit abstention. Never turn missing pixels into a zero.
  for item in select value from jsonb_array_elements(p_reply->'items') loop
    target := p.page->'targets'->n;
    if jsonb_typeof(item) is distinct from 'object' or item->'frame' is distinct from target->'frame'
       or item-array['frame','bytes','aesthetics','faceQuality','jpeg','width','height','x','y','focus','confirmedBps','source','orientation'] <> '{}'
       or item->'orientation' is distinct from '1'::jsonb
       or item->>'source' is distinct from (case when detail then 'embedded' else 'preview' end)
       or jsonb_typeof(item->'bytes') is distinct from 'number'
       or (item->>'bytes')::int not between 1 and 134217728
       or (item ? 'confirmedBps' and (jsonb_typeof(item->'confirmedBps')<>'number' or (item->>'confirmedBps')::int not between 1 and 1000000000))
       or (not crops and item ? 'jpeg')
       or (not detail and item ?| array['width','height','x','y','focus'])
    then raise exception 'Invalid evidence item'; end if;
    foreach key in array array['aesthetics','faceQuality','focus'] loop
      if item ? key and (jsonb_typeof(item->key)<>'number' or
         (item->>key)::numeric not between (case when key='aesthetics' then -1 else 0 end)
             and (case when key='focus' then 1000 else 1 end))
      then raise exception 'Invalid hint'; end if;
    end loop;
    if detail then
      foreach key in array array['width','height','x','y'] loop
        if jsonb_typeof(item->key) is distinct from 'number' then raise exception 'Missing geometry'; end if;
      end loop;
      if n=0 then dims := jsonb_build_array(item->'width',item->'height'); end if;
      if dims <> jsonb_build_array(item->'width',item->'height') or
         (item->>'width')::int not between 800 and 12000 or (item->>'height')::int not between 800 and 12000 or
         greatest((item->>'width')::int,(item->>'height')::int)<1600 or
         (item->>'width')::int*(item->>'height')::int>36000000 or
         (item->>'x')::int not between 0 and (item->>'width')::int-192 or
         (item->>'y')::int not between 0 and (item->>'height')::int-192 or
         (item->>'x')::int+96<>(target->>'x')::int*(item->>'width')::int/10000 or
         (item->>'y')::int+96<>(target->>'y')::int*(item->>'height')::int/10000 or
         (crops and jsonb_typeof(item->'jpeg') is distinct from 'string')
      then raise exception 'Invalid geometry'; end if;
    end if;
    if crops then
      patch := decode(item->>'jpeg','base64');
      if length(patch) not between 32 and 65536 or substr(patch,1,2)<>decode('ffd8','hex')
          or position(decode('ffc000110800c000c003','hex') in patch)=0
          or position(decode('ffd9','hex') in patch)<>length(patch)-1
          or position(decode('ffd8','hex') in substr(patch,3))>0
          or position(decode('ffe1','hex') in patch)>0 or position(decode('ffed','hex') in patch)>0
      then raise exception 'Invalid patch'; end if;
    end if;
    n := n+1;
  end loop;
  update photos.evidence_page set answer=p_reply->'items'
    where owner_id=actor and batch_id=p_batch and page=p.page and epoch=p.epoch and answer is null and expires>clock_timestamp();
  if (not found and p.answer is null) or p.expires<=clock_timestamp() then
    raise exception 'Evidence expired';
  end if;
  -- Waiting on the answer row can outlive the signed session. Raising
  -- here also rolls back an answer that was written after sign-out.
  perform photos.check_evidence_session(actor);
  return '{"accepted":true}';
end $$;

-- The caller has to hold the approved private authority. Rotate by revoking
-- first, never by editing a grant in place. In-flight pages cascade atomically.
create function photos.revoke_evidence(actor uuid,card uuid,token uuid)
returns void language plpgsql set search_path='' as $$
begin
  perform 1 from photos.batches where owner_id=actor and id=card for update;
  delete from photos.evidence_scope where owner_id=actor and batch_id=card and epoch=token;
end $$;

create function photos.expire_evidence() returns void language plpgsql set search_path='' as $$
begin
  delete from photos.evidence_scope where expires<=clock_timestamp();
  delete from photos.evidence_page where expires<=clock_timestamp();
end $$;

create function photos.clear_evidence() returns trigger language plpgsql security definer set search_path='' as $$
begin
  delete from photos.evidence_scope where owner_id=new.owner_id and batch_id=new.id
    and (new.waiting is distinct from 'previews_ready' or catalog is distinct from new.preview_set);
  return new;
end $$;
create trigger clear_evidence after update of waiting,preview_set on photos.batches
  for each row when (old.waiting is distinct from new.waiting or old.preview_set is distinct from new.preview_set)
  execute function photos.clear_evidence();

revoke all on function photos.evidence_targets(uuid,uuid,text,jsonb,jsonb),
  photos.revoke_evidence(uuid,uuid,uuid),photos.expire_evidence(),
  photos.ask_evidence(uuid,uuid,uuid,text,jsonb,boolean),photos.current_evidence(uuid,uuid),
  photos.clear_evidence(),photos.bind_evidence(uuid,uuid,uuid),
  public.photo_evidence_consent_v1(uuid,uuid,text,uuid),public.photo_evidence_v1(uuid,uuid,jsonb,uuid)
  from public,anon,authenticated,service_role;
grant execute on function public.photo_evidence_consent_v1(uuid,uuid,text,uuid),
  public.photo_evidence_v1(uuid,uuid,jsonb,uuid) to authenticated;
