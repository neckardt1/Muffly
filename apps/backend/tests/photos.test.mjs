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
  const first=await claim();
  assert.equal(first.stage,"selecting");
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
});
