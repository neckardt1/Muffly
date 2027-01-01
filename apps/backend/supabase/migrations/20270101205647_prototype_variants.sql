-- Preserve the existing RPC signature, owner check, privileges, media and wake contract.
-- The shipped camera trials keep their A/B wire IDs. Pipeline variants use stable slugs.
create or replace function public.muffly_prototype_feedback(p_owner uuid, p_request uuid, p_detail jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  contract constant uuid := '6083e299-39fa-431a-9595-deb945a090dd';
  fields constant text[] := array['decision','revision','build','action','variant','comment','comment_on','live'];
  variant_pattern constant text := case p_detail->>'decision'
    when 'camera.review.second-round' then '^[AB]$'
    when 'camera.review.selection-marks' then '^[AB]$'
    when 'photos.pipeline' then '^[a-z][a-z0-9-]{0,47}$'
  end;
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
       variant_pattern is not null
       and jsonb_typeof(p_detail->'revision')='string' and p_detail->>'revision' ~ '^[a-z0-9-]{1,64}$'
       and jsonb_typeof(p_detail->'build')='string' and length(p_detail->>'build') between 1 and 40
       and jsonb_typeof(p_detail->'live')='boolean'
       and jsonb_typeof(p_detail->'comment')='string'
       and (p_detail->'comment_on'='null' or
            (jsonb_typeof(p_detail->'comment_on')='string' and p_detail->>'comment_on' ~ variant_pattern))
       and (case p_detail->>'action'
         when 'pick' then jsonb_typeof(p_detail->'variant')='string' and p_detail->>'variant' ~ variant_pattern
         when 'neither' then p_detail->'variant'='null'
         when 'comment' then jsonb_typeof(p_detail->'variant')='string' and p_detail->>'variant' ~ variant_pattern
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
