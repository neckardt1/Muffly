import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { checkLearningSession } from './hosted-scenarios/recall-learning.mjs';
import { checkBottomAction } from './mobile-layout.mjs';
import { fixtureGrader, openBrowser, rpc } from './paired-habit-browser.mjs';

async function checkDueRetryAfterReload(db, browser, origin, remote) {
  const owner = randomUUID();
  await db.query('insert into auth.users(id) values ($1)', [owner]);
  for (const [index, front] of ['First memory', 'Second memory', 'Third memory'].entries()) {
    await db.query(`insert into flashcards_private.cards(owner_id,front,back,due_at)
      values($1,$2,'Fixture answer',now()-interval '1 day'+$3*interval '1 second')`, [owner,front,index]);
  }
  const gate = Promise.withResolvers();
  const fault = { gradeGate: gate.promise };
  const {page,context} = await openBrowser(browser,origin,remote,db,owner,fault);
  const button = name => page.getByRole('button',{name,exact:true});
  const heading = name => page.getByRole('heading',{name,exact:true});
  try {
    await button('Start 3-prompt set').click();
    await heading('First memory').waitFor();
    await page.clock.setFixedTime(new Date(Date.now()-75_000));
    await button('Reveal answer').click();
    await button('Again').click();
    // The next known prompt is usable while the first network receipt is still outstanding.
    await heading('Second memory').waitFor();
    await button('Reveal answer').click();
    gate.resolve();
    await page.clock.setFixedTime(new Date());
    await button('Easy').click();
    await heading('First memory').waitFor();
    await page.reload();
    await button('Resume set').click();
    await heading('First memory').waitFor();
    await button('Reveal answer').click();
    await button('Easy').click();
    await heading('Third memory').waitFor();
    await button('Set aside until tomorrow').click();
    await button('Finish').click();
    await page.getByText(/2 of 3 cards studied · 3 attempts/).waitFor();
  } finally {
    gate.resolve();
    await context.close();
  }
}

async function checkDefaultSetSize(db, browser, origin, remote) {
  const owner = randomUUID();
  await db.query('insert into auth.users(id) values ($1)', [owner]);
  await rpc(db,owner,'recall_set_new_limit',{p_limit:16});
  await db.query(`insert into flashcards_private.cards(owner_id,front,back)
    select $1, 'Default size fixture ' || i, 'Fixture answer' from generate_series(1,16) i`, [owner]);
  const { page, context } = await openBrowser(browser,origin,remote,db,owner);
  try {
    await page.getByRole('button',{ name:'Start 15-prompt set', exact:true }).waitFor();
    await page.getByRole('button',{ name:'Choose a set', exact:true }).click();
    const slider = page.getByRole('slider');
    await slider.waitFor();
    assert.equal(await slider.inputValue(), '15');
    assert.equal(await slider.getAttribute('max'), '16');
  } finally {
    await context.close();
  }
}

