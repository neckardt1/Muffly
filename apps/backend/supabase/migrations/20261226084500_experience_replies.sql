-- A retry must recover the original receipt without reapplying an old patch.
alter table muffly_private.work add column reply_patch jsonb;

create function muffly_private.read_outcome(p_owner uuid, p_work uuid)
returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('app',o.app,'kind',o.kind,'detail',o.detail,'reference',o.id,
    'resolved_at',w.resolved_at,'reply',w.reply_patch)
  from muffly_private.work w
  join muffly_private.outcomes o on o.owner_id=w.owner_id and o.id=w.reference
  where w.owner_id=p_owner and w.id=p_work and w.kind='experience.outcome' and o.kind<>'_patch'
$$;

create function muffly_private.reply(p_owner uuid, p_work uuid, p_patch jsonb)
returns boolean language plpgsql set search_path='' as $$
declare target text;
begin
  if jsonb_typeof(p_patch) is distinct from 'object' then
    raise exception using errcode='22023',message='Expected a state patch';
  end if;
  update muffly_private.work w set resolved_at=now(), reply_patch=p_patch
    from muffly_private.outcomes o
    where w.owner_id=p_owner and w.id=p_work and w.kind='experience.outcome' and w.resolved_at is null
      and o.owner_id=w.owner_id and o.id=w.reference and o.kind<>'_patch'
    returning o.app into target;
  if not found then
    if exists (select from muffly_private.work where owner_id=p_owner and id=p_work
        and kind='experience.outcome' and resolved_at is not null and reply_patch=p_patch)
      then return false; end if;
    raise exception using errcode='PT409',message='No matching open outcome';
  end if;

  insert into muffly_private.state as s(owner_id,app,value) values(p_owner,target,p_patch)
    on conflict (owner_id,app) do update set value=s.value||excluded.value;
  return true;
end $$;

revoke all on function muffly_private.read_outcome(uuid,uuid), muffly_private.reply(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
