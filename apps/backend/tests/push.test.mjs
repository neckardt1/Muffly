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

test('diagnostic push belongs to one opted-in production installation and login', async t => {
  const {db,as,a,b,device,token}=await fixture(t);
  const sid=randomUUID(), second=randomUUID();
  await db.query('insert into auth.sessions(id,user_id) values ($1,$2)',[sid,a]);
  const register=(sandbox=false,enabled=true,session=a)=>
    as(a,'select public.muffly_device($1,$2,$3,$4)',[device,token,sandbox,enabled],session);
  const request=async (user=a,owner=user,session=user)=>
    (await as(user,'select public.muffly_test_alert($1,$2) id',[owner,device],session)).rows[0].id;
  const inbox=async (user,session=user)=>
    (await as(user,'select public.muffly_shell($1) s',[user],session)).rows[0].s.notifications.map(n=>n.id);
  const pending=async ()=>(await db.query(
    'select installation, stamp, badge from muffly_push.dot_pending()')).rows;
  await assert.rejects(request(),{code:'42501'});
  await register(true);
  await assert.rejects(request(),{code:'42501'});
  await register(false,false);
  await assert.rejects(request(),{code:'42501'});
  await register();
  await assert.rejects(request(b),{code:'42501'});
  await assert.rejects(request(b,a),{code:'42501'});
  await assert.rejects(request(a,a,sid),{code:'42501'});
  await as(a,'select public.muffly_device($1,$2,false,true)',[second,'b'.repeat(64)],sid);
  await db.query(`insert into muffly_private.apps(owner_id,id,title,html,tier,badge) values
    ($1,'test-link','Hidden','screen','link',11),($1,'test-more','More','screen','secondary',3)`,[a]);
  const testID=await request();
  assert.equal(await request(),testID);
  assert.deepEqual(await pending(),[{installation:device,stamp:testID,badge:4}]);
  assert.deepEqual(await inbox(a),[testID]);
  assert.deepEqual(await inbox(a,sid),[]);
  assert.deepEqual(await inbox(b),[]);
  await db.query('insert into muffly_push.dot_accepted values ($1,$2)',[device,testID]);
  assert.equal(await request(),testID);
  assert.deepEqual(await pending(),[]);
  await db.query("update muffly_private.notifications set at=now()-interval '2 minutes' where id=$1",[testID]);
  const next=await request();
  assert.notEqual(next,testID);
  await db.query("insert into muffly_private.notifications(owner_id,title,alert) values ($1,'Ordinary',true)",[a]);
  assert.equal((await pending()).find(r=>r.installation===second).badge,4);
  assert.equal((await pending()).filter(r=>r.stamp===next).length,1);
  await register(false,true,sid);
  assert.equal((await pending()).filter(r=>r.stamp===next).length,0);
  assert.equal((await inbox(a)).includes(next),false);
  assert.equal((await inbox(a,sid)).includes(next),false);
  await db.query("update muffly_push.devices set seen=now()-interval '91 days' where installation=$1",[device]);
  await assert.rejects(request(a,a,sid),{code:'42501'});
});

test('only committed, due and unread alerts signal the provider, with no payload', async t => {
  const {db,a}=await fixture(t);
  const events=[];
  const stop=await db.listen('muffly_push_due',payload=>events.push(payload));
  await db.query(`insert into muffly_private.notifications(owner_id,title,at,alert) values
    ($1,'Scheduled',now()+interval '1 hour',true), ($1,'Quiet',now(),false)`,[a]);
  await db.exec("begin; update muffly_private.notifications set at=now(); rollback;");
  assert.deepEqual(events,[]);
  await db.exec("update muffly_private.notifications set at=now() where title='Scheduled'");
  assert.deepEqual(events,['']);
  await db.exec("update muffly_private.notifications set read_at=now()");
  assert.deepEqual(events,['']);
  await db.query("insert into muffly_private.notifications(owner_id,title,alert) values ($1,'Immediate',true)",[a]);
  assert.deepEqual(events,['','']);
  await stop();
});

