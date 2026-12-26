-- Invalidation only. A client always re-reads through owner-scoped RPCs.
-- Supabase Realtime is absent from offline databases.
create function muffly_private.topic() returns text
language plpgsql stable security definer set search_path='' as $$
begin
  return 'muffly:'||neckardt_mcp.browser_owner()::text;
exception when insufficient_privilege or invalid_text_representation then return null;
end $$;
revoke all on function muffly_private.topic() from public,anon,authenticated,service_role;
grant execute on function muffly_private.topic() to authenticated;

do $$
begin
  if to_regclass('realtime.messages') is not null then
    execute $policy$
      create policy muffly_owner_refresh on realtime.messages for select to authenticated
        using (extension='broadcast' and (select realtime.topic())=(select muffly_private.topic()))
    $policy$;
  end if;
end $$;

create function muffly_private.invalidate() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if to_regprocedure('realtime.send(jsonb,text,text,boolean)') is not null then
    if tg_op='DELETE' or (tg_op='UPDATE' and old.owner_id<>new.owner_id) then
      perform realtime.send('{}'::jsonb,'changed','muffly:'||old.owner_id::text,true);
    end if;
    if tg_op<>'DELETE' then
      perform realtime.send('{}'::jsonb,'changed','muffly:'||new.owner_id::text,true);
    end if;
  end if;
  return null;
exception when others then
  -- The receipt or publication must commit even during a Realtime outage.
  raise warning 'Muffly refresh deferred (%)',sqlstate;
  return null;
end $$;
revoke all on function muffly_private.invalidate() from public,anon,authenticated,service_role;
create trigger refresh after insert or update or delete on muffly_private.apps
  for each row execute function muffly_private.invalidate();
create trigger refresh after insert or update or delete on muffly_private.notifications
  for each row execute function muffly_private.invalidate();
create trigger refresh after insert or update or delete on muffly_private.state
  for each row execute function muffly_private.invalidate();
create trigger refresh after update of choice,confirmed_at on photos.jobs for each row
  when (new.direction is not null and new.verdict->>'decision'='review' and
        (old.choice is distinct from new.choice or old.confirmed_at is distinct from new.confirmed_at))
  execute function muffly_private.invalidate();
