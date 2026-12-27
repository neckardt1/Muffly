-- Only an explicit request shares a bounded set of silent, timestamped stills.
-- A reply or cancellation drops the images. The batch ID prevents a delayed
-- background upload from reopening completed work.
create table muffly_private.video_reviews (
  owner_id uuid references auth.users on delete cascade,
  batch uuid,
  created_at timestamptz not null default now(),
  clips jsonb,
  suggestions jsonb,
  primary key(owner_id,batch),
  check (clips is null or suggestions is null)
);
revoke all on muffly_private.video_reviews from public,anon,authenticated,service_role;
create trigger refresh after update on muffly_private.video_reviews
  for each row execute function muffly_private.invalidate();

create function public.video_review(p_owner uuid,p_batch uuid,p_clips jsonb default null,p_close boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r muffly_private.video_reviews; c jsonb; n int := 0; ms int;
begin
  perform muffly_private.check_owner(p_owner);
  if p_batch is null then raise exception 'Missing batch'; end if;
  if p_close then
    insert into muffly_private.video_reviews(owner_id,batch) values(p_owner,p_batch)
      on conflict(owner_id,batch) do update set clips=null,suggestions=null;
    perform muffly_private.resolve(p_owner,'video.previews.ready',p_batch);
  elsif p_clips is not null then
    if jsonb_typeof(p_clips)<>'array' or jsonb_array_length(p_clips) not between 1 and 20
       or octet_length(p_clips::text)>4194304 then raise exception 'Invalid clip list'; end if;
    for c in select value from jsonb_array_elements(p_clips) loop
      n := n+1;
      ms := (c->>'duration_ms')::int;
      if not coalesce((c->>'clip')::int=n and ms>0
         and (c->>'width')::int>0 and (c->>'height')::int>0
         and c->>'codec' in ('H.264','HEVC')
         and jsonb_typeof(c->'samples_ms')='array' and jsonb_array_length(c->'samples_ms') between 1 and 8
         and not exists(select from jsonb_array_elements_text(c->'samples_ms') t where t::int not between 0 and ms or t is null)
         and length(c->>'jpeg') between 8 and 200000 and c->>'jpeg' like '/9j/%'
         and c - array['clip','duration_ms','width','height','codec','fps','samples_ms','jpeg']='{}',false)
      then raise exception 'Invalid preview'; end if;
    end loop;
    insert into muffly_private.video_reviews(owner_id,batch,clips) values (p_owner,p_batch,p_clips)
      on conflict do nothing;
    if found then perform muffly_private.wake(p_owner,'video.previews.ready',p_batch); end if;
  end if;
  select * into r from muffly_private.video_reviews where owner_id=p_owner and batch=p_batch;
  if not found then return '{"stage":"new"}'; end if;
  if r.clips is not null and p_clips is not null and r.clips<>p_clips then raise exception 'Batch changed'; end if;
  return jsonb_build_object('stage',case when r.clips is not null then 'waiting'
    when r.suggestions is not null then 'ready' else 'closed' end,'suggestions',r.suggestions);
end $$;
revoke all on function public.video_review(uuid,uuid,jsonb,boolean) from public,anon,service_role;
grant execute on function public.video_review(uuid,uuid,jsonb,boolean) to authenticated;

-- Editorial hints only. The phone always requires the user to choose Keep.
create function muffly_private.video_suggest(p_owner uuid,p_batch uuid,p_suggestions jsonb)
returns void language plpgsql set search_path='' as $$
declare r muffly_private.video_reviews; hint jsonb; n int; seen int[] := '{}';
begin
  select * into strict r from muffly_private.video_reviews where owner_id=p_owner and batch=p_batch for update;
  if r.suggestions = p_suggestions then return; end if;
  if r.clips is null or p_suggestions is null or jsonb_typeof(p_suggestions)<>'array'
     or jsonb_array_length(p_suggestions)>jsonb_array_length(r.clips) then raise exception 'Review unavailable'; end if;
  for hint in select value from jsonb_array_elements(p_suggestions) loop
    n := (hint->>'clip')::int;
    if not coalesce(n between 1 and jsonb_array_length(r.clips) and not n=any(seen)
      and jsonb_typeof(hint->'clip')='number' and jsonb_typeof(hint->'start_ms')='number'
      and jsonb_typeof(hint->'end_ms')='number' and jsonb_typeof(hint->'note')='string'
      and (hint->>'start_ms')::int>=0 and (hint->>'end_ms')::int>(hint->>'start_ms')::int
      and (hint->>'end_ms')::int<=(r.clips->(n-1)->>'duration_ms')::int
      and length(trim(hint->>'note')) between 1 and 240
      and hint - array['clip','start_ms','end_ms','note']='{}',false)
    then raise exception 'Invalid video suggestion'; end if;
    seen:=array_append(seen,n);
  end loop;
  update muffly_private.video_reviews set clips=null,suggestions=p_suggestions
    where owner_id=p_owner and batch=p_batch;
  perform muffly_private.resolve(p_owner,'video.previews.ready',p_batch);
end $$;
revoke all on function muffly_private.video_suggest(uuid,uuid,jsonb) from public,anon,authenticated,service_role;
notify pgrst,'reload schema';
