import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {PGlite} from '@electric-sql/pglite';
import {bootstrap} from '../../web/tests/paired-habit-browser.mjs';

test('morning capture exports only visible Household classes and the selected member’s choices',async t=>{
  const db=new PGlite();
  t.after(()=>db.close());
  await bootstrap(db);
  await db.exec(`alter table auth.users add column email text,add column email_confirmed_at timestamptz default now();
    insert into tasks_private.lists(slot) values(0);`);
  const [one,two,outsider]=[randomUUID(),randomUUID(),randomUUID()];
  for(const [i,user] of [one,two,outsider].entries()){
    const name=['Alpha','Beta','Gamma'][i];
    await db.query("insert into auth.users(id,email) values ($1,$2)",[user,name+'@example.invalid']);
    await db.query("insert into public.account_profiles(user_id,display_name) values($1,$2)",[user,name]);
    if(i<2) await db.query("update tasks_private.lists set slot=$1 where owner_id=$2",[i+1,user]);
  }
  const add=async slot=>(await db.query(`insert into tasks_private.items(list_id,title,request_id)
    select id,'Secret',gen_random_uuid() from tasks_private.lists where slot=$1 returning id`,[slot])).rows[0].id;
  const a=await add(0),b=await add(0),c=await add(0),hidden=await add(0);
  await add(1);await add(2);
  await db.query("update tasks_private.items set show_after_date=current_date+2 where id=$1",[hidden]);
  await db.query("update tasks_private.items set planned_date=current_date-1 where id=$1",[c]);
  await db.query(`insert into tasks_private.focus(owner_id,task_id,state,chosen_day)
    values($1,$3,'promoted',current_date),($2,$4,'promoted',current_date)`,[one,two,a,b]);
  const mask=await readFile(new URL('../../../ops/morning/masked.sql',import.meta.url),'utf8');
  const classes=async name=>db.transaction(async tx=>{
    await tx.query("select set_config('morning.member',$1,true)",[name]);
    return Object.values((await tx.query(mask)).rows[0])[0];
  });
  assert.deepEqual(await classes('Alpha'),['focus','today','other']);
  assert.equal(await classes('Gamma'),null);
  assert.equal(await classes('Unknown'),null);
});
