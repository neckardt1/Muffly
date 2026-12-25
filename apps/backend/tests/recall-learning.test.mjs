import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';
import { bootstrap, fixtureGrader, rpc } from '../../web/tests/paired-habit-browser.mjs';

async function fixture(t) {
  const db = new PGlite();
  t.after(() => db.close());
  await bootstrap(db);
  const owner = randomUUID(), other = randomUUID();
  await db.query('insert into auth.users(id) values ($1),($2)', [owner, other]);
  const call = async (name, args = {}) => (await rpc(db, owner, name, args))[0][name];
  const schedule = async id => (await db.query(
    'select due_at,last_review_at,scheduler_state,revision,active from flashcards_private.cards where owner_id=$1 and id=$2',
    [owner,id])).rows[0];
  const card = async (front,when = '1 day') => (await db.query(
    "insert into flashcards_private.cards(owner_id,front,back,due_at) values($1,$2,'Fixture',now()-$3::interval) returning id",
    [owner,front,when])).rows[0].id;
  const start = (size = 5) => call('recall_start_study_set', {p_id:randomUUID(),p_guided:false,p_size:size});
  const learn = (id,operation='next',event) => call('recall_learning_round',
    {p_id:id,p_operation:operation,...(event ? {p_event:event} : {})});
  const grader = fixtureGrader(db,owner,'fixture');
  const grade = async (item, grade, time = new Date()) => grader(new Request('https://fixture.invalid/grade', {
    method:'POST', headers:{Authorization:'Bearer fixture'}, body:JSON.stringify({
      card_id:item.card_id,revision:item.revision,review_id:item.event_id,grade,reviewed_at:time.toISOString()
    })
  }));
  return {db,owner,other,call,card,start,learn,grade,schedule};
}

test('due steps interleave, Learn Ahead is opt-in, and Undo restores the pre-grade schedule', async t => {
  const {db,owner,other,card,start,learn,grade,schedule,call} = await fixture(t);
  const a = await card('Earlier', '2 days'), b = await card('Later');
  const set = await start();
  const [first,second] = (await learn(set)).items;
  assert.deepEqual([first.card_id,second.card_id],[a,b]);
  const when = Date.now();
  assert.equal((await grade(first,'miss',new Date(when-75_000))).status,200);
  const afterMiss = await learn(set);
  assert.equal(afterMiss.items.length,2,'do not force the last card back to back');
  assert.equal((await learn(set,'ahead',first.event_id)).items.length,2,'there is other work available');
  assert.equal((await grade(second,'medium',new Date(when-2000))).status,200);
  const afterGood = await schedule(b);
  const afterBoth = await learn(set);
  const retry = afterBoth.items.at(-1);
  assert.equal(retry.card_id,a);
  assert.equal(retry.revision,1);
  assert.equal(retry.returning_card,true);
  assert.deepEqual((await learn(set)).items,afterBoth.items);
  assert.equal((await grade(retry,'easy',new Date(when))).status,200);
  const offer = await learn(set);
  assert.equal(offer.waiting,second.event_id,'a freshly learned Good card can earn a retry');
  assert.equal(+afterGood.due_at,when-2000+600_000);
  assert.equal(offer.items.length,3,'merely reading the offer does not create another attempt');
  const accepted = await learn(set,'ahead',offer.waiting);
  assert.equal(accepted.items.length,4);
  const early = accepted.items.at(-1);
  assert.equal(early.card_id,b);
  assert.deepEqual((await learn(set,'ahead',offer.waiting)).items,accepted.items);
  const gradeTime = new Date(when+5);
  assert.equal((await grade(early,'easy',gradeTime)).status,200);
  const done = await learn(set);
  assert.equal(done.waiting,null);
  assert.equal(done.undo,early.event_id);
  await assert.rejects(learn(set,'undo',first.event_id),{code:'PT409'});
  for (const op of ['next','undo','aside','ahead']) {
    const args = {p_id:set,p_operation:op,...(op==='next'?{}:{p_event:early.event_id})};
    await assert.rejects(rpc(db,other,'recall_learning_round',args),{code:'PT404'});
    await assert.rejects(rpc(db,other,'recall_learning_round',{...args,p_owner:owner}),{code:'42501'});
  }
  const undone = await learn(set,'undo',early.event_id);
  assert.deepEqual(await schedule(b),{...afterGood,revision:3});
  assert.equal(undone.items.at(-1).revision,3);
  assert.deepEqual((await learn(set,'undo',early.event_id)).items,undone.items,'lost correction receipt is safe to retry');
  assert.equal((await grade(early,'easy',gradeTime)).status,409);
  assert.equal((await grade(undone.items.at(-1),'easy',new Date(when+10))).status,200);
  const home = await call('recall_study_home');
  assert.equal(home.rounds[0].total,2);
  assert.equal(home.rounds[0].answered,2);
  assert.equal(home.rounds[0].attempts,4);
  assert.equal((await db.query('select count(*)::int n from flashcards_private.reviews where owner_id=$1',[owner])).rows[0].n,4);
  await rpc(db,owner,'recall_finish_round',{p_owner:owner,p_round_id:set});
  await assert.rejects(learn(set,'undo',undone.items.at(-1).event_id),{code:'PT409'});
});

