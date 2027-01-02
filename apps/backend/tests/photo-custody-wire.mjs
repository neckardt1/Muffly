// Optional replay of a synthetic owner's actual Swift requests. Invoke with
// the private xcresulttool export directory, never app data or credentials.
import assert from 'node:assert/strict';
import {readFile, readdir} from 'node:fs/promises';
import {randomUUID} from 'node:crypto';
import {PGlite} from '@electric-sql/pglite';

const dir = process.argv[2];
assert.ok(dir,'Pass the synthetic XCTest attachment directory');
const tests = JSON.parse(await readFile(dir+'/manifest.json','utf8'));
const read = name => readFile(new URL(name,import.meta.url),'utf8');
const db = new PGlite();
const fields = {
  photo_begin_retained_v1:['p_owner','p_batch','p_parts','p_focus_note'],
  photo_retained_v1:['p_owner','p_batch'],
  photo_lock_v1:['p_owner','p_batch','p_revision','p_decisions'],
  photo_export_v1:['p_owner','p_batch','p_lock','p_frame','p_identity','p_attempt','p_action','p_receipt'],
  photo_history_v1:['p_owner','p_sha256','p_after']
};

async function replay(calls) {
  assert.equal(calls[0].op,'photo_begin_retained_v1');
  const {p_owner:owner,p_batch:batch,p_parts:parts}=calls[0].args;
  const {p_revision:revision,p_decisions:plan}=calls.find(c=>c.op==='photo_lock_v1').args;
  assert.equal(parts.flatMap(p=>p.frames).length,3);
  assert.deepEqual(plan.map(f=>f.decision),['save','save','reject']);
  await db.query('insert into auth.users(id) values ($1)',[owner]);
  await db.query('insert into auth.sessions(id,user_id) values ($1,$1)',[owner]);
  const run = async(op,params)=>{
    assert.ok(Object.hasOwn(fields,op));
    const names=fields[op];
    assert.deepEqual(Object.keys(params).sort(),names.toSorted());
    const args=names.map(k=>['p_parts','p_decisions','p_identity'].includes(k)?JSON.stringify(params[k]):params[k]);
    return db.transaction(async tx=>{
      await tx.exec('set local role authenticated');
      await tx.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({
        sub:owner,session_id:owner,role:'authenticated',aud:'authenticated',is_anonymous:false,exp:Math.floor(Date.now()/1000)+600
      })]);
      return (await tx.query(`select public.${op}(${names.map((k,i)=>k+'=>$'+(i+1)).join(',')}) data`,args)).rows[0].data;
    });
  };
  assert.equal(await run(calls[0].op,calls[0].args),batch);
  // Exercise directed selection and an actual revision. The database issues
  // fresh child and lock UUIDs. Substitute only those opaque server tokens.
  for(const f of plan)
    await db.query("insert into storage.objects values ('photos',$1)",[owner+'/'+f.parent+'/preview/'+f.slot+'.jpg']);
  await db.query("update photos.jobs set stage='selecting' where owner_id=$1 and batch_id=$2",[owner,batch]);
  const direct = async(catalog,op,picks)=>{
    const phase=op==='select'?'previews':'edits';
    await db.query(`update photos.batches set waiting='${phase}_ready',${op==='select'?'preview':'edit'}_set=$3
      where owner_id=$1 and id=$2`,[owner,batch,catalog]);
    await db.query('select photos.direct($1,$2,$3,$4,$5)',[owner,batch,catalog,op,JSON.stringify(picks)]);
  };
  const picks=[{frame:1},{frame:2}];
  await direct(randomUUID(),'select',picks);
  const edits=new Map();
  for(const {frame,id} of (await db.query(
    'select frame,id from photos.jobs where owner_id=$1 and frame is not null',[owner])).rows) {
    const f=plan[frame-1];
    edits.set(f.edit,id);
    await db.query("insert into storage.objects(bucket_id,name,metadata) values ('photos',$1,$2)",
      [owner+'/'+id+'/raw/0.arw',JSON.stringify({size:f.bytes})]);
  }
  const render=async()=>{
    for(const f of plan.filter(f=>f.edit)) {
      const args=[owner,edits.get(f.edit)];
      await db.query("update photos.jobs set stage='developing',result_sha256=$3 where owner_id=$1 and id=$2",
        [...args,f.result_sha256]);
      await db.query('update photos.jobs set rendered=true where owner_id=$1 and id=$2',args);
      await db.query(`insert into storage.objects(bucket_id,name) select 'photos',photos.export_path(j,k)
        from photos.jobs j cross join unnest(array['result','review']) k where j.owner_id=$1 and j.id=$2`,args);
    }
  };
  await render();
  await direct(randomUUID(),'reedit',picks);
  await render();
  await direct(revision,'final',picks.map(p=>({...p,decision:'review',score_tenths:88})));
  const translate = f=>{
    if(f.edit===null) return f;
    assert.ok(edits.has(f.edit));
    return {...f,edit:edits.get(f.edit)};
  };
  let lock,wireLock,receipts=0;
  for(const {op,args} of calls.slice(1)){
    if(op==='photo_lock_v1') args.p_decisions=args.p_decisions.map(translate);
    if(op==='photo_export_v1'){
      wireLock ??= args.p_lock;
      assert.ok(lock && args.p_lock===wireLock);
      args.p_lock=lock;
      args.p_identity=translate(args.p_identity);
    }
    const result=await run(op,args);
    if(op==='photo_lock_v1'){
      lock ??= result;
      assert.equal(result,lock);
    } else if(op==='photo_export_v1'){
      assert.equal(result.dispatch,args.p_action==='start');
      assert.equal(result.receipt,args.p_receipt);
      if(args.p_action==='saved') receipts++;
    } else if(op==='photo_history_v1') assert.equal(result[0].batch,batch);
    else {
      assert.equal(result.owner,owner);
      assert.equal(result.lock,lock??null);
      assert.equal(result.can_delete,false);
      assert.equal(result.frames[2].result,null);
    }
  }
  const final=await run('photo_retained_v1',{p_owner:owner,p_batch:batch});
  assert.ok(receipts>0);
  assert.equal(final.frames.filter(f=>f.write==='saved').length,receipts);
  assert.equal(final.frames[2].decision,'reject');
  assert.equal(final.frames[1].registered_complete,receipts===2);
  console.log('PASS',calls.length,'native requests, durable receipts',receipts,', rejected original retained');
}

try {
  await db.exec(await read('./photo-evidence-fixture.sql'));
  const migrations = new URL('../supabase/migrations/',import.meta.url);
  for(const name of (await readdir(migrations)).filter(n=>n.endsWith('.sql')).sort())
    await db.exec(await read('../supabase/migrations/'+name));
  await db.exec(await read('../photos/custody/contract.sql'));
  let count=0;
  for(const test of tests) for(const file of test.attachments){
    if(!/^synthetic-(retained|photokit)-rpcs/.test(file.suggestedHumanReadableName)) continue;
    assert.match(file.exportedFileName,/^[0-9A-Fa-f-]+\.json$/);
    await replay(JSON.parse(await readFile(dir+'/'+file.exportedFileName,'utf8')));
    count++;
  }
  assert.ok(count>0,'No synthetic native RPCs found');
} finally { await db.close(); }
