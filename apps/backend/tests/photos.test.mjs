import { execFileSync } from "node:child_process";
import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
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
    create table storage.objects(bucket_id text,name text,created_at timestamptz default now(),metadata jsonb,unique(bucket_id,name));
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
  let resultHeader = "heic";
  const run = (user,sql,args) => db.transaction(async tx => {
    await tx.exec("set local role authenticated");
    const headers = sql.includes("public.photo_begin") ? {"x-muffly-photo-result":resultHeader} : {};
    await tx.query("select set_config('request.headers',$1,true)",[JSON.stringify(headers)]);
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
  // Pre-rollout, unknown headers and partial batches stay JPEG even after
  // an upgrade and retry. The first accepted import owns the capability.
  for(const header of [undefined,"heif"]){
    resultHeader=header;
    const batch=randomUUID();
    await rpc(a,"begin_directed",["dng"],batch,0,2);
    resultHeader="heic";
    await rpc(a,"begin_directed",["dng"],batch,0,2);
    id=randomUUID();
    await rpc(a,"begin_directed",["dng"],batch,1,2);
    await db.query("update photos.jobs set stage='developing',pick=0 where batch_id=$1",[batch]);
    for(let i=0;i<2;i++){
      const legacy=await claim();
      assert.equal(legacy.result,legacy.prefix+"result.jpg");
      await assert.rejects(worker(legacy.ticket,insert,[legacy.prefix+"result.heic"]),/row-level/);
    }
    await db.query("delete from photos.jobs where batch_id=$1",[batch]);
    await db.query("delete from photos.batches where id=$1",[batch]);
    id=randomUUID();
  }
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
  const result=first.prefix+"result.heic";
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
  assert.equal(second.result,result);
  await assert.rejects(worker(second.ticket,insert,[first.prefix+"result.jpg"]),/row-level/);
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
    assert.equal(develop.result,develop.prefix+"result.heic");
    // Simulate an old worker that uploaded before the rollout, then lost its response.
    await db.query("update photos.jobs set heic=false where ticket=$1",[develop.ticket]);
    const legacy=develop.prefix+"result.jpg";
    await worker(develop.ticket,insert,[legacy]);
    await db.query("update photos.jobs set until_at=now()-interval '1 second' where ticket=$1",[develop.ticket]);
    const resumed=await claim();
    assert.equal(resumed.result,legacy);
    develop.ticket=resumed.ticket;
    await db.query("update photos.jobs set stage='ready',ticket=null,until_at=null where ticket=$1",[develop.ticket]);
    assert.deepEqual(await run(b,read),[]);
    assert.equal((await rpc(a,"status")).result,legacy);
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
dest=job['prefix']+'result.heic'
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
    (folder/'result.heic').write_bytes(b'final')
    return folder/'result.heic'
def ask(folder,pictures,prompt,fields):
    if decision is None:
        assert len(pictures)==4 and list(fields)==['picks']
        return dict(picks=[0,1,2])
    assert pictures==['finished.jpg'] and (folder/'result.heic').read_bytes()==b'final'
    return dict(decision=decision,score=8.7 if decision=="review" else 8.2)
worker.db,worker.storage,worker.develop=db,storage,export
develop.sandbox=lambda *_: []
develop.subprocess.run=lambda *a,**kw: None
develop.ask=ask
with tempfile.TemporaryDirectory() as folder:
    worker.process(job,Path(folder))
`],{cwd:new URL("../photos/",import.meta.url),input:JSON.stringify([job,decision,delivered]),encoding:"utf8"});
    if (job.batch_edit && delivered) {
      assert.match(sql,/^update photos.jobs set rendered=true/);
      await db.exec(sql);
      return;
    }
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
    assert.ok(["ranked","rejected","saved","cancelled"].includes(clean.stage));
    await worker(clean.ticket,"delete from storage.objects");
    const remaining=await db.query("select name from storage.objects where bucket_id='photos' and starts_with(name,$1)",[clean.prefix]);
    assert.deepEqual(remaining.rows,[],"cleanup removes even older inputs within the exact terminal prefix");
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
    await worker(edit.ticket,insert,[edit.prefix+"result.heic"]);
    await processJob(edit,decision,pick===2);
    const result=await rpc(a,"status");
    assert.deepEqual(await editQueue(a,scope),{[id]:"edited"});
    assert.deepEqual(result.verdict,{decision,score:decision==="review"?9:8,score_tenths:decision==="review"?87:82});
    assert.equal(result.stage,pick===0?"rejected":"ready");
    assert.equal(result.result,pick===0?null:edit.prefix+"result.heic");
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
  await t.test("a whole import chooses across bursts independently of another card and another owner",async()=>{
    const batchClaim = await readFile(new URL("../photos/batch.sql",import.meta.url),"utf8");
    const nextBatch = async ()=>(await db.query(batchClaim)).rows[0]?.json_build_object;
    const publish = async (job,picks)=>(await db.query("select photos.finish_batch($1,$2) ok",
      [job.ticket,JSON.stringify(picks)])).rows[0].ok;
    const card=randomUUID(),other=randomUUID(),left=randomUUID(),right=randomUUID();
    const begin=async(job,group,part,count=2)=>{
      id=job;
      await rpc(a,"begin_batch",formats,group,part,count);
      for (const index of [0,1]) await put(a,"preview/"+index+".jpg");
    };
    await begin(left,card,0);
    assert.equal(await nextBatch(),undefined);
    assert.equal(await claim(),undefined);
    await assert.rejects(rpc(a,"begin_batch",formats,other,0,2),/Batch changed/);
    await assert.rejects(rpc(a,"begin_batch",formats,card,0,3),/Batch changed/);
    await assert.rejects(rpc(b,"status"),/unavailable/);
    assert.deepEqual((await rpc(a,"begin_batch",formats,card,0,2)).missing,[]);
    await begin(randomUUID(),other,0,1);
    const independent=await nextBatch();
    assert.equal(independent.batch,other);
    assert.equal(await publish(independent,[]),true);
    await cleanJob();
    await begin(right,card,1);
    const first=await nextBatch();
    assert.equal(first.phase,"previews");
    assert.deepEqual(first.members.map(m=>m.prefix),[left,right].map(job=>a+"/"+job+"/"));
    assert.equal((await worker(first.members[0].ticket,read)).length,2);
    assert.equal(await nextBatch(),undefined);
    await db.query("update photos.batches set until_at=now()-interval '1 second' where id=$1",[card]);
    const retry=await nextBatch();
    assert.equal(await publish(first,[]),false);
    assert.deepEqual(await worker(first.members[0].ticket,read),[]);
    // Frames 1 and 3 are similar in different bursts. Frame 4 has a
    // different expression. Frame 2 did not make the preview cut.
    assert.equal(await publish(retry,[1,3,4].map(frame=>({frame}))),true);
    assert.equal(await publish(retry,[]),false);
    assert.equal(await nextBatch(),undefined);
    await cleanJob(); await cleanJob();
    const shortlist=[];
    for (const parent of [left,right]) {
      id=parent;
      const result = await rpc(a,"status");
      assert.deepEqual(result.choices.map(c=>c.pick),parent===left?[0]:[0,1]);
      if (parent===left) await assert.rejects(rpc(a,"keep",1),/Choice unavailable/);
      for (const choice of result.choices) {
        id=parent;
        const raw=await rpc(a,"keep",choice.pick);
        id=choice.job;
        shortlist.push(id);
        await put(a,raw.raw.split(id+"/")[1]);
        const job=await claim();
        assert.equal(job.batch_edit,true);
        await worker(job.ticket,insert,[job.prefix+"result.heic"]);
        await processJob(job,"no per-image verdict");
        assert.equal((await rpc(a,"status")).stage,"developing");
        assert.equal((await rpc(a,"status")).result,null);
        if (shortlist.length<3) assert.equal(await nextBatch(),undefined);
      }
    }
    const compare=await nextBatch();
    assert.equal(compare.phase,"edits");
    assert.deepEqual(compare.members.map(m=>m.frame),[1,3,4]);
    assert.equal(await nextBatch(),undefined);
    assert.deepEqual(await editQueue(a,shortlist),Object.fromEntries(shortlist.map(id=>[id,"edited"])));
    await db.query("select photos.fail_batch($1)",[compare.ticket]);
    assert.equal(await nextBatch(),undefined);
    id=shortlist[0];
    assert.equal((await rpc(a,"status")).stage,"failed");
    await rpc(a,"action","retry");
    await processJob(await claim(),"no duplicate export",true);
    const again=await nextBatch();
    assert.equal(await publish(compare,[]),false);

    // No remote endpoint. Capture the post in the isolated database.
    await db.exec(`
      create schema vault; create table vault.decrypted_secrets(name text,decrypted_secret text);
      insert into vault.decrypted_secrets values ('habit_notify_dispatch_url','https://test.supabase.co/functions/v1/neckardt-apps-mcp/deliver'),
        ('habit_notify_dispatch_secret',repeat('x',32));
      create schema net; create table net.sent(body jsonb);
      create function net.http_post(url text,body jsonb,headers jsonb,timeout_milliseconds integer)
        returns void language sql as $$insert into net.sent values($2)$$;
      create table auth.oauth_clients(id uuid, deleted_at timestamptz,redirect_uris text,registration_type text,
        client_type text,token_endpoint_auth_method text);
      create table auth.oauth_consents(id uuid default gen_random_uuid(),user_id uuid,client_id uuid,revoked_at timestamptz);
    `);
    const client=randomUUID(),session=randomUUID();
    await db.query("insert into neckardt_mcp.clients(client_id,display_name,callback_url,subscriptions) values ($1,'fixture','https://test.invalid/ok',true)",[client]);
    await db.query("insert into auth.oauth_clients values ($1,null,'https://test.invalid/ok','manual','public','none')",[client]);
    await db.query("insert into auth.sessions(id,user_id,oauth_client_id) values ($1,$2,$3)",[session,a,client]);
    await db.query("insert into auth.oauth_consents(user_id,client_id) values ($1,$2)",[a,client]);
    const notify=async(action,payload)=>(await db.query("select public.photo_notify($1,$2) answer",[action,JSON.stringify(payload)])).rows[0].answer;
    const listener={owner_id:a,client_id:client,session_id:session,id:"sub_photo",url:"https://test.invalid/webhook",
      secret:"synthetic",expires_at:new Date(Date.now()+60000).toISOString()};
    await assert.rejects(notify("subscribe",{...listener,owner_id:b}),/Inactive/);
    await assert.rejects(run(a,"select public.photo_notify('subscribe','{}')"),/permission/);
    await notify("subscribe",listener);
    assert.equal(await publish(again,[{frame:3,decision:"save",score_tenths:87},{frame:4,decision:"review",score_tenths:84}]),true);
    const posts=(await db.query("select body from net.sent")).rows;
    assert.equal(posts.length,1);
    const receipt={delivery_id:posts[0].body.photo_delivery_id};
    const summary=await notify("claim",receipt);
    assert.deepEqual([summary.batch_id,summary.shortlisted,summary.keepers,summary.alternatives],[card,3,1,1]);
    assert.equal(await notify("claim",receipt),null);
    await notify("ack",{...receipt,http_status:204});
    for (const [index,expected] of ["rejected","save","review"].entries()) {
      id=shortlist[index];
      const result=await rpc(a,"status");
      assert.equal(result.verdict?.decision??result.stage,expected);
      if (index) await rpc(a,"action","saved");
      await cleanJob();
    }
    await db.query("update photos.batches set focus=array[$1::uuid] where owner_id=$2 and id=$3",[shortlist[2],a,card]);
    const focus=async owner=>(await run(owner,"select public.photo_batch_focus($1) focus",[[card,other]]))[0].focus;
    assert.deepEqual(await focus(a),{[card]:[shortlist[2]]});
    assert.deepEqual(await focus(b),{});
    assert.equal((await rpc(a,"status")).stage,"saved");
    await begin(randomUUID(),randomUUID(),0,1);
    await publish(await nextBatch(),[]);
    const later=(await db.query("select delivery_id from photos.batches where delivery='pending'")).rows[0];
    await db.exec("update auth.oauth_consents set revoked_at=now()");
    assert.equal(await notify("claim",later),null);
    await assert.rejects(notify("subscribe",listener),/Inactive/);
    await cleanJob();
    assert.equal(await claim(),undefined);
    assert.equal(await nextBatch(),undefined);
  });
  await t.test("Dot inspects the exact batch twice, can re-edit, and receives real owner-scoped outcomes",async suite=>{
    const batchSQL = await readFile(new URL("../photos/batch.sql",import.meta.url),"utf8");
    const next = async ()=>(await db.query(batchSQL)).rows[0]?.json_build_object;
    const python = (code,data)=>execFileSync("python3",["-B","-c",code],
      {cwd:new URL("../photos/",import.meta.url),encoding:"utf8",input:JSON.stringify(data)});
    const handoff=async job=> {
      assert.equal(job.directed,true);
      const sql = python(`
import json,tempfile,sys
from pathlib import Path
import editorial
job=json.load(sys.stdin)
def catalog(folder,entries,storage):
    (folder/'sheet-0001.jpg').write_bytes(b'synthetic')
    for n,_,path in entries:
        assert 'preview' in path if job['phase']=='previews' else 'result' in path
        (folder/f'{n}.jpg').write_bytes(b'synthetic')
    return ['sheet-0001.jpg']
editorial.catalog=catalog
editorial.choose=lambda *_: sys.exit('unrequested model call')
with tempfile.TemporaryDirectory() as tmp:
    root=Path(tmp)
    editorial.CATALOGS=root/'catalog'
    assert editorial.process(job,root,None,lambda s:print(s) or 't') is None
    assert any(editorial.directory(job['owner'],job['batch']).glob('*.jpg'))
`,job);
      assert.equal((await db.query(sql)).rows[0].catalog_ready,true);
    };
    const direct=async (job,action,picks,user=a,tx=db)=>tx.query(python(`
import curate,sys,json
from uuid import UUID
job,action,picks,owner=json.load(sys.stdin)
curate.db=print
curate.apply(owner,UUID(job['batch']),UUID(job['ticket']),action,picks)
`,[job,action,picks,user]));
    const card=randomUUID(),other=randomUUID(),left=randomUUID(),right=randomUUID();
    const begin=async(job,group,part,count=2)=>{
      id=job;
      const status=group===card?await rpc(a,"begin_with_policy",formats,group,part,count,90,"  Include everyone 🌻  "):
        await rpc(a,"begin_directed",formats,group,part,count);
      assert.equal(status.directed,true);
      assert.ok(!JSON.stringify(status).includes("Include everyone"));
      for (const index of [0,1]) await put(a,"preview/"+index+".jpg");
    };
    const open=async()=> (await db.query("select kind from muffly_private.work where reference=$1 and owner_id=$2 and resolved_at is null",
      [card,a])).rows.map(row=>row.kind);
    await begin(left,card,0);
    assert.equal(await next(),undefined);
    await begin(right,card,1);
    const before=await next();
    await assert.rejects(run(a,"select photos.catalog_ready($1)",[before.ticket]),/permission/);
    assert.equal((await db.query("select photos.finish_batch($1,'[]')",[before.ticket])).rows[0].finish_batch,false);
    await handoff(before);
    const checkNote=async()=>{
      assert.equal((await db.query("select focus_note from photos.batches where owner_id=$1 and id=$2",[a,card])).rows[0].focus_note,
        "Include everyone 🌻");
      assert.ok(!JSON.stringify((await db.query("select * from muffly_private.work where reference=$1",[card])).rows).includes("Include everyone"));
    };
    const diagnostics=async (owner,batch=card)=>(await db.query(python(`
import report,sys,json
print(report.batch_sql(*json.load(sys.stdin)))
`,[owner,batch]))).rows[0]?.json_build_object;
    assert.equal(await diagnostics(b),undefined);
    assert.equal((await diagnostics(a)).waiting,"previews_ready");
    // A lost acknowledgement must not manufacture another retry or transfer.
    const submitEvents=async(user,owner,events)=>(await run(user,
      "select public.photo_record_diagnostics($1,$2::jsonb) as outcomes",[owner,JSON.stringify(events)]))[0].outcomes;
    const phone=async(owner,batch=card)=>(await db.query(
      "select * from photos.client_report($1,$2)",[owner,batch])).rows;
    const event={id:randomUUID(),job:left,batch:card,local:false,stage:"original",code:"http",
      occurred:Date.now()+0.25,attempt:1,bytes:52428801,http:413};
    const beforeServer={id:randomUUID(),job:randomUUID(),batch:randomUUID(),local:true,stage:"copy",code:"missing",
      occurred:Date.now(),attempt:1};
    assert.deepEqual(await submitEvents(a,a,[beforeServer,event]),["accepted","accepted"]);
    await submitEvents(a,a,[{...event,code:"ok"}]);
    const rows=await phone(a);
    assert.equal(rows.length,1);
    assert.equal(rows[0].code,"http");
    assert.equal(rows[0].http,413);
    assert.equal(rows[0].server_stage,"selecting");
    const clientReport=async owner=>(await db.query(python(`
import report,sys,json
print(report.client_sql(*json.load(sys.stdin)))
`,[owner,card]))).rows.map(r=>r.row_to_json);
    assert.equal((await clientReport(a))[0].http,413);
    assert.deepEqual(await clientReport(b),[]);
    assert.ok(!JSON.stringify(await clientReport(a)).includes(left));
    assert.ok(rows[0].occurred && rows[0].recorded);
    assert.equal((await phone(a,beforeServer.batch))[0].phone_only,true);
    assert.equal((await phone(a,beforeServer.batch))[0].server_stage,null);
    assert.deepEqual(await phone(b),[]);
    await assert.rejects(submitEvents(b,a,[event]),/Invalid owner/);
    assert.deepEqual(await submitEvents(b,b,[event,{...event,job:randomUUID()}]),["rejected","rejected"]);
    assert.deepEqual(await submitEvents(a,a,[{...event,batch:randomUUID()},{...event,local:true}]),
      ["rejected","rejected"]);
    const mixed=[{...event,id:randomUUID(),job:randomUUID()},null,{...event,id:"bad-uuid"},
      {...event,id:randomUUID(),occurred:Date.now()-8*86400000},{...beforeServer,id:randomUUID()}];
    for(let retry=0;retry<2;retry++)
      assert.deepEqual(await submitEvents(a,a,mixed),["rejected","rejected","rejected","expired","accepted"]);
    assert.equal((await phone(a,beforeServer.batch)).length,2);
    assert.deepEqual(await phone(b),[]);
    for (const user of [a,b]) {
      await assert.rejects(run(user,"select * from photos.client_report($1,$2)",[a,card]),/permission/);
      await assert.rejects(run(user,"select * from photos.client_events"),/permission/);
    }
    for(const fields of [{name:"sample.dng"},{code:"raw error"},{stage:"url"},{bytes:-1},{http:600},{attempt:0},
                         {bytes:"123"},{local:null},{occurred:null}])
      assert.deepEqual(await submitEvents(a,a,[{...event,...fields}]),["rejected"]);
    await assert.rejects(submitEvents(a,a,Array(33).fill(event)),/Invalid diagnostic page/);
    await submitEvents(a,a,[{...event,id:randomUUID(),occurred:Date.now()-8*86400000}]);
    assert.equal((await phone(a)).length,1);
    await db.query("update photos.client_events set recorded=now()-interval '8 days' where id=$1",[event.id]);
    assert.deepEqual(await phone(a),[]);
    await db.query(`insert into photos.client_events(owner_id,id,job,batch,local,stage,code,attempt,occurred)
      select $1,gen_random_uuid(),$2,$3,false,'queue','queued',1,now() from generate_series(1,4100)`,[a,left,card]);
    await submitEvents(a,a,[{...event,id:randomUUID()}]);
    assert.equal((await db.query("select count(*)::int as n from photos.client_events where owner_id=$1",[a])).rows[0].n,4096);

    await checkNote();
    await assert.rejects(run(b,"select focus_note from photos.batches where id=$1",[card]),/permission/);
    assert.deepEqual(await open(),["photo.previews.ready"]);
    assert.equal((await rpc(a,"status")).waiting,"previews_ready");
    assert.equal((await db.query("select photos.catalog_ready($1)",[before.ticket])).rows[0].catalog_ready,false);
    await db.query("update photos.batches set waiting_since=now()-interval '3 weeks' where id=$1",[card]);
    assert.equal(await claim(),undefined);
    assert.equal(await next(),undefined);
    await assert.rejects(rpc(a,"keep",0),/unavailable/);
    for(const picks of [[{frame:5}],[{frame:1},{frame:1}],[{frame:1,ev:100}],[{frame:1,command:"bad"}]])
      await assert.rejects(direct(before,"select",picks),/Invalid|unavailable/);
    await assert.rejects(direct(before,"select",[],b),/unavailable/);
    await assert.rejects(direct(before,"final",[]),/unavailable/);
    await begin(randomUUID(),other,0,1);
    const independent=await next();
    assert.equal(independent.batch,other);
    await handoff(independent);
    const uploadNotices=async()=> (await db.query(
      "select id,title,body,target,alert,push_title,push_body from muffly_private.notifications where originals_batch is not null")).rows;
    const directory=async owner=>(await run(owner,"select public.muffly_shell($1) s",[owner]))[0].s;
    const pendingUploads=async()=> (await db.query("select installation,stamp from muffly_push.dot_pending()")).rows;
    await assert.rejects(run(b,"insert into photos.upload_reminders values ($1)",[b]),/permission/);
    await db.query("insert into photos.upload_reminders values ($1)",[a]);
    for(const owner of [a,b])await run(owner,"select public.muffly_device($1,$2,true,true)",
      [owner,(owner===a?"a":"b").repeat(64)]);
    await direct(independent,"select",[]);
    assert.deepEqual(await uploadNotices(),[]);
    await cleanJob();
    assert.deepEqual(await open(),["photo.previews.ready"]);

    // Similar frames 1 and 3 span bursts. Frame 4 is a distinct expression.
    const selected=[{frame:1,ev:-0.2},{frame:3,vibrance:12},{frame:4,delegate:"Keep the evening's warmth."}];
    await assert.rejects(db.transaction(async tx=>{
      await direct(before,"select",selected,a,tx);
      throw Error("abort selection");
    }),/abort selection/);
    assert.deepEqual(await uploadNotices(),[]);
    await direct(before,"select",selected);
    await direct(before,"select",selected);
    const [notice]=await uploadNotices();
    assert.deepEqual(await uploadNotices(),[{id:notice.id,title:"3 photos shortlisted",body:"Open Muffly to upload the originals.",
      target:"photos",alert:true,push_title:"3 photos shortlisted",push_body:"Open Muffly to upload the originals."}]);
    assert.deepEqual(await pendingUploads(),[{installation:a,stamp:notice.id}]);
    assert.equal((await directory(a)).notifications.find(n=>n.id===notice.id).target,"photos");
    assert.ok(!(await directory(b)).notifications.some(n=>n.id===notice.id));
    await assert.rejects(direct(before,"select",selected,b),/unavailable/);
    await assert.rejects(run(a,"select * from photos.commands"),/permission/);
    await assert.rejects(direct(before,"select",[]),/unavailable/);
    assert.deepEqual(await open(),[]);
    await cleanJob(); await cleanJob();
    const frames=[];
    const render=async (edit,edition=0)=>{
      const suffix=edition ? "-"+edition : "";
      const original=/\.(jpg|jpeg|heic|heif)$/.test(edit.raw) && !Object.keys(edit.direction).length;
      assert.equal(edit.result,edit.prefix+"result"+suffix+(original?".jpg":".heic"));
      assert.equal(edit.review,edit.prefix+"review"+suffix+".jpg");
      const sql=python(`
import worker,develop,sys,tempfile,json
from pathlib import Path
job=json.load(sys.stdin)
def db(sql):
    if sql.startswith('select'): return '[]'
    print(sql+';')
    return '1'
uploads=[]
phone=job['raw'].endswith(('.jpg','.jpeg','.heic','.heif'))
unchanged=phone and not job['direction']
def storage(job,path,method='GET',data=None):
    if method=='POST':
        if path==job['result'] and unchanged:
            assert data==(b'input' if job['raw'].endswith(('.jpg','.jpeg')) else b'full comparison')
        uploads.append(path)
    return b'input'
def render(folder,raw,name,settings,progress,full=False):
    assert not unchanged and (folder/raw).read_bytes()==b'input'
    if full:
        d=job['direction']
        assert settings==((1,5) if d.get('delegate') else (d.get('ev',0),d.get('vibrance',0)))
    (folder/name).write_bytes(b'synthetic output')
def ask(folder,pictures,prompt,*args):
    assert job['direction']['delegate'] in prompt
    if phone: assert pictures==['inspection.jpg']
    return dict(ev=1,vibrance=5)
worker.db,worker.storage,develop.render,develop.ask=db,storage,render,ask
worker.sandbox=develop.sandbox=lambda folder:[folder]
def convert(args,**kwargs):
    if args[-1]=='result.jpg':
        assert unchanged and '-auto-orient' in args and '-thumbnail' not in args
        assert 'heic:'+Path(job['raw']).name+'[0]' in args
        (args[0]/args[-1]).write_bytes(b'full comparison')
        return
    assert '-strip' in args
    (args[0]/args[-1]).write_bytes(b'synthetic preview')
worker.subprocess.run=convert
with tempfile.TemporaryDirectory() as tmp:
    assert worker.process(job,Path(tmp)) is None
    assert uploads==[job['result'],job['review']]
`,edit);
      for (const path of [edit.result,edit.review]) await worker(edit.ticket,insert,[path]);
      await db.exec(sql);
    };
    for(const parent of [left,right]) {
      id=parent;
      const result=await rpc(a,"status");
      assert.deepEqual(result.choices.map(c=>c.pick),parent===left?[0]:[0,1]);
      for(const choice of result.choices){
        id=parent;
        const child=await rpc(a,"keep",choice.pick);
        assert.equal(child.original_copy,false);
        id=choice.job;
        frames.push(id);
        // A client-side rejection before upload leaves no server evidence of the cause.
        const snapshot=async()=> (await diagnostics(a)).jobs.find(j=>j.frame===selected[frames.length-1].frame);
        const missing=await snapshot();
        assert.equal(missing.stage,'need_raw');
        assert.equal(missing.raw_received,null);
        assert.equal(missing.rendered,false);
        assert.equal(missing.codec,null);
        assert.equal((await snapshot()).row_marker,missing.row_marker);
        await put(a,child.raw.split(id+"/")[1]);
        // Already in storage but still need_raw until the worker claims it.
        assert.equal((await pendingUploads()).length,frames.length===3?0:1);
        assert.equal((await directory(a)).notifications.some(n=>n.id===notice.id),frames.length<3);
        let claimed=await claim();
        if(frames.length===1){
          await db.query("update photos.jobs set stage='failed',ticket=null,until_at=null where ticket=$1",[claimed.ticket]);
          const failed=await snapshot();
          assert.equal(failed.codec,'HEIC');
          assert.ok(failed.raw_received);
          const retry=await rpc(a,"action","retry");
          assert.equal(retry.raw,null);
          const queued=await snapshot();
          assert.equal(queued.stage,'need_raw');
          assert.equal(queued.codec,'HEIC');
          assert.notEqual(queued.row_marker,failed.row_marker);
          assert.equal(queued.raw_received,failed.raw_received);
          claimed=await claim();
          assert.equal(claimed.retry,false,"owner Retry differs from a lease reclaim");
          assert.equal(claimed.result,claimed.prefix+"result.heic");
        }
        assert.equal(claimed.owner,a);
        assert.equal(claimed.batch,card);
        assert.equal(claimed.frame,selected[frames.length-1].frame);
        assert.ok(claimed.directed_since>0 && claimed.large_batch===false);
        assert.ok(!JSON.stringify(claimed).includes("Include everyone"));
        await render(claimed);
        assert.equal((await rpc(a,"status")).stage,"developing");
        assert.deepEqual(await run(a,read),[]);
      }
    }
    const edits=await next();
    await handoff(edits);
    const trace=await diagnostics(a);
    assert.equal(trace.waiting,"edits_ready");
    assert.equal(trace.jobs.filter(j=>j.frame && j.raw_received && j.result_uploaded && j.rendered).length,3);
    for(const value of [a,card,left,frames[0],notice.id,"Include everyone","evening","/raw/"])
      assert.ok(!JSON.stringify(trace).includes(value));
    assert.deepEqual(await open(),["photo.edits.ready"]);
    await checkNote();
    assert.equal(await next(),undefined);
    assert.equal(await claim(),undefined);
    await assert.rejects(direct(edits,"reedit",[{frame:2}]),/unavailable/);
    await direct(edits,"reedit",[{frame:4,ev:0.3}]);
    await direct(edits,"reedit",[{ev:0.3,frame:4}]); // same canonical JSON, no duplicate export
    await assert.rejects(direct(edits,"reedit",[{frame:4,ev:0.4}]),/unavailable/);
    assert.deepEqual(await open(),[]);
    assert.equal(await next(),undefined);
    const revision=await claim();
    assert.equal(revision.prefix,a+"/"+frames[2]+"/");
    await render(revision,1);
    const final=await next();
    assert.equal(final.members.at(-1).result,revision.result);
    await handoff(final);
    await assert.rejects(direct(edits,"final",[]),/unavailable/);
    assert.deepEqual(await open(),["photo.edits.ready"]);
    const decisions=[{frame:3,decision:"save",score_tenths:92},{frame:4,decision:"review",score_tenths:84}];
    await db.query("update photos.batches set wake_on_completion=true where owner_id=$1 and id=$2",[a,card]);
    await db.exec("update muffly_push.devices set photo_ready=null");
    await direct(final,"final",decisions);
    assert.equal((await db.query("select photo_ready from muffly_push.devices")).rows[0].photo_ready,null);
    await direct(final,"final",decisions);
    await direct(edits,"reedit",[{frame:4,ev:0.3}]);
    await direct(before,"select",selected);
    assert.deepEqual(await uploadNotices(),[notice]);
    await db.query("delete from photos.upload_reminders where owner_id=$1",[a]);
    await assert.rejects(direct(final,"final",[]),/unavailable/);
    assert.equal((await db.query("select count(*)::int n from photos.commands where owner_id=$1 and batch_id=$2",[a,card])).rows[0].n,3);
    assert.deepEqual(await open(),[]);
    const reviews=async (user,owner=user)=>(await run(user,"select public.photo_reviews($1,$2) result",[owner,card]))[0].result;
    assert.deepEqual(await reviews(a,b),[]);
    assert.deepEqual(await reviews(b),[]);
    assert.deepEqual(await reviews(a),[{job:frames[2],batch:card,frame:4,choice:null,score:8.4,edition:1,status:"available",original_copy:false}]);
    id=frames[0]; assert.equal((await rpc(a,"status")).stage,"rejected");
    id=frames[1]; assert.equal((await rpc(a,"status")).verdict.decision,"save");
    await rpc(a,"action","saved");
    await cleanJob(); await cleanJob();
    id=frames[2];
    assert.equal((await rpc(a,"status")).result,revision.result);
    assert.deepEqual((await run(a,read)).map(r=>r.name).sort(),[revision.result,revision.review]);
    assert.deepEqual(await run(b,read),[]);
    await assert.rejects(rpc(a,"action","saved"),/match/);
    await assert.rejects(rpc(a,"action","verified"),/match/);
    const choose=async (user,owner,action)=>(await run(user,
      "select public.photo_choice($1,$2,$3) result",[owner,id,action]))[0].result;
    await assert.rejects(choose(b,b,"keep"),/unavailable/);
    await assert.rejects(choose(a,b,"keep"),/Account changed/);
    await assert.rejects(run(a,"select public.photo_choice($1,$2,'keep',$3)",[a,id,other]),/unavailable/);
    assert.equal(await choose(a,a,"dismiss"),"pending");
    assert.equal(await choose(a,a,"keep"),"pending","Offline Keep wins over an unconfirmed dismissal");
    assert.equal((await rpc(a,"action","available")).stage,"ready");
    assert.equal((await choose(a,a,"keep")),"pending");
    await assert.rejects(choose(a,a,"dismiss"),/already/);
    await assert.rejects(rpc(a,"action","dismissed"),/match/);
    assert.equal((await reviews(a))[0].status,"pending");
    assert.deepEqual(await open(),[],"caching or queuing is not a final receipt");
    const pendingSave=(await diagnostics(a)).jobs.find(j=>j.frame===4);
    assert.equal(pendingSave.stage,'ready');
    assert.ok(pendingSave.available_on_phone && pendingSave.result_uploaded);
    assert.equal(pendingSave.choice,'keep');
    assert.equal(pendingSave.confirmed,null);
    assert.equal(pendingSave.receipt,null);
    const pending=async user=>(await run(user,"select public.photo_pending($1) result",[[id]]))[0].result;
    assert.deepEqual(await pending(a),{[id]:"keep"});
    assert.deepEqual(await pending(b),{});
    const clean=await claim();
    assert.equal(clean.stage,"ready");
    await worker(clean.ticket,"delete from storage.objects");
    assert.equal((await run(a,read)).length,2);
    assert.equal((await rpc(a,"action","verified")).stage,"saved");
    assert.equal((await rpc(a,"action","verified")).stage,"saved");
    assert.equal(await choose(a,a,"keep"),"saved");
    assert.deepEqual((await db.query("select receipt from photos.jobs where batch_id=$1 and confirmed_at is not null order by frame",[card])).rows,
      [{receipt:"saved"},{receipt:"verified"}]);
    assert.equal((await reviews(a))[0].status,"saved");
    assert.deepEqual(await open(),["photo.receipts.complete"]);
    assert((await db.query("select completed_at from photos.batches where owner_id=$1 and id=$2",[a,card])).rows[0].completed_at);
    assert.deepEqual(await pending(a),{});
    await cleanJob();
    assert.equal(await claim(),undefined);
    // A consumed choice cannot be resurrected by another account or late save.
    await assert.rejects(choose(a,a,"dismiss"),/already/);

    // The user reconciles one interrupted auto-save and skips another.
    const recovery=randomUUID(),one=randomUUID(),two=randomUUID();
    await db.query("insert into photos.batches(owner_id,id,parts,phase,directed,wake_on_completion) values($1,$2,1,'ready',true,true)",[a,recovery]);
    for (const job of [one,two]) await db.query(`insert into photos.jobs(owner_id,id,batch_id,formats,stage,direction,verdict)
      values($1,$2,$3,'{dng}','ready','{}','{"decision":"save"}')`,[a,job,recovery]);
    id=one;
    assert.equal((await rpc(a,"action","verified")).stage,"saved");
    assert.equal((await rpc(a,"action","verified")).stage,"saved");
    id=two;
    assert.equal((await rpc(a,"action","cancelled")).stage,"cancelled");
    assert.equal((await rpc(a,"action","cancelled")).stage,"cancelled");
    assert.deepEqual((await db.query("select receipt,choice,stage from photos.jobs where batch_id=$1 and confirmed_at is not null order by receipt",[recovery])).rows,
      [{receipt:"skipped",choice:null,stage:"cancelled"},{receipt:"verified",choice:"keep",stage:"saved"}]);
    assert.equal((await db.query("select count(*)::int n from muffly_private.work where reference=$1 and kind='photo.receipts.complete'",[recovery])).rows[0].n,1);
    assert.ok((await db.query("select completed_at from photos.batches where id=$1",[recovery])).rows[0].completed_at);
    await cleanJob(); await cleanJob();

    await suite.test("phone stills keep exact supplied bytes unless Dot requests an edit",async()=>{
      id=randomUUID();
      const phone=randomUUID(), parent=id, stills=["heic","jpeg","heif","jpg"];
      await assert.rejects(rpc(a,"begin",["heic"]),/Expected/);
      await assert.rejects(rpc(a,"begin_batch",stills,phone,0,1),/Expected/);
      for(const bad of [["mov"],["../x.jpg"],["HEIC"],["arw","jpg"],Array(21).fill("jpg"),[]])
        await assert.rejects(rpc(a,"begin_directed",bad,phone,0,2));
      const part=()=>rpc(a,"begin_directed",stills,phone,0,2);
      assert.deepEqual((await part()).missing.sort(),[0,1,2,3]);
      await put(a,"preview/0.jpg");
      assert.deepEqual((await part()).missing.sort(),[1,2,3]);
      await assert.rejects(rpc(a,"begin_directed",["jpg"],phone,0,2),/changed/);
      for (const index of [1,2,3]) await put(a,"preview/"+index+".jpg");
      await assert.rejects(put(a,"raw/0.heic"),/row-level/);
      id=randomUUID();
      await assert.rejects(rpc(a,"begin_directed",["arw"],phone,1,2),/source changed/);
      await rpc(a,"begin_directed",["jpg"],phone,1,2);
      await put(a,"preview/0.jpg");
      const previews=await next();
      await handoff(previews);
      const picks=[{frame:1},{frame:2},{frame:3,ev:0.4},{frame:4,delegate:"Lift shadows"}];
      await direct(previews,"select",picks);
      await direct(previews,"select",picks);
      assert.equal((await rpc(a,"status")).stage,"rejected","the fifth original stays local");
      await cleanJob(); await cleanJob();
      id=parent;
      const choices=(await rpc(a,"status")).choices;
      assert.equal(choices.length,4);
      for (const choice of choices) {
        id=parent;
        const child=await rpc(a,"keep",choice.pick);
        id=choice.job;
        assert.equal(child.original_copy,choice.pick<2);
        const raw="raw/0."+stills[choice.pick];
        assert.equal(child.raw,a+"/"+id+"/"+raw);
        await assert.rejects(put(b,raw),/row-level/);
        await assert.rejects(put(a,"raw/0.dng"),/row-level/);
        await put(a,raw);
        assert.equal((await rpc(a,"status")).raw,null);
        await render(await claim());
      }
      const first=await next();
      await handoff(first);
      await direct(first,"reedit",[{frame:2,ev:0},{frame:3}]);
      for(let i=0;i<2;i++) await render(await claim(),1);
      const formatsAfterReedit=(await diagnostics(a,phone)).jobs.filter(j=>j.frame).map(j=>j.codec);
      assert.deepEqual(formatsAfterReedit,["JPEG","HEIC","JPEG","HEIC"]);
      const comparison=await next();
      await handoff(comparison);
      await direct(comparison,"final",[
        {frame:1,decision:"save",score_tenths:90},{frame:2,decision:"review",score_tenths:85},
        {frame:3,decision:"review",score_tenths:83}]);
      const review=async user=>(await run(user,"select public.photo_reviews($1,$2) r",[a,phone]))[0].r;
      assert.deepEqual(await review(b),[]);
      assert.deepEqual((await review(a)).map(r=>[r.frame,r.original_copy,r.edition]),[[2,false,1],[3,true,1]]);
      for(const {job,pick} of choices) {
        id=job;
        const result=await rpc(a,"status");
        await assert.rejects(rpc(b,"status"),/unavailable/);
        if(pick===3) { assert.equal(result.stage,"rejected"); continue; }
        assert.equal(result.original_copy,pick!==1);
        if(pick>0) {
          await rpc(a,"action","available");
          await assert.rejects(rpc(a,"action","saved"),/match/);
          await run(a,"select public.photo_choice($1,$2,'keep',$3)",[a,id,phone]);
        }
        assert.equal((await rpc(a,"action","saved")).stage,"saved");
        assert.equal((await rpc(a,"action","saved")).stage,"saved");
      }
      assert.equal((await db.query("select count(*)::int n from photos.jobs where owner_id=$1 and batch_id=$2 and receipt='saved'",[a,phone])).rows[0].n,3);
      for(let i=0;i<4;i++) await cleanJob();
    });

    await suite.test("cancelled legacy jobs clean orphan RAW variants only under their own prefix",async()=>{
      id=randomUUID();
      await rpc(a,"begin",["arw"]);
      const old=a+"/"+id+"/raw/unused.dng", other=b+"/"+id+"/raw/unused.dng";
      await db.query(insert,[old]);
      await db.query(insert,[other]);
      await rpc(a,"action","cancelled");
      await cleanJob();
      assert.deepEqual((await db.query("delete from storage.objects where name=$1 returning name",[other])).rows,[{name:other}]);
    });

    await suite.test("only sealed selected originals enter the queue, resume and retain their codec",async()=>{
      const batch=randomUUID(), chunk=32*1024**2, size=50*1024**2+1;
      const digest=(...buffers)=>buffers.reduce((hash,data)=>hash.update(data),createHash("sha256")).digest("hex");
      const buffers=[Buffer.alloc(chunk,1),Buffer.alloc(size-chunk,2)];
      const sha=digest(...buffers), parts=buffers.map(data=>digest(data));
      const reserve=async(user=a,owner=user,n=size,hash=sha,hashes=parts,execute=run)=>
        (await execute(user,"select public.photo_raw_parts($1,$2,$3,$4,$5) m",[owner,id,n,hash,hashes]))[0].m;
      await begin(randomUUID(),batch,0,1);
      await assert.rejects(reserve(),/unavailable/);
      const catalog=await next();
      await handoff(catalog);
      await direct(catalog,"select",[{frame:1},{frame:2}]);
      const children=(await rpc(a,"status")).choices;
      await cleanJob();
      id=children[0].job;
      const raw=(await rpc(a,"status")).raw;
      const part=(i,n,user=a)=>run(user,"insert into storage.objects(bucket_id,name,metadata) values ('photos',$1,jsonb_build_object('size',$2::int))",[raw+".part"+i,n]);
      const waiting=async()=>(await run(a,"select public.photo_edit_queue($1) q",[[id]]))[0].q[id];
      const left=async()=>(await db.query("select photos.missing_originals($1,$2) n",[a,batch])).rows[0].n;
      await assert.rejects(part(0,chunk),/row-level/);
      await assert.rejects(reserve(b),/unavailable/);
      await assert.rejects(reserve(b,a),/Account changed/);
      for(const args of [[size-1],[4*chunk+1,sha,[sha,sha,sha,sha]],[size,"bad"],[size,sha,[sha]],[size,sha,[sha,null]]])
        await assert.rejects(reserve(a,a,...args),/Invalid/);
      assert.deepEqual(await reserve(),[0,1]);
      await assert.rejects(reserve(a,a,size,sha,parts.slice().reverse()),/changed/);
      await assert.rejects(run(a,insert,[raw]),/row-level/);
      for (const suffix of [2, "00", "0/x", "-1", "1.jpg"]) {
        await assert.rejects(part(suffix,1),/row-level/);
      }
      await assert.rejects(part(0,chunk+1),/row-level/);
      await assert.rejects(part(0,chunk,b),/row-level/);
      await part(1,size-chunk);
      await assert.rejects(part(1,size-chunk),/duplicate key/);
      assert.deepEqual(await reserve(),[0]);
      assert.equal((await rpc(a,"status")).raw,raw);
      assert.equal(await waiting(),"waiting");
      assert.equal(await left(),2);
      assert.equal(await claim(),undefined);
      await part(0,chunk);
      assert.equal(await claim(),undefined);
      await assert.rejects(db.transaction(async tx=>{
        const exec=async(_,q,v)=>(await tx.query(q,v)).rows;
        await tx.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({
          sub:a,session_id:a,role:"authenticated",aud:"authenticated",is_anonymous:false
        })]);
        assert.deepEqual(await reserve(a,a,size,sha,parts,exec),[]);
        throw Error("rolled back");
      }),/rolled back/);
      assert.equal(await claim(),undefined);
      assert.deepEqual(await reserve(),[]);
      assert.equal((await rpc(a,"status")).raw,null);
      assert.equal(await waiting(),"queued");
      assert.equal(await left(),1);
      await assert.rejects(part(0,chunk),/row-level/);
      const edit=await claim();
      assert.equal(edit.result,edit.prefix+"result.heic");
      assert.deepEqual(await reserve(),[],"lost seal response after claim");
      assert.deepEqual((await worker(edit.ticket,read)).map(x=>x.name).sort(),[raw+".part0",raw+".part1"]);
      assert.deepEqual(await run(b,read),[]);
      const access="select public.photo_worker_access($1,'read') ok";
      for (const name of [raw,raw+".part00",raw+".part2",raw+".part0/x",raw.replace(a,b)])
        assert.equal((await worker(edit.ticket,access,[name]))[0].ok,false);
      await assert.rejects(worker(edit.ticket,insert,[raw+".part0"]),/row-level/);
      const trace=(await diagnostics(a,batch)).jobs.find(j=>j.frame===1);
      assert.equal(trace.expected_parts,2);
      assert.equal(trace.received_parts,2);
      assert.ok(trace.raw_received && !JSON.stringify(trace).includes(sha));
      python("import runpy; runpy.run_path('../tests/photo-parts.py')",edit);
      await db.query("update photos.jobs set stage='failed',ticket=null,until_at=null where ticket=$1",[edit.ticket]);
      assert.equal((await rpc(a,"action","retry")).raw,null);
      const retry=await claim();
      assert.equal(retry.result,edit.result);
      assert.deepEqual(retry.raw_manifest,edit.raw_manifest);
      assert.deepEqual(await worker(edit.ticket,read),[]);
      await db.query(insert,[raw+".part3"]);
      await db.query(insert,[raw+".legacy"]);
      assert.equal((await worker(retry.ticket,read)).length,2,"renderer cannot read undeclared orphans");
      await rpc(a,"action","cancelled");
      assert.deepEqual(await worker(retry.ticket,read),[]);
      await cleanJob();
      id=children[1].job;
      const second=(await rpc(a,"status")).raw;
      assert.deepEqual(await reserve(a,a,4*chunk,sha,[sha,sha,sha,sha]),[0,1,2,3]);
      await run(a,"insert into storage.objects(bucket_id,name,metadata) values ('photos',$1,'{\"size\":3}')",[second+".part0"]);
      await assert.rejects(reserve(a,a,4*chunk,sha,[sha,sha,sha,sha]),/length/);
      assert.equal(await claim(),undefined);
      await rpc(a,"action","cancelled");
      await cleanJob();
      assert.equal((await db.query("select count(*)::int n from storage.objects where name like '%.part%'")).rows[0].n,0);
      const done=await next();
      await handoff(done);
      assert.equal((await diagnostics(a,batch)).phase,"ready");
    });

    // Skipping the final live part during a handoff closes even the work record.
    const skipped=randomUUID();
    await begin(randomUUID(),skipped,0,1);
    const cancel=await next();
    await handoff(cancel);
    assert.equal((await rpc(a,"action","cancelled")).stage,"cancelled");
    assert.equal((await db.query("select count(*)::int n from muffly_private.work where reference=$1 and resolved_at is null",[skipped])).rows[0].n,0);
    await assert.rejects(direct(cancel,"select",[{frame:1}]),/unavailable/);
    assert.equal(await next(),undefined);
  });
  await t.test("one immutable private note per owner and batch, including phone stills and old RPC clients",async()=>{
    const batch=randomUUID(), note="Only the top 3.\nAvoid repeats.";
    for(const [actor,focus] of [[a,note],[b,null]]) {
      id=randomUUID();
      const begin=(...extra)=>rpc(actor,"begin_with_policy",["heic"],batch,0,2,90,...extra);
      await assert.rejects(begin("A".repeat(2001)),/too long/);
      if (focus) await begin(focus);
      else await begin();
      await begin(focus??"  \n");
      await assert.rejects(begin("different note"),/note differs/);
      if(focus) await assert.rejects(begin(),/note differs/);
      id=randomUUID();
      await assert.rejects(rpc(actor,"begin_with_policy",["jpg"],batch,1,2,90,"replacement"),/note differs/);
      await rpc(actor,"begin_with_policy",["jpg"],batch,1,2,90,focus);
      assert.equal((await db.query("select focus_note from photos.batches where owner_id=$1 and id=$2",[actor,batch])).rows[0].focus_note,focus);
    }
  });

  await t.test("a frozen save policy limits Dot's picks before delivery and survives retries",async()=>{
    const old=randomUUID(),current=randomUUID();
    await db.query("insert into photos.batches(owner_id,id,parts,directed,auto_save_tenths) values($1,$2,1,true,null)",[a,old]);
    for (const key of [old,current]) {
      id=randomUUID();
      await rpc(a,"begin_directed",["dng"],key,0,1);
      await assert.rejects(rpc(a,"begin_with_policy",["dng"],key,0,1,0),/policy changed/);
      assert.equal((await db.query("select auto_save_tenths k from photos.batches where owner_id=$1 and id=$2",[a,key])).rows[0].k,
        key===old?null:90);
    }
    const batch=randomUUID();
    for (const [owner,cutoff] of [[a,90],[b,0]]) {
      const previews=randomUUID(), edits=randomUUID();
      const begin=limit=>rpc(owner,"begin_with_policy",["arw","arw","arw"],batch,0,3,limit);
      id=randomUUID();
      for (const value of [null,-1,9,101]) await assert.rejects(begin(value),/Invalid save policy/);
      assert.equal((await begin(cutoff)).directed,true);
      await begin(cutoff);
      await assert.rejects(begin(92),/policy changed/);
      for (const part of [1,2]) {
        id=randomUUID();
        await rpc(owner,"begin_with_policy",["dng","dng"],batch,part,3,cutoff);
      }
      const stage=sql=>db.query(sql+" where owner_id=$1 and batch_id=$2",[owner,batch]);
      const direct=(catalog,action,picks)=>db.query("select photos.direct($1,$2,$3,$4,$5)",
        [owner,batch,catalog,action,JSON.stringify(picks)]);
      await stage("update photos.jobs set stage='selecting'");
      await db.query("update photos.batches set preview_set=$3,waiting='previews_ready' where owner_id=$1 and id=$2",
        [owner,batch,previews]);
      await direct(previews,"select",[1,2,3,4,5,6,7].map(frame=>({frame})));
      assert.deepEqual((await db.query("select id from muffly_private.notifications where originals_batch=$1",[batch])).rows,[]);
      await db.query("update photos.jobs set stage='developing',rendered=true where owner_id=$1 and batch_id=$2 and source_job is not null",
        [owner,batch]);
      await db.query("update photos.batches set edit_set=$3,waiting='edits_ready' where owner_id=$1 and id=$2",
        [owner,batch,edits]);
      const picks=[91,95,95,90,100,89].map((score_tenths,i)=>({frame:i+1,score_tenths,decision:i===4?"review":"save"}));
      await direct(edits,"final",picks);
      const status=async()=>(await db.query("select id,stage,receipt,verdict from photos.jobs where owner_id=$1 and batch_id=$2 and frame is not null order by frame",
        [owner,batch])).rows;
      const jobs=await status();
      assert.deepEqual(jobs.filter(j=>j.verdict?.decision==="save").map(j=>jobs.indexOf(j)+1),cutoff?[2,4]:[]);
      assert.deepEqual(jobs.slice(0,6).map(j=>j.verdict.score_tenths),picks.map(p=>p.score_tenths));
      assert.equal(jobs[6].stage,"rejected");
      id=jobs[0].id;
      await rpc(owner,"action","available");
      await assert.rejects(rpc(owner,"action","saved"),/does not match/);
      await run(owner,"select public.photo_choice($1,$2,'keep',$3)",[owner,id,batch]);
      await rpc(owner,"action","saved");
      await direct(edits,"final",picks);
      assert.equal((await status())[0].receipt,"saved");
      await assert.rejects(direct(edits,"final",[]),/unavailable/);
    }
  });

  await t.test("GPU eligibility counts only outstanding exports in the same directed batch",async()=>{
    const batch=randomUUID();
    await db.exec("update photos.jobs set until_at=now()+interval '1 hour'");
    for(const owner of [a,b]){
      await db.query("insert into photos.batches(owner_id,id,parts,directed,phase) values($1,$2,1,true,'edits')",[owner,batch]);
      await db.query(`insert into photos.jobs(owner_id,id,batch_id,stage,formats,direction,pick)
        select $1,gen_random_uuid(),$2,'need_raw',array['dng'],'{}',0 from generate_series(1,11)`,[owner,batch]);
    }
    const upload=async()=>{
      const key=(await db.query("select photos.raw_path(j) as path from photos.jobs j where batch_id=$1 and owner_id=$2 and stage='need_raw' and formats[1]='dng' limit 1",[batch,a])).rows[0].path;
      await db.query(insert,[key]);
      return claim();
    };
    assert.equal((await upload()).large_batch,false);
    await db.query("insert into photos.jobs(owner_id,id,batch_id,stage,formats,direction,pick) values ($1,$2,$3,'need_raw',array['dng'],'{}',0)",[a,randomUUID(),batch]);
    assert.equal((await upload()).large_batch,true);
    await db.query("update photos.jobs set rendered=true where batch_id=$1 and stage='developing'",[batch]);
    assert.equal((await upload()).large_batch,false);
  });

  await t.test("video storyboards wake Dot once, accept trims and never reopen after close", async () => {
    const batch=randomUUID(), other=randomUUID();
    const submit=async(user,owner,key,clips=null,close=false)=>(await run(user,
      "select public.video_review($1,$2,$3,$4) as state",[owner,key,clips && JSON.stringify(clips),close]))[0].state;
    const suggest=(user,notes)=>db.query("select muffly_private.video_suggest($1,$2,$3)",[user,batch,JSON.stringify(notes)]);
    const clips=[1,2].map(clip=>({clip,duration_ms:6100,width:1920,height:1080,codec:"H.264",fps:30,
      samples_ms:[500,2000,4200],jpeg:"/9j/AAAA"}));
    const notes=[{clip:2,start_ms:290,end_ms:4500,note:"Camera settles here"}];
    const waiting=async()=>Number((await db.query(
      "select count(*) n from muffly_private.work where owner_id=$1 and kind='video.previews.ready' and reference=$2 and resolved_at is null",
      [a,batch])).rows[0].n);
    await assert.rejects(submit(b,a,batch,clips));
    await assert.rejects(submit(a,a,batch,[{...clips[0],samples_ms:[-1]}]));
    await assert.rejects(submit(a,a,batch,[{...clips[0],path:"not allowed"}]));
    await assert.rejects(submit(a,a,batch,[{...clips[0],jpeg:"/9j/"+"x".repeat(200000)}]));
    assert.equal((await submit(a,a,batch,clips)).stage,"waiting");
    assert.equal((await submit(a,a,batch,clips)).stage,"waiting");
    assert.equal((await submit(b,b,batch)).stage,"new");
    assert.equal((await submit(a,a,other)).stage,"new");
    await assert.rejects(submit(a,a,batch,clips.slice(0,1)));
    await assert.rejects(run(a,"select * from muffly_private.video_reviews",[]));
    await assert.rejects(run(a,"select muffly_private.video_suggest($1,$2,$3)",[a,batch,JSON.stringify(notes)]));
    await assert.rejects(suggest(b,notes));
    for(const bad of [{clip:3},{start_ms:-1},{end_ms:6200},{end_ms:290},{clip:"2"},{note:""}])
      await assert.rejects(suggest(a,[{...notes[0],...bad}]));
    await assert.rejects(suggest(a,[notes[0],notes[0]]));
    assert.equal(await waiting(),1);
    await suggest(a,notes);
    await suggest(a,notes);
    assert.equal(await waiting(),0);
    assert.deepEqual(await submit(a,a,batch,clips),{stage:"ready",suggestions:notes});
    assert.equal((await db.query("select clips from muffly_private.video_reviews where batch=$1",[batch])).rows[0].clips,null);
    assert.equal((await submit(a,a,batch,null,true)).stage,"closed");
    assert.equal((await submit(a,a,batch,clips)).stage,"closed");
    assert.equal((await submit(a,a,other,null,true)).stage,"closed");
    assert.equal((await submit(a,a,other,clips)).stage,"closed");
    await assert.rejects(suggest(a,notes));
    assert.equal(await waiting(),0);
  });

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
    if sql == worker.BATCH: return ''
    if sql == worker.CLAIM:
        assert len(active) < worker.MAX_JOBS
        ticket = next(jobs,None)
        if not ticket: return ''
        active.add(ticket)
        return json.dumps(dict(ticket=ticket,prefix=ticket+'/',count=4,ranked=True,
            stage='developing' if ticket in ('c','d') else 'selecting',raw=ticket+'/0.dng',result=ticket+'/result.heic'))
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
        assert '--hq' in cmd and cmd[4].endswith('.jpg')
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

def full(folder,source,target,sandbox,*,progress):
    assert develop.render_slot.locked() and target.name=='result.heic'
    ticket=(folder/source).read_text()[0]
    renders.append(ticket)
    target.write_text(ticket*256)
develop.render_heic = full
worker.db, worker.storage = db, storage
develop.sandbox, develop.subprocess.run, develop.ask = lambda folder: [str(folder)], run, ask
logs = io.StringIO()
with contextlib.redirect_stdout(logs):
    worker.drain()
events = [json.loads(line[6:]) for line in logs.getvalue().splitlines()]
assert len({e['attempt'] for e in events})==6
assert sum(e['phase']=='darktable_export' for e in events)==2
assert sum(e['phase']=='result_upload' and e['bytes']==256 for e in events)==2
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
    if sql == worker.BATCH: return ''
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

// The CLI sees one ordered catalog, with the same frame numbers in both passes.
test("batch catalog accepts sparse picks, rejects out-of-scope frames and keeps the other card private", () => {
  execFileSync("python3",["-B","-c",`
import editorial as e, develop, json, tempfile, os, time
from pathlib import Path
from uuid import uuid4
a,b,batch,lease=[str(uuid4()) for _ in range(4)]
parts=[dict(count=2,frame=None,prefix='first/',ticket='x'),
       dict(count=2,frame=None,prefix='skipped/',ticket=None),
       dict(count=2,frame=None,prefix='next/',ticket='z')]
job=dict(owner=a,batch=batch,ticket=lease,phase='previews',members=parts)
assert [n for n,m,path in e.frames(job)]==[1,2,5,6]
def fake_catalog(folder,entries,storage):
    assert [n for n,m,path in entries]==[1,2,5,6]
    (folder/'sheet-0001.jpg').write_bytes(b'synthetic')
    return ['sheet-0001.jpg']
e.catalog=fake_catalog
def ask(folder,pictures,prompt,schema,whole):
    assert whole and pictures==['sheet-0001.jpg'] and set(schema)=={'frames'}
    return dict(frames=[1,5,6])
develop.ask=ask
queries=[]
with tempfile.TemporaryDirectory() as tmp:
    root=Path(tmp)
    e.CATALOGS=root/'catalogs'
    assert e.process(job,root,None,lambda sql:queries.append(sql) or 't') is None
    assert json.loads(queries[0].split("'")[3])==[dict(frame=n) for n in [1,5,6]]
    assert not e.directory(b,batch).exists()
    stored=next(e.directory(a,batch).glob("*.jpg"))
    os.utime(stored,(time.time()-e.WEEK-10,)*2)
    e.expire()
    assert not stored.exists()
# Keep one of two similar smiles across parts, plus a distinct expression.
develop.ask=lambda *_:dict(keepers=[dict(frame=5,score=8.7)],alternatives=[dict(frame=6,score=8.3)])
assert e.choose(None,[],[1,5,6],True)==[dict(frame=5,decision='save',score_tenths=87),
                                     dict(frame=6,decision='review',score_tenths=83)]
for invalid in [dict(frames=[1,1]),dict(frames=[3]),dict(frames=[True]),dict(frames=[0])]:
    develop.ask=lambda *_:invalid
    try: e.choose(None,[],[1,2,5,6],False)
    except ValueError: continue
    raise AssertionError(invalid)
for invalid in [dict(frame=1,score=8.25),dict(frame=1,score=False),dict(frame=17,score=5)]:
    develop.ask=lambda *_:dict(keepers=[invalid],alternatives=[])
    try: e.choose(None,[],[1,5,6],True)
    except ValueError: continue
    raise AssertionError(invalid)
`],{cwd:new URL("../photos/",import.meta.url)});
});

test("GPU leases are owner-bound, prepaid and cleaned up across retries, cancellation and restart",()=>{
  execFileSync("python3",["-B","-c", "import runpy;runpy.run_path('../tests/photo-gpu.py')"],
    {cwd:new URL("../photos/",import.meta.url)});
});

test("HEIC worker reports fixed export failure codes without exposing subprocess data",()=>{
  execFileSync("python3",["-B","-c", "import runpy;runpy.run_path('../tests/photo-export.py')"],
    {cwd:new URL("../photos/",import.meta.url)});
});
