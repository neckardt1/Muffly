import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {EventEmitter,once} from 'node:events';
import {test} from 'node:test';
import {PGlite} from '@electric-sql/pglite';
import {bootstrap} from '../../web/tests/paired-habit-browser.mjs';
import {acknowledge,queue,sendDue} from '../../../ops/muffly-push.mjs';

async function fixture(t) {
  const db = new PGlite();
  t.after(() => db.close());
  await bootstrap(db);
  const a=randomUUID(), b=randomUUID(), device=randomUUID(), token='a'.repeat(64);
  await db.exec('create table auth.sessions(id uuid primary key,user_id uuid,oauth_client_id uuid,not_after timestamptz)');
  for (const user of [a,b]) {
    await db.query('insert into auth.users(id) values ($1)',[user]);
    await db.query('insert into auth.sessions(id,user_id) values ($1,$1)',[user]);
  }
  const as = (owner,sql,args=[],session=owner) => db.transaction(async tx => {
    await tx.exec('set local role authenticated');
    await tx.query("select set_config('request.jwt.claim.sub',$1,true)",[owner]);
    await tx.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({
      sub:owner,session_id:session,role:'authenticated',aud:'authenticated',is_anonymous:false
    })]);
    return tx.query(sql,args);
  });
  return {db,as,a,b,device,token};
}

test('device registration, reminders and photo readiness stay with the current account', async t => {
  const {db,as,a,b,device,token}=await fixture(t);
  const register = (owner,value) => as(owner,'select public.muffly_device($1,$2)',[device,value]);
  const pending = async hour => (await db.query(`select kind from muffly_push.pending(
    ((now() at time zone 'America/Los_Angeles')::date + $1::time) at time zone 'America/Los_Angeles')
    order by kind`, [hour])).rows.map(r=>r.kind);
  await assert.rejects(register(a,'invalid'));
  await register(a,token);
  await register(b,null);
  assert.deepEqual(await pending('08:30'),[]);
  await db.query("insert into flashcards_private.cards(owner_id,front,back,due_at) values($1,'Test','Test',now()-interval '2 days')",[a]);
  assert.deepEqual(await pending('07:30'),[]);
  assert.deepEqual(await pending('08:30'),[], 'due cards alone are not a notification');
  const round=randomUUID();
  await db.query('insert into flashcards_private.practice_rounds(owner_id,round_id) values($1,$2)',[a,round]);
  await db.query('insert into muffly_daily.days(owner_id,day) values($1,flashcards_private.study_day(now()))',[a]);
  await db.query("insert into muffly_daily.actions(owner_id,day,kind,target) values($1,flashcards_private.study_day(now()),'practice',$2)",[a,round]);
  assert.deepEqual(await pending('08:30'),['habits']);
  await db.exec("update muffly_push.devices set reminded=flashcards_private.study_day(now())");
  assert.deepEqual(await pending('08:30'),[]);
  await db.query("insert into photos.jobs(owner_id,id,formats) values($1,$2,array['nef'])",[a,randomUUID()]);
  await db.exec("update photos.jobs set stage='ready'");
  const photo = async () => (await db.query("select kind from muffly_push.pending() where kind='photos'")).rows.length;
  assert.equal(await photo(),1);
  await register(a,token);
  assert.equal(await photo(),1);
  await register(b,token);
  assert.equal(await photo(),0);
  assert.deepEqual(await pending('08:30'),[]);
  await register(b,null);
  assert.equal((await db.query("select * from muffly_push.devices")).rows.length,0);
  await assert.rejects(db.exec("set role authenticated; select * from muffly_push.pending()"));
});

