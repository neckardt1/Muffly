-- Private opt-in. The normal Dot alert preference and session checks still apply.
create table photos.upload_reminders (
  owner_id uuid primary key references auth.users on delete cascade
);
alter table photos.upload_reminders enable row level security;
revoke all on photos.upload_reminders from public,anon,authenticated,service_role;

alter table muffly_private.notifications add column originals_batch uuid;
create unique index one_originals_notice on muffly_private.notifications(owner_id,originals_batch)
  where originals_batch is not null;

-- A queued original remains need_raw until a worker claims it. Use the same
-- storage check as photo_edit_queue so a delayed send cannot ask for it again.
create function photos.missing_originals(actor uuid, card uuid) returns integer
language plpgsql stable strict set search_path='' as $$
begin
  return (select count(*)::int from photos.jobs j
    where j.owner_id=actor and j.batch_id=card and j.frame is not null and j.stage='need_raw'
      and not exists(select from storage.objects o where o.bucket_id='photos' and o.name=photos.raw_path(j)));
end $$;

create function photos.prompt_upload() returns trigger language plpgsql set search_path='' as $$
declare n integer; heading text; message text;
begin
  if not exists(select from photos.upload_reminders where owner_id=new.owner_id) then return null; end if;
  n := photos.missing_originals(new.owner_id,new.id);
  if n=0 then return null; end if;
  heading := case when n=1 then '1 photo shortlisted' else n||' photos shortlisted' end;
  message := case when n=1 then 'Open Muffly to upload the original.' else 'Open Muffly to upload the originals.' end;
  insert into muffly_private.notifications(owner_id,originals_batch,target,alert,title,body,push_title,push_body)
    values(new.owner_id,new.id,'photos',true,heading,message,heading,message)
    on conflict(owner_id,originals_batch) where originals_batch is not null do nothing;
  return null;
end $$;
revoke all on function photos.prompt_upload(),photos.missing_originals(uuid,uuid)
  from public,anon,authenticated,service_role;

-- apply_batch has published all the child jobs at this point. Empty selections
-- go straight to ready. A rollback also rolls back the notice and NOTIFY.
create trigger prompt_upload after update of phase on photos.batches
  for each row when (new.directed and old.phase='previews' and new.phase='edits')
  execute function photos.prompt_upload();

-- Both APNs and the authenticated shell resolve unread notices here.
create or replace function muffly_private.unread(at_time timestamptz)
returns setof muffly_private.notifications language sql stable set search_path='' as $$
  select n.* from muffly_private.notifications n where n.read_at is null and
    (n.originals_batch is null or photos.missing_originals(n.owner_id,n.originals_batch)>0) and
    (n.home_day is null or (n.home_day=(at_time at time zone 'America/Los_Angeles')::date
      and n.at<=at_time and exists(select from muffly_private.apps a
        where a.owner_id=n.owner_id and a.home and a.id=n.target and a.tier is distinct from 'link')))
$$;
