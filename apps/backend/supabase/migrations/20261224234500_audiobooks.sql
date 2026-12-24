-- A site with no HTML is the existing shareable item (including pending invites).
create schema audiobooks;
revoke all on schema audiobooks from public, anon, authenticated, service_role;
create table audiobooks.books (
  slug text primary key references public.sites on delete cascade,
  parts integer not null check (parts between 1 and 4096),
  mime text not null check (mime in ('audio/mpeg','audio/mp4'))
);
create table audiobooks.listens (
  slug text references audiobooks.books on delete cascade,
  listener uuid references auth.users on delete cascade,
  listened_at timestamptz not null,
  seconds double precision not null check (seconds between 0 and 10000000),
  primary key (slug,listener,listened_at)
);
alter table audiobooks.books enable row level security;
alter table audiobooks.listens enable row level security;

create function public.audiobook_add(p_id uuid, p_title text, p_parts integer, p_mime text, p_user uuid)
returns void language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner(); book text := 'audio-' || p_id;
begin
  if actor is distinct from p_user or length(p_title)>240 then raise exception 'Invalid book'; end if;
  insert into public.sites values(book,p_title,actor);
  insert into audiobooks.books values(book,p_parts,p_mime);
end $$;

create function public.audiobook_library(p_user uuid)
returns table(slug text,title text,owner_id uuid,parts integer,mime text)
language plpgsql stable security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  if actor is distinct from p_user then raise exception 'Account changed'; end if;
  return query select s.slug,s.title,s.owner_id,b.parts,b.mime from audiobooks.books b
    join public.sites s using(slug) where public.can_view_private_site(s.slug) order by s.title;
end $$;

-- Append offline observations using their original time. Replays are idempotent.
create function public.audiobook_sync(p_user uuid,p_slug text,p_entries jsonb)
returns table(listener uuid,label text,at_ms bigint,seconds double precision)
language plpgsql security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  if actor is distinct from p_user or not public.can_view_private_site(p_slug)
    then raise exception using errcode='42501', message='Book unavailable'; end if;
  insert into audiobooks.listens
    select p_slug,actor,to_timestamp(e.at_ms/1000.0),e.seconds
      from jsonb_to_recordset(p_entries) e(at_ms bigint,seconds double precision)
      where e.at_ms between 1 and extract(epoch from now()+interval '2 minutes')*1000
    on conflict do nothing;
  return query
    with members as (
      select s.owner_id as id from public.sites s where s.slug=p_slug
      union select v.viewer_id from public.site_viewers v where v.site_slug=p_slug
    )
    select m.id,coalesce(nullif(trim(a.display_name),''),'Listener '||left(m.id::text,6)),
      (extract(epoch from l.listened_at)*1000)::bigint,l.seconds
    from members m left join public.account_profiles a on a.user_id=m.id
    cross join lateral (select t.listened_at,t.seconds from audiobooks.listens t
      where t.slug=p_slug and t.listener=m.id order by t.listened_at desc limit 40) l
    order by l.listened_at desc;
end $$;

-- Object names are owner UUID / book slug / part number. Never issue public URLs.
create function public.audiobook_readable(object_name text) returns boolean
language sql stable security definer set search_path='' as $$
  select exists (select 1 from audiobooks.books b join public.sites s using(slug)
    where s.slug=split_part(object_name,'/',2) and s.owner_id::text=split_part(object_name,'/',1)
      and public.can_view_private_site(s.slug) and neckardt_mcp.browser_owner() is not null)
$$;
revoke all on function public.audiobook_add(uuid,text,integer,text,uuid), public.audiobook_library(uuid),
  public.audiobook_sync(uuid,text,jsonb), public.audiobook_readable(text) from public,anon,authenticated,service_role;
grant execute on function public.audiobook_add(uuid,text,integer,text,uuid), public.audiobook_library(uuid),
  public.audiobook_sync(uuid,text,jsonb), public.audiobook_readable(text) to authenticated;

-- Schema-only PGlite fixtures have no Storage service.
do $$
begin
  if to_regclass('storage.buckets') is not null then
    insert into storage.buckets(id,name,public,file_size_limit) values ('audiobooks','audiobooks',false,5242880);
    create policy audiobook_upload on storage.objects for insert to authenticated with check (
      bucket_id='audiobooks' and split_part(name,'/',1)=(select auth.uid())::text
      and name ~ '^[0-9a-f-]+/audio-[0-9a-f-]{36}/[0-9]+$'
      and current_setting('request.jwt.claims',true)::jsonb->'is_anonymous'='false'::jsonb
      and not (current_setting('request.jwt.claims',true)::jsonb ? 'client_id')
    );
    create policy audiobook_download on storage.objects for select to authenticated using (
      bucket_id='audiobooks' and public.audiobook_readable(name)
    );
  end if;
end $$;
