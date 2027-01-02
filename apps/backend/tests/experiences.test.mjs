import { strict as assert } from "node:assert";
import { randomUUID } from "node:crypto";
import test from "node:test";
import { PGlite } from "@electric-sql/pglite";
import { bootstrap } from "../../web/tests/paired-habit-browser.mjs";

async function fixture(t) {
  const db = new PGlite();
  t.after(() => db.close());
  await bootstrap(db);
  const a = randomUUID(), b = randomUUID();
  await db.exec(`
    create table auth.sessions(id uuid primary key,user_id uuid,oauth_client_id uuid,not_after timestamptz);
    create table auth.oauth_clients(id uuid, deleted_at timestamptz,redirect_uris text,registration_type text,
      client_type text,token_endpoint_auth_method text);
    create table auth.oauth_consents(id uuid default gen_random_uuid(),user_id uuid,client_id uuid,revoked_at timestamptz);`);
  await db.query("insert into auth.users(id) values ($1),($2)", [a,b]);
  await db.query("insert into auth.sessions(id,user_id) values ($1,$1),($2,$2)", [a,b]);
  const sql = async (statement, ...args) => (await db.query(statement,args)).rows;
  const asUser = async (owner,statement,args=[],claims={}) => db.transaction(async tx => {
    await tx.exec("set local role authenticated");
    await tx.query("select set_config('request.jwt.claims',$1,true),set_config('request.jwt.claim.sub',$2,true)",
      [JSON.stringify({sub:owner,session_id:owner,aud:"authenticated",role:"authenticated",is_anonymous:false,...claims}),owner]);
    return (await tx.query(statement,args)).rows;
  });
  const rpc = async (owner,fn,...args) => (await asUser(owner,
    `select public.muffly_${fn}(${[owner,...args].map((_,i)=>"$"+(i+1))}) v`,[owner,...args]))[0].v;
  return {a,b,sql,asUser,rpc};
}

