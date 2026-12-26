import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {test} from 'node:test';
import {PGlite} from '@electric-sql/pglite';
import {bootstrap} from '../../web/tests/paired-habit-browser.mjs';

test('device registration, reminders and photo readiness stay with the current account', async t => {
  const db = new PGlite();
  t.after(() => db.close());
  await bootstrap(db);
  const a=randomUUID(), b=randomUUID(), device=randomUUID(), token='a'.repeat(64);
  await db.exec('create table auth.sessions(id uuid primary key,user_id uuid,oauth_client_id uuid,not_after timestamptz)');
  for (const user of [a,b]) {
    await db.query('insert into auth.users(id) values ($1)',[user]);
    await db.query('insert into auth.sessions(id,user_id) values ($1,$1)',[user]);
  }
  const register = (owner,value) => db.transaction(async tx => {
    await tx.exec('set local role authenticated');
    await tx.query("select set_config('request.jwt.claim.sub',$1,true)",[owner]);
    await tx.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({
      sub:owner,session_id:owner,role:'authenticated',aud:'authenticated',is_anonymous:false
    })]);
    await tx.query('select public.muffly_device($1,$2)',[device,value]);
  });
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