test('previews are private until the final opted-in send, with a generic fallback and account isolation', async t => {
  const {db,as,a,b,device,token}=await fixture(t);
  const register=(owner,installation,key)=>as(owner,'select public.muffly_device($1,$2,false,true)',[installation,key]);
  await register(a,device,token);
  await register(b,randomUUID(),'b'.repeat(64));
  const publish=async(owner,title=null,body=null)=>(await db.query(
    `insert into muffly_private.notifications(owner_id,title,body,target,alert,push_title,push_body)
       values($1,'inbox only','private text','private-target',true,$2,$3) returning id`,[owner,title,body])).rows[0].id;
  const own=await publish(a,'Public title','Public text'), other=await publish(b,'Unrelated','Unrelated text');
  const generic=await publish(a);
  const changed=await publish(a,'Revoke','Old');
  const run=async sql=>{
    const {rows}=await db.query(sql);
    return rows.length ? JSON.stringify(Object.values(rows[0])[0]) : '';
  };
  const raw=await run(queue);
  assert.doesNotMatch(raw,/inbox only|private|Public|Unrelated|Revoke/);
  const rows=JSON.parse(raw), row=id=>rows.find(r=>r.stamp===id);
  const sent=[];
  const open=()=>Object.assign(new EventEmitter(),{setTimeout(){},close(){},request(){
    const req=new EventEmitter();
    req.end=data=>{
      assert.doesNotMatch(data,/inbox only|private|Unrelated|Revoke/);
      sent.push(JSON.parse(data));
      req.emit('response',{':status':200});
      req.emit('end');
    };
    return req;
  }});
  const send=r=>sendDue(r,()=>'mock',run,open);
  await send({...row(own),stamp:other});
  assert.equal(sent.length,0);
  await send(row(own));
  assert.deepEqual(sent[0].aps.alert,{title:'Public title',body:'Public text'});
  await send({...row(generic),push_title:'Revoke'});
  await db.query('update muffly_private.notifications set push_title=null,push_body=null where id=$1',[changed]);
  await send(row(changed));
  for (const p of sent.slice(1)) assert.deepEqual(p.aps.alert,{title:'Muffly',body:'You have a new message.'});
  assert.deepEqual(sent.map(x=>x.dotNotice),[own,generic,changed]);
  await send(row(own));
  assert.equal(sent.length,3);
  // Dot can reuse the exact inbox text, including punctuation and emoji.
  const full=(await db.query(`insert into muffly_private.notifications(owner_id,title,body,alert,push_title,push_body)
    values ($1,$2,$3,true,$2,nullif($3,'')) returning id`,[a,'Good morning','Let’s plan your day! ☀️'])).rows[0].id;
  await send(JSON.parse(await run(queue)).find(r=>r.stamp===full));
  assert.deepEqual(sent[3].aps.alert,{title:'Good morning',body:'Let’s plan your day! ☀️'});
  assert.equal(sent[3].dotNotice,full);
  const inbox=(await as(a,'select public.muffly_shell($1) s',[a])).rows[0].s.notifications;
  assert.equal(inbox.find(n=>n.id===own).body,'private text');
  assert.ok(!JSON.stringify(inbox).includes('Public text'));
  await assert.rejects(as(b,'select push_title from muffly_private.notifications'),{code:'42501'});
  await assert.rejects(publish(a,'x'.repeat(121)),{code:'23514'});
  await assert.rejects(publish(a,null,'y'.repeat(1001)),{code:'23514'});
});