test("replaceable Home, durable work, account isolation, notification timing and stable tools", async t => {
  const {a,b,sql,asUser,rpc} = await fixture(t);
  const base = await rpc(a,"shell");
  assert.equal(base.home,null);
  assert.equal(base.apps.filter(app=>app.builtin).length,7);
  const id = "exercise-" + randomUUID();
  await sql(`insert into muffly_private.apps(owner_id,id,title,position,html,home,capabilities,wake_on) values
    ($1,$2,'Unseen',0,'<form></form>',true,'{tasks.read}','{completed}'),
    ($1,'tasks','List',-1,null,false,'{}','{}')`,a,id);
  const shell = await rpc(a,"shell");
  assert.equal(shell.home,id);
  assert.deepEqual(shell.apps.slice(0,2).map(x=>x.title),["List","Unseen"]);
  assert.equal(shell.apps[1].html,undefined);
  assert.deepEqual(await rpc(b,"shell"),base);
  assert.equal(await rpc(b,"screen",id),null);
  const {revision} = await rpc(a,"screen",id);
  const request = randomUUID();
  const save = (patch,op=request,rev=revision) => rpc(a,"save",id,rev,patch,op);
  assert.deepEqual(await save({scratch:"start"}),{scratch:"start"});
  const state = {scratch:"revised",answers:[1,2]};
  await save(state,randomUUID());
  assert.deepEqual(await save({scratch:"start"}),state);
  await assert.rejects(save({scratch:"overwrite"}),{code:"PT409"});
  await assert.rejects(rpc(b,"save",id,revision,state,request),{code:"PT409"});
  await assert.rejects(asUser(b,"select public.muffly_shell($1)",[a]),{code:"42501"});
  for (const claims of [{client_id:randomUUID()},{session_id:b},{is_anonymous:true}])
    await assert.rejects(asUser(a,"select public.muffly_shell($1)",[a],claims),{code:"42501"});
  for (const table of ["apps","work","outcomes","notifications","state","deliveries","listeners"])
    await assert.rejects(asUser(a,"select * from muffly_private."+table),{code:"42501"});
  const outcome = (kind,op=randomUUID()) => rpc(a,"outcome",id,revision,kind,{answer:"test"},op);
  await outcome("deferred"); await outcome("unhelpful");
  assert.equal((await sql("select * from muffly_private.work")).length,0);
  const op = randomUUID();
  assert.equal(await outcome("completed",op),op);
  assert.equal(await outcome("completed",op),op);
  await assert.rejects(outcome("unhelpful",op),{code:"PT409"});
  assert.deepEqual(await sql("select kind,reference from muffly_private.work"),[{kind:"experience.outcome",reference:op}]);
  await sql("update muffly_private.apps set badge=2 where id=$1",id);
  assert.equal((await rpc(a,"shell")).apps[1].badge,2);
  assert.equal((await rpc(a,"screen",id)).revision,revision);
  await sql("update muffly_private.apps set html='<article></article>',title='Replacement',capabilities='{}' where owner_id=$1 and id=$2",a,id);
  assert.notEqual((await rpc(a,"screen",id)).revision,revision);
  assert.deepEqual((await rpc(a,"screen",id)).state,state);
  await assert.rejects(save({old:"frame"},randomUUID()),{code:"PT409"});
  await assert.rejects(outcome("deferred"),{code:"PT409"});
  assert.equal(await outcome("completed",op),op,"same receipt after replacement");
  await assert.rejects(outcome("deferred",op),{code:"PT409"});
  assert.deepEqual(await save({scratch:"start"}),{scratch:"start"},"no access to replacement state");
  await sql("update muffly_private.apps set replaces='tasks', position=null where id=$1",id);
  const overridden = (await rpc(a,"shell")).apps;
  assert.equal(overridden[0].id,id);
  assert(!overridden.some(x=>x.id==="tasks"));
  assert.equal(overridden.length,base.apps.length);
  const notes = await sql(`insert into muffly_private.notifications(owner_id,title,at,target,alert)
    values ($1,'Now',now(),$2,true), ($1,'Later',now()+interval '1 day',$2,false),
      ($1,'Future',now()+interval '10 days',null,true) returning id`,a,id);
  await rpc(b,"read",notes[0].id);
  await rpc(a,"read",notes[1].id);
  assert.deepEqual((await rpc(a,"shell")).notifications.map(n=>n.title),["Now","Later"]);
  assert.deepEqual((await rpc(b,"shell")).notifications,[]);
  await rpc(a,"read",notes[0].id);
  assert.equal((await rpc(a,"shell")).notifications.length,1);
  await sql("delete from muffly_private.apps where owner_id=$1",a);
  assert.deepEqual((await rpc(a,"shell")).apps,base.apps);
  assert.equal(await rpc(a,"screen",id),null);
  assert.equal(await outcome("completed",op),op,"same receipt after unregister");
  await assert.rejects(outcome("completed"),{code:"PT409"});
  assert.equal((await sql("select * from muffly_private.outcomes where id=$1",op)).length,1);
  assert.deepEqual((await sql("select value from muffly_private.state where owner_id=$1",a))[0].value,state);
  assert.equal((await sql("select * from muffly_private.work where resolved_at is null")).length,1);
});