export async function checkStudyDesk(db, browser, origin, remote) {
  await checkDefaultSetSize(db, browser, origin, remote);
  await checkDueRetryAfterReload(db,browser,origin,remote);
  const owner = randomUUID(),
    other = randomUUID();
  await db.query('insert into auth.users values ($1),($2)', [owner, other]);
  await rpc(db,owner,'recall_set_new_limit',{p_limit:10});
  const labels = [
    ['Blue'],
    ['Green'],
    ['Blue', 'Green'],
    [],
    ['Blue'],
    ['Green'],
    ['Blue', 'Green'],
    [],
    ['Blue'],
    ['Green']
  ];
  const ids = [];
  for (const [i, tags] of labels.entries()) {
    const id = randomUUID();
    ids.push(id);
    await db.query(
      `insert into flashcards_private.cards(owner_id,id,front,back,due_at,study_labels)
      values($1,$2,$3,'Fixture only',now()-interval '1 day'+$4*interval '1 second',$5)`,
      [owner, id, 'Fixture prompt ' + (i + 1), i, tags]
    );
  }
  const foreign = randomUUID();
  await db.query(
    "insert into flashcards_private.cards(owner_id,id,front,back,study_labels) values($1,$2,'Other account','Private',ARRAY['Other'])",
    [other, foreign]
  );
  const home = async (who, labels) =>
    (await rpc(db, who, 'recall_study_home', labels ? { p_labels: labels } : {}))[0].recall_study_home;
  assert.equal((await home(owner, ['Blue'])).recalls, 5);
  assert.equal((await home(owner, ['Green'])).recalls, 5);
  assert.equal((await home(owner, ['Blue', 'Green'])).recalls, 8);
  assert.deepEqual(
    (await home(other)).categories.map((c) => c.label),
    ['Other']
  );
  await assert.rejects(rpc(db, other, 'recall_card_categories', { p_id: ids[0], p_labels: ['Changed'], p_expected: [] }), {
    code: 'PT409'
  });
  const fault = {};
  const first = await openBrowser(browser, origin, remote, db, owner, fault);
  const { page } = first;
  const button = (p, name) => p.getByRole('button', { name, exact: true });
  const second = await openBrowser(browser, origin, remote, db, owner);
  const their = await openBrowser(browser, origin, remote, db, other);
  try {
    for (const [width, height] of [
      [320, 568],
      [390, 844],
      [430, 932],
      [1280, 800]
    ]) {
      await page.setViewportSize({ width, height });
      await page.getByRole('heading', { name: 'Study library' }).waitFor();
      assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
      assert(await button(page, 'Start 10-prompt set').isVisible());
      if (width <= 430) {
        await checkBottomAction(page, button(page, 'Start 10-prompt set'));
        await checkBottomAction(page, button(page, 'Choose a set'));
      }
    }
    await page.getByText('10 recall cards across 3 categories').waitFor();
    fault.switchedOwner=other;
    await button(page, 'Start 10-prompt set').click();
    await page.getByRole('alert').filter({hasText:/Could not confirm the set/}).waitFor();
    assert.equal((await home(other)).rounds.length,0);
    assert.equal((await home(owner)).rounds.length,0);
    delete fault.switchedOwner;
    await button(page,'Refresh').click();
    await button(page, 'Choose a set').click();
    await page.getByRole('checkbox', { name: /Uncategorized/ }).uncheck();
    await page.getByRole('dialog').getByText(/8 prompts available/).waitFor();
    await page.getByRole('checkbox', { name: 'All categories', exact: true }).check();
    await page.getByRole('dialog').getByText(/10 prompts available/).waitFor();
    await page.setViewportSize({ width: 390, height: 844 });
    const slider = page.getByRole('slider');
    assert.equal(await slider.inputValue(), '10');
    const bounds = await slider.boundingBox();
    const y = bounds.y + bounds.height / 2;
    const touch = await page.context().newCDPSession(page);
    const drag = (type, fraction) => touch.send('Input.dispatchTouchEvent', {
      type, touchPoints: [{ x: bounds.x + bounds.width * fraction, y }]
    });
    await drag('touchStart', .45);
    await drag('touchMove', .2);
    assert(Number(await slider.inputValue()) < 5);
    await drag('touchMove', .8);
    await touch.send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
    await touch.detach();
    assert(Number(await slider.inputValue()) > 5);
    await page.keyboard.press('Escape');
    await button(page, 'Choose a set').click();
    assert.equal(await slider.inputValue(), '10');
    await page.keyboard.press('Escape');
    assert(await button(page, 'Choose a set').evaluate(el => el === document.activeElement));
    await their.page.getByText('1 recall card across 1 category').waitFor();
    assert.equal(await their.page.getByText('Blue', { exact: true }).count(), 0);

    // Use the regular daily planning handoff. Its existing per-owner daily-plan
    // marker represents completion of Tasks; entering/reloading prep cannot create a round.
    const day = await page.evaluate(
      ({ remote, owner }) => {
        const day = new Intl.DateTimeFormat('en-CA', {
          timeZone: 'America/Los_Angeles',
          year: 'numeric',
          month: '2-digit',
          day: '2-digit'
        }).format(new Date());
        localStorage.setItem('home.daily.' + remote + '.' + owner + '.planned', day);
        return day;
      },
      { remote, owner }
    );
    // Cap this fixture's guided set to five new cards so the parallel Green set still has unreserved cards.
    await rpc(db,owner,'recall_set_new_limit',{p_limit:5});
    await page.goto(origin + '/recall/?plan=' + day);
    await button(page, 'Begin').waitFor();
    assert.equal((await home(owner)).rounds.length, 0);
    await button(page, 'Begin').click();
    await page.getByRole('heading', { name: 'Fixture prompt 1' }).waitFor();
    await rpc(db,owner,'recall_set_new_limit',{p_limit:10});
    for (let i = 0; i < 2; i++) {
      await page.getByRole('heading', { name: 'Fixture prompt ' + (i + 1) }).waitFor();
      await button(page, 'Reveal answer').click();
      await button(page, 'Good').click();
    }
    await page.getByRole('heading', { name: 'Fixture prompt 3' }).waitFor();
    await button(page, 'Habits home').click();
    await page.getByRole('heading', { name: 'Study library' }).waitFor();
    await page.getByText('Saved · 2 of 5 answered').waitFor();
    const enlarged = await page.addStyleTag({ content: ':root { font-size: 200%; }' });
    await page.setViewportSize({ width: 320, height: 568 });
    await checkBottomAction(page, button(page, 'Resume set'));
    await checkBottomAction(page, button(page, 'Choose a set'));
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    await enlarged.evaluate(el => el.remove());
    const guide = (await home(owner)).rounds[0];
    const frozen = await rpc(db, owner, 'recall_study_manifest', { p_id: guide.id });
    assert.equal(frozen.length, 5);
    assert.deepEqual(await rpc(db, other, 'recall_study_manifest', { p_id: guide.id }), []);
    await button(page, 'Choose Green').click();
    assert(await page.getByRole('checkbox', { name: 'Green', exact: true }).isChecked());
    await page.getByText(/Green · 3 prompts available/).waitFor();
    await page.getByRole('slider').fill('2');
    await button(page, 'Start 2-prompt set').click();
    await page.getByRole('heading', { name: 'Fixture prompt 6' }).waitFor();
    await button(page, 'Reveal answer').click();
    await button(page, 'Good').click();
    await page.getByRole('heading', { name: 'Fixture prompt 7' }).waitFor();
    await button(page, 'Habits home').click();
    await page.getByText('Saved · 1 of 2 answered').waitFor();
    const sets = (await home(owner)).rounds;
    const manual = sets.find((r) => r.independent);
    const manualRows = await rpc(db, owner, 'recall_study_manifest', { p_id: manual.id });
    assert.equal(new Set([...frozen, ...manualRows].map((row) => row.card_id)).size, 7);
    assert.deepEqual(await rpc(db, owner, 'recall_study_manifest', { p_id: guide.id }), frozen);
    assert.deepEqual((await home(other)).rounds, []);
    await second.page.reload();
    await second.page.getByText(/other saved set/).click();
    await second.page
      .locator('.study-bookmark')
      .filter({ hasText: 'Guided set' })
      .getByRole('button', { name: 'Resume' })
      .click();
    await second.page.getByRole('heading', { name: 'Fixture prompt 3' }).waitFor();
    assert(await button(second.page,'Skip for today').isVisible());
    await button(second.page, 'Reveal answer').click();
    await button(second.page, 'Good').click();
    await second.page.getByRole('heading', { name: 'Fixture prompt 4' }).waitFor();
    await button(second.page, 'Habits home').click();
    await second.page.getByText('3 answers today').waitFor({ state: 'hidden' });
    await second.page.getByText('4 answers today').waitFor();
    await page.goto(origin + '/recall/?plan=' + day);
    await button(page, 'Resume guided set').click();
    await page.getByRole('heading', { name: 'Fixture prompt 4' }).waitFor();
    await button(page, 'Skip for today').click();
    await page.waitForURL(origin + '/');
    assert.equal(
      await page.evaluate(
        ({ remote, owner }) => localStorage.getItem('home.daily.' + remote + '.' + owner + '.dismissed'),
        { remote, owner }
      ),
      day
    );
    const today = (await rpc(db,owner,'daily_home'))[0].daily_home;
    assert.equal(today.practice.status,'skipped');
    assert.deepEqual(new Set((await home(owner)).rounds.map(r=>r.id)),new Set([guide.id,manual.id]));
    // Skipping suppresses today's prompt, but the original set reopens at the saved card.
    await page.goto(origin + '/recall/?set=' + guide.id);
    await page.getByRole('heading', { name: 'Fixture prompt 4' }).waitFor();
    // End only the guided fixture before testing the independent set's release.
    await rpc(db,owner,'recall_release_study_set',{p_id:guide.id});
    assert.deepEqual((await home(owner)).rounds.map(r=>r.id), [manual.id]);
    assert.equal((await home(owner)).recalls,5);
    assert.equal((await home(owner)).guided_finished_at,null);
    assert.equal((await home(other)).today_recalls, 0);

    await page.goto(origin + '/recall/');
    await button(page, 'Browse all cards').click();
    const row = page
      .locator('.catalog-row')
      .filter({ has: page.getByText('Fixture prompt 10', { exact: true }) });
    await row.locator('summary').click();
    await row.getByRole('button', { name: 'Edit categories' }).click();
    const input = row.getByLabel('Categories, one per line');
    assert.equal(await input.inputValue(), 'Green');
    await input.fill('Uncategorized');
    await row.getByRole('button', { name: 'Save categories' }).click();
    await row.getByText(/Leave the field empty for Uncategorized/).waitFor();
    await input.fill('Green\nBlue');
    await row.getByRole('button', { name: 'Save categories' }).click();
    await row.getByText('Categories saved.').waitFor();
    assert.deepEqual((await home(owner)).overall, { fresh: 6, learning: 4, longer: 0 });
    assert.deepEqual(await rpc(db, owner, 'recall_study_manifest', { p_id: manual.id }), manualRows);
    await page.getByRole('link',{name:'Habits home'}).click();
    await button(page,'Resume set').click();
    await button(page,'End this set').click();
    await page.locator('.library-summaries').getByText(/6 prompts available/).waitFor();
    assert.deepEqual((await home(owner)).rounds,[]);
    assert.equal((await home(owner)).today_recalls,4);
    assert.equal((await rpc(db,owner,'recall_round_preview'))[0].due_reviews,6);
    // A completed manual set does not dismiss the other account's pending daily practice.
    const otherPage = their.page;
    await db.query("insert into flashcards_private.cards(owner_id,front,back) values($1,'Another fixture','Answer')",[other]);
    await otherPage.reload();
    await button(otherPage,'Choose a set').click();
    await otherPage.getByRole('spinbutton', {name:'New cards per Pacific day'}).fill('1');
    await button(otherPage,'Save limit').click();
    await otherPage.getByRole('dialog').getByText(/1 prompt available/).waitFor();
    await otherPage.getByRole('spinbutton', {name:'New cards per Pacific day'}).fill('5');
    await button(otherPage,'Save limit').click();
    await otherPage.getByRole('dialog').getByText(/2 prompts available/).waitFor();
    await otherPage.getByRole('slider').fill('1');
    await otherPage.getByRole('dialog').getByRole('button', { name: 'Start 1-prompt set' }).click();
    await checkLearningSession(otherPage);
    await otherPage.getByRole('heading',{name:'Saved.'}).waitFor();
    assert.equal((await home(other)).guided_finished_at,null);
    assert.equal((await home(other)).recalls,1);
    await otherPage.evaluate(({remote,other,day})=>localStorage.setItem('home.daily.'+remote+'.'+other+'.planned',day),{remote,other,day});
    await otherPage.goto(origin+'/recall/?plan='+day);
    await button(otherPage,'Begin').waitFor();

    // One device rates offline while the other releases the set. The original event
    // must stay in the outbox until its actual FSRS receipt arrives.
    await button(page,'Choose a set').click();
    await page.getByRole('slider').fill('5');
    await page.getByRole('dialog').getByRole('button', { name: 'Start 5-prompt set' }).click();
    const offlineSet=(await home(owner)).rounds[0].id;
    const offlineItems=await rpc(db,owner,'recall_study_manifest',{p_id:offlineSet});
    const [offlineItem]=offlineItems;
    fault.offlineGrade=true;
    await button(page,'Reveal answer').click();
    await button(page,'Good').click();
    await page.getByText('1 save needs a retry.').waitFor();
    const otherDevice=fixtureGrader(db,owner,'other-device');
    for (const item of offlineItems.slice(2,4)) {
      const receipt=await otherDevice(new Request('https://fixture.invalid/grade',{
        method:'POST',headers:{authorization:'Bearer other-device'},body:JSON.stringify({
          review_id:item.event_id,card_id:item.card_id,revision:item.revision,grade:'easy',reviewed_at:new Date().toISOString()
        })
      }));
      assert.equal(receipt.status,200);
    }
    await button(page,'Habits home').click();
    await page.getByText('2 of 5 answered · 2 recall attempts · Answers to sync').waitFor();
    await second.page.goto(origin+'/recall/');
    await button(second.page,'Resume set').click();
    await button(second.page,'End this set').click();
    await second.page.getByRole('heading',{name:'Overall progress'}).waitFor();
    await page.reload();
    await page.getByText(/Answers to sync/).waitFor();
    await button(page,'Resume set').click();
    await button(page,'Retry save').waitFor();
    delete fault.offlineGrade;
    await button(page,'Retry save').click();
    await page.getByRole('heading',{name:'Saved.'}).waitFor();
    const afterRelease=await rpc(db,owner,'recall_study_manifest',{p_id:offlineSet});
    assert.equal(afterRelease[0].event_id,offlineItem.event_id);
    assert.equal(afterRelease[0].answer,'medium');
    assert.equal(afterRelease[1].answer,'released');
    assert.equal((await home(owner)).today_recalls,7);
  } finally {
    await Promise.all([first.context.close(), second.context.close(), their.context.close()]);
  }
}
