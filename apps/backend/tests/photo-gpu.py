"""Exercise the worker lifecycle with a fake control plane. No paid connections."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
from unittest.mock import patch
from uuid import uuid4

import develop
import runpod as gpu


def deny(action):
    try:
        action()
    except ValueError:
        return
    raise AssertionError("unexpected acceptance")


def test(root):
    gpu.CONFIG = root/'config'
    gpu.STATE = root/'state'
    gpu.CONFIG.mkdir()
    owner = str(uuid4())
    (gpu.CONFIG/'photo-owner').write_text(owner)
    pods = {'other':dict(id='other',name='existing')}
    calls = []
    balance = dict(billingMode='PREPAID',balanceAmount=2)
    card = dict(id=gpu.GPU,secure=True,availability='LOW',price=dict(secure=.27))

    def api(path,method='GET',body=None,once=None):
        if path=='billing/balance':return balance
        if path.startswith('catalog/'):return {'gpus':[card]}
        if path=='pods' and method=='GET':return {'pods':list(pods.values())}
        if path=='pods' and method=='POST':
            assert calls[-1]=='watchdog' and body['name']==once
            assert body['cloud']=='SECURE' and body['gpu']==dict(id=gpu.GPU,count=1)
            assert not body['mounts'] and body['restarts']==dict(policy='NEVER',terminateOnExit=True)
            assert owner not in json.dumps(body) and 'api-key' not in json.dumps(body)
            calls.append('create')
            pods['ours']=dict(body,id='ours',cost=.27)
            return pods['ours']
        assert path=='pods/ours'
        if method=='DELETE':
            calls.append('delete')
            del pods['ours']
            return {}
        return pods.get('ours')

    def run(args,**kw):
        if args[0]=='ssh-keygen':
            f=Path(args[-1])
            f.write_text('fixture')
            f.with_suffix('.pub').write_text('ssh-ed25519 fixture')
        if args[0]=='systemd-run': calls.append('scheduled')
        if args[0]=='systemctl' and 'is-active' in args:
            assert calls[-1]=='scheduled'
            calls.append('watchdog')
        if args[0]=='ssh':
            assert kw['input'].endswith(b'<xmp/>synthetic') and owner.encode() not in kw['input']
            return subprocess.CompletedProcess(args,0,stdout=b'28 304\n\xff\xd8'+b'z'*300+b'\xff\xd9')
        return subprocess.CompletedProcess(args,0)

    def ready(lease,pid):
        assert pid=='ours'
        lease.ssh=['ssh']

    job=dict(owner=owner,batch=str(uuid4()),raw='test.dng',large_batch=True,directed_since=time.time()+1,direction={})
    with patch.object(gpu,'api',api), patch.object(gpu.subprocess,'run',run), patch.object(gpu.Lease,'connect',ready):
        for field,value in [('balanceAmount',.99),('billingMode','POSTPAID')]:
            with patch.dict(balance,{field:value}): deny(gpu.preflight)
        with patch.dict(card,availability='NONE'): deny(gpu.preflight)
        with patch.dict(card['price'],secure=2): deny(gpu.preflight)
        with patch.object(gpu,'LEASE',14400): deny(gpu.preflight)
        renderer=gpu.Renderer()
        for change in [dict(directed_since=1),dict(owner=str(uuid4())),dict(large_batch=False),dict(raw='test.heic'),
                       dict(direction=None),dict(directed_since=None),dict(batch='invalid')]:
            assert renderer.for_job(dict(job,**change)) is None
        assert not calls

        with ThreadPoolExecutor(3) as pool:
            exports=list(pool.map(renderer.for_job,[job]*3))
        lease=renderer.lease
        lease.thread.join()
        assert calls==['scheduled','watchdog','create']
        assert renderer.for_job(dict(job,batch=str(uuid4()))) is None
        assert renderer.for_job(dict(job,owner=str(uuid4()))) is None
        raw,xmp,out=[root/f for f in ('test.dng','edit.xmp','result.jpg')]
        raw.write_bytes(b'synthetic')
        xmp.write_bytes(b'<xmp/>')
        assert exports[0](raw,xmp,out) and out.stat().st_size==304
        assert renderer.tick(finished=str(uuid4()))
        assert not renderer.tick(finished=job['batch'])
        assert calls[-1]=='delete' and list(pods)==['other']
        assert not (lease.folder/'identity').exists() and not (lease.folder/'active').exists()
        assert gpu.Renderer().for_job(job) is None  # No new spend on retry/re-edit.

        def open_batch():
            data=dict(job,batch=str(uuid4()))
            engine=gpu.Renderer()
            export=engine.for_job(data)
            engine.lease.thread.join()
            return engine,export

        engine,export=open_batch()
        engine.lease.last-=gpu.IDLE+1
        assert not engine.tick() and list(pods)==['other']
        engine,export=open_batch()
        engine.lease.deadline=time.monotonic()-1
        assert not export(raw,xmp,out) and not engine.tick()
        engine,export=open_batch()
        with patch.object(gpu.subprocess,'run',return_value=subprocess.CompletedProcess([],0,b'3 2000\nshort')):
            assert not export(raw,xmp,out)
        assert not engine.tick()
        assert list(pods)==['other']

        # Lost POST response: after restart, reconcile the unique name only.
        engine,export=open_batch()
        (engine.lease.folder/'id').unlink()
        gpu.Renderer()
        assert list(pods)==['other']
        assert not (engine.lease.folder/'active').exists()
        engine,export=open_batch()
        original=pods['ours']['name']
        pods['ours']['name']='mismatched'
        assert not gpu.recover(engine.lease.folder)
        assert set(pods)=={'other','ours'}
        pods['ours']['name']=original
        engine.close()
        assert list(pods)==['other']
        assert calls.count('watchdog')==calls.count('create')==calls.count('delete')
        def no_timer(args,**kw):
            if args[0]=='systemctl' and 'is-active' in args: raise OSError('timer absent')
            return run(args,**kw)
        with patch.object(gpu.subprocess,'run',no_timer):
            engine,export=open_batch()
            assert not export(raw,xmp,out)
            engine.close()
        assert list(pods)==['other']

    # A delegated proof uses the regular local path. A failed remote export
    # falls back to the same sidecar, with no second editorial pass.
    renders=[]
    def local(folder,raw,name,settings,full=False):
        renders.append((settings,full))
        (folder/name).write_bytes(b'local')
    with patch.object(develop,'render',local),patch.object(develop,'decide',return_value={'ev':1,'vibrance':3}) as decide:
        output=develop.develop(root,raw.name,lambda _:None,{'delegate':'warmth'},lambda *args:False)
        assert output.read_bytes()==b'local'
        assert renders==[((0,0),False),((1,3),True)] and decide.call_count==1
        assert xmp.read_text()==develop.sidecar(1,3)


os.umask(0o077)
with tempfile.TemporaryDirectory() as tmp:
    test(Path(tmp))
