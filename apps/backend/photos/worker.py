"""One VPS timer drains ready bursts. All input files stay in a temporary job folder."""
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import time
from tempfile import TemporaryDirectory
import urllib.request
from uuid import uuid4

import editorial
import heic
import runpod
from develop import select, develop, judge, sandbox
from metrics import attempt, failure, timed

MAX_JOBS = 3
renderer = None
CONFIG = json.loads((Path(__file__).resolve().parents[1]/'supabase/functions/_shared/public-config.json').read_text())


def db(sql):
    result = subprocess.run(['psql','-XAtq','-v','ON_ERROR_STOP=1'],input=sql,text=True,
                            capture_output=True,check=True,timeout=30)
    return result.stdout.strip()


# A lost process is reclaimable after the lease. Inputs and results are immutable.
BATCH = Path(__file__).with_name('batch.sql').read_text()
CLAIM = Path(__file__).with_name('claim.sql').read_text()


def storage(job, path, method='GET', data=None):
    headers = {'apikey':CONFIG['publishableKey'],'x-photo-ticket':job['ticket'],
               'Content-Type':'application/json' if method=='DELETE' else
                              'image/heic' if path.endswith('.heic') else 'image/jpeg'}
    req = urllib.request.Request(CONFIG['url']+'/storage/v1/object/photos'+('/'+path if path else ''),
                                 data,headers,method=method)
    with urllib.request.urlopen(req,timeout=90) as res:
        limit = 2*1024*1024 if '/preview/' in path else 50*1024*1024
        if '.part' in path:
            limit = 32 * 1024**2
        payload = res.read(limit+1)
        if len(payload)>limit:
            raise ValueError('Photo too large')
        return payload


class RawIntegrityError(ValueError): pass
class ResultIntegrityError(ValueError): pass