test("operator replies bind the exact event to its owner's live state, including lost replies", async t => {
  const {a,b,sql,asUser,rpc} = await fixture(t);
  const first=randomUUID(), second=randomUUID();
  for (const owner of [a,b]) {
    await sql(`insert into muffly_private.apps(owner_id,id,title,html,wake_on)
      values($1,'example','Example','<main></main>','{note}')`,owner);
    const {revision} = await rpc(owner,"screen","example");
    await rpc(owner,"outcome","example",revision,"note",{text:owner===a?"first":"private"},first);
    if (owner===a) await rpc(owner,"outcome","example",revision,"note",{text:"second"},second);
  }
  await sql("select muffly_private.wake($1,'photo.edits.ready',$2)",a,first);
  const work = async (owner,ref,kind="experience.outcome") => (await sql(
    "select id from muffly_private.work where owner_id=$1 and reference=$2 and kind=$3",owner,ref,kind))[0].id;
  const one=await work(a,first), two=await work(a,second), other=await work(b,first);
  const photo=await work(a,first,"photo.edits.ready");
  const read = async (owner,id) => (await sql("select muffly_private.read_outcome($1,$2) v",owner,id))[0].v;
  const reply = async (owner,id,patch) => (await sql("select muffly_private.reply($1,$2,$3) v",owner,id,JSON.stringify(patch)))[0].v;
  assert.deepEqual(await read(a,one),{app:"example",kind:"note",detail:{text:"first"},reference:first,
    resolved_at:null,reply:null});
  for (const id of [other,photo,first]) {
    assert.equal(await read(a,id),null);
    await assert.rejects(reply(a,id,{feedback:"wrong"}),{code:"PT409"});
  }
  await assert.rejects(asUser(a,"select muffly_private.read_outcome($1,$2)",[a,one]),{code:"42501"});
  await assert.rejects(asUser(a,"select muffly_private.reply($1,$2,'{}')",[a,one]),{code:"42501"});
  await assert.rejects(reply(a,one,[]),{code:"22023"});
  await assert.rejects(reply(a,one,{feedback:"x".repeat(1048576)}),{code:"23514"});
  assert.equal((await read(a,one)).resolved_at,null,"failed state write rolls back resolution");
  const {revision}=await rpc(a,"screen","example");
  await rpc(a,"save","example",revision,{draft:"typed since read"},randomUUID());
  assert.equal(await reply(a,one,{feedback:"first reply"}),true);
  const receipt=await read(a,one);
  assert.ok(receipt.resolved_at);
  assert.deepEqual(receipt.reply,{feedback:"first reply"});
  assert.equal((await read(a,two)).resolved_at,null);
  assert.equal((await read(b,other)).resolved_at,null);
  assert.deepEqual((await rpc(b,"screen","example")).state,{});
  assert.equal((await sql("select resolved_at from muffly_private.work where id=$1",photo))[0].resolved_at,null);
  await sql("update muffly_private.apps set html='<p>Revised</p>' where owner_id=$1",a);
  assert.equal(await reply(a,two,{feedback:"later reply"}),true);
  assert.equal(await reply(a,one,{feedback:"first reply"}),false);
  await assert.rejects(reply(a,one,{feedback:"conflicting retry"}),{code:"PT409"});
  assert.deepEqual((await rpc(a,"screen","example")).state,{draft:"typed since read",feedback:"later reply"});
  assert.equal(await reply(b,other,{feedback:"no prior state"}),true);
  assert.deepEqual((await rpc(b,"screen","example")).state,{feedback:"no prior state"});
});

