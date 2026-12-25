-- Only the VPS operator can provision an edition or publish immutable segments.
create table audiobooks.editions (
  slug text primary key references audiobooks.books on delete cascade,
  status text not null default 'queued' check (status in ('queued','ready','credits','complete','paused')),
  heard double precision not null default 0 check (heard >= 0)
);
create table audiobooks.segments (
  slug text references audiobooks.editions on delete cascade,
  idx integer check (idx >= 0),
  title text not null,
  seconds double precision not null check (seconds > 0 and seconds <= 7200),
  digest text not null,
  paths text[] not null check (cardinality(paths)>0),
  ready boolean not null default false,
  expires timestamptz not null default now() + interval '10 minutes',
  primary key(slug,idx)
);
alter table audiobooks.editions enable row level security;
alter table audiobooks.segments enable row level security;

-- The renderer holds no Storage admin key. Each random 256-bit object name
-- authorizes a single insert during staging. No listing, overwrite or read.
create function public.audiobook_staging(p_name text) returns boolean
language sql stable security definer set search_path='' as $$
  select exists(select 1 from audiobooks.segments
    where not ready and expires>now() and p_name=any(paths))
$$;
revoke all on function public.audiobook_staging(text) from public,authenticated,service_role;
grant execute on function public.audiobook_staging(text) to anon;
do $$
begin
  if to_regclass('storage.objects') is not null then
    create policy staged_audio on storage.objects for insert to anon
      with check (bucket_id='audiobooks' and public.audiobook_staging(name));
  end if;
end $$;

create function public.audiobook_editions(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  if neckardt_mcp.browser_owner() is distinct from p_user then raise exception 'Account changed'; end if;
  return coalesce((select jsonb_object_agg(e.slug,jsonb_build_object('status',e.status,
    'segments',coalesce((select jsonb_agg(jsonb_build_object('title',s.title,'seconds',s.seconds,
      'paths',s.paths) order by s.idx) from audiobooks.segments s where s.slug=e.slug and s.ready),'[]')))
    from audiobooks.editions e where public.can_view_private_site(e.slug)),'{}');
end $$;

-- Only playback events that were actually saved for this member can advance
-- the rolling target. Seeking, replay and stale devices never add to the buffer.
create function public.audiobook_heard(p_user uuid,p_slug text,p_times bigint[]) returns void
language plpgsql security definer set search_path='' as $$
begin
  if neckardt_mcp.browser_owner() is distinct from p_user or not public.can_view_private_site(p_slug)
    then raise exception using errcode='42501',message='Book unavailable'; end if;
  update audiobooks.editions set heard=greatest(heard,(
    select max(l.seconds) from audiobooks.listens l
    where l.slug=p_slug and l.listener=p_user and l.listened_at=any(
      select to_timestamp(t/1000.0) from unnest(p_times) t)
      and l.seconds <= (select sum(seconds) from audiobooks.segments where slug=p_slug and ready)
  )) where slug=p_slug;
end $$;
revoke all on function public.audiobook_editions(uuid),public.audiobook_heard(uuid,text,bigint[])
  from public,anon,authenticated,service_role;
grant execute on function public.audiobook_editions(uuid),public.audiobook_heard(uuid,text,bigint[]) to authenticated;
