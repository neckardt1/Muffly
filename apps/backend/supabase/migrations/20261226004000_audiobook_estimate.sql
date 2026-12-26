alter table audiobooks.editions add column estimated_seconds integer check (estimated_seconds > 0);
create or replace function public.audiobook_editions(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  if neckardt_mcp.browser_owner() is distinct from p_user then raise exception 'Account changed'; end if;
  return coalesce((select jsonb_object_agg(e.slug,jsonb_strip_nulls(jsonb_build_object(
    'estimated_seconds',case when e.status <> 'complete' then e.estimated_seconds end,
    'status',e.status,'segments',coalesce(parts.items,'[]'),
    'trial',case when e.trial_first is not null or
        (s.owner_id=p_user and e.status='ready' and e.trial_next is not null)
      then jsonb_build_object(
        'status',case when e.trial_first is null then 'available'
          when e.trial_end<e.trial_first+6 then 'stopped'
          when parts.ready>=e.trial_end then 'complete' else 'active' end,
        'first',coalesce(e.trial_first,e.trial_next),'count',coalesce(e.trial_end-e.trial_first,6),
        'extra_cents',48,'total_cents',144,
        'can_manage',s.owner_id=p_user and (e.trial_first is null or e.trial_next<e.trial_end))
      end)))
    from audiobooks.editions e join public.sites s using(slug)
    cross join lateral (
      select count(*) ready, jsonb_agg(jsonb_build_object(
        'title',a.title,'seconds',a.seconds,'paths',a.paths,'model',
        case when a.idx>=e.trial_first and a.idx<e.trial_end then a.model end
      ) order by a.idx) items from audiobooks.segments a where a.slug=e.slug and a.ready
    ) parts where public.can_view_private_site(e.slug)),'{}');
end $$;