test("missed work, interrupted claims, reconnect, duplicate stages, revoked connections and completed work", async t => {
  const {a,b,sql,asUser} = await fixture(t);
  const client=randomUUID(),session=randomUUID(),batch=randomUUID();
  await sql("insert into neckardt_mcp.clients(client_id,display_name,callback_url,subscriptions) values ($1,'test','https://test.invalid/ok',true)",client);
  await sql("insert into auth.oauth_clients values ($1,null,'https://test.invalid/ok','manual','public','none')",client);
  await sql("insert into auth.sessions(id,user_id,oauth_client_id) values ($1,$2,$3)",session,a,client);
  await sql("insert into auth.oauth_consents(user_id,client_id) values ($1,$2)",a,client);
  const notify=async(action,payload)=>(await sql("select public.muffly_notify($1,$2) v",action,payload))[0].v;
  const listener={owner_id:a,client_id:client,session_id:session,id:"fixture",url:"https://test.invalid/hook",
    secret:"synthetic",expires_at:new Date(Date.now()+3600000).toISOString()};
  await assert.rejects(notify("subscribe",{...listener,owner_id:b}),/Inactive/);
  await assert.rejects(asUser(a,"select public.muffly_notify('subscribe','{}')"),{code:"42501"});
  const stage = (fn,kind,owner=a)=>sql(`select muffly_private.${fn}($1,$2,$3)`,owner,kind,batch);
  const preview = "photo.previews.ready", edits = "photo.edits.ready";
  const attempts = async ()=>(await sql("select body from net.requests")).map(({body})=>({delivery_id:body.work_delivery_id}));
  await stage("wake",preview); await stage("wake",preview); await stage("wake",preview,b);
  assert.equal((await attempts()).length,0);
  await notify("subscribe",listener);
  assert.equal((await attempts()).length,1);
  const [ticket]=await attempts();
  const offered = await notify("claim",ticket);
  assert.equal(offered.kind,preview);
  assert.equal(offered.reference,batch);
  assert.equal(await notify("claim",ticket),null);
  await notify("ack",{...ticket,http_status:null});
  await sql("update muffly_private.deliveries set retry_after=now()");
  await sql("select muffly_private.dispatch()");
  const retry=(await attempts())[1];
  assert.notEqual(ticket.delivery_id,retry.delivery_id);
  assert.equal((await notify("claim",retry)).work_id,offered.work_id);
  await notify("ack",{...ticket,http_status:204}); // stale success
  await notify("subscribe",listener);
  assert.equal((await attempts()).length,2,"no duplicate on active renewal");
  listener.url="https://test.invalid/other";
  await notify("subscribe",listener);
  const last=(await attempts())[2];
  assert.equal((await notify("claim",last)).work_id,offered.work_id);
  await notify("ack",{...last,http_status:204});
  await notify("subscribe",listener);
  assert.equal((await attempts()).length,3);
  listener.url="https://test.invalid/reconnected";
  await notify("subscribe",listener);
  const reconnected=(await attempts())[3];
  const resumed=await notify("claim",reconnected);
  assert.equal(resumed.work_id,offered.work_id);
  assert.equal(resumed.url,listener.url);
  await notify("ack",{...reconnected,http_status:204});
  listener.session_id=randomUUID();
  await sql("insert into auth.sessions(id,user_id,oauth_client_id) values ($1,$2,$3)",listener.session_id,a,client);
  await notify("subscribe",listener);
  const newSession=(await attempts())[4];
  assert.equal((await notify("claim",newSession)).work_id,offered.work_id,"accepted but unresolved");
  await stage("resolve",preview);
  await stage("wake",edits);
  const pending=(await attempts())[5];
  await stage("resolve",edits);
  assert.equal(await notify("claim",pending),null);
  await sql("update muffly_private.listeners set expires_at=now()");
  await stage("wake",edits);
  assert.equal((await attempts()).length,6);
  await notify("subscribe",listener);
  assert.equal((await attempts()).length,7);
  await sql("update auth.oauth_consents set revoked_at=now()");
  assert.equal(await notify("claim",(await attempts())[6]),null);
  await assert.rejects(notify("subscribe",listener),/Inactive/);
  await notify("unsubscribe",listener);
  assert.equal((await sql("select * from muffly_private.listeners")).length,0);
  assert.equal((await sql("select * from muffly_private.work where resolved_at is null")).length,2);
});

