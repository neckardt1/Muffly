-- Operator-provisioned reciprocal membership. No credentials or account IDs in source.
create table audiobooks.partners (
  owner_id uuid primary key references auth.users on delete cascade,
  partner_id uuid unique not null references auth.users on delete cascade,
  label text not null check (trim(label)<>''),
  check (owner_id<>partner_id)
);
alter table audiobooks.partners enable row level security;
revoke all on audiobooks.partners from public,anon,authenticated,service_role;

create function audiobooks.include_partner() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  insert into public.site_viewers(site_slug,viewer_id)
    select s.slug,p.partner_id from public.sites s join audiobooks.partners p using(owner_id)
    where s.slug=new.slug on conflict do nothing;
  return new;
end $$;
revoke all on function audiobooks.include_partner() from public,anon,authenticated,service_role;
create trigger include_partner after insert on audiobooks.books
  for each row execute function audiobooks.include_partner();

drop function public.audiobook_library(uuid);
create function public.audiobook_library(p_user uuid)
returns table(slug text,title text,owner_id uuid,parts integer,mime text,household boolean)
language plpgsql stable security definer set search_path='' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  if actor is distinct from p_user then raise exception 'Account changed'; end if;
  return query select s.slug,s.title,s.owner_id,b.parts,b.mime,
    exists(select 1 from audiobooks.partners p join public.site_viewers v on v.viewer_id=p.partner_id
      where p.owner_id=s.owner_id and v.site_slug=s.slug and actor in (p.owner_id,p.partner_id))
    from audiobooks.books b
    join public.sites s using(slug) where public.can_view_private_site(s.slug) order by s.title;
end $$;

-- Append offline observations using their original time. Replays are idempotent.
create or replace function public.audiobook_sync(p_user uuid,p_slug text,p_entries jsonb)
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
    select m.id,coalesce(nullif(trim(a.display_name),''),p.label,'Listener '||left(m.id::text,6)),
      (extract(epoch from l.listened_at)*1000)::bigint,l.seconds
    from members m left join public.account_profiles a on a.user_id=m.id
    left join audiobooks.partners p on p.owner_id=m.id and p.partner_id=actor
    cross join lateral (select t.listened_at,t.seconds from audiobooks.listens t
      where t.slug=p_slug and t.listener=m.id order by t.listened_at desc limit 40) l
    order by l.listened_at desc;
end $$;

revoke all on function public.audiobook_library(uuid) from public,anon,authenticated,service_role;
grant execute on function public.audiobook_library(uuid) to authenticated;
