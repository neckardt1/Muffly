-- Keep media out of the long-lived outcome, work event, webhook and RPC response.
create table muffly_private.prototype_audio (
  owner_id uuid not null, request_id uuid not null,
  clip bytea not null check (octet_length(clip) between 64 and 1048576),
  expires_at timestamptz not null default now() + interval '24 hours',
  primary key(owner_id,request_id),
  foreign key(owner_id,request_id) references muffly_private.outcomes(owner_id,id) on delete cascade
);
alter table muffly_private.prototype_audio enable row level security;
revoke all on muffly_private.prototype_audio from public,anon,authenticated,service_role;

-- Same trusted SQL boundary as read_outcome. A 12 KiB slice fits in the connector
-- response. Offsets are bytes and every full slice is a multiple of three.
create function muffly_private.read_prototype_audio(p_owner uuid,p_work uuid,p_offset integer default 0)
returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('offset',p_offset,'bytes',octet_length(a.clip),
    'sha256',o.detail->>'audio_sha256','expires_at',a.expires_at,
    'm4a',replace(encode(substring(a.clip from p_offset+1 for 12288),'base64'),chr(10),''))
  from muffly_private.work w
  join muffly_private.outcomes o on o.owner_id=w.owner_id and o.id=w.reference
  join muffly_private.prototype_audio a on a.owner_id=o.owner_id and a.request_id=o.id
  where w.owner_id=p_owner and w.id=p_work and w.kind='experience.outcome'
    and o.app='prototype-lab' and o.kind='prototype.feedback'
    and a.expires_at>statement_timestamp() and p_offset between 0 and octet_length(a.clip)-1
$$;
revoke all on function muffly_private.read_prototype_audio(uuid,uuid,integer)
  from public,anon,authenticated,service_role;

create function muffly_private.purge_prototype_audio() returns void language sql set search_path='' as $$
  delete from muffly_private.prototype_audio where expires_at<=statement_timestamp()
$$;
revoke all on function muffly_private.purge_prototype_audio() from public,anon,authenticated,service_role;
do $$ begin
  if exists(select from pg_extension where extname='pg_cron') then
    perform cron.schedule('muffly-purge-prototype-audio','*/5 * * * *','select muffly_private.purge_prototype_audio()');
  end if;
end $$;

-- Require the recorder's M4A movie header. Allow AAC encoder padding around
-- a 90 s recording. The reader must still treat the media as untrusted.
create function muffly_private.check_prototype_audio(clip bytea) returns void
language plpgsql immutable set search_path='' as $$
declare
  movie int := position('moov'::bytea in clip);
  header int := movie + 8;
  scale bigint;
  ticks bigint;
begin
  if octet_length(clip) not between 64 and 1048576 or substring(clip from 5 for 8)<>'ftypM4A '::bytea
    or movie<13 or substring(clip from header for 5)<>decode('6d76686400','hex')
    or octet_length(clip)<header+24 or position('mdat'::bytea in clip)=0
    or position('mp4a'::bytea in clip)=0 or position('soun'::bytea in clip)=0 then
    raise exception using errcode='22023',message='Invalid recording';
  end if;
  scale := ('x'||encode(substring(clip from header+16 for 4),'hex'))::bit(32)::bigint;
  ticks := ('x'||encode(substring(clip from header+20 for 4),'hex'))::bit(32)::bigint;
  if scale=0 or ticks=0 or ticks*10>scale*901 then
    raise exception using errcode='22023',message='Invalid recording duration';
  end if;
end $$;
revoke all on function muffly_private.check_prototype_audio(bytea) from public,anon,authenticated,service_role;