test("foreground invalidation carries no data and only the matching signed-in browser can receive", async t => {
  const db = new PGlite();
  t.after(() => db.close());
  const file = "20261226072500_private_refresh.sql";
  await bootstrap(db,file);
  await db.exec(`
    create schema realtime;
    grant usage on schema realtime to authenticated;
    create function realtime.topic() returns text language sql stable as $$select current_setting('test.topic')$$;
    create table realtime.messages (extension text);
    grant select on realtime.messages to authenticated;
    alter table realtime.messages enable row level security;
    insert into realtime.messages values ('broadcast'),('presence');
    create table realtime.sent(payload jsonb,event text,topic text,private boolean);
    create function realtime.send(jsonb,text,text,boolean) returns void language sql as $$
      insert into realtime.sent values($1,$2,$3,$4)
    $$;
    create table auth.sessions(id uuid primary key,user_id uuid,oauth_client_id uuid,not_after timestamptz)`);
  const {readFile} = await import("node:fs/promises");
  await db.exec(await readFile(new URL("../supabase/migrations/"+file,import.meta.url),"utf8"));
  const owner=randomUUID(),other=randomUUID(),topic="muffly:"+owner;
  for (const who of [owner,other]) {
    await db.query("insert into auth.users(id) values ($1)",[who]);
    await db.query("insert into auth.sessions(id,user_id) values ($1,$1)",[who]);
  }
  const join = (id,extra={}) => db.transaction(async tx=>{
    await tx.exec("set local role authenticated");
    await tx.query(`select set_config('request.jwt.claims',$1,true),set_config('request.jwt.claim.sub',$2,true),
      set_config('test.topic',$3,true)`,
      [JSON.stringify({sub:id,session_id:id,aud:"authenticated",role:"authenticated",is_anonymous:false,...extra}),id,topic]);
    return (await tx.query("select extension from realtime.messages")).rows;
  });
  assert.deepEqual(await join(owner),[{extension:"broadcast"}]);
  assert.deepEqual(await join(other),[]);
  assert.deepEqual(await join(owner,{client_id:randomUUID()}),[]);
  assert.deepEqual(await join(owner,{is_anonymous:true}),[]);
  await db.query("insert into muffly_private.apps(owner_id,id,title,html) values ($1,'live','Example','private')",[owner]);
  await db.query("insert into muffly_private.state(owner_id,app,value) values ($1,'live','{}')",[owner]);
  await db.query("delete from muffly_private.apps where owner_id=$1",[owner]);
  await db.query("insert into muffly_private.notifications(owner_id,title) values ($1,'Private notice')",[owner]);
  await db.query(`insert into photos.jobs(owner_id,id,formats,direction,verdict)
    values($1,gen_random_uuid(),'{dng}','{}','{"decision":"review"}')`,[owner]);
  await db.query("update photos.jobs set choice='keep' where owner_id=$1",[owner]);
  assert.deepEqual((await db.query("select * from realtime.sent")).rows,
    Array(5).fill({payload:{},event:"changed",topic,private:true}));
  await db.query("delete from auth.sessions where id=$1",[owner]);
  assert.deepEqual(await join(owner),[]);
});

test("launcher tiers keep private direct links and built-in positions independent", async t => {
  const {a,b,sql,rpc} = await fixture(t);
  const entries = async owner => (await rpc(owner,"shell")).apps;
  const original=await entries(a);
  assert.ok(original.every(r=>r.tier==="primary"));
  await sql(`insert into muffly_private.apps(owner_id,id,title,position,html,tier,home) values
    ($1,'extra','Extra',1,'form',null,false), ($1,'private-link','Example',2,'private','link',false),
    ($1,'added','Added',null,'screen','primary',false), ($1,'daily','Today',null,'home',null,true)`,a);
  const list=await entries(a);
  assert.equal(list.find(r=>r.id==="extra").tier,"secondary");
  assert.equal(list.find(r=>r.id==="private-link").tier,"link");
  assert.deepEqual(list.filter(r=>r.tier==="primary").map(r=>r.id),[...original.map(r=>r.id),"added","daily"]);
  assert.deepEqual(await entries(b),original);
  const {revision,html}=await rpc(a,"screen","private-link");
  assert.equal(html,"private");
  assert.equal(await rpc(b,"screen","private-link"),null);
  await sql("update muffly_private.apps set tier='secondary' where owner_id=$1 and id='private-link'",a);
  assert.equal((await rpc(a,"screen","private-link")).revision,revision);
  await assert.rejects(sql("update muffly_private.apps set tier='bad' where owner_id=$1",a),{code:"23514"});
});
test("morning brief feedback: private, stable across retry, distinct from camera decisions", async t => {
  const {a,b,sql,asUser,rpc} = await fixture(t);
  const detail = {decision:"home.brief",revision:"ten-minutes-v1",build:"8",action:"pick",
    variant:"lineup",comment_on:"focus",comment:"Synthetic comparison",live:false};
  const id=randomUUID();
  const send=(changes={},key=id)=>rpc(a,"prototype_feedback",key,{...detail,...changes});
  await assert.rejects(asUser(b,"select public.muffly_prototype_feedback($1,$2,$3)",[a,id,detail]),{code:"42501"});
  for (const change of [{variant:"iris"},{comment_on:"A"},{variant:"lineup2"},{variant:null}])
    await assert.rejects(send(change),{code:"22023"});
  assert.deepEqual(await send(),{id,sent:false});
  assert.deepEqual(await send(),{id,sent:false});
  await assert.rejects(send({variant:"focus"}),{code:"PT409"});
  const [work]=await sql("select id from muffly_private.work where owner_id=$1 and reference=$2",a,id);
  const read=async owner=>(await sql("select muffly_private.read_outcome($1,$2) v",owner,work.id))[0].v;
  assert.deepEqual(await read(a),{app:"prototype-lab",kind:"prototype.feedback",detail,reference:id,resolved_at:null,reply:null});
  assert.equal(await read(b),null);
  assert.equal((await sql("select * from muffly_private.work")).length,1);
  await send({action:"comment",variant:"focus"},randomUUID());
  await send({action:"neither",variant:null,comment_on:null},randomUUID());
});

