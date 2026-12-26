import { execFileSync } from "node:child_process";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFile, readdir } from "node:fs/promises";
import test from "node:test";
import { PGlite } from "@electric-sql/pglite";

test("private bursts require previews, restrict RAWs to the pick and isolate worker access", async t => {
  const db = new PGlite();
  t.after(() => db.close());
  await db.exec(`
    create role authenticated; create role anon; create role service_role; create role supabase_auth_admin;
    create schema auth;
    create table auth.oauth_authorizations(id uuid primary key);
    create table auth.users(id uuid primary key, is_anonymous boolean not null default false);
    create table auth.sessions(id uuid primary key,user_id uuid,oauth_client_id uuid,not_after timestamptz);
    create function auth.uid() returns uuid language sql stable as $$
      select (current_setting('request.jwt.claims', true)::jsonb->>'sub')::uuid
    $$;
    create schema storage;
    create table storage.buckets(id text primary key,name text,public boolean,file_size_limit bigint);
    create table storage.objects(bucket_id text,name text);
    alter table storage.objects enable row level security;
    grant usage on schema auth,storage to authenticated;
    grant usage on schema storage to anon;
    grant select,insert,delete on storage.objects to anon;
    grant select,insert on storage.objects to authenticated;
  `);
  const dir = new URL("../supabase/migrations/",import.meta.url);
  for (const file of (await readdir(dir)).filter(name=>name.endsWith(".sql")).sort())
    await db.exec(await readFile(new URL(file,dir),"utf8"));
  let id = randomUUID();
  const [a,b,c] = Array.from({length:3},()=>randomUUID());
  for (const user of [a,b,c]) {
    await db.query("insert into auth.users(id) values ($1)",[user]);
    await db.query("insert into auth.sessions(id,user_id) values ($1,$1)",[user]);
  }
  const run = (user,sql,args) => db.transaction(async tx => {
    await tx.exec("set local role authenticated");
    await tx.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({
      sub:user,session_id:user,role:"authenticated",aud:"authenticated",is_anonymous:false
    })]);
    return (await tx.query(sql,args)).rows;
  });
  const claim = async () => (await db.query(await readFile(
    new URL("../photos/claim.sql",import.meta.url),"utf8"))).rows[0]?.row_to_json;
  const rpc = async (user, name, ...values) => {
    const params = [id,...values];
    const args = params.map((_,i)=>"$"+(i+1)).join(",");
    return (await run(user,`select public.photo_${name}(${args}) as data`,params))[0].data;
  };
  const insert = "insert into storage.objects values ('photos',$1)";
  const put = (user,path) => run(user,insert,[a+"/"+id+"/"+path]);
  const worker = (ticket,sql,params=[]) => db.transaction(async tx=>{
    await tx.exec("set local role anon");
    await tx.query("select set_config('request.headers',$1,true)",[JSON.stringify({"x-photo-ticket":ticket})]);
    return (await tx.query(sql,params)).rows;
  });
  await assert.rejects(rpc(a,"begin",["../a"]),/Expected/);
  const formats=["arw","dng"];
  assert.deepEqual((await rpc(a,"begin",formats)).missing,[0,1]);
  await assert.rejects(rpc(a,"begin",["dng"]),/changed/);
  await assert.rejects(rpc(b,"status"),/unavailable/);
  await assert.rejects(put(b,"preview/0.jpg"),/row-level/);
  await assert.rejects(put(a,"raw/1.dng"),/row-level/);
  await put(a,"preview/0.jpg");
  assert.deepEqual((await rpc(a,"begin",formats)).missing,[1]);
  assert.equal(await claim(),undefined);
  await put(a,"preview/1.jpg");
  const queueSQL=execFileSync("python3",["-B","-c","import report; print(report.QUEUE)"],
    {cwd:new URL("../photos/",import.meta.url),encoding:"utf8"});
  const queue=async ()=>(await db.query(queueSQL)).rows[0].json_build_object;
  assert.equal((await queue())["ready for shortlist"],1);
  const first=await claim();
  assert.equal(first.stage,"selecting");
  assert.equal(first.retry,false);
  assert.ok(first.age_s>=0);
  assert.equal((await queue())["active shortlist"],1);
  assert.equal(await claim(),undefined);
  const read="select name from storage.objects";
  assert.equal((await worker(first.ticket,read)).length,2);
  assert.deepEqual(await worker(randomUUID(),read),[]);
  const result=first.prefix+"result.jpg";
  await assert.rejects(worker(first.ticket,insert,[result]),/row-level/);
  await db.exec("update photos.jobs set pick=1, stage='need_raw', ticket=null, until_at=null");
  assert.deepEqual(await worker(first.ticket,read),[]);
  assert.equal((await rpc(a,"status")).raw,first.prefix+"raw/1.dng");
  await assert.rejects(put(a,"raw/0.arw"),/row-level/);
  await assert.rejects(put(a,"result.jpg"),/row-level/);
  await put(a,"raw/1.dng");
  assert.equal((await rpc(a,"status")).raw,null);
  const second=await claim();
  assert.equal(second.stage,"developing");
  await worker(second.ticket,insert,[result]);
  assert.deepEqual(await run(a,read),[]);
  await db.exec("update photos.jobs set stage='ready', ticket=null, until_at=null");
  assert.deepEqual(await run(a,read),[{name:result}]);
  assert.deepEqual(await run(b,read),[]);
  await assert.rejects(rpc(b,"action","saved"),/unavailable/);
  assert.equal((await rpc(a,"action","saved")).stage,"saved");
  assert.deepEqual(await run(a,read),[]);
  const cleanup=await claim();
  assert.equal((await worker(cleanup.ticket,"delete from storage.objects returning name")).length,4);
  await db.exec("update photos.jobs set cleaned=true, ticket=null, until_at=null");

  // Run the actual worker with synthetic Codex output and no image or network access.
  const rank = async choices => {
    id=randomUUID();
    const formats=["arw","dng","arw","dng"];
    assert.deepEqual((await rpc(a,"begin_ranked",formats)).choices,[]);
    for (const i of formats.keys()) await put(a,"preview/"+i+".jpg");
    const job=await claim();
    assert.equal(job.ranked,true);
    const sql=execFileSync("python3",["-B","-c",`
import json,sys,tempfile
from pathlib import Path
import worker,develop
job,choices=json.load(sys.stdin)
worker.storage=lambda *_: b''
develop.sandbox=lambda *_: []
develop.subprocess.run=lambda *a,**kw: None
develop.ask=lambda *_: dict(choices=choices)
worker.db=lambda sql: print(sql+';') or '1'
with tempfile.TemporaryDirectory() as folder:
    worker.process(job,Path(folder))
`],{cwd:new URL("../photos/",import.meta.url),input:JSON.stringify([job,choices]),encoding:"utf8"});
    await db.exec(sql);
    const status=await rpc(a,"status");
    const cleanup=await claim();
    assert.equal(cleanup.stage,status.stage);
    assert.equal((await worker(cleanup.ticket,"delete from storage.objects returning name")).length,4);
    await db.query("update photos.jobs set cleaned=true,ticket=null,until_at=null where ticket=$1",[cleanup.ticket]);
    return status;
  };
  assert.equal((await rank([])).stage,"rejected");
  const choices=[{pick:1,score:9,auto:true},{pick:2,score:8,auto:true},{pick:0,score:8,auto:false}];
  const ranked=await rank(choices);
  assert.equal(ranked.stage,"ranked");
  assert.deepEqual(ranked.choices.map(({job,...choice})=>choice),choices);
  assert.deepEqual((await rpc(a,"status")).choices,ranked.choices);
  await assert.rejects(rpc(b,"keep",1),/unavailable/);
  await assert.rejects(rpc(a,"keep",3),/unavailable/);
  await assert.rejects(put(a,"raw/1.dng"),/row-level/);
  const parent=id;
  for (const {job,pick} of ranked.choices) {
    // Optional choices stay local until explicitly selected.
    assert.equal(await claim(),undefined);
    id=job;
    await assert.rejects(rpc(a,"status"),/unavailable/);
    id=parent;
    const child=await rpc(a,"keep",pick);
    assert.equal(child.pick,0);
    const raw=pick===1?"raw/0.dng":"raw/0.arw";
    assert.equal(child.raw,a+"/"+job+"/"+raw);
    id=job;
    await assert.rejects(put(b,raw),/row-level/);
    await put(a,raw);
    const develop=await claim();
    assert.equal(develop.stage,"developing");
    assert.equal(develop.raw,child.raw);
    await worker(develop.ticket,insert,[develop.prefix+"result.jpg"]);
    await db.query("update photos.jobs set stage='ready',ticket=null,until_at=null where ticket=$1",[develop.ticket]);
    assert.deepEqual(await run(b,read),[]);
    assert.equal((await rpc(a,"action","saved")).stage,"saved");
    id=parent;
    assert.equal((await rpc(a,"keep",pick)).stage,"saved");
    const clean=await claim();
    assert.equal((await worker(clean.ticket,"delete from storage.objects returning name")).length,2);
    await db.query("update photos.jobs set cleaned=true,ticket=null,until_at=null where ticket=$1",[clean.ticket]);
  }
  assert.equal(await claim(),undefined);

  // Exercise the new RPC and real worker decisions with a synthetic export.
  const processJob = async (job, decision, delivered = false) => {
    assert.equal(job.shortlist,true);
    const sql=execFileSync("python3",["-B","-c",`
import json,sys,tempfile
from pathlib import Path
import worker,develop
job,decision,delivered=json.load(sys.stdin)
dest=job['prefix']+'result.jpg'
def db(sql):
    if sql.startswith('select'): return json.dumps([dest] if delivered else [])
    print(sql+';')
    return '1'
def storage(job,path,method='GET',data=None):
    if path==dest:
        assert delivered or (method=='POST' and data==b'final')
        return b'final'
    assert not delivered
    return b'input'
def export(folder,raw,progress):
    assert not delivered
    (folder/'result.jpg').write_bytes(b'final')
    return folder/'result.jpg'
def ask(folder,pictures,prompt,fields):
    if decision is None:
        assert len(pictures)==4 and list(fields)==['picks']
        return dict(picks=[0,1,2])
    assert pictures==['finished.jpg'] and (folder/'result.jpg').read_bytes()==b'final'
    return dict(decision=decision,score=8.7 if decision=="review" else 8.2)
worker.db,worker.storage,worker.develop=db,storage,export
develop.sandbox=lambda *_: []
develop.subprocess.run=lambda *a,**kw: None
develop.ask=ask
with tempfile.TemporaryDirectory() as folder:
    worker.process(job,Path(folder))
`],{cwd:new URL("../photos/",import.meta.url),input:JSON.stringify([job,decision,delivered]),encoding:"utf8"});
    const progress=sql.split(";")[0];
    assert.match(progress,/until_at=now\(\)\+interval '30 minutes'/);
    await db.query("update photos.jobs set until_at=now()+interval '5 seconds' where ticket=$1",[job.ticket]);
    await db.exec(progress);
    assert.equal((await db.query("select until_at>now()+interval '29 minutes' as fresh from photos.jobs where ticket=$1",[job.ticket])).rows[0].fresh,true);
    assert.equal(await claim(),undefined);
    await db.exec(sql);
    assert.equal((await db.query(progress)).rows.length,0,"The completed ticket cannot renew");
  };
  const cleanJob = async () => {
    const clean=await claim();
    assert.ok(["ranked","rejected","saved"].includes(clean.stage));
    await worker(clean.ticket,"delete from storage.objects");
    await db.query("update photos.jobs set cleaned=true,ticket=null,until_at=null where ticket=$1",[clean.ticket]);
  };
  id=randomUUID();
  const editQueue=async (user,ids)=>(await run(user,
    "select public.photo_edit_queue($1::uuid[]) as data",[ids]))[0].data;
  assert.equal((await db.query("select has_function_privilege('anon','public.photo_edit_queue(uuid[])','execute') ok")).rows[0].ok,false);
  const frames=["dng","arw","dng","arw"];
  assert.equal((await rpc(a,"begin_ranked",frames)).shortlist,false);
  assert.equal((await rpc(a,"begin_shortlist",frames)).shortlist,false,"Existing rankings keep their protocol");
  id=randomUUID();
  const burst=id;
  assert.equal((await rpc(a,"begin_shortlist",frames)).shortlist,true);
  assert.equal((await rpc(a,"begin_ranked",frames)).shortlist,true);
  for (const index of frames.keys()) await put(a,"preview/"+index+".jpg");
  await processJob(await claim(),null);
  const candidates=(await rpc(a,"status")).choices;
  assert.deepEqual(candidates.map(({job,...rest})=>rest),[{pick:0},{pick:1},{pick:2}]);
  await cleanJob();
  await assert.rejects(rpc(a,"keep",3),/unavailable/);
  await assert.rejects(rpc(b,"keep",0),/unavailable/);
  await db.query("insert into muffly_push.devices(installation,owner_id,token,sandbox) values($1,$1,repeat('a',64),true)",[a]);
  for (const [pick,decision] of ["reject","save","review"].entries()) {
    const child=await rpc(a,"keep",pick);
    id=candidates[pick].job;
    assert.equal(child.raw,a+"/"+id+"/raw/0."+frames[pick]);
    const scope=[id,id,burst,randomUUID()];
    assert.deepEqual(await editQueue(a,scope),{[id]:"waiting"});
    await put(a,"raw/0."+frames[pick]);
    assert.deepEqual(await editQueue(a,scope),{[id]:"queued"});
    assert.deepEqual(await editQueue(b,scope),{});
    assert.deepEqual(await editQueue(a,[]),{});
    assert.equal((await queue())["ready for edit"],1);
    let edit=await claim();
    assert.equal(edit.stage,"developing");
    assert.equal(edit.retry,false);
    assert.deepEqual(await editQueue(a,scope),{[id]:"active"});
    if(pick===0) {
      const stale=edit.ticket;
      await db.query("update photos.jobs set until_at=now()-interval '1 second' where ticket=$1",[stale]);
      assert.equal((await queue())["awaiting reclaim"],1);
      assert.deepEqual(await editQueue(a,scope),{[id]:"queued"});
      edit=await claim();
      assert.equal(edit.retry,true);
      assert.notEqual(edit.ticket,stale);
      assert.deepEqual(await worker(stale,read),[]);
      assert.equal(await claim(),undefined);
    }
    await worker(edit.ticket,insert,[edit.prefix+"result.jpg"]);
    await processJob(edit,decision,pick===2);
    const result=await rpc(a,"status");
    assert.deepEqual(await editQueue(a,scope),{[id]:"edited"});
    assert.deepEqual(result.verdict,{decision,score:decision==="review"?9:8,score_tenths:decision==="review"?87:82});
    assert.equal(result.stage,pick===0?"rejected":"ready");
    assert.equal(result.result,pick===0?null:edit.prefix+"result.jpg");
    await assert.rejects(rpc(b,"status"),/unavailable/);
    if (pick!==0) await rpc(a,"action","saved");
    id=burst;
    assert.equal((await rpc(a,"keep",pick)).stage,pick===0?"rejected":"saved");
    await cleanJob();
    assert.deepEqual(await editQueue(a,scope),{[scope[0]]:"edited"});
  }
  assert.deepEqual(await editQueue(a,candidates.map(c=>c.job)),Object.fromEntries(candidates.map(c=>[c.job,"edited"])));
  assert.equal((await db.query("select photo_ready from muffly_push.devices")).rows[0].photo_ready,null);
  assert.equal(await claim(),undefined);
});

