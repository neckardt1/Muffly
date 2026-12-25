-- One burst per job. Only the worker can select a frame or publish an edit.
create schema photos;
revoke all on schema photos from public,anon,authenticated,service_role;
create table photos.jobs (
  owner_id uuid references auth.users on delete cascade,
  id uuid,
  formats text[] not null,
  stage text not null default 'previews' check (stage in
    ('previews','selecting','need_raw','developing','ready','rejected','failed','saved','cancelled')),
  pick integer check (pick >= 0 and pick < cardinality(formats)),
  detail text,
  created timestamptz not null default now(),
  ticket uuid,
  until_at timestamptz,
  cleaned boolean not null default false,
  primary key(owner_id,id)
);
alter table photos.jobs enable row level security;

create function photos.prefix(j photos.jobs) returns text language sql immutable set search_path='' as $$
  select j.owner_id::text||'/'||j.id::text||'/'
$$;

create function photos.raw_path(j photos.jobs) returns text language sql immutable set search_path='' as $$
  select photos.prefix(j)||'raw/'||j.pick||'.'||j.formats[j.pick+1]
$$;

create function photos.missing(j photos.jobs) returns integer[] language plpgsql stable set search_path='' as $$
begin
  return array(select i from generate_series(0,cardinality(j.formats)-1) i where not exists (
    select 1 from storage.objects where bucket_id='photos' and name=photos.prefix(j)||'preview/'||i||'.jpg'
  ));
end $$;

create function public.photo_status(p_job uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs; missing integer[] := '{}';
begin
  select * into j from photos.jobs where owner_id=actor and id=p_job;
  if not found then raise exception using errcode='42501',message='Job unavailable'; end if;
  if j.stage='previews' then missing:=photos.missing(j); end if;
  return jsonb_build_object('stage',j.stage,'pick',j.pick,'detail',j.detail,'missing',missing,
    'raw',case when j.stage='need_raw' and not exists (
      select 1 from storage.objects where bucket_id='photos' and name=photos.raw_path(j)
    ) then photos.raw_path(j) end,
    'result',case when j.stage='ready' then photos.prefix(j)||'result.jpg' end);
end $$;

create function public.photo_begin(p_job uuid,p_formats text[]) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  if p_job is null or p_formats is null or cardinality(p_formats) not between 1 and 20
    or array_ndims(p_formats)<>1 or array_lower(p_formats,1)<>1
    or not p_formats <@ array['arw','dng'] or array_position(p_formats,null) is not null
    then raise exception 'Expected 1–20 ARW/DNG frames'; end if;
  insert into photos.jobs(owner_id,id,formats) values(actor,p_job,p_formats) on conflict do nothing;
  if not exists(select 1 from photos.jobs where owner_id=actor and id=p_job and formats=p_formats)
    then raise exception 'Frame list changed'; end if;
  return public.photo_status(p_job);
end $$;

create function public.photo_action(p_job uuid,p_action text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  update photos.jobs set stage=case
    when p_action='retry' then case when pick is null then 'previews' else 'need_raw' end
    else p_action end,detail=null,ticket=null,until_at=null
  where owner_id=actor and id=p_job and (
    (p_action='saved' and stage='ready') or (p_action='retry' and stage='failed')
    or (p_action='cancelled' and stage not in ('saved','rejected','cancelled')));
  return public.photo_status(p_job);
end $$;

create function public.photo_access(p_name text,p_write boolean) returns boolean
language plpgsql stable security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); j photos.jobs;
begin
  select * into j from photos.jobs where owner_id=actor and id::text=split_part(p_name,'/',2);
  if not found then return false; end if;
  if not p_write then return j.stage='ready' and p_name=photos.prefix(j)||'result.jpg'; end if;
  return (j.stage='previews' and exists(select 1 from generate_series(0,cardinality(j.formats)-1) i
    where p_name=photos.prefix(j)||'preview/'||i||'.jpg'))
    or (j.stage='need_raw' and p_name=photos.raw_path(j));
end $$;

-- The operator claims a short-lived, random per-job capability over private SQL.
-- No service key on the phone or in Codex. Storage sets request.headers.
create function public.photo_worker_access(p_name text,p_op text) returns boolean
language sql stable security definer set search_path='' as $$
  select exists(select 1 from photos.jobs j where
    j.ticket::text=nullif(current_setting('request.headers',true),'')::jsonb->>'x-photo-ticket'
    and j.until_at>now() and starts_with(p_name,photos.prefix(j)) and (
      p_op='read' or (p_op='write' and j.stage='developing' and p_name=photos.prefix(j)||'result.jpg')
      or (p_op='delete' and j.stage in ('saved','cancelled','rejected'))))
$$;

revoke all on function public.photo_begin(uuid,text[]),public.photo_status(uuid),public.photo_action(uuid,text),
  public.photo_access(text,boolean),public.photo_worker_access(text,text) from public,anon,authenticated,service_role;
grant execute on function public.photo_begin(uuid,text[]),public.photo_status(uuid),public.photo_action(uuid,text),
  public.photo_access(text,boolean) to authenticated;
grant execute on function public.photo_worker_access(text,text) to anon;

do $$
begin
  if to_regclass('storage.objects') is not null then
    insert into storage.buckets(id,name,public,file_size_limit) values('photos','photos',false,52428800);
    create policy photo_input on storage.objects for insert to authenticated
      with check(bucket_id='photos' and public.photo_access(name,true));
    create policy photo_result on storage.objects for select to authenticated
      using(bucket_id='photos' and public.photo_access(name,false));
    create policy photo_fetch on storage.objects for select to anon
      using(bucket_id='photos' and public.photo_worker_access(name,'read'));
    create policy photo_publish on storage.objects for insert to anon
      with check(bucket_id='photos' and public.photo_worker_access(name,'write'));
    create policy photo_cleanup on storage.objects for delete to anon
      using(bucket_id='photos' and public.photo_worker_access(name,'delete'));
  end if;
end $$;
