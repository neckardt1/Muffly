"""One private, numbered catalog for an import, independent of transport chunks."""
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal
import json
import os
from hashlib import sha256
from pathlib import Path
import shutil
import subprocess
import time
from uuid import UUID

from develop import decide, sandbox
from metrics import timed

CATALOGS = Path.home()/'.local/state/muffly-photo-reviews'
WEEK = 7*86400


def frames(job):
    index = 0
    for member in job['members']:
        for i in range(member['count']):
            index += 1  # Cancelled parts leave holes, never renumber subsequent photos.
            if member['ticket']:
                edited = member['frame'] is not None
                yield (member['frame'] if edited else index, member,
                       (member.get('result') or member['prefix']+'result.jpg') if edited else member['prefix']+f'preview/{i}.jpg')


def catalog(folder, entries, storage):
    # Download only the next few images. Drop the full bytes as soon as a
    # stripped, orientation-correct inspection image is available.
    def fetch(entry):
        number, member, path = entry
        payload = storage(member,path)
        subprocess.run(sandbox(folder)+['convert','-limit','memory','256MiB','-limit','disk','768MiB',
            '-define','jpeg:size=1600x1600','heic:-[0]' if path.endswith('.heic') else 'jpeg:-[0]',
            '-auto-orient','-thumbnail','1440x1440>',
            '-strip','-quality','86',f'{number}.jpg'], input=payload,capture_output=True,timeout=35,check=True)
        return len(payload)

    with timed('catalog_download',count=len(entries)) as event, ThreadPoolExecutor(max_workers=3) as pool:
        event['bytes'] = sum(pool.map(fetch,entries))
    sheets = []
    side = 4 if len(entries)<=64 else 6
    size = 390 if side==4 else (260 if len(entries)<=750 else 192)
    for start in range(0,len(entries),side*side):
        path = f'sheet-{len(sheets)+1:04d}.jpg'
        command = ['montage','-limit','memory','180MiB','-limit','disk','256MiB',
                   '-define',f'jpeg:size={size*2}x{size*2}','-font','DejaVu-Sans',
                   '-pointsize','23','-background','#181818','-fill','white']
        for number,_,_ in entries[start:start+side*side]:
            command += ['-label',str(number),f'{number}.jpg']
        subprocess.run(sandbox(folder)+command+['-tile',f'{min(side,len(entries))}x','-geometry',
            f'{size}x{size}+3+3>','-gravity','Center','-strip','-quality','88',path],
            capture_output=True,timeout=90,check=True)
        sheets.append(path)
    return sheets