test('undo of the first grade restores a pristine card and set-aside never grades it', async t => {
  const {db,owner,card,start,learn,grade,schedule,call} = await fixture(t);
  const id = await card('Pristine');
  const original = await schedule(id);
  const set = await start(1);
  const [prompt] = (await learn(set)).items;
  assert.equal((await grade(prompt,'easy')).status,200);
  assert.equal((await call('recall_study_home')).learning.introduced,1);
  const restored = (await learn(set,'undo',prompt.event_id)).items.at(-1);
  assert.deepEqual(await schedule(id),{...original,revision:2});
  assert.equal((await call('recall_study_home')).learning.introduced,0);
  assert.equal((await grade(restored,'miss')).status,200,'a restored new card still uses the new-card scheduler');
  const beforeAside = await schedule(id);
  const again = (await learn(set,'ahead',restored.event_id)).items.at(-1);
  await learn(set,'aside',again.event_id);
  assert.deepEqual(await schedule(id),beforeAside);
  assert.equal((await learn(set)).waiting,null);
  assert.deepEqual((await call('recall_study_home')).learning.aside,[id]);
  assert.equal((await grade(again,'easy')).status,409);
  assert.equal((await call('recall_study_home')).today_recalls,1);
  await db.query("update flashcards_private.cards set buried_on=buried_on-1,due_at=now()-interval '1 minute' where id=$1",[id]);
  assert.equal((await call('recall_study_home')).recalls,1,'next-day eligibility even while the original set stays open');
  assert.equal((await learn(set)).waiting,null);
  assert.equal((await rpc(db,owner,'recall_study_manifest',{p_id:await start(1)}))[0].card_id,id);
});

test('the owner-wide introduction cap reserves slots across sets and studied cards come first', async t => {
  const {db,owner,other,card,start,call,grade,learn} = await fixture(t);
  const studied = await card('Review','100 days');
  const firstExposure = {card_id:studied,event_id:randomUUID(),revision:0};
  assert.equal((await grade(firstExposure,'easy',new Date(Date.now()-90*86400000))).status,200);
  for (let i=0;i<5;i++) await card('New '+i,'200 days');
  await assert.rejects(rpc(db,other,'recall_set_new_limit',{p_owner:owner,p_limit:0}),{code:'42501'});
  await assert.rejects(call('recall_set_new_limit',{p_limit:-1}),{code:'22023'});
  await call('recall_set_new_limit',{p_limit:0});
  assert.equal((await call('recall_study_home')).recalls,1);
  await call('recall_set_new_limit',{p_limit:2});
  const one = await start(2);
  const items = (await learn(one)).items;
  assert.equal(items[0].card_id,studied,'overdue review precedes even older never-seen cards');
  const two = await start(2);
  assert.equal((await learn(two)).items.length,1);
  assert.equal(await start(),null);
  await call('recall_set_new_limit',{p_limit:0});
  assert.equal((await learn(one)).items.length,2,'a lower limit preserves an open reservation');
  assert.equal((await grade(items[1],'medium')).status,200);
  assert.equal((await call('recall_study_home')).learning.introduced,1);
  assert.equal(await start(),null,'grading a reserved card does not free another slot');
  await call('recall_set_new_limit',{p_limit:2});
  await call('recall_release_study_set',{p_id:two});
  assert.equal((await call('recall_study_home')).recalls,1);
});

