"""Publish validated VPS renderer checkpoints. One pass per timer tick."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
CONFIG = json.loads((ROOT / 'apps/backend/supabase/functions/_shared/public-config.json').read_text())
HOME = Path.home()


def db(sql):
    result = subprocess.run(['psql', '-XAtq', '-v', 'ON_ERROR_STOP=1'], input=sql,
                            text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError('Database request failed')
    return result.stdout.strip()


def quote(text):
    return "'" + text.replace("'", "''") + "'"


def publish(slug, idx, meta, audio):
    raw = audio.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    if (meta['index'] != idx or meta['sha256'] != digest or meta['voice'] != 'matilda'
            or meta['model'] != 'elevenlabs/eleven-v4-turbo'):
        raise ValueError('Invalid checkpoint')
    # Never expose pending paths to a client. The single-use names expire if interrupted.
    size = 5 * 1024 * 1024
    paths = ','.join("owner_id::text||'/'||slug||'/" + secrets.token_hex(32) + "'"
                     for _ in range(0, len(raw), size))
    where = f"slug={quote(slug)} and idx={idx}"
    missing = db(f"""
        insert into audiobooks.segments(slug,idx,title,seconds,digest,paths)
          select slug,{idx},{quote(meta['title'])},{float(meta['seconds'])},'{digest}',array[{paths}]
          from public.sites where slug={quote(slug)}
          on conflict(slug,idx) do update set expires=now()+interval '10 minutes'
          where not segments.ready and segments.digest=excluded.digest;
        select json_build_object('paths',paths,'missing',array(
          select path from unnest(paths) path where not exists (
            select 1 from storage.objects where bucket_id='audiobooks' and name=path)))
          from audiobooks.segments where {where} and digest='{digest}' and not ready;
    """)
    upload = json.loads(missing)
    for i, path in enumerate(upload['paths']):
        if path not in upload['missing']:
            continue
        request = urllib.request.Request(CONFIG['url']+'/storage/v1/object/audiobooks/'+path,
            raw[i*size:(i+1)*size], headers={'apikey':CONFIG['publishableKey'],
            'Content-Type':'application/octet-stream', 'Cache-Control':'no-store'})
        with urllib.request.urlopen(request, timeout=90) as response:
            if response.status not in (200, 201):
                raise RuntimeError('Upload failed')
    if db(f"""update audiobooks.segments set ready=true where {where}
        and cardinality(paths)=(select count(*) from storage.objects where bucket_id='audiobooks'
          and name=any(paths)) returning idx""") != str(idx):
        raise RuntimeError('Storage verification failed')


def ingest(name, slug):
    manifest = Path('matilda',name+'.manifest')
    if not manifest.exists():
        return
    rows = json.loads(manifest.read_text())['parts']
    state = json.loads(db(f"""select json_build_object('heard',heard,'count',
        (select count(*) from audiobooks.segments where slug={quote(slug)} and ready))
        from audiobooks.editions where slug={quote(slug)}"""))
    if len(rows) < state['count']:
        raise RuntimeError('Manifest regressed')
    for idx in range(state['count'],len(rows)):
        publish(slug,idx,rows[idx],Path('matilda',name,f'{idx:04}.mp3'))
    duration = sum(row['seconds'] for row in rows)
    complete = len(rows) == len(json.loads(Path(name+'.json').read_text()))
    status = 'complete' if complete else 'ready' if duration >= state['heard']+6900 else 'queued'
    if not complete and duration < state['heard']+7200:
        status = extend(name, len(rows), duration, state['heard']+7200)
    db(f"update audiobooks.editions set status='{status}' where slug={quote(slug)}")
    print(name,len(rows),round(duration),status,flush=True)


def extend(name, idx, duration, target):
    # Initial production and this timer share the same lock, source, metadata
    # and ambiguous-request marker. At most one new segment per edition per tick.
    with open('matilda/job.lock','a') as lock:
        try:
            fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 'queued'
        from importlib import import_module
        sys.path.insert(0,str(Path.cwd()))
        key = import_module('quota').key
        if target <= 7200:
            # The initial pass belongs to the standalone renderer.
            if duration >= 6900:
                return 'ready'
            marker = Path('matilda',name,f'{idx:04}.request')
            if marker.exists() and marker.read_text() == '402':
                return 'credits'
            return 'paused'
        return render(name,idx,duration,target,key)


def render(name,idx,duration,target,key):
    import array
    import time
    path = Path('matilda',name,f'{idx:04}.mp3')
    meta = path.with_suffix('.json')
    pending = path.with_suffix('.request')
    manifest = Path('matilda',name+'.manifest')
    data = json.loads(manifest.read_text())
    if data['next_index'] != idx:
        return 'queued'
    record = json.loads(Path(name+'.json').read_text())[idx]
    text = record['text']
    sha = hashlib.sha256(text.encode()).hexdigest()
    model = 'elevenlabs/eleven-v4-turbo'
    headers = {'Authorization':'Bearer '+key,'Content-Type':'application/json'}
    api = 'https://openrouter.ai/api/v1/'
    if not path.exists():
        if meta.exists() or (pending.exists() and pending.read_text() not in ('429','402')):
            return 'paused'
        with urllib.request.urlopen(urllib.request.Request(api+'credits',headers=headers),timeout=25) as r:
            balance = json.load(r)['data']
        if balance['total_credits']-balance['total_usage'] < max(1,len(text)*0.0002):
            return 'credits'
        if pending.exists() and time.time()-pending.stat().st_mtime < 120:
            return 'queued'
        # Stop at the nearest segment boundary; don't spend on a small seek/replay.
        if duration + len(text)*0.07 > target:
            return 'ready'
        payload = json.dumps(dict(model=model,voice='matilda',input=text,response_format='mp3')).encode()
        atomic(pending,str(time.time()).encode())
        try:
            with urllib.request.urlopen(urllib.request.Request(api+'audio/speech',payload,headers),timeout=400) as r:
                if r.headers.get_content_type()!='audio/mpeg':
                    return 'paused'
                atomic(path,r.read())
        except urllib.error.HTTPError as e:
            if e.code in (402,429):
                pending.write_text(str(e.code))
                return 'credits' if e.code==402 else 'queued'
            return 'paused'
    pcm = subprocess.check_output(['./ffmpeg','-v','error','-xerror','-i',str(path),
        '-ac','1','-ar','8000','-f','s16le','pipe:1'],stderr=subprocess.DEVNULL)
    seconds = len(pcm)/16000
    if not len(text)/30 < seconds < len(text)/6+6 or max(array.array('h',pcm))<=800:
        return 'paused'
    row = dict(index=idx,title=record['title'],model=model,voice='matilda',seconds=seconds,
        start=duration,chars=len(text),input=sha,sha256=hashlib.sha256(path.read_bytes()).hexdigest())
    if meta.exists() and json.loads(meta.read_text())['input'] != sha:
        return 'paused'
    atomic(meta,json.dumps(row).encode())
    data['parts'].append(row)
    data.update(seconds=duration+seconds,next_index=idx+1)
    atomic(manifest,json.dumps(data).encode())
    return 'queued'


def atomic(path,raw):
    tmp = path.with_suffix('.tmp')
    tmp.write_bytes(raw)
    tmp.replace(path)


if __name__=='__main__':
    os.umask(0o077)
    state = HOME/'db-release-state'
    cfg = json.loads((state/'config.json').read_text())
    os.environ.update(PGHOST=cfg['host'],PGPORT=str(cfg['port']),PGDATABASE=cfg['database'],
        PGUSER=cfg['user'],PGPASSFILE=cfg['passfile'],PGSSLMODE='verify-full',PGSSLROOTCERT=str(state/'root.crt'))
    os.chdir(HOME/'sarah')
    with open('matilda/feed.lock','a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        for name,slug in json.loads((state/'matilda-books.json').read_text()).items():
            try:
                ingest(name,slug)
            except Exception as error:
                print(name,type(error).__name__,getattr(error,'code',''),flush=True)
                db(f"update audiobooks.editions set status='paused' where slug={quote(slug)}")