test("reject malformed Codex choices before writing a ranking", () => {
  execFileSync("python3",["-B","-c",`
import develop
from develop import validate_choices
item=dict(pick=0,score=9,auto=True)
for choices in [[item,item],[dict(item,pick=-1)],[dict(item,pick=2)],[dict(item,pick=True)],
                [dict(item,score=11)],[dict(item,auto='yes')],[dict(item,job='bogus')]]:
    try: validate_choices(choices,2)
    except ValueError: continue
    raise AssertionError(choices)
develop.sandbox=lambda *_: []
develop.subprocess.run=lambda *a,**kw: None
for picks in [[1,1],[0,2],[False],[1.2],None]:
    develop.ask=lambda *_: dict(picks=picks)
    try: develop.select(None,2,shortlist=True)
    except ValueError: continue
    raise AssertionError(picks)
for bad in [dict(decision="maybe",score=7),dict(decision="save",score=True),
            *[dict(decision="review",score=score) for score in [11,0.9,8.27,"8.7",
                float('nan'),float('inf'),-float('inf'),None]]]:
    develop.ask=lambda *_: bad
    try: develop.judge(None)
    except ValueError: continue
    raise AssertionError(bad)
for score,rounded,tenths in [(1,1,10),(8,8,80),(8.2,8,82),(8.5,9,85),(8.7,9,87),(10,10,100)]:
    develop.ask=lambda folder,pictures,prompt,fields: dict(decision="review",score=score)
    assert develop.judge(None)==dict(decision="review",score=rounded,score_tenths=tenths)
`],{cwd:new URL("../photos/",import.meta.url)});
});

