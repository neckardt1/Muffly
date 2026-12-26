-- trial_next is the first uncommitted renderer index. Before opt-in the feed
-- offers it only for a full, bounded batch with no pending audio at that index.
alter table audiobooks.editions
  add column trial_next integer check (trial_next>=0),
  add column trial_first integer,
  add column trial_end integer,
  add column trial_full integer[];
alter table audiobooks.segments add column model text
  check (model in ('elevenlabs/eleven-v4','elevenlabs/eleven-v4-turbo'));

create function public.audiobook_trial(p_user uuid,p_slug text,p_first integer,p_action text)
returns void language plpgsql security definer set search_path='' as $$
begin
  if neckardt_mcp.browser_owner() is distinct from p_user or not exists (
    select from public.sites where slug=p_slug and owner_id=p_user
  ) then raise exception using errcode='42501',message='Book unavailable'; end if;
  if p_action='start' then
    -- A single shuffle per edition. A stale confirmation cannot move the offer
    -- past a new render, repeat the trial, or reveal its future assignments.
    update audiobooks.editions set trial_first=p_first,trial_end=p_first+6,
      trial_full=array(select i from generate_series(p_first,p_first+5) i order by random() limit 3)
      where slug=p_slug and trial_next=p_first and trial_first is null and status='ready'
      and not exists (select from audiobooks.segments where slug=p_slug and idx>=p_first);
  elsif p_action='stop' then
    update audiobooks.editions set trial_end=trial_next
      where slug=p_slug and trial_first=p_first and trial_next<trial_end;
  else
    raise exception 'Invalid trial action';
  end if;
  if not found then raise exception 'Trial changed. Refresh this book.'; end if;
end $$;
revoke all on function public.audiobook_trial(uuid,text,integer,text) from public,anon,authenticated,service_role;
grant execute on function public.audiobook_trial(uuid,text,integer,text) to authenticated;

-- Serialize the renderer with start/stop. A committed request (even on a
-- retry after a rate limit) keeps its assignment if the owner stops the trial.
create function audiobooks.reserve_narration(p_slug text,p_idx integer,p_commit boolean) returns text
language sql set search_path='' as $$
  update audiobooks.editions
    set trial_next=case when trial_first is null then null
      when p_commit then greatest(trial_next,p_idx+1) else trial_next end
    where slug=p_slug and (trial_first is null or p_idx<=trial_next or trial_next>=trial_end)
    returning case when p_idx>=trial_first and p_idx<trial_end then
      case when p_idx=any(trial_full) then 'elevenlabs/eleven-v4' else 'elevenlabs/eleven-v4-turbo' end
      else 'default' end
$$;
revoke all on function audiobooks.reserve_narration(text,integer,boolean) from public,anon,authenticated,service_role;

create or replace function public.audiobook_editions(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  if neckardt_mcp.browser_owner() is distinct from p_user then raise exception 'Account changed'; end if;
  return coalesce((select jsonb_object_agg(e.slug,jsonb_strip_nulls(jsonb_build_object(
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