def choose(folder, sheets, numbers, final):
    if not numbers:
        return []
    # Let the editor inspect close calls at a larger size. Never expose the
    # originals, file names, storage paths, credentials or another card.
    context = (f'One camera import. {len(sheets)} numbered contact sheets in /work. '
               'Use view_image on /work/sheet-0001.jpg etc. or /work/<number>.jpg for detail as useful. ')
    if final:
        prompt = ('Curate these finished edits together. Choose definitive keepers and meaningful optional '
                  'alternatives. Avoid near repeats across the shoot. A distinct expression can be worth it. '
                  'Score your picks from 1 to 10 in tenths. Omit the rest.')
        choice = dict(type='array',items=dict(type='object',properties=dict(frame=dict(type='integer'),
            score=dict(type='number')),required=['frame','score'],additionalProperties=False))
        fields = dict(keepers=choice,alternatives=choice)
    else:
        prompt = ('Which frame numbers deserve a RAW edit? Consider the whole shoot. Include interesting maybes '
                  'and distinct expressions. Skip redundant shots.')
        fields = dict(frames=dict(type='array',items=dict(type='integer')))
    # Include every sheet of an ordinary card. For very large shoots,
    # sample the whole span in context, retaining every page for view_image.
    attached = sheets if len(sheets)<=32 else [sheets[i*(len(sheets)-1)//31] for i in range(32)]
    if len(attached)<len(sheets):
        context += 'Only overview samples are attached. Inspect the remaining sheets in /work. '
    result = decide('codex_final' if final else 'codex_shortlist',folder,attached,context+prompt,fields,True)
    if not isinstance(result,dict) or result.keys()!=fields.keys():
        raise ValueError('Invalid selection')
    available = set(numbers)
    picks = []
    for name,items in result.items():
        if not isinstance(items,list):
            raise ValueError('Invalid choices')
        for item in items:
            number = item['frame'] if final else item
            if type(number) is not int or number not in available:
                raise ValueError('Unknown or repeated frame')
            available.remove(number)
            pick = dict(frame=number)
            if final:
                score = item['score']
                if type(score) not in (int,float) or not 1<=score<=10 or Decimal(str(score))*10%1:
                    raise ValueError('Invalid score')
                pick.update(decision='save' if name=='keepers' else 'review',score_tenths=round(score*10))
            picks.append(pick)
    return picks


def directory(owner,batch):
    return CATALOGS/str(UUID(owner))/str(UUID(batch))


def expire(db=None):
    # Keep the current working catalog until the editorial handoff is resolved.
    pending = set(db("""select unnest(array[preview_set,edit_set]) from photos.batches
        where directed and phase<>'ready'""").splitlines()) if db else set()
    for path in CATALOGS.glob('*/*/*.jpg'):
        if path.name[:36] not in pending and path.stat().st_mtime<time.time()-WEEK:
            path.unlink(missing_ok=True)


def process(job,folder,storage,db):
    lease = str(UUID(job['ticket']))
    try:
        entries = list(frames(job))
        final = job['phase']=='edits'
        # Only an explicitly scoped, pre-authorized trial can collect proofs.
        # The normal catalog path never scans, stores or expires trial files.
        epoch = None
        if (not final and job.get('directed') and
                os.getenv('MUFFLY_TRIAL_CATALOG') == f"{job['owner']}/{job['batch']}"):
            try:
                actor, card = UUID(job['owner']), UUID(job['batch'])
                epoch = UUID(db(f"""select epoch from photos.evidence_scope
                    where owner_id='{actor}' and batch_id='{card}' and catalog='{lease}'
                      and previews is null and expires>clock_timestamp()"""))
            except (OSError,ValueError,subprocess.SubprocessError):
                pass
        hashes = {}
        numbers = {path:n for n,_,path in entries} if epoch else {}

        def capture(member,path):
            data = storage(member,path)
            hashes[str(numbers[path])] = sha256(data).hexdigest()
            return data

        sheets = catalog(folder,entries,capture if epoch else storage)
        # Stage under the lease so a late process cannot overwrite a newer catalog.
        destination = directory(job['owner'],job['batch'])
        destination.mkdir(parents=True,mode=0o700,exist_ok=True)
        for sheet in sheets:
            shutil.copyfile(folder/sheet,destination/f'{lease}-{sheet}')
        if job.get('directed'):
            for number,_,_ in entries:
                shutil.copyfile(folder/f'{number}.jpg',destination/f'{lease}-{number}.jpg')
            query = f"select photos.catalog_ready('{lease}')"
        else:
            picks = choose(folder,sheets,[n for n,_,_ in entries],final)
            query = f"select photos.finish_batch('{lease}','{json.dumps(picks)}')"
        if db(query)!='t':
            return 'cancelled'
        if epoch and len(hashes)==len(entries):
            # The lease can expire or be revoked during rendering. A late or
            # failed optional write cannot overwrite another grant or undo ready.
            try:
                proofs = json.dumps(hashes).encode().hex()
                db(f"""update photos.evidence_scope set previews=convert_from(decode('{proofs}','hex'),'utf8')::jsonb
                    where owner_id='{actor}' and batch_id='{card}' and catalog='{lease}' and epoch='{epoch}'
                      and previews is null and expires>clock_timestamp()""")
            except (OSError,subprocess.SubprocessError):
                pass
    except Exception:
        # A lost transaction reply cannot turn a published batch back into a failure.
        db(f"select photos.fail_batch('{lease}')")
        raise