test("bounded jobs overlap preview reads and proof reviews but serialize RAW renders", () => {
  execFileSync("python3",["-B","-c",`
import json, threading, io, contextlib
from pathlib import Path
import worker, develop, report

jobs = iter(['a','b','c','d','lost','bad'])
active, folders, updates, uploads, reviews, renders = set(), set(), [], [], [], []
downloads = threading.Barrier(4,timeout=5)
proofs = threading.Barrier(2,timeout=5)

def db(sql):
    if sql == worker.CLAIM:
        assert len(active) < worker.MAX_JOBS
        ticket = next(jobs,None)
        if not ticket: return ''
        active.add(ticket)
        return json.dumps(dict(ticket=ticket,prefix=ticket+'/',count=4,ranked=True,
            stage='developing' if ticket in ('c','d') else 'selecting',raw=ticket+'/0.dng'))
    if sql.startswith('select'): return '[]'
    ticket = sql.split("where ticket='")[1].split("'")[0]
    if 'ticket=null' in sql:
        active.remove(ticket)
        if ticket=='lost': return ''  # Cancelled while a request was in flight.
        updates.append((ticket,sql.split("stage='")[1].split("'")[0]))
    return '1'

def storage(job,path,method='GET',data=None):
    ticket = job['ticket']
    assert path.startswith(ticket+'/')
    if ticket in ('lost','bad'): raise OSError()
    if method=='POST':
        assert data==ticket.encode()*256
        uploads.append(ticket)
    elif '/preview/' in path:
        downloads.wait()  # Two frames from each burst before either can complete.
    return path.encode()

def run(cmd,**kwargs):
    folder = Path(cmd[0])
    if cmd[1]=='darktable-cli':
        assert develop.render_slot.locked()
        assert ('--hq' in cmd)==(cmd[4]!='result.jpg')
        if '--hq' in cmd: assert cmd[cmd.index('--hq')+1]=='false'
        assert 'plugins/imageio/format/jpeg/quality=95' in cmd
        ticket = (folder/cmd[2]).read_text()[0]
        renders.append(ticket)
        (folder/cmd[4]).write_text(ticket*256)

def ask(folder,pictures,*args):
    folders.add(folder)
    if len(pictures)==4:
        ticket = (folder/'input-0.jpg').read_text()[0]
        assert [(folder/f'input-{i}.jpg').read_text() for i in range(4)]==[f'{ticket}/preview/{i}.jpg' for i in range(4)]
        reviews.append(ticket)
        return dict(choices=[dict(pick=0,score=8,auto=False)])
    reviews.append((folder/pictures[0]).read_text()[0])
    proofs.wait()
    return dict(ev=.5,vibrance=0)

worker.db, worker.storage = db, storage
develop.sandbox, develop.subprocess.run, develop.ask = lambda folder: [str(folder)], run, ask
logs = io.StringIO()
with contextlib.redirect_stdout(logs):
    worker.drain()
events = [json.loads(line[6:]) for line in logs.getvalue().splitlines()]
assert len({e['attempt'] for e in events})==6
assert sum(e['phase']=='darktable_export' for e in events)==2
assert sum(e['phase']=='jpeg_upload' and e['bytes']==256 for e in events)==2
assert all('wait_ms' in e for e in events if e['phase'].startswith(('darktable','codex')))
assert all('ticket' not in e and 'prefix' not in e and 'path' not in e for e in events)
summary = io.StringIO()
with contextlib.redirect_stdout(summary):
    report.summarize(logs.getvalue().splitlines(),5)
assert '2 edits finished' in summary.getvalue() and 'darktable_export' in summary.getvalue()
assert not active and sorted(reviews)==list('abcd')
assert sorted(renders)==list('ccdd') and sorted(uploads)==list('cd')
assert len(folders)==4 and not any(path.exists() for path in folders)
assert sorted(updates)==[('a','ranked'),('b','ranked'),('bad','failed'),('c','ready'),('d','ready')]
`],{cwd:new URL("../photos/",import.meta.url),timeout:20000});
});