test('retention counts the first retrieval per card per Pacific day and repeated miss days flag a rewrite', async t => {
  const {db,other,card,schedule,grade,call} = await fixture(t);
  const weak = await card('Rewrite'), strong = await card('Remembered');
  const noon = new Date(); noon.setUTCHours(20,0,0,0);
  const answer = async (id,rating,days,minutes=0) => {
    const {revision} = await schedule(id);
    assert.equal((await grade({card_id:id,revision,event_id:randomUUID()},rating,new Date(+noon-days*86400000+minutes*60000))).status,200);
  };
  for (const id of [weak,strong]) await answer(id,'easy',5);
  for (const day of [3,2,1]) {
    await answer(weak,'miss',day);
    await answer(weak,'miss',day,2);
    await answer(weak,'medium',day,4);
    if (day===2) assert.deepEqual((await call('recall_study_home')).learning.rewrite,[]);
  }
  await answer(strong,'medium',1);
  const stats = (await call('recall_study_home')).learning;
  assert.deepEqual([stats.retained,stats.tested],[1,4]);
  assert.deepEqual(stats.rewrite,[weak]);
  assert.equal((await schedule(weak)).active,true);
  const their = (await rpc(db,other,'recall_study_home'))[0].recall_study_home.learning;
  assert.deepEqual([their.retained,their.tested,their.rewrite],[0,0,[]]);
});

test('a shared completion preserves recall order and leaves out deliberate corrections', async t => {
  const {db,owner,card,start,learn,grade,call} = await fixture(t);
  await db.query('select public.habit_notify_subscribe_automatic($1)',[{
    owner_id:owner,id:'local',url:'https://fixture.invalid',secret:'synthetic',share_items:true,
    expires_at:new Date(Date.now()+3600000).toISOString()
  }]);
  const ids = [];
  for (const [i,front] of ['Early','Spacer','Aside','Corrected'].entries()) ids.push(await card(front,(4-i)+' days'));
  const set=await start(4);
  const [a,b,c,d]=(await learn(set)).items;
  const now=Date.now();
  assert.equal((await grade(a,'miss',new Date(now-80_000))).status,200);
  assert.equal((await grade(b,'easy',new Date(now-4_000))).status,200);
  const retry=(await learn(set)).items.at(-1);
  assert.equal(retry.card_id,a.card_id);
  assert.equal((await grade(retry,'easy',new Date(now-3_000))).status,200);
  await learn(set,'aside',c.event_id);
  assert.equal((await grade(d,'medium',new Date(now-2_000))).status,200);
  const corrected=(await learn(set,'undo',d.event_id)).items.at(-1);
  assert.equal((await grade(corrected,'easy',new Date(now-1000))).status,200);
  const saved=(await call('recall_study_home')).rounds[0];
  assert.deepEqual([saved.total,saved.answered,saved.attempts,saved.superseded],[4,3,4,0]);
  const finished=await learn(set,'finish');
  assert(finished.items[0].finished_at);
  assert.deepEqual((await learn(set,'finish')).items,finished.items);
  const [{delivery_id}]=(await db.query('select delivery_id from habit_notify.deliveries where owner_id=$1 and round_id=$2',[owner,set])).rows;
  const [{result}]=(await db.query("select public.habit_notify_rpc('claim',$1) as result",[{delivery_id}])).rows;
  assert.deepEqual([result.review_count,result.superseded_count],[4,0]);
  assert.deepEqual(result.items.map(i=>[i.position,i.card_id]),[[0,ids[0]],[1,ids[1]],[2,ids[0]],[3,ids[3]]]);
});

test('card feedback replays once, stays private and leaves the schedule intact', async t => {
  const {db,owner,other,call,card,schedule} = await fixture(t);
  const id = await card('A cue');
  const original = await schedule(id);
  const args = {p_id:randomUUID(),p_card:id,p_kind:'comment',p_note:'Clarify the cue'};
  for (let i=0;i<2;i++) assert.equal(await call('recall_feedback',args),args.p_id);
  await assert.rejects(call('recall_feedback',{...args,p_note:'Different'}));
  await assert.rejects(rpc(db,other,'recall_feedback',args));
  await assert.rejects(rpc(db,other,'recall_feedback',{...args,p_owner:owner}));
  await call('recall_feedback',{...args,p_id:randomUUID(),p_kind:'humanify',p_note:''});
  assert.equal((await call('recall_study_home')).learning.feedback.length,2);
  assert.deepEqual((await rpc(db,other,'recall_study_home'))[0].recall_study_home.learning.feedback,[]);
  assert.deepEqual(await schedule(id),original);
});
