import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { readFile, readdir } from "node:fs/promises";
import test from "node:test";
import { PGlite } from "@electric-sql/pglite";

test("Matilda request boundaries and OpenRouter receipts with mocked audio", () => {
  execFileSync("python3",["-B","test-audiobook-feed.py"],{cwd:new URL("../../../ops/",import.meta.url)});
});

test("book audio, membership, listener attribution and offline replays", async t => {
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
    grant select,insert on storage.objects to authenticated;
  `);
  const dir = new URL("../supabase/migrations/",import.meta.url);
  for (const file of (await readdir(dir)).filter(name=>name.endsWith(".sql")).sort())
    await db.exec(await readFile(new URL(file,dir),"utf8"));
  const [a,b,c,id] = Array.from({length:4},()=>randomUUID());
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
  const slug = "audio-"+id;
  const put = who => run(who,"insert into storage.objects values ('audiobooks',$1)",[a+"/"+slug+"/0"]);
  const get = who => run(who,"select * from storage.objects");
  const sync = (who,entries=[],actor=who) => run(who,"select * from public.audiobook_sync($1,$2,$3)",
    [actor,slug,JSON.stringify(entries)]);
  await assert.rejects(put(c),/row-level security/);
  await put(a);
  await run(a,"select public.audiobook_add($1,'Sample',1,'audio/mpeg',$2)",[id,a]);
  assert.equal((await get(a)).length,1);
  assert.deepEqual(await get(b),[]);
  await sync(a,[{at_ms:2000,seconds:5}]);
  await db.query("insert into public.site_viewers values ($1,$2)",[slug,b]);
  assert.equal((await get(b)).length,1);
  assert.deepEqual(await get(c),[]);
  await assert.rejects(sync(c),/unavailable/);
  await assert.rejects(sync(b,[],a),/unavailable/);
  await sync(b,[{at_ms:3000,seconds:45}]);
  const result = await sync(a,[{at_ms:1000,seconds:80},{at_ms:2000,seconds:99}]);
  assert.deepEqual(result.map(r=>[r.listener,r.seconds]),[[b,45],[a,5],[a,80]]);
  await db.query("insert into audiobooks.editions(slug) values ($1)",[slug]);
  await db.query(`insert into audiobooks.segments(slug,idx,title,seconds,digest,paths)
    values ($1,0,'One',50,'fixture',array['private-part'])`,[slug]);
  const manifest = async who => (await run(who,"select public.audiobook_editions($1) as data",[who]))[0].data;
  assert.deepEqual(await manifest(c),{});
  assert.deepEqual((await manifest(b))[slug].segments,[]);
  const stage = async path => db.transaction(async tx => {
    await tx.exec("set local role anon");
    return (await tx.query("select public.audiobook_staging($1) as allowed",[path])).rows[0].allowed;
  });
  assert.equal(await stage("different-part"),false);
  assert.equal(await stage("private-part"),true);
  await db.query("update audiobooks.segments set ready=true where slug=$1",[slug]);
  assert.equal(await stage("private-part"),false);
  assert.equal((await manifest(b))[slug].segments[0].seconds,50);
  const heard = async (who,times) => run(who,"select public.audiobook_heard($1,$2,$3)",[who,slug,times]);
  const high = async () => (await db.query("select heard from audiobooks.editions")).rows[0].heard;
  await assert.rejects(heard(c,[3000]),/unavailable/);
  await heard(a,[1000,3000]); // Out of bounds or another listener's timestamp.
  assert.equal(await high(),0);
  await heard(b,[3000]);
  await heard(a,[2000]);
  assert.equal(await high(),45);
  await run(a,"select public.revoke_site_viewer($1,$2)",[slug,b]);
  await assert.rejects(sync(b),/unavailable/);
  assert.deepEqual(await get(b),[]);
  assert.equal((await sync(a)).length,2);
  assert.deepEqual(await manifest(b),{});
  await assert.rejects(heard(b,[3000]),/unavailable/);

  await db.query("insert into audiobooks.partners values ($1,$2,'First'),($2,$1,'Second')",[a,b]);
  const library = who => run(who,"select * from public.audiobook_library($1)",[who]);
  for (const who of [a,b,c])
    await run(who,"select public.audiobook_add($1,'New',1,'audio/mpeg',$2)",[randomUUID(),who]);
  assert.equal((await library(c)).length,1);
  assert.equal((await library(c))[0].household,false);
  await db.query("insert into public.site_viewers values ($1,$2)",[slug,b]);
  for (const who of [a,b]) {
    const books = await library(who);
    assert.equal(books.length,3);
    assert.ok(books.every(row=>row.household && row.owner_id!==c));
  }
  assert.equal((await sync(a))[0].label,"Second");
  await sync(a,[{at_ms:4000,seconds:45}]);
  await sync(a,[{at_ms:3500,seconds:15}]);
  const log = await sync(b);
  assert.equal(log.find(row=>row.listener===a).seconds,45);
  assert.equal(log.filter(row=>row.listener===b).length,1);
  assert.equal(await high(),45);
  await assert.rejects(sync(c),/unavailable/);

  const trial = (who,action,first=1,actor=who) => run(who,
    "select public.audiobook_trial($1,$2,$3,$4)",[actor,slug,first,action]);
  const reserve = async (idx,commit=false,book=slug) => (await db.query(
    "select audiobooks.reserve_narration($1,$2,$3) as model",[book,idx,commit])).rows[0].model;
  const offer = () => db.query("update audiobooks.editions set status='ready',trial_next=1 where slug=$1",[slug]);
  assert.equal((await manifest(a))[slug].trial,undefined);
  await assert.rejects(trial(a,"start"),/Refresh/);
  await offer();
  assert.equal(await reserve(1),"default"); // A render beats the confirmation.
  await assert.rejects(trial(a,"start"),/Refresh/);
  await offer();
  await db.query("update audiobooks.editions set estimated_seconds=12000 where slug=$1",[slug]);
  assert.equal((await manifest(b))[slug].estimated_seconds,12000);
  const before = (await manifest(a))[slug];
  assert.deepEqual(before.trial,{first:1,count:6,status:"available",can_manage:true,extra_cents:48,total_cents:144});
  assert.equal((await manifest(b))[slug].trial,undefined);
  await assert.rejects(trial(b,"start"),/unavailable/);
  await assert.rejects(trial(b,"start",1,a),/unavailable/);
  await assert.rejects(trial(a,"start",0),/Refresh/);
  await assert.rejects(run(a,"select audiobooks.reserve_narration($1,1,true)",[slug]),/permission denied/);
  await assert.rejects(run(a,"select trial_full from audiobooks.editions"),/permission denied/);
  await trial(a,"start");
  await assert.rejects(trial(a,"start"),/Refresh/);
  await assert.rejects(trial(b,"stop"),/unavailable/);
  assert.deepEqual((await manifest(b))[slug].trial,{...before.trial,status:"active",can_manage:false});
  const models = [];
  for (let i=1;i<=6;i++) {
    const model = await reserve(i);
    assert.equal(await reserve(i,true),model);
    assert.equal(await reserve(i),model);
    models.push(model);
    await db.query(`insert into audiobooks.segments(slug,idx,title,seconds,digest,paths,model)
      values ($1,$2,'Same heading',10,'fixture',array['private-part'],$3)`,[slug,i,model]);
    assert.equal((await manifest(a))[slug].segments.length,i);
    await db.query("update audiobooks.segments set ready=true where slug=$1 and idx=$2",[slug,i]);
    assert.equal((await manifest(b))[slug].segments[i].model,model);
  }
  assert.equal(models.filter(m=>m==="elevenlabs/eleven-v4").length,3);
  assert.equal(models.filter(m=>m==="elevenlabs/eleven-v4-turbo").length,3);
  assert.equal(await reserve(7),"default");
  assert.equal(await reserve(8),"default");
  const after = (await manifest(a))[slug];
  assert.equal(after.trial.status,"complete");
  assert.deepEqual(after.segments[0],before.segments[0]);
  assert.equal(await high(),45);
  assert.deepEqual(await manifest(c),{});
  await assert.rejects(trial(a,"start",8),/Refresh/);
  await assert.rejects(trial(a,"stop"),/Refresh/);

  const second = (await library(a)).find(row=>row.slug!==slug && row.owner_id===a).slug;
  await db.query("insert into audiobooks.editions(slug,status,trial_next) values ($1,'ready',0)",[second]);
  await run(a,"select public.audiobook_trial($1,$2,0,'start')",[a,second]);
  const committed = await reserve(0,true,second);
  assert.notEqual(await reserve(1,false,second),"default");
  await run(a,"select public.audiobook_trial($1,$2,0,'stop')",[a,second]);
  assert.equal((await manifest(a))[second].trial.status,"stopped");
  assert.equal((await manifest(a))[second].trial.count,1);
  assert.equal(await reserve(0,false,second),committed);
  assert.equal(await reserve(1,true,second),"default");
  assert.equal(await reserve(2,false,second),"default");
});