test('Dot sends only fresh opted-in notices and keeps acceptance separate from reading', async t => {
  const {db,as,a,b,device,token}=await fixture(t);
  const register=(owner,id,value)=>as(owner,'select public.muffly_device($1,$2,false,true)',[id,value]);
  const toggle=(owner,on)=>as(owner,'select public.muffly_alerts($1,$2)',[device,on]);
  const publish=async (owner,alert=true,delay='0 seconds')=>{
    const id=randomUUID();
    await db.query(`insert into muffly_private.notifications(owner_id,id,title,body,target,alert,at)
      values($1,$2,'private title','private body','private-target',$3,now()+$4::interval)`,[owner,id,alert,delay]);
    return id;
  };
  const run=async sql=>{
    const {rows}=await db.query(sql);
    return rows.length ? JSON.stringify(Object.values(rows[0])[0]) : '';
  };
  const pending=async ()=>JSON.parse(await run(queue)).filter(row=>row.kind==='dot');
  const skip=row=>sendDue(row,()=>assert.fail('stale push'),run,()=>assert.fail('network'));
  await assert.rejects(toggle(a,true),{code:'42501'});
  await as(a,'select public.muffly_device($1,$2,true)',[device,token]); // legacy client
  await publish(a,true,'-1 minute');
  assert.deepEqual(await pending(),[]);
  await assert.rejects(toggle(b,true),{code:'42501'});
  await assert.rejects(as(a,'select * from muffly_push.dot_pending()'),{code:'42501'});
  await toggle(a,true);
  const second=randomUUID();
  await register(a,second,'e'.repeat(64));
  await register(b,randomUUID(),'c'.repeat(64));
  await db.query(`insert into muffly_private.apps(owner_id,id,title,badge,replaces,html) values
    ($1,'tasks','Tasks',90,null,null),($1,'brief','Brief',2,'tasks','screen'),($1,'recall','Habits',3,null,null)`,[a]);
  const one=await publish(a), two=await publish(a), other=await publish(b);
  await publish(a,false);
  await publish(a,true,'1 hour');
  const rows=await pending();
  assert.equal(rows.length,5);
  const first=rows.find(r=>r.stamp===one && r.installation===device);
  assert.equal(first.badge,9); // four unread due, plus 2 and 3 on visible apps
  assert.equal(rows.find(r=>r.stamp===other).badge,1);
  assert(!JSON.stringify(rows).includes('private'));
  await as(a,'select public.muffly_read($1,$2)',[a,two]);
  await skip(rows.find(r=>r.stamp===two));
  const request=new EventEmitter();
  request.end=data=>request.emit('posted',JSON.parse(data));
  const posted=once(request,'posted');
  const delivery=sendDue(first,()=>'stub',run,()=>Object.assign(new EventEmitter(),{setTimeout(){},close(){},request:()=>request}));
  const [payload]=await posted;
  assert.equal(payload.aps.badge,8,'badge refreshed after another notice was read');
  await as(a,'select public.muffly_device($1,$2,true,true)',[device,token]);
  const refreshed=(await pending()).find(r=>r.installation===device);
  assert.notEqual(refreshed.seen,first.seen);
  assert.equal(refreshed.binding,first.binding);
  await skip(first); // stale preflight still fenced, even on the same binding
  request.emit('response',{':status':200});
  request.emit('end');
  await delivery;
  await skip(refreshed); // APNs accepted the POST across the same-device refresh
  await skip(first);
  await db.exec(acknowledge(first,'sent'));
  assert.deepEqual((await pending()).filter(r=>r.stamp===one).map(r=>r.installation),[second]);
  assert.equal((await db.query('select read_at from muffly_private.notifications where id=$1',[one])).rows[0].read_at,null);

  const stale=await publish(a);
  const old=(await pending()).find(r=>r.stamp===stale && r.installation===device);
  await register(a,device,'d'.repeat(64));
  await skip(old);
  await db.exec(acknowledge(old,'retire'));
  await db.exec(acknowledge(old,'sent'));
  const rotated=(await pending()).find(r=>r.installation===device);
  assert.equal(rotated.stamp,stale);
  assert.equal(rotated.token,'d'.repeat(64));
  await toggle(a,false);
  await skip(rotated);
  await publish(a,true,'-1 second');
  await toggle(a,true);
  assert(!(await pending()).some(r=>r.installation===device),'no backlog from disabled period');
  const removed=await publish(a);
  const deleted=(await pending()).find(r=>r.stamp===removed);
  await db.query('delete from muffly_private.notifications where id=$1',[removed]);
  await skip(deleted);
  const moved=await publish(a);
  const deferred=(await pending()).find(r=>r.stamp===moved);
  await db.query("update muffly_private.notifications set at=now()+interval '1 day' where id=$1",[moved]);
  await skip(deferred);
  const current=await publish(a);
  const previous=(await pending()).find(r=>r.installation===device && r.stamp===current);
  await register(b,device,'d'.repeat(64));
  await skip(previous);
  await db.exec(acknowledge(previous,'retire'));
  await assert.rejects(toggle(a,true),{code:'42501'});
  await publish(b);
  assert.equal((await pending()).find(r=>r.installation===device).badge,2);
  assert.equal((await db.query("select count(*) from muffly_push.dot_pending(now()+interval '2 days')")).rows[0].count,0);
  await db.query("update muffly_push.devices set seen=now()-interval '91 days' where installation=$1",[device]);
  assert(!(await pending()).some(r=>r.installation===device));
  await assert.rejects(toggle(b,true),{code:'42501'});
});