test("pipeline feedback preserves stable variant IDs and keeps legacy decisions strict", async t => {
  const {a,b,sql,asUser,rpc} = await fixture(t);
  const detail = {decision:"photos.pipeline",revision:"flow-123",build:"8",action:"pick",
    variant:"proof-sheet",comment_on:"stack",comment:"Synthetic",live:false};
  const id=randomUUID();
  const submit=(data=detail,request=id)=>rpc(a,"prototype_feedback",request,data);
  await assert.rejects(asUser(b,"select public.muffly_prototype_feedback($1,$2,$3)",[a,id,detail]),{code:"42501"});
  for (const change of [{decision:"camera.review.second-round"},{decision:"unknown"},{variant:"B"},
    {variant:""},{variant:5},{variant:"third choice"},{variant:"a".repeat(49)},{comment_on:"C"},
    {action:"comment"},{action:"neither"}])
    await assert.rejects(submit({...detail,...change}),{code:"22023"});
  assert.deepEqual(await submit(),{id,sent:false});
  assert.deepEqual(await submit(),{id,sent:false});
  await assert.rejects(submit({...detail,variant:"stack"}),{code:"PT409"});
  assert.deepEqual((await sql("select detail from muffly_private.outcomes where owner_id=$1 and id=$2",a,id))[0].detail,detail);
  assert.equal((await sql("select * from muffly_private.work")).length,1);
  await submit({...detail,action:"comment",variant:"stack"},randomUUID());
  await submit({...detail,action:"neither",variant:null,comment_on:null},randomUUID());
});

