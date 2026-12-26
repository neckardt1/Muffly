import assert from 'node:assert/strict';
import {generateKeyPairSync,verify} from 'node:crypto';
import {EventEmitter} from 'node:events';
import test from 'node:test';
import {acknowledge,deliver,provider,pushWorker} from './muffly-push.mjs';

test('a burst during delivery triggers one fresh queue read after the receipt',async () => {
  const rows=[{stamp:'backlog'}], sent=[];
  let scans=0;
  const started=Promise.withResolvers(), finish=Promise.withResolvers();
  const wake=pushWorker(() => { scans++; return rows.slice(); },async row => {
    sent.push(row.stamp);
    started.resolve();
    await finish.promise;
    assert.equal(rows.shift(),row);
  });
  const initial=wake();
  await started.promise;
  rows.push({stamp:'new'});
  assert.equal(await wake(),false);
  assert.equal(await wake(),false);
  assert.equal(scans,1);
  finish.resolve();
  assert.equal(await initial,true);
  assert.deepEqual(sent,['backlog','new']);
  assert.equal(scans,2);
  await wake(); // Reconnecting to LISTEN also requests catch-up.
  assert.equal(sent.length,2);
});

test('minute checks recover scheduled and failed alerts without fast retries on unrelated wakes',async t => {
  const errors=t.mock.method(console,'error',()=>{});
  const rows=new Set(['failed']), attempts=[];
  let offline=true, fail=true;
  const wake=pushWorker(() => {
    if (offline) throw Error('private connection');
    return [...rows].map(stamp=>({stamp}));
  },async row => {
    attempts.push(row.stamp);
    if (fail) { fail=false; throw Error('private token'); }
    rows.delete(row.stamp);
    if (row.stamp==='failed') { rows.add('during retry'); await wake(); }
  });
  assert.equal(await wake(),false);
  offline=false;
  await wake();
  rows.add('immediate');
  await wake();
  assert.deepEqual(attempts,['failed','immediate']);
  rows.add('scheduled'); // Became due with no notification.
  await wake(true);
  assert.deepEqual(attempts,['failed','immediate','failed','scheduled','during retry']);
  assert.equal(errors.mock.callCount(),2);
  assert(!JSON.stringify(errors.mock.calls.map(c=>c.arguments)).includes('private'));
});

test('provider signs, reuses its token and handles delivery receipts',async () => {
  const {privateKey,publicKey}=generateKeyPairSync('ec',{namedCurve:'prime256v1'});
  const token=provider({team:'TEAM',keyId:'KEY'},privateKey);
  const [head,claims,signature]=token().split('.');
  assert.equal(token(),[head,claims,signature].join('.'));
  assert(verify('sha256',Buffer.from(head+'.'+claims),{key:publicKey,dsaEncoding:'ieee-p1363'},Buffer.from(signature,'base64url')));
  for (const kind of ['photos','habits','dot']) for (const status of [200,410,500]) {
    const row={sandbox:kind==='photos',kind,token:'f'.repeat(64),stamp:'634509d8-f624-4c8d-b8dc-96a947d5404b',
      installation:'634509d8-f624-4c8d-b8dc-96a947d5404c',binding:'stable',seen:'time',badge:7,
      owner_id:'private actor',title:'private title',target:'private link'};
    const request=new EventEmitter();
    request.end = data => {
      assert.equal(JSON.parse(data).muffly,kind);
      assert(!data.includes(row.token));
      if (kind==='dot') assert.deepEqual(JSON.parse(data),{
        aps:{alert:{title:'Muffly',body:'You have a new message.'},sound:'default',badge:7},
        muffly:'dot',dotNotice:row.stamp
      });
      else assert.deepEqual(JSON.parse(data),{
        aps:{alert:{title:'Muffly',body:kind==='photos'?'Your photo edits are ready.':'Habit practice is ready.'},
          sound:'default'},muffly:kind,device:row.installation
      });
      request.emit('response',{':status':status});
      request.emit('end');
    };
    const mock = url => {
      assert.equal(url.includes('sandbox'),row.sandbox);
      return Object.assign(new EventEmitter(),{setTimeout(){},close(){},request(headers){
        assert.equal(headers['apns-topic'],'com.neckardt.Muffly');
        assert.equal(headers[':path'],'/3/device/'+row.token);
        assert.equal(headers['apns-collapse-id'],kind==='dot' ? row.stamp : kind);
        if (kind==='dot') assert.equal(headers['apns-expiration'],'0');
        return request;
      }});
    };
    const send=deliver(row,token(),mock);
    if(status===500) {await assert.rejects(send); continue;}
    const sql=acknowledge(row,await send);
    if (kind==='dot' && status===200) assert(sql.includes("and binding='stable'") && !sql.includes('seen='));
    else assert(sql.includes("and seen='time'"));
    assert(!sql.includes(row.token));
    assert(sql.startsWith(status===410?'delete':kind==='dot'?'insert':'update'));
  }
});

test('custom previews fit the APNs byte budget and retain the same opaque tap route',async () => {
  const stamp='634509d8-f624-4c8d-8c4d-96a947d5404b';
  const payload=async fields=>{
    const request=new EventEmitter();
    let output;
    request.end=data=>{
      assert.ok(Buffer.byteLength(data)<=4096);
      output=JSON.parse(data);
      request.emit('response',{':status':200});
      request.emit('end');
    };
    const open=()=>Object.assign(new EventEmitter(),{setTimeout(){},close(){},request:()=>request});
    assert.equal(await deliver({stamp,kind:'dot',badge:2,...fields},'synthetic',open),'sent');
    assert.equal(output.muffly,'dot');
    assert.equal(output.dotNotice,stamp);
    assert.equal(output.aps.badge,2);
    assert.equal(output.aps.sound,'default');
    return output.aps.alert;
  };
  assert.deepEqual(await payload({push_title:'Ready',push_body:'Plan a day 🚲'}),
    {title:'Ready',body:'Plan a day 🚲'});
  assert.deepEqual(await payload({push_body:'Just a note'}),{title:'Muffly',body:'Just a note'});
  assert.deepEqual(await payload({push_title:'All done'}),{title:'All done',body:''});
  const fits='水'.repeat(1000);
  assert.equal((await payload({push_body:fits})).body,fits);
  for (const text of ['🍊','\u0001','"\\\u0001\u0002\u0003']) {
    const body=text.repeat(1000/[...text].length);
    const alert=await payload({push_title:'🚲'.repeat(120),push_body:body});
    assert.ok(alert.body.endsWith('…') && alert.body.isWellFormed());
    assert.ok(body.startsWith(alert.body.slice(0,-1)));
  }
});