test('Dot opt-in follows one live browser session and never exports that session', async t => {
  const {db,as,a,b,device,token}=await fixture(t);
  const session=randomUUID();
  await db.query('insert into auth.sessions(id,user_id) values ($1,$2)',[session,a]);
  const register=(sid,value=token,sandbox=false)=>as(a,'select public.muffly_device($1,$2,$3,true)',
    [device,value,sandbox],sid);
  const toggle=sid=>as(a,'select public.muffly_alerts($1,true)',[device],sid);
  const current=async ()=>(await db.query('select * from muffly_push.dot_pending()')).rows;
  const publish=()=>db.query("insert into muffly_private.notifications(owner_id,title,alert) values($1,'Test',true)",[a]);
  await assert.rejects(register(b),{code:'42501'});
  await register(session);
  await publish();
  const [initial]=await current();
  assert(initial.binding);
  assert(!JSON.stringify(initial).includes(session));
  assert(!JSON.stringify(initial).includes(a));
  await register(session,token,true);
  const [sandbox]=await current();
  assert.notEqual(sandbox.binding,initial.binding);
  await register(session,'d'.repeat(64),true);
  const [rotated]=await current();
  assert.notEqual(rotated.binding,sandbox.binding);
  await toggle(session);
  assert.equal((await current())[0].binding,rotated.binding);
  await db.query("update auth.sessions set not_after=now() where id=$1",[session]);
  assert.deepEqual(await current(),[]);
  await assert.rejects(toggle(session),{code:'42501'});
  await db.query("update auth.sessions set not_after=null,oauth_client_id=gen_random_uuid() where id=$1",[session]);
  assert.deepEqual(await current(),[]);
  await db.query("update auth.sessions set oauth_client_id=null,user_id=$2 where id=$1",[session,b]);
  assert.deepEqual(await current(),[]);
  await db.query("delete from auth.sessions where id=$1",[session]);
  await db.exec(acknowledge(rotated,'sent'));
  assert.deepEqual((await db.query('select * from muffly_push.dot_accepted')).rows,[]);
  assert.deepEqual(await current(),[]);
  await toggle(a);
  assert.deepEqual(await current(),[],'renewing consent cannot replay a revoked session’s backlog');
  await publish();
  const [renewed]=await current();
  assert.notEqual(renewed.binding,rotated.binding);
  await db.query('insert into auth.sessions(id,user_id) values ($1,$2)',[session,a]);
  await register(session,'d'.repeat(64),true);
  assert.deepEqual(await current(),[],'registration in a different session also starts fresh');
  await publish();
  assert.notEqual((await current())[0].binding,renewed.binding);
});