test('one Home readiness receipt drives a quiet count, optional alert and clear', async t => {
  const {db,as,a,b,device,token}=await fixture(t);
  const sql=async (q,...args)=>(await db.query(q,args)).rows;
  const run=async q=>{
    const [v]=await sql(q);
    return v ? JSON.stringify(Object.values(v)[0]) : '';
  };
  const register=(owner,enabled)=>as(owner,'select public.muffly_device($1,$2,false,$3)',[device,token,enabled]);
  await register(a,true);
  await as(b,'select public.muffly_device($1,$2,false,true)',[randomUUID(),'b'.repeat(64)]);
  await sql(`insert into muffly_private.apps(owner_id,id,title,html,home,badge,tier) values
    ($1,'today','Today','<main/>',true,2,null), ($2,'today','Other','<main/>',true,8,null),
    ($1,'lab','Lab','<main/>',false,88,'link')`,a,b);
  await sql("insert into muffly_private.notifications(owner_id,title) values ($1,'Another item')",a);
  const shell=async actor=>(await as(actor,'select public.muffly_shell($1) s',[actor])).rows[0].s;
  const tile=async actor=>(await shell(actor)).apps.find(x=>x.id==='today');
  const pending=async()=>JSON.parse(await run(queue)).filter(r=>['badge','dot'].includes(r.kind));
  assert.deepEqual(await pending(),[]);
  await assert.rejects(as(a,'select * from muffly_push.badge_pending()'),{code:'42501'});
  const signals=[];
  const stop=await db.listen('muffly_push_due',s=>signals.push(s));
  const day="(now() at time zone 'America/Los_Angeles')::date";
  const morning=async()=> (await sql(`select muffly_private.home_ready($1,'today',${day}) id`,a))[0].id;
  const remind=async()=> (await sql(`select muffly_private.remind_home($1,'today',${day},'Morning','Ready?') id`,a))[0].id;
  await assert.rejects(as(a,`select muffly_private.home_ready($1,'today',${day})`,[a]),{code:'42501'});
  assert.equal((await sql(`select muffly_private.home_ready($1,'today',${day}-1) id`,a))[0].id,null);
  assert.equal(await remind(),null);
  const sent=[];
  const send=row=>sendDue(row,()=>'mock',run,()=>Object.assign(new EventEmitter(),{
    setTimeout(){},close(){},request(headers){
      const req=new EventEmitter();
      req.end=data=>{
        assert.equal(headers['apns-push-type'],'alert');
        assert.equal(headers['apns-expiration'],'0');
        assert.equal(headers['apns-collapse-id'],row.kind==='badge'?'badge':row.stamp);
        sent.push(JSON.parse(data)); req.emit('response',{':status':200}); req.emit('end');
      };
      return req;
    }
  }));
  const id=await morning();
  assert.equal(await morning(),null);
  assert.deepEqual(signals,['']);
  const [quiet]=await pending();
  assert.equal(quiet.kind,'badge');
  assert.equal(quiet.installation,device);
  assert.equal((await pending()).length,1);
  assert.equal((await tile(a)).ready,id);
  assert.equal((await tile(a)).badge,3);
  assert.equal((await shell(a)).notifications.length,1);
  assert.equal((await tile(b)).ready,null);
  await as(b,'select public.muffly_read($1,$2)',[b,id]);
  await send(quiet);
  await register(a,true);
  await send(quiet);
  assert.deepEqual(sent,[{aps:{badge:4}}]);
  assert.deepEqual(await pending(),[]);
  assert.equal((await tile(a)).ready,id);
  // Midnight clears the ready unit even if a device missed the alert.
  assert.deepEqual(await sql("select kind,badge from muffly_push.badge_pending(now()+interval '1 day')"),[{kind:'badge',badge:3}]);
  await as(a,'select public.muffly_read($1,$2)',[a,id]);
  assert.equal(await remind(),null);
  assert.equal(await morning(),null);
  assert.equal((await tile(a)).badge,2);
  assert.deepEqual(signals,['','']);
  await send((await pending())[0]);
  assert.deepEqual(sent.pop(),{aps:{badge:3}});
  assert.deepEqual(await pending(),[]);
  // Simulate the next morning, leaving the existing receipt in history.
  await sql('update muffly_private.notifications set home_day=home_day-1 where id=$1',id);
  const next=await morning();
  await send((await pending())[0]);
  assert.equal(await remind(),next);
  assert.equal(await remind(),null);
  const [alert]=await pending();
  assert.equal(alert.kind,'dot');
  assert.equal((await pending()).length,1);
  assert.equal((await tile(a)).badge,2);
  assert.equal((await tile(a)).ready,next);
  assert.equal((await shell(a)).notifications.length,2);
  await send(alert);
  await send(alert);
  assert.deepEqual(sent.pop(),{aps:{alert:{title:'Morning',body:'Ready?'},sound:'default',badge:4},
    muffly:'dot',dotNotice:next});
  assert.deepEqual(await pending(),[]);
  await sql("update muffly_private.apps set badge=0 where owner_id=$1 and home",a);
  await sql("update muffly_private.notifications set read_at=now() where owner_id=$1 and read_at is null",a);
  const [clear]=await pending();
  await send(clear);
  assert.deepEqual(sent.pop(),{aps:{badge:0}});
  assert.deepEqual(await pending(),[]);
  // A queued send is bound to this login, preference and current publication.
  await sql('update muffly_private.notifications set home_day=home_day-2 where id=$1',next);
  await morning();
  const [stale]=await pending();
  await sql("update muffly_private.apps set home=false where owner_id=$1",a);
  await send(stale);
  assert.equal(await remind(),null);
  await register(a,false);
  assert.deepEqual(await pending(),[]);
  await register(b,true);
  await send(stale);
  assert.deepEqual(await pending(),[]);
  assert.equal(sent.length,2);
  await stop();
});
