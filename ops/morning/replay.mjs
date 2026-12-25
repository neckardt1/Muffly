import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {PGlite} from '@electric-sql/pglite';
import {chromium} from 'playwright-core';
import {bootstrap,openBrowser} from '../../apps/web/tests/paired-habit-browser.mjs';
import {servePages} from '../../apps/web/tests/serve-pages.mjs';

const classes=JSON.parse(readFileSync(0,'utf8'));
assert(Array.isArray(classes) && classes.every(k=>['focus','today','quiet','other'].includes(k)));
const frames=[];
let db;
let browser,files,step='Prepare disposable account';
const picks=['Check the calendar','Pack a water bottle'];

async function seed(owner) {
  await db.query("insert into auth.users(id) values($1)",[owner]);
  await db.query("update tasks_private.lists set slot=1 where owner_id=$1",[owner]);
  await db.exec("insert into tasks_private.lists(slot) values (0)");
  const insert=async(slot,title,today)=> (await db.query(`insert into tasks_private.items(list_id,title,request_id,created_by,planned_date)
    select id,$1,gen_random_uuid(),$2,case when $3 then flashcards_private.study_day(now()) end
    from tasks_private.lists where slot=$4 returning id`,[title,owner,today,slot])).rows[0].id;
  for (const title of picks) await insert(1,title,false);
  // Focus uses newest-first insertion. Synthetic ordinals preserve tie order without titles.
  for(let i=classes.length-1;i>=0;i--) {
    const kind=classes[i];
    const id=await insert(0,'Household '+String(i+1).padStart(4,'0'),kind==='today'||kind==='quiet');
    if(kind==='focus'||kind==='quiet') await db.query(`insert into tasks_private.focus(owner_id,task_id,state,chosen_day)
        values ($1,$2,$3,flashcards_private.study_day(now()))`,[owner,id,kind==='focus'?'promoted':'deprioritized']);
  }
  await db.query(`insert into flashcards_private.cards(owner_id,kind,front,back,due_at)
    values($1,'habit-recall','What comes after breakfast?','Fill the water bottle.',now()-interval '1 day')`,[owner]);
}

async function swipe(page,title) {
  const item=page.getByRole('button',{name:title,exact:true});
  await item.evaluate(el=>el.scrollIntoView({block:"center"}));
  const box=await item.boundingBox();
  const cdp=await page.context().newCDPSession(page);
  const saved=page.waitForResponse(r=>r.url().endsWith('/rpc/tasks_change'));
  for(const dx of [0,15,32,55,79,102]) {
    await cdp.send('Input.dispatchTouchEvent',{type:dx?'touchMove':'touchStart',
      touchPoints:[{x:box.x+20+dx,y:box.y+box.height/2}]});
  }
  await cdp.send('Input.dispatchTouchEvent',{type:'touchEnd',touchPoints:[]});
  await cdp.detach();
  assert((await saved).ok());
  const focus=page.getByRole('region',{name:'Focus',exact:true});
  await focus.getByRole('button',{name:title,exact:true}).waitFor();
}

async function run(origin,skip) {
  const owner=randomUUID();
  db=new PGlite();
  await bootstrap(db);
  await seed(owner);
  const {page,context}=await openBrowser(browser,origin,'https://abcdefghijklmnopqrst.supabase.co',db,owner,{},'/');
  const button=name=>page.getByRole('button',{name,exact:true});
  const capture=async label=>{
    await page.evaluate(()=>document.fonts.ready);
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth));
    const image=await page.screenshot({type:'jpeg',quality:78,animations:'disabled'});
    frames.push({label,image:image.toString('base64')});
  };
  page.setDefaultTimeout(7500);
  await page.setViewportSize({width:390,height:844});
  await page.emulateMedia({colorScheme:skip?'dark':'light',reducedMotion:'reduce'});
  try {
    step='Open Home';
    await button('Pick tasks').waitFor();
    if(!skip) await capture('Home');
    await button('Pick tasks').click();
    step='Prioritize and reorder Today';
    await page.getByRole('heading',{name:'Today',exact:true}).waitFor();
    if(!skip) await capture('Today');
    for(const title of [...picks,picks[0]]) await swipe(page,title);
    await page.reload();
    const top=page.getByRole('region',{name:'Focus',exact:true}).locator('.tasks-title');
    await top.first().waitFor();
    assert.deepEqual((await top.allTextContents()).slice(0,2),picks);
    if(!skip) await capture('Saved order after reload');
    step='Begin guided practice';
    await button('Done').click();
    await button('Begin').click();
    await button('Reveal answer').click();
    await button('Hide answer').waitFor();
    await button('Good').click({trial:true});
    step='Resume revealed card after reload';
    await page.reload();
    const resume=button('Resume guided set');
    await resume.or(button('Hide answer')).waitFor();
    if(await resume.isVisible()) await resume.click();
    await page.getByText('Fill the water bottle.',{exact:true}).waitFor();
    await capture(skip?'Skip path':'Revealed answer after reload');
    step=skip?'Skip practice':'Grade and finish';
    if(skip) await button('Skip for today').click();
    else {
      await button('Good').click();
      await button('Finish').click();
    }
    await page.waitForURL(origin+'/');
    await page.reload();
    await button(picks[0]).waitFor();
    const count=(await db.query('select count(*)::int n from flashcards_private.reviews where owner_id=$1',[owner])).rows[0].n;
    assert.equal(count,skip?0:1);
    await capture(skip?'Home after skipping':'Home after finishing');
  } catch(e) {
    if(process.env.SYNTHETIC_DEBUG) console.error(e.message,await page.locator('body').innerText());
    throw e;
  } finally { await context.close(); }
}

try {
  const site=await servePages(resolve(process.argv[2]||'_site'));
  files=site.files;
  browser=await chromium.launch({executablePath:process.env.CHROME_BIN||'/usr/bin/chromium'});
  await run(site.origin,false);
  await db.close();
  await run(site.origin,true);
  process.stdout.write(JSON.stringify(frames));
} catch(error) {
  if(process.env.SYNTHETIC_DEBUG) console.error(error.message);
  console.error('Rehearsal failed at '+step);
  process.exitCode=1;
} finally {
  await browser?.close();
  files?.close();
  await db?.close();
}
