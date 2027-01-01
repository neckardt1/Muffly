"""Exercise the real worker on the claim returned by the migration test."""
from hashlib import sha256
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch

import worker

job = json.load(sys.stdin)
manifest = job['raw_manifest']
chunk = 32 * 1024**2


def attempt(mode):
    def storage(job, path, method='GET', data=None):
        if path == job['raw']+'.part0':
            return b'\x01' * chunk
        assert path == job['raw']+'.part1'
        if mode == 'missing':
            raise FileNotFoundError
        return (b'X' if mode == 'corrupt' else b'\x02') * (manifest['bytes']-chunk-(mode == 'short'))

    def render(folder, raw, progress, direction, export):
        assert mode == 'good' and export is None
        assert sha256((folder/raw).read_bytes()).hexdigest() == manifest['sha256']
        raise InterruptedError  # Stop before any real renderer or upload.

    test = dict(job,raw_manifest=dict(manifest))
    if mode == 'whole':
        test['raw_manifest']['sha256'] = '0'*64
    updates = []
    def db(sql):
        if sql.startswith('select'):
            return '[]'
        updates.append(sql)
        return '1'

    with TemporaryDirectory() as folder, patch.object(worker,'storage',storage), \
            patch.object(worker,'db',db), \
            patch.object(worker,'renderer') as gpu, patch.object(worker,'develop',side_effect=render) as develop:
        result = worker.process(test,Path(folder))
        gpu.for_job.assert_not_called()
        assert any("Verify the original on the card" in q and "Reprocess photos" in q
                   for q in updates) == (mode in ('short','corrupt','whole'))
        assert develop.call_count == int(mode == 'good')
        assert result == {'missing':'FileNotFoundError','good':'cancelled'}.get(mode,'RawIntegrityError')


for mode in ('short','missing','corrupt','whole','good'):
    attempt(mode)
