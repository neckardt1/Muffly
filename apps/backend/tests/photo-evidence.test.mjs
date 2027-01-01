import assert from 'node:assert/strict';
import {randomUUID as uuid,createHash} from 'node:crypto';
import {execFileSync} from 'node:child_process';
import {readFile, readdir} from 'node:fs/promises';
import test from 'node:test';
import {PGlite} from '@electric-sql/pglite';

test('optional evidence on the active directed preview catalog', async t => {
  const db = new PGlite();
  t.after(() => db.close());
  await db.exec(await readFile(new URL('./photo-evidence-fixture.sql',import.meta.url),'utf8'));
  const dir = new URL('../supabase/migrations/',import.meta.url);
  for (const name of (await readdir(dir)).filter(n => n.endsWith('.sql')).sort())
    await db.exec(await readFile(new URL(name,dir),'utf8'));
  await db.exec(await readFile(new URL('../photos/trial/evidence.sql',import.meta.url),'utf8'));
  // Optional replay of synthetic phone test attachments. Keep the opaque
  // session identifiers generated on the phone except for the two server
  // nonces. Exercise the full image bytes and exact JSON keys and values.
  const wire = [];
  if (process.env.MUFFLY_SYNTHETIC_REPLY_DIR) {
    const folder = process.env.MUFFLY_SYNTHETIC_REPLY_DIR;
    const manifest = JSON.parse(await readFile(folder+'/manifest.json','utf8'));
    for (const test of manifest) for (const file of test.attachments) {
      if (!file.suggestedHumanReadableName.startsWith('synthetic-')) continue;
      wire.push(JSON.parse(await readFile(folder+'/'+file.exportedFileName,'utf8')));
    }
    assert.deepEqual(wire.map(e=>e.p_reply.page.subject).sort(),['eye','face','overview','texture']);
    const scores = name => wire.find(e=>e.p_reply.page.subject===name).p_reply.items.map(i=>i.focus);
    assert.ok(scores('face').every(Number.isFinite));
    assert.deepEqual(scores('face'),scores('texture'));
  }
  const [other,skip,right] = Array.from({length:3},()=>uuid());
  const owner = wire[0]?.p_owner.toLowerCase() ?? uuid();
  const batch = wire[0]?.p_batch.toLowerCase() ?? uuid();
  const left = wire[0]?.p_reply.page.targets[0].parent ?? uuid();
  for(const user of [owner,other]) {
    await db.query('insert into auth.users(id) values ($1)',[user]);
    await db.query('insert into auth.sessions(id,user_id) values ($1,$1)',[user]);
  }
  const auth = (user,sql,args=[]) => db.transaction(async tx=>{
    await tx.exec('set local role authenticated');
    await tx.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({
      sub:user,session_id:user,role:'authenticated',aud:'authenticated',is_anonymous:false
    })]);
    return (await tx.query(sql,args)).rows[0]?.data;
  });
  let activeEpoch = null;
  const exchange = (reply=null,epoch=activeEpoch) => auth(owner,
    'select public.photo_evidence_v1($1,$2,$3,$4) data',[owner,batch,reply,epoch]);
  for (const [index,job] of [left,skip,right].entries()) {
    await auth(owner,"select public.photo_begin_directed($1,array['arw','dng'],$2,$3,3)",[job,batch,index]);
    if (job===skip) {
      await db.query("update photos.jobs set stage='cancelled' where id=$1",[job]);
    } else for(const slot of [0,1]) {
      await auth(owner,"insert into storage.objects values ('photos',$1)",[owner+'/'+job+'/preview/'+slot+'.jpg']);
    }
  }
  const consent = (action,nonce=null,user=owner,card=batch) => auth(user,
    'select public.photo_evidence_consent_v1($1,$2,$3,$4) data',[owner,card,action,nonce]);
  await assert.rejects(consent('prepare',null,other),/owner/);
  await assert.rejects(consent('prepare',null,owner,uuid()),/unavailable/);
  await assert.rejects(consent('approve',uuid()),/consent/);
  await assert.rejects(auth(owner,'select photos.bind_evidence(null,null,null)'),/permission/);
  const first=(await consent('prepare')).nonce;
  assert.deepEqual(await exchange(),{});
  await assert.rejects(consent('approve',first,other),/owner/);
  await assert.rejects(consent('revoke',null,other),/owner/);
  await assert.rejects(consent('revoke'),/Missing offer/);
  assert.deepEqual(await consent('revoke',first),{revoked:true});
  assert.deepEqual(await consent('revoke',first),{revoked:true});
  await assert.rejects(consent('approve',first),/consent/);
  const expired=(await consent('prepare')).nonce;
  await db.query("update photos.evidence_scope set expires=now()-interval '1 minute'");
  await assert.rejects(consent('approve',expired),/consent/);
  const offer = await consent('prepare');
  // Lost withdrawal confirmations can be retried across another prepared
  // offer and another active grant without deleting either.
  assert.deepEqual(await consent('revoke',first),{revoked:true});
  const permission = await consent('approve',offer.nonce);
  assert.deepEqual(await consent('revoke',first),{revoked:true});
  const epoch = permission.epoch;
  assert.notEqual(epoch,offer.nonce);
  assert.equal(permission.ttl,600);
  activeEpoch=epoch;
  await assert.rejects(consent('approve',offer.nonce),/consent/);
  await assert.rejects(consent('prepare'),/consent/);
  const bind = async ticket => (await db.query('select photos.bind_evidence($1,$2,$3) data',
    [owner,batch,ticket])).rows[0].data;
  assert.equal(await bind(uuid()),null);
  const lease = (await db.query(await readFile(new URL('../photos/batch.sql',import.meta.url),'utf8'))).rows[0].json_build_object;
  await assert.rejects(consent('prepare'),/window closed/);
  assert.equal(await bind(uuid()),null);
  const preview = 'a'.repeat(64);
  const targets = [2,5].map(frame=>({frame,preview}));
  const ask = async (subject,rows,catalog=lease.ticket,crops=false) => (await db.query(
    'select photos.ask_evidence($1,$2,$3,$4,$5,$6) data',[owner,batch,catalog,subject,JSON.stringify(rows),crops])).rows[0].data;
  assert.deepEqual(await exchange(),{});
  await assert.rejects(auth(owner,'select * from photos.evidence_page'),/permission/);
  await assert.rejects(auth(owner,'select photos.ask_evidence(null,null,null,null,null)'),/permission/);
  await assert.rejects(ask('overview',targets,uuid()),/unavailable/);
  await assert.rejects(auth(owner,'select * from photos.evidence_scope'),/permission/);
  await assert.rejects(auth(owner,'select photos.revoke_evidence(null,null,null)'),/permission/);
  // The later negative tests seed another revision after the real grant
  // window closes to exercise stale writes, replay and expiry independently.
  const grant = async (proofs=null) => (activeEpoch=(await db.query(
    'insert into photos.evidence_scope(owner_id,batch_id,catalog,previews,approved) values ($1,$2,$3,$4,true) returning epoch',
    [owner,batch,lease.ticket,proofs])).rows[0].epoch);
  const revoke = epoch => db.query('select photos.revoke_evidence($1,$2,$3)',[owner,batch,epoch]);
  const empty = async () => {
    for (const table of ['evidence_page','evidence_scope'])
      assert.equal((await db.query('select * from photos.'+table)).rows.length,0);
    assert.deepEqual(await exchange(),{inactive:true});
  };
  // Capture the grant lookup and single guarded write. The ordinary worker
  // must ignore unset or invalid scopes, races and unavailable trial SQL.
  const [lookup,record] = JSON.parse(execFileSync('python3',['-B','-c',String.raw`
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
`],{cwd:new URL('../photos/',import.meta.url),input:JSON.stringify([lease,epoch]),encoding:'utf8'}));
  assert.equal((await db.query(lookup)).rows[0].bind_evidence,epoch);
  await db.query('select photos.catalog_ready($1)',[lease.ticket]);
  assert.equal(await bind(lease.ticket),null);
  await assert.rejects(ask('overview',targets),/Inactive grant/);
  assert.equal((await db.query(record)).affectedRows,1);
  assert.equal((await db.query(record)).affectedRows,0);
  const proof = createHash('sha256').update('synthetic').digest('hex');
  const proofs = Object.fromEntries([1,2,5,6].map(n=>[n,proof]));
  assert.deepEqual((await db.query('select previews from photos.evidence_scope')).rows[0].previews,proofs);
  await assert.rejects(ask('overview',[{frame:4,preview}]),/Invalid/);
  await assert.rejects(ask('overview',[targets[0],targets[0]]),/Invalid/);
  // Use the normal catalog writer and private operator parser. Replace only
  // the decoder, credentials and psql transport. Run the emitted SQL below.
  const operator = (args,input,answer) => JSON.parse(execFileSync('python3',['-B','-c',String.raw`
import io,json,sys
from contextlib import redirect_stdout
import evidence_trial as op
job, args, payload, answer = json.load(sys.stdin)
owner, batch, catalog = job['owner'], job['batch'], job['ticket']
queries = []
op.account = lambda address: owner
op.configure_database = lambda: None
op.db = lambda sql: queries.append(sql) or answer
sys.argv = ['trial','--owner','synthetic@example.invalid','--batch',batch,'--catalog',catalog]+args
sys.stdin = io.StringIO(json.dumps(payload))
with redirect_stdout(io.StringIO()) as output:
    op.main()
assert len(queries)==1
print(json.dumps([queries[0],output.getvalue()]))
`],{cwd:new URL('../photos/',import.meta.url),input:JSON.stringify([lease,args,input,answer]),encoding:'utf8'}));
  for (const envelope of wire) {
    const {page,items} = envelope.p_reply;
    assert.equal(envelope.p_owner.toLowerCase(),owner);
    assert.match(envelope.p_epoch,/^[A-F0-9-]{36}$/);
    assert.equal(envelope.p_batch.toLowerCase(),batch);
    const replay = Object.fromEntries(page.targets.map(t=>[t.frame,t.preview]));
    await db.query('update photos.evidence_scope set previews=$1',[replay]);
    const actual = await ask(page.subject,page.targets,lease.ticket,page.crops);
    assert.deepEqual({...page,catalog:actual.catalog,request:actual.request},actual);
    assert.equal(items.length,page.subject==='eye'?0:2);
    assert.deepEqual(await exchange({page:actual,items}),{accepted:true});
    t.diagnostic('Accepted synthetic iPhone reply for '+page.subject);
  }
  await db.query('update photos.evidence_scope set previews=$1',[proofs]);
  const [sql] = operator(['--ask','overview'],[{frame:2},{frame:5}],JSON.stringify({request:uuid()}));
  const page = (await db.query(sql)).rows[0].ask_evidence;
  assert.equal(page.targets[0].preview,createHash('sha256').update('synthetic').digest('hex'));
  assert.deepEqual(page.targets.map(x=>[x.parent,x.slot,x.frame]),[[left,1,2],[right,0,5]]);
  assert.deepEqual(await exchange(),{page});
  await assert.rejects(exchange(null,null),/Stale evidence grant/);
  assert.deepEqual(await exchange(null,offer.nonce),{inactive:true});
  await assert.rejects(auth(other,'select public.photo_evidence_v1($1,$2)',[owner,batch]),/owner/);
  assert.deepEqual(await auth(other,'select public.photo_evidence_v1($1,$2) data',[other,batch]),{});
  const items = targets.map(t=>({frame:t.frame,bytes:25*1024**2,aesthetics:0.2,source:"preview",orientation:1,confirmedBps:2500000}));
  for(const bad of [{gps:'x'},{source:'embedded'},{orientation:8},{confirmedBps:0},{bytes:0},{faceQuality:2},{frame:5},{jpeg:'xx'}]) {
    await assert.rejects(exchange({page,items:[{...items[0],...bad},items[1]]}),/Invalid/);
  }
  const ok = {accepted:true};
  assert.deepEqual(await exchange({page,items}),ok);
  assert.deepEqual(await exchange({page,items}),ok);
  assert.deepEqual(await exchange(),{});
  await assert.rejects(exchange({page,items:[]}),/Stale/);
  await assert.rejects(ask('overview',targets,lease.ticket,true),/Invalid/);
  const points = targets.map(t=>({...t,x:5000,y:5000}));
  const focus = await ask('eye',points);
  const measured=items.map(i=>({...i,source:"embedded",x:864,y:544,width:1920,height:1280,focus:200}));
  await assert.rejects(exchange({page:focus,items:measured.map(i=>({...i,jpeg:'x'}))}),/Invalid/);
  assert.deepEqual(await exchange({page:focus,items:measured}),ok);
  const eye = await ask('eye',points,lease.ticket,true);
  await assert.rejects(exchange({page:eye,items:measured}),/Invalid/);
  await assert.rejects(exchange({page,items}),/Stale/);
  // Header stub only for transport validation, with the isolated decoder mocked.
  const header=Buffer.from('ffd8ffc000110800c000c003012200021101031101ffda000c03010002110311003f00','hex');
  const patch = Buffer.concat([header,Buffer.alloc(48),Buffer.from('ffd9','hex')]).toString('base64');
  // Only the sandboxed decoder can attest pixels. Exercise the process
  // boundary with a test double here. The opt-in phone replay uses its scan.
  const captured = wire.find(e=>e.p_reply.page.subject==='texture')?.p_reply.items[0]?.jpeg;
  execFileSync('python3',['-B','-c',String.raw`
from base64 import b64decode,b64encode
from pathlib import Path
from types import SimpleNamespace
import json,sys,subprocess
import evidence_trial as op
data = b64decode(json.load(sys.stdin))
op.checked_jpeg(data)
for bad in [b'bad',data[:-1],data+data,data+b'trailer',data+b'payload\xff\xd9',
            data[:2]+b'\xff\xe1\x00\x04AB'+data[2:],data.replace(b'\x00\xc0\x00\xc0',b'\x00\xc0\x00\x60',1)]:
    try: op.checked_jpeg(bad)
    except ValueError: continue
    raise AssertionError('invalid scan accepted')
def run(args,**kwargs):
    assert args[0]=='bwrap' and '--unshare-all' in args and '--share-net' not in args
    assert '-regard-warnings' in args and '-strip' in args and kwargs['timeout']==10
    if mode=='fail': raise subprocess.CalledProcessError(1,args)
    if mode=='timeout': raise subprocess.TimeoutExpired(args,10)
    if mode!='missing': (Path(args[args.index('--bind')+1])/'crop.size').write_bytes(mode)
    return SimpleNamespace(stdout=data)
op.subprocess.run=run
for mode in ['fail','timeout','missing',b'96x192',b'192x192']:
    try: result=op.image({'jpeg':b64encode(data)})
    except (ValueError,subprocess.SubprocessError,OSError):
        assert mode!=b'192x192'
    else:
        assert mode==b'192x192' and result==data
`],{cwd:new URL('../photos/',import.meta.url),input:JSON.stringify(captured??patch)});

  if (process.env.MUFFLY_TEST_LINUX_CROPS === '1') {
    assert.ok(captured,'Export the synthetic iPhone replies first');
    execFileSync('python3',['-B','-c',String.raw`
from base64 import b64decode,b64encode
import evidence_trial as op
import json,subprocess,sys
if sys.platform != 'linux':
    raise RuntimeError('Requires the isolated Linux decoder host')
for item in json.load(sys.stdin):
    data = b64decode(item['jpeg'],validate=True)
    clean = op.image(item)
    assert clean.startswith(b'\xff\xd8') and clean.endswith(b'\xff\xd9')
    assert not any(x in clean for x in [b'Exif\0',b'Photoshop 3.0',b'http://ns.adobe.com/',b'\xff\xfe'])
    scan = data.index(b'\xff\xda')
    offset = scan+2+int.from_bytes(data[scan+2:scan+4],'big')
    broken = data[:offset] + b'\0\xff\xd9'
    op.checked_jpeg(broken)  # Header alone would pass. Require a decoder failure.
    try: op.image({'jpeg':b64encode(broken)})
    except (ValueError,subprocess.CalledProcessError): pass
    else: raise AssertionError('decoder accepted an incomplete scan')
`],{cwd:new URL('../photos/',import.meta.url),
      input:JSON.stringify(wire.find(e=>e.p_reply.page.subject==='texture').p_reply.items)});
  }

  const crops=measured.map(i=>({...i,jpeg:patch}));
  for(const override of [{source:'raster'},{x:500},{jpeg:'AA=='},{jpeg:Buffer.concat([Buffer.from(patch,'base64'),Buffer.from(patch,'base64')]).toString('base64')},{width:2000},{jpeg:'A'.repeat(90000)}])
    await assert.rejects(exchange({page:eye,items:[crops[0],{...crops[1],...override}]}),/Invalid/);
  await assert.rejects(exchange({page:{...eye,subject:'face'},items:crops}),/Stale/);
  assert.deepEqual(await exchange({page:eye,items:crops}),ok);
  const readArgs=['--read',eye.request];
  const [readSQL] = operator(readArgs,null,'pending');
  const answer = (await db.query(readSQL)).rows[0].coalesce;
  assert.deepEqual(JSON.parse(answer),crops);
  const out = JSON.parse(operator(readArgs,null,answer)[1]);
  assert.equal(out.originalBytes,52428800);
  assert.equal(out.secondsAtConfirmedRate,20.97);
  assert.ok(out.items.every(i=>i.hasCrop && !('jpeg' in i)));
  await assert.rejects(exchange({page:eye,items:crops},uuid()),/Stale evidence grant/);
  await assert.rejects(consent('revoke',null,other),/owner/);
  assert.deepEqual(await consent('revoke',first),{revoked:true});
  assert.deepEqual(JSON.parse((await db.query(readSQL)).rows[0].coalesce),crops);
  assert.deepEqual(await consent('revoke',offer.nonce),{revoked:true});
  await empty();
  await assert.rejects(exchange({page:eye,items:crops}),/Stale/);
  assert.equal((await db.query(readSQL)).rows.length,0);
  const second=await grant();
  assert.equal((await db.query(record)).affectedRows,0);
  await revoke(second);
  const next=await grant(proofs);
  const stale=await ask('overview',targets);
  await revoke(next);
  await grant(proofs);
  const active=await ask('overview',targets);
  await assert.rejects(exchange({page:stale,items}),/Stale/);
  await assert.rejects(exchange({page:active,items},epoch),/Stale evidence grant/);
  assert.deepEqual(await exchange(),{page:active});
  await db.exec("update photos.evidence_scope set expires=now()-interval '1 minute'");
  assert.deepEqual(await exchange(),{inactive:true});
  await assert.rejects(exchange({page:active,items}),/Stale/);
  await assert.rejects(ask('overview',targets),/Inactive grant/);
  const schedule=await readFile(new URL('../photos/trial/purge.sql',import.meta.url),'utf8');
  await assert.rejects(db.query(schedule),/cron/);
  await db.exec(`create schema cron;
    create function cron.schedule(text,text,text) returns text language sql as $$select $3$$;`);
  const command=(await db.query(schedule)).rows[0].schedule;
  assert.equal(command,'select photos.expire_evidence()');
  await db.query(command);
  await empty();
  await grant(proofs);
  const declined=await ask('overview',targets);
  assert.deepEqual(await exchange({page:declined,items:[]}),ok);
  const outstanding=await ask('overview',targets);
  // Old clients and Dot can proceed even with an outstanding page.
  await db.query("select photos.direct($1,$2,$3,'select',$4)",
    [owner,batch,lease.ticket,JSON.stringify([{frame:1},{frame:2},{frame:5}])]);
  await empty();
  await assert.rejects(exchange({page:outstanding,items}),/Stale/);
  const ids=await db.query("select frame from photos.jobs where batch_id=$1 and stage='need_raw' order by frame",[batch]);
  assert.deepEqual(ids.rows.map(j=>j.frame),[1,2,5]);
});
