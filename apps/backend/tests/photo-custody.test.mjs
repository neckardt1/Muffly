import assert from 'node:assert/strict';
import {createHash, randomUUID as uuid} from 'node:crypto';
import {readFile, readdir} from 'node:fs/promises';
import test from 'node:test';
import {PGlite} from '@electric-sql/pglite';

const read = path => readFile(new URL(path,import.meta.url),'utf8');
const hash = value => createHash('sha256').update(value).digest('hex');
const original = (name,bytes=8) => ({format:'arw',bytes,sha256:hash(name)});
const identity = ({parent,slot,bytes,sha256,edit,edition,result_sha256}) =>
  ({parent,slot,bytes,sha256,edit,edition,result_sha256});
const decide = (frames,saves=[]) => frames.map(f=>({...identity(f),decision:saves.includes(f.frame)?'save':'reject'}));

test('retained camera imports across restart, curation, lock and PhotoKit outbox replay',async t=>{
  const db = new PGlite();
  t.after(()=>db.close());
  await db.exec(await read('./photo-evidence-fixture.sql'));
  await db.exec('grant usage on schema storage to anon; grant select,insert,delete on storage.objects to anon');
  const dir = new URL('../supabase/migrations/',import.meta.url);
  for (const name of (await readdir(dir)).filter(n=>n.endsWith('.sql')).sort())
    await db.exec(await read('../supabase/migrations/'+name));
  await db.exec(await read('../photos/trial/evidence.sql'));
  await db.exec(await read('../photos/custody/contract.sql'));
  const [owner,other,batch,left,right] = Array.from({length:5},()=>uuid());
  for (const user of [owner,other]) {
    await db.query('insert into auth.users(id) values ($1)',[user]);
    await db.query('insert into auth.sessions(id,user_id) values ($1,$1)',[user]);
  }
  const session = (user,sql,args=[],ticket=null,claims={})=>db.transaction(async tx=>{
    await tx.exec(ticket ? 'set local role anon' : 'set local role authenticated');
    await tx.query("select set_config('request.headers',$1,true)",[JSON.stringify({'x-photo-ticket':ticket})]);
    if (!ticket) await tx.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({
      sub:user,session_id:user,role:'authenticated',aud:'authenticated',is_anonymous:false,exp:Math.floor(Date.now()/1000)+600,...claims
    })]);
    return (await tx.query(sql,args)).rows;
  });
  const rpc = async(user,fn,...args)=>(await session(user,
    `select public.photo_${fn}(${args.map((_,i)=>'$'+(i+1)).join(',')}) data`,args))[0].data;
  const begin = (parts,key=batch,user=owner)=>rpc(user,'begin_retained_v1',user,key,JSON.stringify(parts));
  const history = (user=owner,digests=null,after=null)=>rpc(user,'history_v1',user,digests,after);
  const snapshot = (key=batch,user=owner)=>rpc(user,'retained_v1',user,key);
  const lock = (revision,plan,key=batch,user=owner)=>rpc(user,'lock_v1',user,key,revision,JSON.stringify(plan));
  const get = async(path,user=owner)=>(await session(user,
    "select name from storage.objects where bucket_id='photos' and name=$1",[path])).length;
  const put = (path,ticket=null)=>session(owner,
    "insert into storage.objects(bucket_id,name,metadata) values ('photos',$1,$2)",[path,JSON.stringify({size:8})],ticket);
  const jobSQL = await read('../photos/claim.sql'), batchSQL = await read('../photos/batch.sql');
  const claim = async()=>(await db.query(jobSQL)).rows[0]?.row_to_json;
  const catalog = async()=>{
    const {ticket} = (await db.query(batchSQL)).rows[0].json_build_object;
    assert.equal((await db.query('select photos.catalog_ready($1) ok',[ticket])).rows[0].ok,true);
    return ticket;
  };
  const direct = (catalog,action,picks,key=batch)=>db.query('select photos.direct($1,$2,$3,$4,$5)',
    [owner,key,catalog,action,JSON.stringify(picks)]);
  const parts = [{job:left,frames:[original('source01'),original('source02'),original('source03')]},
    {job:right,frames:[original('source04',52428801),original('source05')]}];
  const first = parts[0].frames[0];
  const preview = (parent,slot)=>owner+'/'+parent+'/preview/'+slot+'.jpg';
  await t.test('atomic registration, per-owner identity, no adoption of legacy jobs',async()=>{
    const malformed=structuredClone(parts);
    malformed[1].frames[1].filename='private';
    await assert.rejects(begin(malformed),/manifest/);
    assert.deepEqual(await history(),[]);
    await assert.rejects(rpc(other,'begin_retained_v1',owner,batch,JSON.stringify(parts)),/Account changed/);
    assert.equal(await begin(parts),batch);
    assert.equal(await begin(parts),batch);
    await assert.rejects(begin(parts.slice(0,1)),/manifest changed/);
    await assert.rejects(rpc(owner,'begin_batch',uuid(),['arw'],batch,0,2),/Undeclared|duplicate key/);
    await assert.rejects(rpc(owner,'begin_batch',uuid(),['arw'],batch,2,3),/Batch changed/);
    await assert.rejects(db.query("update photos.jobs set part=null where owner_id=$1 and id=$2",[owner,left]),
      /Retained member changed/);
    const changed=structuredClone(parts);
    changed[0].frames[0].sha256=hash('newbytes');
    await assert.rejects(begin(changed),/manifest changed/);
    const legacy=uuid(), parent=uuid();
    await rpc(owner,'begin_with_policy',parent,['arw'],legacy,0,1,0);
    await assert.rejects(begin([{job:parent,frames:[first]}],legacy),/already exists/);
    // A maintenance UPDATE must not adopt an existing legacy batch member,
    // even when it chooses an otherwise unused part or strips the part index.
    for (const part of [2,null]) {
      await assert.rejects(db.query('update photos.jobs set batch_id=$3,part=$4 where owner_id=$1 and id=$2',
        [owner,parent,batch,part]),/Retained member changed/);
    }
    assert.equal((await db.query('select batch_id from photos.jobs where owner_id=$1 and id=$2',
      [owner,parent])).rows[0].batch_id,legacy);
    await assert.rejects(snapshot(batch,other),/unavailable/);
    assert.deepEqual(await history(other,[first.sha256]),[]);
    await assert.rejects(session(owner,'select * from photos.originals'),/permission denied/);
    await assert.rejects(session(owner,'select public.photo_history_v1($1)',[owner],uuid()),/permission denied/);
    for(const claims of [{session_id:uuid()},{is_anonymous:true},{client_id:uuid()}])
      await assert.rejects(session(owner,'select public.photo_history_v1($1)',[owner],null,claims),/Sign in/);
    const view=await snapshot();
    assert.equal(view.frames.length,5);
    assert.equal(view.can_delete,false);
    assert.ok(view.frames.every(f=>!f.registered_complete && !f.edit && !f.raw && !f.decision));
    for(const f of view.frames) await put(f.preview);
    assert.equal(await get(preview(left,1),other),0);
    assert.equal(await get(preview(left,1)),1);
  });

  await t.test('retained calls fail closed when the signed expiry is absent, invalid or past',async()=>{
    const expired={exp:Math.floor(Date.now()/1000)-1};
    const query=(sql,args,claims=expired)=>session(owner,sql,args,null,claims);
    for(const exp of [undefined,null,0,'9000000000',{},expired.exp])
      await assert.rejects(query('select public.photo_history_v1($1)',[owner],{exp}),/expired/);
    await assert.rejects(query('select public.photo_begin_retained_v1($1,$2,$3)',
      [owner,uuid(),JSON.stringify([{job:uuid(),frames:[first]}])]),/expired/);
    await assert.rejects(query('select public.photo_retained_v1($1,$2)',[owner,batch]),/expired/);
    await assert.rejects(query('select public.photo_lock_v1($1,$2,null,null)',[owner,batch]),/expired/);
    await assert.rejects(query("select public.photo_export_v1($1,$2,null,1,null,null,'start')",[owner,batch]),/expired/);
    await assert.rejects(query('select public.photo_retained_path_v1($1)',[preview(left,0)]),/expired/);
    assert.equal((await history()).length,1);
    assert.equal((await snapshot()).lock,null);
  });

  await t.test('withdrawing optional evidence cannot withdraw a retained original or decide a frame',async()=>{
    const consent=(action,nonce=null)=>rpc(owner,'evidence_consent_v1',owner,batch,action,nonce);
    const {nonce}=await consent('prepare');
    const {epoch}=await consent('approve',nonce);
    assert.ok(epoch);
    assert.deepEqual(await consent('revoke',nonce),{revoked:true});
    assert.deepEqual(await consent('revoke',nonce),{revoked:true});
    const view=await snapshot();
    assert.equal(view.frames.length,5);
    assert.ok(view.frames.every(f=>!f.decision && !f.edit));
    assert.equal(await get(preview(left,1)),1);
  });

  const previews=await catalog();
  await direct(previews,'select',[1,3,4,5].map(frame=>({frame})));
  const selected=(await snapshot()).frames;
  await t.test('sparse selections retain omitted sources and bind multipart to the original',async()=>{
    assert.deepEqual(selected.map(f=>f.stage),['need_raw','ranked','need_raw','need_raw','need_raw']);
    assert.equal(await claim(),undefined);
    await assert.rejects(lock(previews,decide(selected)),/Review unavailable/);
    await assert.rejects(rpc(owner,'action',left,'cancelled'),/Retained|unavailable/);
    const multi=selected[3], hashes=[hash('part1'),hash('part2')];
    const reserve=digest=>rpc(owner,'raw_parts',owner,multi.edit,multi.bytes,digest,hashes);
    await assert.rejects(reserve(hash('wrong')),/manifest differs/);
    assert.deepEqual(await reserve(multi.sha256),[0,1]);
    for(const [index,bytes] of [33554432,18874369].entries()) {
      await session(owner,"insert into storage.objects(bucket_id,name,metadata) values ('photos',$1,$2)",
        [owner+'/'+multi.edit+'/raw/0.arw.part'+index,JSON.stringify({size:bytes})]);
      assert.equal(await claim(),undefined);
      assert.deepEqual(await reserve(multi.sha256),index?[]:[1]);
    }
    for(const f of [selected[0],selected[2],selected[4]]) await put(owner+'/'+f.edit+'/raw/0.arw');
  });

  await t.test('an unrendered selected failure has no final catalog and cannot be implicitly dropped',async()=>{
    const job=selected[0].edit;
    await db.query("update photos.jobs set stage='failed' where owner_id=$1 and id=$2",[owner,job]);
    assert.equal((await snapshot()).revision,null);
    await assert.rejects(lock(previews,decide(selected)),/Review unavailable/);
    await assert.rejects(rpc(owner,'action',job,'cancelled'),/Retained/);
    assert.equal((await db.query(batchSQL)).rows.length,0);
    assert.equal((await snapshot()).frames[0].decision,null);
  });

  const rendered = new Map();
  const render = async()=>{
    const j=await claim();
    assert.equal(j.stage,'developing');
    assert.deepEqual(j.custody,{sha256:selected[j.frame-1].sha256,bytes:selected[j.frame-1].bytes});
    assert.equal(j.result_sha256,null);
    await assert.rejects(db.query('update photos.jobs set rendered=true where ticket=$1',[j.ticket]),/Unverified render/);
    await db.query('update photos.jobs set result_sha256=$2 where ticket=$1',[j.ticket,hash(j.result)]);
    await put(j.result,j.ticket);
    await put(j.review,j.ticket);
    await db.query('update photos.jobs set rendered=true,ticket=null,until_at=null where ticket=$1',[j.ticket]);
    rendered.set(j.frame,j);
  };
  for(let i=0;i<3;i++) await render();
  // This one failed child is now the only blocker. The worker cannot
  // publish an edits catalog until the selected original renders.
  assert.equal((await db.query(batchSQL)).rows.length,0);
  await rpc(owner,'action',selected[0].edit,'retry');
  await render();
  const old=rendered.get(1);
  const edits=await catalog();
  await direct(edits,'reedit',[{frame:1,ev:0.3}]);
  const stale=(await snapshot()).frames;
  await render();
  const finalCatalog=await catalog();
  const finalPicks=[1,4,5].map(frame=>({frame,decision:'save',score_tenths:97}));
  await direct(finalCatalog,'final',finalPicks);
  const ready=await snapshot(), plan=decide(ready.frames,[1,4]);
  let token;
  await t.test('Storage blocks pre-lock downloads, legacy receipts and stale editions',async()=>{
    assert.equal(ready.phase,'ready');
    assert.equal(ready.frames[2].stage,'rejected');
    assert.equal(ready.frames[2].decision,null);
    assert.ok(ready.frames[2].result_sha256);
    assert.equal(ready.revision,finalCatalog);
    assert.equal(ready.frames[0].edition,1);
    assert.equal(ready.frames[0].result_sha256,hash(rendered.get(1).result));
    assert.ok(ready.frames.every(f=>!f.decision && !f.result && !f.registered_complete));
    for(const j of rendered.values()) {
      assert.equal(await get(j.result),0);
      assert.equal(await get(j.review),j.frame===3?0:1);
      assert.equal(await get(j.review,other),0);
    }
    assert.equal(await get(old.review),0);
    assert.equal(await get(old.result),0);
    assert.deepEqual(ready.frames.map(f=>f.source),['stored','card_only','stored','stored','stored']);
    assert.equal(await get(ready.frames[0].raw),1);
    assert.equal(await get(ready.frames[0].raw,other),0);
    assert.equal(await get(ready.frames[3].raw+'.part0'),1);
    const id=ready.frames[0].edit;
    for(const action of ['saved','verified','cancelled','available','dismissed'])
      await assert.rejects(rpc(owner,'action',id,action),/Retained|does not match/);
    await assert.rejects(rpc(owner,'choice',owner,id,'keep',batch),/Retained/);
    assert.equal(await claim(),undefined);
    const staleTicket=rendered.get(3).ticket;
    assert.deepEqual(await session(owner,"delete from storage.objects where name=$1 returning name",
      [rendered.get(3).raw],staleTicket),[]);
    assert.equal(await get(rendered.get(3).raw),1);
  });

  await t.test('every occurrence is explicit, lock retries are immutable and atomic',async()=>{
    await assert.rejects(lock(edits,plan),/changed/);
    await assert.rejects(lock(finalCatalog,plan,batch,other),/unavailable/);
    for(const invalid of [
      decide(stale,[1,4]),plan.slice(1),plan.toReversed(),decide(ready.frames,[1,2]),
      decide(ready.frames,[3]),[plan[0],...plan.slice(0,-1)],
      ...[{decision:null},{edition:0},{sha256:hash('wrong')},{result_sha256:hash('wrong')},
        {slot:2},{decision:'auto'}].map(change=>[{...plan[0],...change},...plan.slice(1)])
    ]) await assert.rejects(lock(finalCatalog,invalid),/stale|explicit/);
    assert.equal((await snapshot()).lock,null);
    // Simulate loss of a journal occurrence. A shorter matching plan must
    // still be rejected against the original declaration.
    await assert.rejects(db.transaction(async tx=>{
      await tx.query('delete from photos.originals where owner_id=$1 and batch_id=$2 and frame=5',[owner,batch]);
      await tx.exec('set local role authenticated');
      await tx.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({
        sub:owner,session_id:owner,role:'authenticated',aud:'authenticated',is_anonymous:false,exp:Math.floor(Date.now()/1000)+600
      })]);
      await tx.query('select public.photo_lock_v1($1,$2,$3,$4)',[owner,batch,finalCatalog,JSON.stringify(plan.slice(0,4))]);
    }),/explicit/);
    const rollback=await session(owner,"select public.photo_retained_v1($1,$2) data",[owner,batch]);
    assert.ok(rollback[0].data.frames.every(f=>!f.decision));
    token=await lock(finalCatalog,plan);
    assert.equal(await lock(finalCatalog,plan),token);
    await assert.rejects(lock(finalCatalog,decide(ready.frames)),/locked/);
    const view=await snapshot();
    assert.deepEqual(view.frames.map(f=>f.registered_complete),[false,true,true,false,true]);
    assert.deepEqual(view.frames.map(f=>f.decision),['save','reject','reject','save','reject']);
    for(const j of rendered.values()) {
      assert.equal(await get(j.result),[1,4].includes(j.frame)?1:0);
      assert.equal(await get(j.result,other),0);
    }
    assert.equal(await get(old.result),0);
    await direct(finalCatalog,'final',finalPicks);
    await assert.rejects(direct(finalCatalog,'reedit',[{frame:1}]),/unavailable/);
  });

  const send=(f,attempt,action,receipt=null,user=owner,key=token,proof=identity(f))=>
    rpc(user,'export_v1',user,batch,key,f.frame,JSON.stringify(proof),attempt,action,receipt);
  const [one,,,,five]=ready.frames, four=ready.frames[3];
  await t.test('missing or truncated sealed part blocks downloads and new dispatch',async()=>{
    const path=ready.frames[3].raw+'.part1';
    await db.query("update storage.objects set name=name||'.missing' where name=$1",[path]);
    assert.equal((await snapshot()).frames[3].source,'recovery');
    assert.equal((await snapshot()).frames[3].result,null);
    assert.equal((await snapshot()).frames[3].raw,null);
    await assert.rejects(send(four,uuid(),'start'),/unavailable/);
    await db.query("update storage.objects set name=$1 where name=$1||'.missing'",[path]);
    for(const size of [8,null]){
      await db.query('update storage.objects set metadata=$1 where name=$2',[size?JSON.stringify({size}):null,path]);
      assert.equal((await snapshot()).frames[3].raw,null);
      assert.equal(await get(rendered.get(4).result),0);
      await assert.rejects(send(four,uuid(),'start'),/unavailable/);
    }
    await db.query('update storage.objects set metadata=$1 where name=$2',[JSON.stringify({size:18874369}),path]);
    assert.equal(await get(rendered.get(4).result),1);
  });

  await t.test('lost starts, partial callback, stale attempts and uncertain writes fail closed',async()=>{
    const a=uuid(),b=uuid(),c=uuid(),receipt=uuid();
    await assert.rejects(send(one,a,'start',null,other),/authorized/);
    await assert.rejects(send(one,a,'start',null,owner,uuid()),/authorized/);
    await assert.rejects(send(one,a,'start',null,owner,token,identity(stale[0])),/authorized/);
    await assert.rejects(send(five,a,'start'),/authorized/);
    await assert.rejects(send(one,a,'saved',receipt),/unavailable/);
    assert.equal((await send(one,a,'start')).dispatch,true);
    assert.equal((await send(one,a,'start')).dispatch,false);
    assert.equal((await snapshot()).frames[0].write,'writing');
    await assert.rejects(send(one,b,'start'),/pending/);
    await assert.rejects(send(one,a,'saved'),/Invalid/);
    await assert.rejects(send(one,a,'verified',receipt),/Invalid/);
    const ack=await send(one,a,'saved',receipt);
    assert.deepEqual(await send(one,a,'saved',receipt),ack);
    await assert.rejects(send(one,a,'saved',uuid()),/Conflicting/);
    await assert.rejects(send(one,a,'failed'),/Conflicting/);
    await assert.rejects(send(four,a,'start'),/attempt changed/);
    assert.equal((await send(four,b,'start')).dispatch,true);
    await send(four,b,'failed');
    assert.equal((await snapshot()).frames[3].write,'failed');
    assert.equal((await send(four,b,'start')).dispatch,false);
    await assert.rejects(send(four,b,'saved',uuid()),/Conflicting/);
    assert.equal((await send(four,c,'start')).dispatch,true);
    await send(four,c,'uncertain');
    await assert.rejects(send(four,c,'failed'),/Conflicting/);
    await assert.rejects(send(four,uuid(),'start'),/pending/);
    await assert.rejects(send(four,c,'saved',receipt),/duplicate key/);
    const partial=await snapshot();
    assert.equal(partial.frames[0].receipt,receipt);
    assert.equal(partial.frames[3].write,'uncertain');
    assert.deepEqual(partial.frames.map(f=>f.registered_complete),[true,true,true,false,true]);
    await send(four,c,'saved',uuid());
    assert.ok((await snapshot()).frames.every(f=>f.registered_complete));
    assert.equal((await snapshot()).can_delete,false);
    assert.equal(await claim(),undefined);
    assert.equal((await db.query("select count(*)::int n from storage.objects where bucket_id='photos'")).rows[0].n,20);
  });

  await t.test('reinstall and renamed reconnect enumerate every occurrence without cross-account skips',async()=>{
    const second=uuid(), moved=uuid();
    await begin([{job:moved,frames:[first]}],second);
    assert.equal((await snapshot()).frames[0].registered_complete,false);
    assert.deepEqual((await history(owner,[first.sha256])).map(b=>b.batch).sort(),[batch,second].sort());
    assert.deepEqual(await history(owner,[hash('same-name-new-bytes')]),[]);
    await put(preview(moved,0));
    const rev=await catalog();
    await direct(rev,'select',[],second);
    const omitted=await snapshot(second);
    assert.equal(omitted.frames[0].raw,null);
    assert.equal(omitted.frames[0].decision,null);
    await lock(rev,decide(omitted.frames),second);
    assert.equal((await snapshot()).frames[0].registered_complete,true);
    assert.equal(await claim(),undefined);
    await begin(parts,batch,other);
    assert.equal((await snapshot(batch,other)).lock,null);
    assert.equal((await snapshot()).lock,token);
    assert.deepEqual((await history(other,[first.sha256])).map(b=>b.batch),[batch]);
    assert.equal((await history(owner,null,[batch,second].sort()[0])).length,1);
    assert.equal((await snapshot()).frames[0].registered_complete,true);
  });

  await t.test('a whole 1,023-frame catalog survives all omissions and reconnect',async()=>{
    const card=uuid(), cardParts=[];
    for(let i=0;i<1023;i+=20){
      const frames=Array.from({length:Math.min(20,1023-i)},(_,j)=>original('card-'+(i+j)));
      cardParts.push({job:uuid(),frames});
    }
    const start=performance.now();
    await begin(cardParts,card);
    const registered=performance.now();
    await session(owner,`insert into storage.objects(bucket_id,name)
      select 'photos',$1::text||'/'||(part->>'job')||'/preview/'||slot||'.jpg'
      from jsonb_array_elements($2::jsonb) part
      cross join lateral generate_series(0,jsonb_array_length(part->'frames')-1) slot`,
      [owner,JSON.stringify(cardParts)]);
    const rev=await catalog();
    await direct(rev,'select',[],card);
    const beforeReview=performance.now();
    const review=await snapshot(card);
    const afterReview=performance.now();
    assert.equal(review.frames.length,1023);
    assert.equal(review.frames[1022].sha256,hash('card-1022'));
    assert.ok(review.frames.every(f=>!f.decision && !f.registered_complete && f.raw===null));
    const all=decide(review.frames);
    await lock(rev,all,card);
    const locked=performance.now();
    assert.ok((await snapshot(card)).frames.every(f=>f.decision==='reject' && f.registered_complete));
    assert.equal(await claim(),undefined);
    assert.deepEqual((await history(owner,[hash('card-999')])).map(r=>r.batch),[card]);
    t.diagnostic(`PGlite 1023 originals, 52 parts. Register ${Math.round(registered-start)} ms, `+
      `review ${Math.round(afterReview-beforeReview)} ms, lock ${Math.round(locked-afterReview)} ms. `+
      `Manifest ${JSON.stringify(cardParts).length} bytes, decisions ${JSON.stringify(all).length} bytes.`);
  });

  await t.test('legacy jobs retain their existing ticket and cleanup behavior',async()=>{
    const key=uuid(), parent=uuid();
    await rpc(owner,'begin_with_policy',parent,['arw'],key,0,1,0);
    const path=preview(parent,0);
    await put(path);
    await rpc(owner,'action',parent,'cancelled');
    const oldClaim=await claim();
    assert.equal(oldClaim.batch,key);
    assert.equal(oldClaim.custody,null);
    assert.deepEqual(await session(owner,"delete from storage.objects where name=$1 returning name",
      [path],oldClaim.ticket),[{name:path}]);
    assert.equal(await get(preview(left,0)),1);
  });
});
