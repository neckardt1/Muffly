"""Read-only summary of aggregate photo queue state and the local user journal."""
import argparse
from collections import Counter, defaultdict
import json
import math
import os
import re
from pathlib import Path
import subprocess
import time

from uuid import UUID

from curate import account
from metrics import batch_tag
from worker import configure_database, db


QUEUE = """
select json_build_object(
  'previews waiting for upload',count(*) filter(where stage='previews' and cardinality(photos.missing(j))>0),
  'ready for shortlist',count(*) filter(where stage='previews' and cardinality(photos.missing(j))=0),
  'waiting for original',count(*) filter(where stage='need_raw' and not photos.raw_ready(j)),
  'ready for edit',count(*) filter(where stage='need_raw' and photos.raw_ready(j)),
  'active shortlist',count(*) filter(where stage='selecting' and until_at>now()),
  'active edit',count(*) filter(where stage='developing' and not rendered and until_at>now()),
  'awaiting comparison',count(*) filter(where stage='developing' and rendered),
  'Dot shortlist', (select count(*) from photos.batches where waiting='previews_ready'),
  'Dot final picks', (select count(*) from photos.batches where waiting='edits_ready'),
  'awaiting reclaim',count(*) filter(where not rendered and stage in ('selecting','developing') and until_at<=now()),
  'awaiting phone',count(*) filter(where stage='ready'),
  'failed',count(*) filter(where stage='failed')
) from photos.jobs j where not cleaned;
"""


