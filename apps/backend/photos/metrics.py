"""Photo worker timings. A random per-attempt tag links events within one process."""
from collections import Counter
from contextlib import contextmanager, nullcontext
from hashlib import sha256
import json
from threading import Lock, local
import time
from uuid import uuid4


current = local()
output = Lock()
active = Counter()


def failure(error):
    if isinstance(error, InterruptedError):
        return 'cancelled'
    if getattr(error, 'code', None) == 429:
        return 'rate_limit'
    stderr = getattr(error, 'stderr', None)
    if isinstance(stderr, str) and any(term in stderr.lower() for term in
                                       ('rate_limit_exceeded', 'too many requests', 'usage limit', 'quota exceeded')):
        return 'rate_limit'
    return type(error).__name__


def batch_tag(owner, batch):
    # Opaque correlation within one import. Neither input is a storage ticket.
    return sha256(f'photo:{owner}:{batch}'.encode()).hexdigest()[:32]


def emit(phase, **fields):
    if not getattr(current, 'attempt', None):
        return
    # Only caller-supplied counts and fixed labels. Never include paths, tickets or exception text.
    event = dict(at=round(time.time(), 3), attempt=current.attempt, phase=phase, **current.scope, **fields)
    try:
        with output:
            print('photo ' + json.dumps(event, separators=(',', ':')), flush=True)
    except OSError:
        pass


@contextmanager
def timed(phase, slot=None, **fields):
    queued = time.monotonic()
    with slot or nullcontext():
        start = time.monotonic()
        if slot:
            fields['wait_ms'] = round((start - queued) * 1000)
        group = 'job' if phase in ('edit','shortlist','cleanup') else phase.split('_')[0]
        with output:
            active[group] += 1
            fields['concurrent'] = active[group]
        try:
            yield fields
        except Exception as error:
            fields['error'] = failure(error)
            raise
        finally:
            with output:
                active[group] -= 1
            emit(phase, ms=round((time.monotonic() - start) * 1000), **fields)


@contextmanager
def attempt(kind, age, retry, job=None):
    current.scope = {}
    if job and job.get('owner') and job.get('batch'):
        current.scope['trace'] = batch_tag(job['owner'],job['batch'])
        if kind=='edit' and job.get('result'):
            current.scope['codec'] = 'HEIC' if job['result'].endswith('.heic') else 'JPEG'
        for key in ('frame','part'):
            if type(job.get(key)) is int:
                current.scope[key] = job[key]
    current.attempt = uuid4().hex[:12]
    try:
        emit('start', kind=kind, age_s=age, retry=retry)
        with timed(kind) as fields:
            yield fields
    finally:
        current.attempt = None
        current.scope = {}