def assemble_raw(job, target):
    manifest = job['raw_manifest']
    total = manifest['bytes']
    chunk = 32 * 1024**2
    hashes = manifest['parts']
    if (not manifest.get('complete_at') or not 50 * 1024**2 < total <= 4 * chunk
            or len(hashes) != (total + chunk - 1) // chunk):
        raise RawIntegrityError
    digest = sha256()
    with target.open('xb') as out:
        for index, expected in enumerate(hashes):
            part = storage(job, job['raw'] + '.part' + str(index))
            if len(part) != min(chunk, total - index*chunk) or sha256(part).hexdigest() != expected:
                raise RawIntegrityError
            digest.update(part)
            out.write(part)
    if target.stat().st_size != total or digest.hexdigest() != manifest['sha256']:
        raise RawIntegrityError
    return total


def process(job, folder):
    ticket = job['ticket']
    prefix = job['prefix']
    def update(values, finish=False):
        if finish:
            values += ',ticket=null,until_at=null'
        if not db(f"update photos.jobs set {values} where ticket='{ticket}' and until_at>now() returning 1"):
            raise InterruptedError('Job cancelled')

    def progress(label):
        # Renew the current claim only at a stage boundary. A cancelled,
        # expired or reassigned ticket can never extend its lease.
        update(f"detail='{label}',until_at=now()+interval '30 minutes'")

    def download_file(path, target, phase):
        with timed(phase) as event:
            event['bytes'] = target.write_bytes(storage(job,path))

    def paths():
        result = db(f"""select coalesce(json_agg(name),'[]') from storage.objects
                     where bucket_id='photos' and starts_with(name,'{prefix}')""")
        return json.loads(result)

    try:
        if job['stage']=='selecting':
            progress('Shortlisting frames for editing' if job.get('shortlist') else 'Comparing previews')
            def download(i):
                return (folder/f'input-{i}.jpg').write_bytes(storage(job,prefix+f'preview/{i}.jpg'))
            with timed('preview_download', count=job['count']) as event, ThreadPoolExecutor(max_workers=2) as previews:
                event['bytes'] = sum(previews.map(download,range(job['count'])))
            if job['ranked']:
                choices = select(folder,job['count'],ranked=True,shortlist=job.get('shortlist'))
                for choice in choices:
                    choice['job'] = str(uuid4())
                stage = 'ranked' if choices else 'rejected'
                # Only validated integers, booleans and locally generated UUIDs.
                update(f"stage='{stage}',choices='{json.dumps(choices)}',detail=null",True)
                return
            pick = select(folder,job['count'])
            update("stage='rejected',detail=null" if pick==-1 else
                   f"stage='need_raw',pick={pick},detail=null",True)
        elif job['stage']=='developing':
            dest = job['result']
            result = folder/('result'+Path(dest).suffix)
            objects = paths()
            custody = job.get('custody')
            # A recovered, already-published result still needs a verified
            # source before it can acquire a retained-import receipt.
            if dest not in objects or custody:
                raw = Path(job['raw']).name
                camera_raw = Path(raw).suffix in ('.arw','.dng')
                progress('Reading RAW' if camera_raw else 'Reading full-size still')
                legacy = result.suffix == '.jpg'
                export = None
                if job.get('raw_manifest'):
                    # The disposable renderer accepts single-object inputs only.
                    with timed('raw_download') as event:
                        event['bytes'] = assemble_raw(job, folder/raw)
                else:
                    export = renderer.for_job(job) if renderer and not legacy and not custody else None
                    download_file(job['raw'], folder/raw, 'raw_download' if camera_raw else 'still_download')
                if custody:
                    if job.get('raw_manifest'):
                        if any(job['raw_manifest'][key] != custody[key] for key in ('bytes','sha256')):
                            raise RawIntegrityError
                    elif ((folder/raw).stat().st_size != custody['bytes'] or
                          sha256((folder/raw).read_bytes()).hexdigest() != custody['sha256']):
                        raise RawIntegrityError
                    if dest in objects:
                        download_file(dest, result, 'result_recovery')
                        if sha256(result.read_bytes()).hexdigest() != job.get('result_sha256'):
                            raise ResultIntegrityError
            if dest not in objects:
                if legacy:
                    image = develop(folder,raw,progress,job.get('direction'),legacy_jpeg=True)
                elif job.get('direction') is None:
                    image = develop(folder,raw,progress)
                else:
                    image = develop(folder,raw,progress,job['direction'],export)
                if image != result:
                    raise ValueError('Unexpected photo format')
                progress('Uploading finished photo')
                with timed('result_upload', bytes=image.stat().st_size):
                    payload = image.read_bytes()
                    # Bind the bytes before publication. A lost POST response
                    # must never give an unknown object a new trusted digest.
                    if custody:
                        update(f"result_sha256='{sha256(payload).hexdigest()}'")
                    storage(job,dest,'POST',payload)
                    del payload
            if job.get('batch_edit'):
                if job.get('direction') is not None and job['review'] not in objects:
                    # Stripped, bounded alternative for a web review. Never send the
                    # full-resolution original, EXIF or temporary credentials to a screen.
                    if not result.exists():
                        download_file(dest, result, 'result_recovery')
                    progress('Preparing review JPEG')
                    subprocess.run(sandbox(folder)+['convert','-define','jpeg:size=1440x1440',
                        '-limit','memory','256MiB','-limit','disk','768MiB',
                        'heic:result.heic[0]' if result.suffix=='.heic' else 'jpeg:result.jpg[0]',
                        '-auto-orient','-thumbnail','1200x1200>',
                        '-strip','-quality','86','review.jpg'],check=True,capture_output=True,timeout=45)
                    storage(job,job['review'],'POST',(folder/'review.jpg').read_bytes())
                update("rendered=true,detail='Waiting for the batch comparison'",True)
            elif job.get('shortlist'):
                progress('Choosing from the finished edit')
                # If a previous upload lost its response, use that exact export.
                if not result.exists():
                    download_file(dest, result, 'result_recovery')
                verdict = judge(folder, result.name)
                stage = 'rejected' if verdict['decision']=='reject' else 'ready'
                update(f"stage='{stage}',verdict='{json.dumps(verdict)}',detail=null",True)
            else:
                update("stage='ready',detail=null",True)
        else:
            keep = {job['result'],job['review']} if job['stage']=='ready' else set()
            objects = list(set(paths()) - keep)
            if objects:
                storage(job,'','DELETE',json.dumps(dict(prefixes=objects)).encode())
                if set(paths()) - keep:
                    raise RuntimeError('Cleanup incomplete')
            update('cleaned=true',True)
    except InterruptedError:
        return 'cancelled'
    except Exception as error:
        if job['stage'] in ('selecting','developing'):
            try:
                if isinstance(error, ResultIntegrityError):
                    update("stage='failed',detail='Edit verification failed. Original held for recovery.'",True)
                elif isinstance(error, RawIntegrityError):
                    if job.get('custody'):
                        update("stage='failed',detail='RAW verification failed. Keep the card and reprocess the original.'",True)
                    else:
                        update("stage='failed',detail='RAW verification failed. Retry cannot replace damaged parts. Verify the original on the card before Skip, then use Reprocess photos.'",True)
                else:
                    update("stage='failed',detail='Photo processing failed. Retry or cancel.'",True)
            except InterruptedError:
                return 'cancelled'
        # Retry failed cleanup after lease expiry without losing the saved state.
        return failure(error)


def run_job(row):
    job = json.loads(row)
    if 'phase' in job:
        if renderer and job['phase']=='edits' and job['owner']==renderer.owner:
            renderer.tick(finished=job['batch'])
        with attempt('batch_'+job['phase'],job.get('age_s'),job['retry'],job) as event:
            try:
                with TemporaryDirectory(prefix='batch-') as folder:
                    error = editorial.process(job,Path(folder),storage,db)
                    if error:
                        event['error'] = error
            except Exception as error:
                event['error'] = failure(error)
        return
    kind = {'selecting':'shortlist', 'developing':'edit'}.get(job['stage'], 'cleanup')
    with attempt(kind, job.get('age_s'), job.get('retry',False),job) as event:
        # A 67 MP ARW and its 16-bit intermediate can consume another 500 MiB
        # on the VPS tmpfs. Use disk-backed private scratch for these jobs.
        disk = kind=='edit' and job['raw'].endswith('.arw') and heic.COMPAT.is_dir()
        with TemporaryDirectory(prefix='photo-',dir='/var/tmp' if disk else None) as folder:
            error = process(job,Path(folder))
            if error:
                event['error'] = error


def drain():
    # Only claimed work occupies a slot. Keep polling while any slot is free.
    active = set()
    with ThreadPoolExecutor(max_workers=MAX_JOBS) as jobs:
        while True:
            warm = renderer and renderer.tick()
            if len(active)<MAX_JOBS and (row := db(BATCH) or db(CLAIM)):
                active.add(jobs.submit(run_job,row))
                continue
            if not active:
                if warm:
                    time.sleep(4)  # Bridge gaps between phone uploads for at most IDLE.
                    continue
                return
            done,active = wait(active,timeout=10 if len(active)<MAX_JOBS else None,return_when=FIRST_COMPLETED)
            for job in done:
                job.result()


def configure_database():
    cfg_path = Path.home()/'db-release-state'
    cfg = json.loads((cfg_path/'config.json').read_text())
    os.environ.update(PGHOST=cfg['host'],PGPORT=str(cfg['port']),PGDATABASE=cfg['database'],
        PGUSER=cfg['user'],PGPASSFILE=cfg['passfile'],PGSSLMODE='verify-full',
        PGSSLROOTCERT=str(cfg_path/'root.crt'))


if __name__ == '__main__':
    os.umask(0o077)
    configure_database()
    renderer = runpod.Renderer()
    try:
        editorial.expire(db)
        drain()
    finally:
        renderer.close()
