"""One VPS timer drains ready bursts. All input files stay in a temporary job folder."""
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import urllib.request
from uuid import uuid4

from develop import select, develop, judge

CONFIG = json.loads((Path(__file__).resolve().parents[1]/'supabase/functions/_shared/public-config.json').read_text())


def db(sql):
    result = subprocess.run(['psql','-XAtq','-v','ON_ERROR_STOP=1'],input=sql,text=True,
                            capture_output=True,check=True,timeout=30)
    return result.stdout.strip()


# A lost process is reclaimable after the lease. Inputs and results are immutable.
CLAIM = Path(__file__).with_name('claim.sql').read_text()


def storage(job, path, method='GET', data=None):
    headers = {'apikey':CONFIG['publishableKey'],'x-photo-ticket':job['ticket'],
               'Content-Type':'application/json' if method=='DELETE' else 'image/jpeg'}
    req = urllib.request.Request(CONFIG['url']+'/storage/v1/object/photos'+('/'+path if path else ''),
                                 data,headers,method=method)
    with urllib.request.urlopen(req,timeout=90) as res:
        limit = 2*1024*1024 if '/preview/' in path else 50*1024*1024
        payload = res.read(limit+1)
        if len(payload)>limit:
            raise ValueError('Photo too large')
        return payload


def process(job, folder):
    ticket = job['ticket']
    prefix = job['prefix']
    def update(values, finish=False):
        if finish:
            values += ',ticket=null,until_at=null'
        if not db(f"update photos.jobs set {values} where ticket='{ticket}' returning 1") and not finish:
            raise InterruptedError('Job cancelled')

    def progress(label):
        update(f"detail='{label}'")

    def paths():
        result = db(f"""select coalesce(json_agg(name),'[]') from storage.objects
                     where bucket_id='photos' and starts_with(name,'{prefix}')""")
        return json.loads(result)

    try:
        if job['stage']=='selecting':
            progress('Shortlisting frames for editing' if job.get('shortlist') else 'Comparing previews')
            def download(i):
                (folder/f'input-{i}.jpg').write_bytes(storage(job,prefix+f'preview/{i}.jpg'))
            with ThreadPoolExecutor(max_workers=2) as previews:
                list(previews.map(download,range(job['count'])))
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
            dest = prefix+'result.jpg'
            if dest not in paths():
                progress('Reading RAW')
                raw = Path(job['raw']).name
                (folder/raw).write_bytes(storage(job,job['raw']))
                jpeg = develop(folder,raw,progress)
                progress('Uploading JPEG')
                storage(job,dest,'POST',jpeg.read_bytes())
            if job.get('shortlist'):
                progress('Choosing from the finished edit')
                # If a previous upload lost its response, use that exact export.
                jpeg = folder/'result.jpg'
                if not jpeg.exists():
                    jpeg.write_bytes(storage(job,dest))
                verdict = judge(folder)
                stage = 'rejected' if verdict['decision']=='reject' else 'ready'
                update(f"stage='{stage}',verdict='{json.dumps(verdict)}',detail=null",True)
            else:
                update("stage='ready',detail=null",True)
        else:
            objects = paths()
            if objects:
                storage(job,'','DELETE',json.dumps(dict(prefixes=objects)).encode())
                if paths():
                    raise RuntimeError('Cleanup incomplete')
            update('cleaned=true',True)
    except InterruptedError:
        return
    except Exception as error:
        print(job['stage'],type(error).__name__,getattr(error,'code',''),flush=True)
        if job['stage'] in ('selecting','developing'):
            update("stage='failed',detail='Photo processing failed. Retry or cancel.'",True)
        # Retry failed cleanup after lease expiry without losing the saved state.


def run_job(row):
    with TemporaryDirectory(prefix='photo-') as folder:
        process(json.loads(row),Path(folder))


def drain():
    # Claim only when a slot is free. While one job runs, keep checking at the timer cadence.
    active = set()
    with ThreadPoolExecutor(max_workers=2) as jobs:
        while True:
            if len(active)<2 and (row := db(CLAIM)):
                active.add(jobs.submit(run_job,row))
                continue
            if not active:
                return
            done,active = wait(active,timeout=10 if len(active)==1 else None,return_when=FIRST_COMPLETED)
            for job in done:
                job.result()


def main():
    cfg_path = Path.home()/'db-release-state'
    cfg = json.loads((cfg_path/'config.json').read_text())
    os.environ.update(PGHOST=cfg['host'],PGPORT=str(cfg['port']),PGDATABASE=cfg['database'],
        PGUSER=cfg['user'],PGPASSFILE=cfg['passfile'],PGSSLMODE='verify-full',
        PGSSLROOTCERT=str(cfg_path/'root.crt'))
    drain()


if __name__ == '__main__':
    os.umask(0o077)
    main()