test("native Prototype Lab sends one private outcome per explicit request, including lost acknowledgements", async t => {
  const {a,b,sql,asUser,rpc} = await fixture(t);
  const detail = {decision:"camera.review.second-round",revision:"coast-123",build:"7",action:"pick",
    variant:"B",comment_on:"A",comment:"Keep the side-by-side view",live:false};
  const id=randomUUID();
  const submit=(owner=a,request=id,body=detail)=>rpc(owner,"prototype_feedback",request,body);
  const statement="select public.muffly_prototype_feedback($1,$2,$3)";
  await assert.rejects(asUser(a,statement,[b,id,detail]),{code:"42501"});
  for (const claims of [{is_anonymous:true},{client_id:randomUUID()}])
    await assert.rejects(asUser(a,statement,[a,id,detail],claims),{code:"42501"});
  for (const change of [{prompts:["private"]},{revision:3},{decision:"bad"},{variant:null},{comment:"x".repeat(16400)},
                        {action:"comment",comment:""},{action:"neither",variant:"A"}])
    await assert.rejects(submit(a,id,{...detail,...change}),{code:"22023"});
  assert.equal((await sql("select * from muffly_private.work")).length,0);
  assert.deepEqual(await submit(),{id,sent:false});
  assert.deepEqual(await submit(),{id,sent:false});
  await assert.rejects(submit(a,id,{...detail,live:true}),{code:"PT409"});
  assert.equal((await sql("select * from net.requests")).length,0);

  const client=randomUUID(),session=randomUUID();
  await sql("insert into neckardt_mcp.clients(client_id,display_name,callback_url,subscriptions) values ($1,'test','https://test.invalid/ok',true)",client);
  await sql("insert into auth.oauth_clients values ($1,null,'https://test.invalid/ok','manual','public','none')",client);
  await sql("insert into auth.sessions(id,user_id,oauth_client_id) values ($1,$2,$3)",session,a,client);
  await sql("insert into auth.oauth_consents(user_id,client_id) values ($1,$2)",a,client);
  const notify=async(action,payload)=>(await sql("select public.muffly_notify($1,$2) v",action,payload))[0].v;
  await notify("subscribe",{owner_id:a,client_id:client,session_id:session,id:"fixture",url:"https://test.invalid/hook",
    secret:"synthetic",expires_at:new Date(Date.now()+3600000).toISOString()});
  const [{body}] = await sql("select body from net.requests");
  const ticket={delivery_id:body.work_delivery_id};
  const claim=await notify("claim",ticket);
  const {workSummary}=await import("../supabase/functions/neckardt-apps-mcp/apps/muffly/events.ts");
  assert.deepEqual(workSummary(claim),{work_id:claim.work_id,kind:"experience.outcome",reference:id,created_at:claim.finished_at});
  const read=async owner=>(await sql("select muffly_private.read_outcome($1,$2) v",owner,claim.work_id))[0].v;
  assert.deepEqual(await read(a),{app:"prototype-lab",kind:"prototype.feedback",detail,reference:id,resolved_at:null,reply:null});
  assert.equal(await read(b),null);
  await notify("ack",{...ticket,http_status:204});
  assert.deepEqual(await submit(),{id,sent:true});
  await sql("select muffly_private.resolve($1,'experience.outcome',$2)",a,id);
  assert.deepEqual(await submit(),{id,sent:true});
  assert.deepEqual(await submit(b),{id,sent:false});
  assert.equal((await sql("select * from net.requests")).length,1);
  const second=randomUUID();
  assert.deepEqual(await submit(a,second,{...detail,decision:"camera.review.selection-marks",variant:null,
    comment_on:null,action:"neither",live:true}),{id:second,sent:false});
  assert.equal((await sql("select * from net.requests")).length,2);
  assert.equal((await sql("select * from muffly_private.outcomes where owner_id=$1",a)).length,2);
  assert.deepEqual((await read(a)).detail,detail);
});