def resources():
    unit = 'muffly-photos.service'
    data = subprocess.check_output(['systemctl','--user','show',unit,'-p',
        'CPUUsageNSec,ExecMainStartTimestampMonotonic,MemoryCurrent,MemoryPeak,ControlGroup'],text=True)
    props = dict(line.split('=',1) for line in data.splitlines())
    available = int(Path('/proc/meminfo').read_text().split('MemAvailable:')[1].split()[0])//1024
    print(f'Host {os.cpu_count()} CPUs · load {os.getloadavg()[0]:.2f} · available {available} MiB')
    group = props.get('ControlGroup')
    if not group:
        return
    elapsed = max(1,time.monotonic()-int(props['ExecMainStartTimestampMonotonic'])/1e6)
    cores = int(props['CPUUsageNSec'])/1e9/elapsed
    ram,peak = (int(props[k])//1048576 for k in ('MemoryCurrent','MemoryPeak'))
    active = Counter()
    for pid in (Path('/sys/fs/cgroup'+group)/'cgroup.procs').read_text().split():
        try:
            active[Path('/proc',pid,'comm').read_text().strip()] += 1
        except FileNotFoundError:
            pass
    print(f'Worker {cores:.2f} cores since start · {ram} MiB now · {peak} MiB peak · '
          f'{active["darktable-cli"]} renders and {active["codex"]} Codex processes now')


def summarize(lines, minutes):
    phases = defaultdict(list)
    retries = 0
    peaks = Counter()
    for line in lines:
        if not line.startswith('photo '):
            continue
        try:
            event = json.loads(line[6:])
        except ValueError:
            continue
        if event['phase']=='start':
            retries += int(event['retry'])
        else:
            phase = event['phase']
            phases[phase].append(event)
            group = 'job' if phase in ('edit','shortlist','cleanup') else phase.split('_')[0]
            if group in ('job','codex','darktable','gpu'):
                peaks[group] = max(peaks[group],event.get('concurrent',1))
    if not phases:
        print(f'No timed stages completed in the last {minutes} min.')
        return
    edits = sum('error' not in row for row in phases.get('edit',[]))
    print(f'Last {minutes} min · {edits} edits finished ({edits/minutes:.2f}/min) · {retries} reclaimed leases')
    print('Peak concurrency from completed stages',dict(peaks))
    exports = [e for e in phases.get('gpu_export',[]) if 'render_ms' in e]
    if exports:
        render = sum(e['render_ms'] for e in exports)/1000/len(exports)
        rest = sum(e['ms'] for e in exports)/1000/len(exports)-render
        print(f'GPU per export · render {render:.2f}s · transport and queue {rest:.2f}s')
    print('Stage                 n    p50 s   p95 s   mean slot wait s   MB   errors')
    for name,rows in sorted(phases.items()):
        n = len(rows)
        times = sorted(row['ms']/1000 for row in rows)
        wait = sum(row.get('wait_ms',0) for row in rows)/1000/n
        size = sum(row.get('bytes',0) for row in rows)/1e6
        errors = Counter(row['error'] for row in rows if 'error' in row)
        print(f'{name:19s} {n:3d} {times[(n-1)//2]:8.2f} {times[math.ceil(.95*n)-1]:7.2f} '
              f'{wait:18.2f} {size:6.1f}',dict(errors) if errors else '')


def batch_sql(owner, batch):
    return f"""select json_build_object(
      'phase', b.phase, 'waiting', b.waiting, 'waiting_since', b.waiting_since, 'parts', b.parts,
      'accepts_heic', b.accepts_heic,
      'jobs', (select json_agg(json_build_object(
        'frame', j.frame, 'part', j.part, 'stage', j.stage, 'created', j.created,
        'row_marker', md5(j.owner_id::text||j.id::text||j.xmin::text),
        'codec', case when j.frame is null then null when j.heic then 'HEIC'
          when not b.accepts_heic or photos.original_copy(j) or e.name is not null
            or j.stage in ('developing','ready','failed','saved','rejected') then 'JPEG' end,
        'claimed', coalesce(j.until_at>now(),false), 'rendered', j.rendered, 'edition', j.edition,
        'missing_previews', case when j.stage='previews' then cardinality(photos.missing(j)) end,
        'raw_received', coalesce((j.raw_manifest->>'complete_at')::timestamptz,r.created_at),
        'expected_parts', jsonb_array_length(j.raw_manifest->'parts'),
        'received_parts', case when j.raw_manifest is not null then (
          select count(*) from storage.objects o where o.bucket_id='photos'
            and starts_with(o.name,photos.raw_path(j)||'.part')) end,
        'result_uploaded', e.created_at, 'cleaned', j.cleaned,
        'available_on_phone', j.available_at, 'choice', j.choice, 'receipt', j.receipt, 'confirmed', j.confirmed_at
      ) order by j.part,j.frame)
      from photos.jobs j
      left join storage.objects r on r.bucket_id='photos' and r.name=photos.raw_path(j)
      left join storage.objects e on e.bucket_id='photos' and e.name=photos.export_path(j,'result')
      where j.owner_id=b.owner_id and j.batch_id=b.id))
      from photos.batches b where b.owner_id='{UUID(str(owner))}' and b.id='{UUID(str(batch))}'"""


def client_sql(owner, batch):
    # Also works before photo_begin. Do not depend on a worker row for attribution.
    return f"""select row_to_json(r) from (
      select dense_rank() over(order by job) as correlation, phone_only, part, frame,
        server_stage, receipt, confirmed, occurred, recorded, stage, code, attempt, bytes, http
      from photos.client_report('{UUID(str(owner))}','{UUID(str(batch))}')
      order by occurred, recorded
    ) r"""


def batch_report(owner, batch, minutes):
    snapshot = db(batch_sql(owner, batch))
    if not snapshot:
        raise SystemExit('Batch unavailable.')
    print(snapshot)
    trace = batch_tag(owner,batch)
    result = subprocess.run(['journalctl','--user','-u','muffly-photos.service','--no-pager',
        '-o','cat','--since',f'{minutes} minutes ago','--grep',f'^photo .*"trace":"{trace}"'],
        capture_output=True,text=True,timeout=30)
    if result.returncode not in (0,1) or result.stderr:
        raise SystemExit('Worker journal unavailable.')
    matched = 0
    for line in result.stdout.splitlines():
        if not line.startswith('photo '):
            continue
        try:
            event = json.loads(line[6:])
        except ValueError:
            continue
        if not isinstance(event,dict) or event.get('trace')!=trace:
            continue
        if not re.fullmatch(r'[0-9a-f]{12}',str(event.get('attempt',''))):
            continue
        matched += 1
        row = {k:event[k] for k in ('at','frame','part','ms','wait_ms','bytes')
               if type(event.get(k)) in (int,float)}
        if type(event.get('retry')) is bool:
            row['retry'] = event['retry']
        if event.get('codec') in ('JPEG','HEIC'):
            row['codec'] = event['codec']
        for k in ('attempt','phase','kind','error'):
            if isinstance(event.get(k),str) and re.fullmatch(r'[a-zA-Z0-9_]{1,64}',event[k]):
                row[k] = event[k]
        print(json.dumps(row))
    if not matched:
        print('No correlated events in this window. Older worker events cannot be attributed.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--minutes',type=int,default=15)
    parser.add_argument('--owner',help='Confirmed account email for one private import')
    parser.add_argument('--batch',type=UUID)
    parser.add_argument('--client',action='store_true',help='Private seven-day phone trace for this owner and batch')
    args = parser.parse_args()
    if args.client and args.owner is None:
        parser.error('Supply both --owner and --batch for a client trace.')
    if (args.owner is None) != (args.batch is None):
        parser.error('Supply both --owner and --batch.')
    minutes = args.minutes
    if not 1 <= minutes <= 1440:
        parser.error('Choose 1 to 1440 minutes.')
    configure_database()
    os.environ['PGOPTIONS'] = '-c default_transaction_read_only=on -c statement_timeout=5000'
    if args.owner is not None:
        owner = account(args.owner)
        if args.client:
            print(db(client_sql(owner,args.batch)) or 'No retained phone events. Offline or older clients may have none.')
        else:
            batch_report(owner,args.batch,minutes)
        raise SystemExit
    print('Queue',json.loads(db(QUEUE)))
    try:
        resources()
    except (OSError,ValueError,KeyError,subprocess.CalledProcessError):
        print('Worker idle or system counters unavailable.')
    journal = subprocess.check_output(['journalctl','--user','-u','muffly-photos.service','--no-pager',
        '-o','cat','--since',f'{minutes} minutes ago'],text=True)
    summarize(journal.splitlines(),minutes)