test("three job slots cap Codex overlap and keep private material out of timing events", () => {
  execFileSync("python3",["-B","-c",`
import contextlib, io, json, subprocess, threading
from concurrent.futures import ThreadPoolExecutor
import worker, develop, metrics, report

assert worker.MAX_JOBS==3
ready=threading.Barrier(worker.MAX_JOBS)
lock=threading.Lock()
active=peak=0
second=threading.Event()
def ask(*args):
    global active,peak
    with lock:
        active+=1
        peak=max(peak,active)
        if active==2: second.set()
    try:
        assert second.wait(timeout=3)
        if args[0]==0: raise subprocess.CalledProcessError(1,'private-command',stderr="private-message rate_limit_exceeded")
        return {"private-answer":True}
    finally:
        with lock:
            active-=1

def work(index):
    try:
        with metrics.attempt('edit',20,index==1):
            ready.wait(timeout=3)
            develop.decide('codex_final',index,['private-path'],'private-prompt',{})
    except subprocess.CalledProcessError:
        assert index==0

develop.ask=ask
output=io.StringIO()
with contextlib.redirect_stdout(output), ThreadPoolExecutor(max_workers=worker.MAX_JOBS) as pool:
    list(pool.map(work,range(worker.MAX_JOBS)))
assert peak==2 and active==0
events=[json.loads(line[6:]) for line in output.getvalue().splitlines()]
assert len(events)==9 and 'private' not in output.getvalue()
assert sum('error' in e for e in events if e['phase']=='codex_final')==1
assert sum(e.get('retry',False) for e in events)==1
assert max(e['concurrent'] for e in events if e['phase']=='edit')==3
assert max(e['concurrent'] for e in events if e['phase']=='codex_final')==2
summary=io.StringIO()
with contextlib.redirect_stdout(summary):
    report.summarize(output.getvalue().splitlines(),15)
assert "rate_limit" in summary.getvalue() and 'private' not in summary.getvalue()

# A partly full pool must recheck for new work even when two long jobs remain.
sent=iter(['a','b','','c'])
more=threading.Event()
seen=[]
def db(sql):
    assert sql==worker.CLAIM
    return next(sent,'')
def handle(row):
    seen.append(row)
    if row=='c': more.set()
    assert more.wait(timeout=3)
original=worker.wait
def wait(active,timeout,return_when):
    if len(active)==2 and not more.is_set():
        assert timeout==10
        return set(),active
    return original(active,timeout=timeout,return_when=return_when)
worker.db,worker.run_job,worker.wait=db,handle,wait
worker.drain()
assert sorted(seen)==list('abc')
`],{cwd:new URL("../photos/",import.meta.url),timeout:15000});
});