test("voice note and work commit together, retry stays private, expiration cannot be undone", async t => {
  const {a,b,sql,asUser,rpc} = await fixture(t);
  const {createHash} = await import("node:crypto");
  const id = randomUUID();
  const note = {decision:"camera.review.second-round",revision:"sample-1",build:"10",action:"comment",
    variant:"B",comment_on:"B",comment:"Edited fixture\n\n0:00 Time → 0:03 Photo",live:false};
  // Synthetic byte fixture exercises container checks and chunk edges. Playback
  // is tested separately with an actual AAC recording in the simulator.
  const clip = Buffer.alloc(28007);
  clip.write("ftypM4A ",4);
  clip.write("moov",32);
  clip.write("mvhd",40);
  clip.writeUInt32BE(44100,56);
  clip.writeUInt32BE(44100*10,60);
  clip.write("soun mp4a mdat",100);
  const encode = bytes => ({sha256:createHash("sha256").update(bytes).digest("hex"),m4a:bytes.toString("base64")});
  const voice = encode(clip);
  const send = (audio=voice, change={}) => rpc(a,"prototype_feedback",id,{...note,voice:audio,...change});
  const check = () => send({sha256:voice.sha256});
  const statement = "select public.muffly_prototype_feedback($1,$2,$3)";
  await assert.rejects(asUser(b,statement,[a,id,{...note,voice}]),{code:"42501"});
  await assert.rejects(asUser(a,statement,[a,id,{...note,voice}],{client_id:randomUUID()}),{code:"42501"});
  await assert.rejects(check(),{code:"PT404"});
  const long = Buffer.from(clip);
  long.writeUInt32BE(44100*91,60);
  for (const bad of [null, {sha256:"a",m4a:"a"}, {...voice,url:"https://invalid.test"},
    {...voice,m4a:"!"}, {...voice,sha256:"0".repeat(64)}, encode(Buffer.alloc(128)), encode(long),
    encode(Buffer.alloc(1048577))]) {
    await assert.rejects(send(bad),{code:"22023"});
  }
  await assert.rejects(send(voice,{action:"pick"}),{code:"22023"});
  assert.equal((await sql("select * from muffly_private.work")).length,0);
  await assert.rejects(send(),{code:"PT503"});
  await sql("create schema cron");
  await sql("create table cron.job(jobname text, active boolean, command text, schedule text, database text, username text)");
  await sql(`insert into cron.job values ('muffly-purge-prototype-audio',false,
    'select muffly_private.purge_prototype_audio()','*/5 * * * *',current_database(),current_user)`);
  await assert.rejects(send(),{code:"PT503"});
  assert.equal((await sql("select * from muffly_private.outcomes")).length,0);
  await sql("update cron.job set active=true");
  const receipt={id,sent:false,audio_sha256:voice.sha256,available:true};
  assert.deepEqual(await send(),receipt);
  await sql("update cron.job set active=false");
  assert.deepEqual(await send(),receipt);
  assert.deepEqual(await check(),receipt);
  await assert.rejects(send(voice,{comment:"different"}),{code:"PT409"});
  await assert.rejects(send(encode(Buffer.concat([clip,Buffer.from("x")]))),{code:"PT409"});
  await assert.rejects(rpc(a,"prototype_feedback",id,note),{code:"PT409"});
  const work=await sql("select id from muffly_private.work where owner_id=$1",a);
  assert.equal(work.length,1);
  const wid=work[0].id;
  const read="select muffly_private.read_prototype_audio($1,$2,$3) r";
  const audio=async(owner=a,offset=0,key=wid)=>(await sql(read,owner,key,offset))[0].r;
  await assert.rejects(asUser(a,read,[a,wid,0]),{code:"42501"});
  await assert.rejects(asUser(a,"select * from muffly_private.prototype_audio"),{code:"42501"});
  assert.equal(await audio(b),null);
  assert.equal(await audio(a,0,randomUUID()),null);
  assert.equal(await audio(a,-1),null);
  assert.equal(await audio(a,clip.length),null);
  const [{r}] = await sql("select muffly_private.read_outcome($1,$2) r",a,wid);
  assert.deepEqual(r.detail,{...note,audio_sha256:voice.sha256});
  let recovered="";
  for(let offset=0;offset<clip.length;offset+=12288) {
    const part=await audio(a,offset);
    assert.equal(part.offset,offset);
    assert.equal(part.bytes,clip.length);
    assert.equal(part.sha256,voice.sha256);
    recovered+=part.m4a;
  }
  assert.deepEqual(Buffer.from(recovered,"base64"),clip);
  await sql("update muffly_private.prototype_audio set expires_at=now()-interval '1 second'");
  assert.equal(await audio(),null);
  await sql("update cron.job set active=true");
  await rpc(a,"prototype_feedback",randomUUID(),{...note,voice});
  assert.equal((await sql("select * from muffly_private.prototype_audio where request_id=$1",id)).length,0);
  await sql("update muffly_private.prototype_audio set expires_at=now()-interval '1 second'");
  await sql("select muffly_private.purge_prototype_audio()");
  assert.deepEqual(await send(),{...receipt,available:false});
  assert.deepEqual(await check(),{...receipt,available:false});
  assert.equal((await sql("select * from muffly_private.prototype_audio")).length,0);
  assert.equal((await sql("select * from muffly_private.work where reference=$1",id)).length,1);
});
