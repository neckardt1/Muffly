import assert from "node:assert/strict";
import test from "node:test";
import { randomUUID } from "node:crypto";
import { PGlite } from "@electric-sql/pglite";
import { bootstrap } from "../../web/tests/paired-habit-browser.mjs";

test("Daily Home resolves live records, isolates accounts, preserves skips, and separates pins from punts", async t => {
  const db=new PGlite();
  t.after(()=>db.close());
  await bootstrap(db);
  const [a,b]=[randomUUID(),randomUUID()];
  await db.query("insert into auth.users(id) values($1),($2)",[a,b]);
  async function asUser(owner,sql,params=[]) {
    return db.transaction(async tx=>{
      await tx.exec("set local role authenticated");
      await tx.query("select set_config('request.jwt.claims',$1,true),set_config('request.jwt.claim.sub',$2,true)",
        [JSON.stringify({sub:owner,role:"authenticated",aud:"authenticated",is_anonymous:false}),owner]);
      return (await tx.query(sql,params)).rows;
    });
  }
  const read=async owner=>(await asUser(owner,"select public.daily_home($1) value",[owner]))[0].value;
  const snap=async owner=>(await asUser(owner,"select public.tasks_read($1) value",[owner]))[0].value;
  const day=(await read(a)).day;
  assert.equal((await read(a)).state,"unprepared");
  assert.deepEqual((await read(b)).actions,[]);
  const listA=(await snap(a)).lists[0].id, listB=(await snap(b)).lists[0].id;
  const [task,secret,urgent]=[randomUUID(),randomUUID(),randomUUID()];
  await db.query(`insert into tasks_private.items(id,list_id,created_by,request_id,title,deadline_date)
      values($1,$2,$3,$1,'Fixture task',null),($4,$5,$6,$4,'Private problem',null),
      ($7,$2,$3,$7,'Real deadline',$8::date)`,[task,listA,a,secret,listB,b,urgent,day]);
  await asUser(a,"select public.tasks_focus($1,$2,'promoted')",[a,task]);
  assert.equal((await read(a)).fallback_tasks[0].id,task);
  assert.equal((await read(a)).urgent_tasks[0].id,urgent);
  const promoteReceipt=(await asUser(a,"select public.tasks_change($1,$2,1,'edited',$3) receipt",
    [a,task,JSON.stringify({plannedDate:"2099-01-01",plannedTime:null})]))[0].receipt;
  assert.equal((await snap(a)).focus.find(f=>f.taskId===task).punted,true);
  assert.equal((await read(a)).fallback_tasks.length,0);
  await asUser(a,"select public.tasks_undo($1,$2)",[a,promoteReceipt]);
  assert.equal((await snap(a)).focus.find(f=>f.taskId===task).punted,undefined);
  assert.equal((await read(a)).fallback_tasks[0].id,task);
  await asUser(a,"select public.tasks_change($1,$2,1,'edited',$3)",
    [a,urgent,JSON.stringify({plannedDate:"2099-01-01",plannedTime:null})]);
  assert.equal((await read(a)).urgent_tasks[0].id,urgent,"future plan never hides a real deadline");

  const card=(await db.query("insert into flashcards_private.cards(owner_id,front,back) values($1,'Fixture','Answer') returning id",[a])).rows[0].id;
  const round=(await asUser(a,"select public.recall_start_study_set($1,$2,1,true) id",[a,randomUUID()]))[0].id;
  assert(round);
  assert.equal((await read(a)).practice.status,"resume");
  const device=randomUUID();
  await db.query("insert into muffly_push.devices(installation,owner_id,token,sandbox) values($1,$2,$3,true)",[device,a,"a".repeat(64)]);
  const morning=()=>db.query("select * from muffly_push.pending(($1::date+time '08:30') at time zone 'America/Los_Angeles') where kind='habits'",[day]);
  assert.equal((await morning()).rows.length,0,"no raw due reminder without a prepared action");

  await db.query("insert into muffly_daily.days(owner_id,day,quiet) values($1,$2,false),($3,$2,true)",[a,day,b]);
  const [taskAction,practiceAction,otherAction,siteAction]=[randomUUID(),randomUUID(),randomUUID(),randomUUID()];
  const slug="private-fixture-"+randomUUID().slice(0,8);
  await db.query("insert into public.sites(slug,title,owner_id) values($1,'Fixture site',$2)",[slug,b]);
  await db.query(`insert into muffly_daily.actions(owner_id,day,id,position,kind,target,context)
     values($1,$2,$3,0,'task',$4,'Small first step'),($1,$2,$5,1,'practice',$6,null),
       ($1,$2,$7,2,'task',$8,'Never visible'),($1,$2,$9,3,'site',$10,null)`,
    [a,day,taskAction,task,practiceAction,round,otherAction,secret,siteAction,slug]);
  let plan=await read(a);
  assert.equal(plan.state,"prepared");
  assert.deepEqual(plan.actions.map(action=>action.target),[task,round],"omit inaccessible records");
  assert.equal(plan.actions[0].context,"Small first step");
  assert.equal(plan.actions[1].total,1);
  assert.equal((await read(b)).state,"quiet");
  // An old account can have Tasks and a plan without a practice deck.
  const removed=await db.query("delete from flashcards_private.app_owner where owner_id=$1 returning owner_id",[b]);
  assert.equal(removed.rows.length,1);
  await db.query("update tasks_private.items set deadline_date=$1 where id=$2",[day,secret]);
  const noDeck=await read(b);
  assert.equal(noDeck.state,"quiet");
  assert.equal(noDeck.practice.status,"empty");
  assert.equal(noDeck.urgent_tasks[0].id,secret);
  await db.query("update muffly_daily.days set quiet=false where owner_id=$1 and day=$2",[b,day]);
  await db.query("insert into muffly_daily.actions(owner_id,day,kind,target) values($1,$2,'task',$3)",[b,day,secret]);
  assert.deepEqual((await read(b)).actions.map(row=>row.target),[secret]);
  assert.equal((await morning()).rows.length,1);
  // A quiet tomorrow and a prepared today have the exact same task/card rows.
  // Advance only the fixture's Pacific civil day, not the records or scheduler.
  const beforeTasks=(await snap(a)).tasks;
  await db.query("insert into muffly_daily.days(owner_id,day,quiet) values($1,$2::date+1,true)",[a,day]);
  await db.exec(`create or replace function flashcards_private.study_day(at_time timestamptz)
    returns date language sql immutable set search_path='' as $$ select (at_time at time zone 'America/Los_Angeles')::date + 1 $$`);
  const quiet=await read(a);
  assert.equal(quiet.state,"quiet");
  assert.notEqual(quiet.day,day);
  assert.deepEqual(quiet.actions,[]);
  assert.equal(quiet.urgent_tasks[0].id,urgent,"real commitments remain accessible on quiet days");
  assert.deepEqual((await snap(a)).tasks,beforeTasks);
  await db.exec(`create or replace function flashcards_private.study_day(at_time timestamptz)
    returns date language sql immutable set search_path='' as $$ select (at_time at time zone 'America/Los_Angeles')::date $$`);
  assert.equal((await read(a)).actions[0].context,"Small first step");
  await assert.rejects(asUser(b,"select public.daily_home($1)",[a]),{code:"42501"});
  await assert.rejects(asUser(b,"select public.daily_action_feedback($1,$2,$3,'later')",[b,day,taskAction]),{code:"PT404"});
  await assert.rejects(asUser(b,"select * from muffly_daily.actions"),{code:"42501"});
  await asUser(a,"select public.daily_action_feedback($1,$2,$3,'later')",[a,day,taskAction]);
  assert.equal((await read(a)).actions[0].status,"later");
  await asUser(a,"select public.daily_action_feedback($1,$2,$3,'reset')",[a,day,taskAction]);
  await assert.rejects(asUser(a,"select public.daily_action_feedback($1,$2,$3,'done')",[a,day,taskAction]),{code:"PT404"});
  const version=(await snap(a)).tasks.find(x=>x.id===task).version;
  await asUser(a,"select public.tasks_change($1,$2,$3,'completed')",[a,task,version]);
  assert.equal((await read(a)).actions[0].status,"done","actual completion wins");
  await asUser(a,"select public.daily_practice_skip($1,$2)",[a,day]);
  await asUser(a,"select public.daily_practice_skip($1,$2)",[a,day]);
  plan=await read(a);
  assert.equal(plan.practice.status,"skipped");
  assert.equal(plan.actions[1].status,"later");
  assert.equal((await morning()).rows.length,0);
  const stillOpen=(await db.query("select finished_at from flashcards_private.practice_rounds where owner_id=$1 and round_id=$2",[a,round])).rows[0];
  assert.equal(stillOpen.finished_at,null,"skip guidance does not erase the bookmark");
  assert.equal((await db.query("select count(*)::int n from flashcards_private.cards where owner_id=$1 and id=$2",[a,card])).rows[0].n,1);
});
