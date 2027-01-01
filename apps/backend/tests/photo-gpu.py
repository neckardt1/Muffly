"""Exercise the worker lifecycle with a fake control plane. No paid connections."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import time
from unittest.mock import patch
from uuid import uuid4

import develop
import heic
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

    def box(kind, data):
        return (8+len(data)).to_bytes(4,'big') + kind + data

    config = bytes([1])+bytes(16)+bytes([250,250])
    frame = (box(b'ftyp',b'heix') + box(b'meta',box(b'hvcC',config)+box(b'colr',b'prof'))
             + box(b'mdat',bytes(256)))
    assert gpu.complete_export(frame)
    for invalid in [frame[:-1],frame.replace(config,bytes(19)),frame.replace(b'prof',b'nclx'),
                    frame.replace(b'heix',b'avif'),b'\xff\xd8'+bytes(300)+b'\xff\xd9']:
        assert not gpu.complete_export(invalid)

    # Both renderers must produce a full 16-bit intermediate and validate
    # the finished file. No JPEG or lower depth retry if an encoder is missing.
    target = root/'out.heic'
    info = dict(MajorBrand='heix',BitDepthLuma=10,BitDepthChroma=10,ImageWidth=6000,ImageHeight=4000,
                ProfileDescription='sRGB',Orientation=1,MediaDataSize=256,MediaDataOffset=len(frame)-256)
    def encode(args,**kw):
        assert kw['cwd']==root
        if args[0]=='darktable-cli':
            assert 'plugins/imageio/format/png/bpp=16' in args and '--width' not in args and '--height' not in args
            (root/args[3]).write_bytes(b'\x89PNG\r\n\x1a\n'+bytes(8)+struct.pack('>II',6000,4000)+b'\x10\x02')
        elif args[0]=='heif-enc':
            assert args[args.index('-b')+1]=='10' and args[args.index('-e')+1]=='x265'
            target.write_bytes(frame)
        else:
            assert args[0]=='exiftool'
        return subprocess.CompletedProcess(args,0,stdout=json.dumps([info]).encode(),stderr=b'processed on GPU')
    with patch.object(subprocess,'run',encode):
        for accelerated in (True,False):
            heic.render_heic(root,'input.dng',target,[],gpu=accelerated)
            assert target.read_bytes()==frame and not (root/'export.png').exists()
        for bad in [dict(BitDepthLuma=8),dict(ImageHeight=1024),dict(ProfileDescription=''),dict(Orientation=6)]:
            with patch.dict(info,bad):
                deny(lambda: heic.render_heic(root,'input.dng',target,[]))

    # Include metadata in the object budget. An oversized export reuses the
    # full-size PNG and never feeds the first lossy encode to the next one.
    def noisy(oversized, expected, remote=False):
        qualities, renders, tags, progress = [], [], [], []
        def command(args, **kw):
            if args[0]=='darktable-cli':
                renders.append(1)
            if args[0]=='heif-enc':
                assert not target.exists() and args[-1]=='export.png' and (root/'export.png').exists()
                qualities.append(int(args[args.index('-q')+1]))
            if '-overwrite_original' in args:
                tags.append(1)
                if len(tags)<=oversized:
                    with target.open('ab') as f:
                        f.write(b'x')
            return encode(args, **kw)
        target.unlink(missing_ok=True)
        with patch.object(subprocess,'run',command), patch.object(heic,'LIMIT',len(frame)):
            try:
                heic.render_heic(root,'input.dng',target,[],gpu=remote,progress=None if remote else progress.append)
                assert oversized<len(expected) and target.read_bytes()==frame
            except heic.HeicSizeError:
                assert oversized==len(expected) and not target.exists()
        assert progress==([] if remote else ['Encoding HEIC']*len(expected))
        assert qualities==expected and len(renders)==1 and len(tags)==len(expected)
        assert not (root/'export.png').exists()

    noisy(0,[82])
    noisy(1,[82,76])
    noisy(2,[82,76,70])
    noisy(3,[82,76,70])
    noisy(1,[82],remote=True)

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
            return subprocess.CompletedProcess(args,0,stdout=f'28 {len(frame)}\n'.encode()+frame)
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
        raw,xmp,out=[root/f for f in ('test.dng','edit.xmp','result.heic')]
        raw.write_bytes(b'synthetic')
        xmp.write_bytes(b'<xmp/>')
        assert exports[0](raw,xmp,out) and out.read_bytes()==frame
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
    def local(folder,raw,name,settings,progress,full=False):
        renders.append((settings,full))
        (folder/name).write_bytes(b'local')
    with patch.object(develop,'render',local):
        legacy = develop.develop(root,raw.name,lambda _:None,{},legacy_jpeg=True)
        assert legacy.name=='result.jpg' and renders==[((0,0),True)]
        renders.clear()
    with patch.object(develop,'render',local),patch.object(develop,'decide',return_value={'ev':1,'vibrance':3}) as decide:
        output=develop.develop(root,raw.name,lambda _:None,{'delegate':'warmth'},lambda *args:False)
        assert output.read_bytes()==b'local'
        assert renders==[((0,0),False),((1,3),True)] and decide.call_count==1
        assert xmp.read_text()==develop.sidecar(1,3)


os.umask(0o077)
with tempfile.TemporaryDirectory() as tmp:
    test(Path(tmp))
