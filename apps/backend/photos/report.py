"""Read-only summary of aggregate photo queue state and the local user journal."""
import argparse
from collections import Counter, defaultdict
import json
import math
import os
from pathlib import Path
import subprocess
import time

from worker import configure_database, db


QUEUE = """
select json_build_object(
  'previews waiting for upload',count(*) filter(where stage='previews' and cardinality(photos.missing(j))>0),
  'ready for shortlist',count(*) filter(where stage='previews' and cardinality(photos.missing(j))=0),
  'waiting for original',count(*) filter(where stage='need_raw' and not exists
      (select 1 from storage.objects where bucket_id='photos' and name=photos.raw_path(j))),
  'ready for edit',count(*) filter(where stage='need_raw' and exists
      (select 1 from storage.objects where bucket_id='photos' and name=photos.raw_path(j))),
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


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--minutes',type=int,default=15)
    minutes = parser.parse_args().minutes
    if not 1 <= minutes <= 1440:
        parser.error('Choose 1 to 1440 minutes.')
    configure_database()
    os.environ['PGOPTIONS'] = '-c default_transaction_read_only=on -c statement_timeout=5000'
    print('Queue',json.loads(db(QUEUE)))
    try:
        resources()
    except (OSError,ValueError,KeyError,subprocess.CalledProcessError):
        print('Worker idle or system counters unavailable.')
    journal = subprocess.check_output(['journalctl','--user','-u','muffly-photos.service','--no-pager',
        '-o','cat','--since',f'{minutes} minutes ago'],text=True)
    summarize(journal.splitlines(),minutes)
