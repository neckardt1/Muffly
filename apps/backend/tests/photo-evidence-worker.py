"""Capture SQL emitted by the real catalog worker using synthetic bytes only."""
import json, os, sys, tempfile, subprocess
from pathlib import Path
import editorial as e
job,epoch = json.load(sys.stdin)
def render(folder,entries,storage):
    for n,m,path in entries:
        (folder/f'{n}.jpg').write_bytes(storage(m,path))
    return []
e.catalog=render
with tempfile.TemporaryDirectory() as temp:
    folder=Path(temp)
    e.CATALOGS=folder/'catalogs'
    name = 'MUFFLY_TRIAL_CATALOG'
    active = job['owner']+'/'+job['batch']
    def run(scope,phase='ok'):
        queries=[]
        if scope is None: os.environ.pop(name,None)
        else: os.environ[name]=scope
        def db(sql):
            queries.append(sql)
            if 'catalog_ready' in sql: return 't'
            if phase=='race': raise FileNotFoundError()
            if 'bind_evidence' in sql: return '' if phase=='expired' else epoch
            if phase=='write': raise subprocess.TimeoutExpired('synthetic',1)
        e.process(job,folder,lambda m,path:b'synthetic',db)
        assert not list(e.CATALOGS.rglob('*.json'))
        assert all('fail_batch' not in query for query in queries)
        return queries
    for scope in [None,'invalid',active[::-1]]:
        out=run(scope)
        assert len(out)==1 and 'catalog_ready' in out[0]
    assert len(run(active,'race'))==2 and len(run(active,'expired'))==2
    assert len(run(active,'write'))==3
    fetch,ready,record=run(active)
    assert 'catalog_ready' in ready
    print(json.dumps([fetch,record]))
