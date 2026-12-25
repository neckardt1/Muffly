-- Review notes are private to the same owner and learning readers as recall cards.
-- An occasion and its response never enter the feedback stream.
create table flashcards_private.feedback (
  owner_id uuid not null references auth.users on delete cascade,
  id uuid not null,
  card_id uuid not null,
  kind text not null check(kind in ('comment','humanify')),
  note text not null,
  created_at timestamptz not null default now(),
  primary key(owner_id,id),
  check(case when kind='comment' then length(trim(note))>0 and length(note)<=1000 else note='' end)
);
alter table flashcards_private.feedback enable row level security;
revoke all on flashcards_private.feedback from public,anon,authenticated,service_role;
create index on flashcards_private.feedback(owner_id,created_at desc);

create function public.recall_feedback(p_owner uuid,p_id uuid,p_card uuid,p_kind text,p_note text)
returns uuid language plpgsql security definer set search_path='' as $$
begin
  perform flashcards_private.require_study_owner(p_owner);
  if not exists(select from flashcards_private.cards where owner_id=p_owner and id=p_card
      and kind in ('fact','habit-recall')) then
    raise exception using errcode='PT404',message='Card unavailable';
  end if;
  insert into flashcards_private.feedback(owner_id,id,card_id,kind,note)
    values(p_owner,p_id,p_card,p_kind,p_note) on conflict do nothing;
  if not exists(select from flashcards_private.feedback where owner_id=p_owner and id=p_id
      and card_id=p_card and kind=p_kind and note=p_note) then
    raise exception using errcode='PT409',message='Feedback already saved';
  end if;
  return p_id;
end $$;
revoke all on function public.recall_feedback(uuid,uuid,uuid,text,text) from public,anon,authenticated,service_role;
grant execute on function public.recall_feedback(uuid,uuid,uuid,text,text) to authenticated;

-- Keep the existing owner and OAuth checks in study_home and get_habit_learning.
alter function flashcards_private.learning_summary(uuid) rename to learning_stats;
create function flashcards_private.learning_summary(actor uuid) returns jsonb
language sql stable set search_path='' as $$
  select flashcards_private.learning_stats(actor) || jsonb_build_object('feedback',
    coalesce((select jsonb_agg(f order by f.created_at desc) from (
      select id,card_id,kind,note,created_at from flashcards_private.feedback
      where owner_id=actor order by created_at desc limit 50
    ) f),'[]'::jsonb))
$$;
revoke all on function flashcards_private.learning_summary(uuid) from public,anon,authenticated,service_role;