create or replace function public.muffly_prototype_feedback(p_owner uuid, p_request uuid, p_detail jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  contract constant uuid := '6083e299-39fa-431a-9595-deb945a090dd';
  fields constant text[] := array['decision','revision','build','action','variant','comment','comment_on','live'];
  delivered boolean;
  voice jsonb;
  fingerprint text;
  media bytea;
  available boolean;
begin
  perform muffly_private.check_owner(p_owner);
  if p_detail ? 'voice' then
    voice := p_detail->'voice';
    p_detail := p_detail-'voice';
    fingerprint := voice->>'sha256';
    if not coalesce(jsonb_typeof(voice)='object' and voice-array['sha256','m4a']='{}'
        and jsonb_typeof(voice->'sha256')='string' and fingerprint ~ '^[0-9a-f]{64}$'
        and p_detail->>'action'='comment' and p_detail->'live'='false',false) then
      raise exception using errcode='22023',message='Invalid voice note';
    end if;
    if voice ? 'm4a' then
      if jsonb_typeof(voice->'m4a') is distinct from 'string' or octet_length(voice->>'m4a')>1398104 then
        raise exception using errcode='22023',message='Invalid recording size';
      end if;
      begin
        media := decode(voice->>'m4a','base64');
      exception when data_exception then
        raise exception using errcode='22023',message='Invalid recording encoding';
      end;
      if encode(sha256(media),'hex')<>fingerprint then
        raise exception using errcode='22023',message='Recording mismatch';
      end if;
      perform muffly_private.check_prototype_audio(media);
    end if;
  end if;
  if p_request is null or jsonb_typeof(p_detail) is distinct from 'object'
     or not (p_detail ?& fields) or p_detail - fields <> '{}'
     or octet_length(p_detail::text)>16384
     or not coalesce(
       p_detail->>'decision' in ('camera.review.second-round','camera.review.selection-marks')
       and jsonb_typeof(p_detail->'revision')='string' and p_detail->>'revision' ~ '^[a-z0-9-]{1,64}$'
       and jsonb_typeof(p_detail->'build')='string' and length(p_detail->>'build') between 1 and 40
       and jsonb_typeof(p_detail->'live')='boolean'
       and jsonb_typeof(p_detail->'comment')='string'
       and p_detail->'comment_on' in ('"A"', '"B"', 'null')
       and (case p_detail->>'action'
         when 'pick' then p_detail->>'variant' in ('A','B')
         when 'neither' then p_detail->'variant'='null'
         when 'comment' then p_detail->>'variant' in ('A','B')
           and p_detail->'comment_on'=p_detail->'variant' and btrim(p_detail->>'comment')<>''
         else false end), false)
  then raise exception using errcode='22023',message='Invalid prototype feedback'; end if;

  if voice is not null then
    p_detail := p_detail || jsonb_build_object('audio_sha256',fingerprint);
    -- A digest alone checks an earlier submission. Never create a text-only fallback.
    if media is null and not exists (select from muffly_private.outcomes
        where owner_id=p_owner and id=p_request) then
      raise exception using errcode='PT404',message='No recording receipt';
    end if;
  end if;
  insert into muffly_private.outcomes(owner_id,id,app,revision,kind,detail)
    values(p_owner,p_request,'prototype-lab',contract,'prototype.feedback',p_detail)
    on conflict do nothing;
  if found then
    if voice is not null then
      -- Fail closed without the private retention job. Never block receipt checks.
      if to_regclass('cron.job') is null then
        raise exception using errcode='PT503',message='Recording retention unavailable';
      end if;
      if not exists(select from cron.job where jobname='muffly-purge-prototype-audio' and active
          and database=current_database() and username=current_user
          and command='select muffly_private.purge_prototype_audio()' and schedule='*/5 * * * *') then
        raise exception using errcode='PT503',message='Recording retention unavailable';
      end if;
      -- Clear any backlog even if the scheduled runner missed a tick.
      perform muffly_private.purge_prototype_audio();
      insert into muffly_private.prototype_audio(owner_id,request_id,clip) values(p_owner,p_request,media);
    end if;
    perform muffly_private.wake(p_owner,'experience.outcome',p_request);
  elsif not exists (select from muffly_private.outcomes where owner_id=p_owner and id=p_request
      and (app,revision,kind,detail)=('prototype-lab',contract,'prototype.feedback',p_detail)) then
    raise exception using errcode='PT409',message='Request changed';
  end if;

  select w.resolved_at is not null or exists (
    select from muffly_private.deliveries d where d.work_id=w.id and d.owner_id=p_owner
      and d.accepted_at is not null
  ) into strict delivered from muffly_private.work w
    where w.owner_id=p_owner and w.reference=p_request and w.kind='experience.outcome';
  if voice is not null then
    select exists(select from muffly_private.prototype_audio
      where owner_id=p_owner and request_id=p_request and expires_at>statement_timestamp()) into available;
    return jsonb_build_object('id',p_request,'sent',delivered,'audio_sha256',fingerprint,'available',available);
  end if;
  return jsonb_build_object('id',p_request,'sent',delivered);
end $$;
revoke all on function public.muffly_prototype_feedback(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function public.muffly_prototype_feedback(uuid,uuid,jsonb) to authenticated;
notify pgrst,'reload schema';
