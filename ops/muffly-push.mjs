// Single VPS process. Device tokens, provider credentials and payloads stay out of logs and argv.
import {execFileSync,spawn} from 'node:child_process';
import {sign} from 'node:crypto';
import {once} from 'node:events';
import {readFileSync, statSync} from 'node:fs';
import {connect} from 'node:http2';
import {homedir} from 'node:os';
import {fileURLToPath,pathToFileURL} from 'node:url';
import {setTimeout as sleep} from 'node:timers/promises';

const state = homedir() + '/db-release-state/';
function privateFile(file) {
  const path = state + file;
  if (statSync(path).mode & 0o077) throw Error('Private file permissions required');
  return readFileSync(path, 'utf8');
}

function databaseEnv() {
  const cfg = JSON.parse(privateFile('config.json'));
  return {...process.env,PGHOST:cfg.host,PGPORT:String(cfg.port),PGDATABASE:cfg.database,PGUSER:cfg.user,
    PGPASSFILE:cfg.passfile,PGSSLMODE:'verify-full',PGSSLROOTCERT:state+'root.crt'};
}

function query(sql) {
  return execFileSync('psql', ['-XAtq', '-v', 'ON_ERROR_STOP=1'], {
    input:sql, encoding:'utf8', timeout:30000, stdio:['pipe','pipe','pipe'], env:databaseEnv()
  });
}

async function listen(wake) {
  const script = fileURLToPath(new URL('./muffly-push-listen.py',import.meta.url));
  for (;;) {
    try {
      const child = spawn('/usr/bin/python3',[script],{env:databaseEnv(),stdio:['pipe','pipe','ignore']});
      child.stdout.on('data',async () => {
        if (await wake()) console.log('Push signal checked.');
      });
      await once(child,'close');
    } catch { /* Child errors can contain connection details. */ }
    console.error('Push listener unavailable. Continuing minute checks and retrying the listener.');
    await sleep(60000);
  }
}

export function provider({team,keyId}, key) {
  let issued=0, token;
  const encode = data => Buffer.from(JSON.stringify(data)).toString('base64url');
  return () => {
    const now = Math.floor(Date.now()/1000);
    if (!token || now-issued >= 2400) {
      const data = encode({alg:'ES256',kid:keyId}) + '.' + encode({iss:team,iat:now});
      token = data + '.' + sign('sha256',Buffer.from(data),{key,dsaEncoding:'ieee-p1363'}).toString('base64url');
      issued = now;
    }
    return token;
  };
}

export function deliver(row, bearer, open = connect) {
  return new Promise((resolve,reject) => {
    const host = row.sandbox ? 'api.sandbox.push.apple.com' : 'api.push.apple.com';
    const dot = row.kind==='dot';
    const client = open('https://'+host);
    const fail = () => { client.destroy(); reject(Error('APNs unavailable')); };
    client.on('error', fail);
    client.setTimeout(15000,fail);
    const request = client.request({
      ':method':'POST', ':path':'/3/device/'+row.token, authorization:'bearer '+bearer,
      'apns-push-type':'alert', 'apns-topic':'com.neckardt.Muffly', 'apns-collapse-id':dot ? row.stamp : row.kind,
      'apns-expiration':dot || row.kind==='badge' ? '0' : String(Math.floor(Date.now()/1000)+1800)
    });
    let status, body='';
    request.on('response',headers => { status=headers[':status']; });
    request.on('error', fail);
    request.on('data',chunk => { body+=chunk; });
    request.on('end',() => {
      client.close();
      if (status===200) resolve('sent');
      else if (status===410 || (status===400 && body.includes('BadDeviceToken'))) resolve('retire');
      else reject(Error('Delivery failed'));
    });
    // A badge is an APNs alert-type delivery, with no presentation or tap route.
    if (row.kind==='badge') {
      request.end(JSON.stringify({aps:{badge:row.badge}}));
      return;
    }
    const text = dot ? 'You have a new message.' :
      row.kind==='photos' ? 'Your photo edits are ready.' : 'Habit practice is ready.';
    const aps = {alert:{title:'Muffly',body:text},sound:'default'};
    if (dot) {
      aps.badge=row.badge;
      if (row.push_title || row.push_body) {
        aps.alert={title:row.push_title || 'Muffly',body:row.push_body || ''};
      }
    }
    const route = dot ? {dotNotice:row.stamp} : {device:row.installation};
    const payload = {aps,muffly:row.kind,...route};
    // Count JSON escapes, routing and the badge in the APNs 4 KiB budget.
    if (Buffer.byteLength(JSON.stringify(payload))>4096) {
      const body=aps.alert.body;
      aps.alert.body='…';
      let remaining=4096-Buffer.byteLength(JSON.stringify(payload)), prefix='';
      for (const character of body) {
        remaining-=Buffer.byteLength(JSON.stringify(character))-2;
        if (remaining<0) break;
        prefix+=character;
      }
      aps.alert.body=prefix+'…';
    }
    request.end(JSON.stringify(payload));
  });
}

const quote = value => "'" + value.replaceAll("'","''") + "'";
const device = row => ' where installation='+quote(row.installation)+' and seen='+quote(row.seen);
const notice = row => ' from muffly_push.'+(row.kind==='badge' ? 'badge_pending' : 'dot_pending')
  +'() d where installation='+quote(row.installation)
  +' and binding='+quote(row.binding)+' and stamp='+quote(row.stamp);

export function acknowledge(row,result) {
  if (result==='retire') return 'delete from muffly_push.devices'+device(row);
  if (result!=='sent') throw Error('No receipt');
  if (row.kind==='badge') return 'update muffly_push.devices set home_stamp='+quote(row.stamp)
    +' where installation='+quote(row.installation)+' and binding='+quote(row.binding);
  if (row.kind==='dot') return 'insert into muffly_push.dot_accepted(installation,notice) select installation,stamp::uuid'
    +notice(row)+' on conflict do nothing';
  const match = device(row);
  return row.kind==='habits'
    ? 'update muffly_push.devices set reminded='+quote(row.stamp)+match
    : 'update muffly_push.devices set photo_ready=null'+match+' and photo_ready='+quote(row.stamp);
}

export const queue = `select coalesce(json_agg(d),'[]') from (
  select p.*, null::bigint badge, null::uuid binding from muffly_push.pending() p
  union all select * from muffly_push.dot_pending()
  union all select * from muffly_push.badge_pending()) d`;

export async function sendDue(row,bearer,run=query,open=connect) {
  // Earlier network requests can take seconds. Discard superseded alerts
  // and get the current badge immediately before contacting APNs.
  if (row.kind==='dot' || row.kind==='badge') {
    // Only fetch explicitly published preview text for the still-eligible
    // installation, in the same snapshot as the final delivery check.
    const select = row.kind==='badge' ? 'select to_jsonb(d)' : `select to_jsonb(d) || (
      select jsonb_build_object('push_title',n.push_title,'push_body',n.push_body)
      from muffly_private.notifications n where n.id=d.stamp::uuid)`;
    const current = await run(select+notice(row)+' and seen='+quote(row.seen));
    if (!current.trim()) return;
    row = JSON.parse(current);
  }
  await run(acknowledge(row,await deliver(row,bearer(),open)));
}

// Wakeups are hints. One consumer drains the durable queue, checking again
// after a notification during delivery, once the previous receipts are stored.
export function pushWorker(load,send) {
  let busy=false, again=false;
  const failed = new Set();
  return async function wake(retry=false) {
    if (retry) failed.clear();
    if (busy) { again=true; return false; }
    busy=true;
    let checked=false;
    do {
      again=false;
      try {
        for (const row of await load()) {
          const id = [row.installation,row.binding,row.kind,row.stamp].join('/');
          if (failed.has(id)) continue;
          try { await send(row); }
          catch {
            failed.add(id);
            console.error('APNs delivery failed. Retrying on the next minute check.');
          }
        }
        checked=true;
      } catch { console.error('Push queue unavailable.'); }
    } while (again);
    busy=false;
    return checked;
  };
}

async function main() {
  const bearer = provider(JSON.parse(privateFile('apns.json')),privateFile('apns.p8'));
  bearer();
  const wake = pushWorker(() => JSON.parse(query(queue)),row => sendDue(row,bearer));
  void listen(wake);
  setInterval(() => wake(true),60000);
  await wake();
}
if (process.argv[1] && pathToFileURL(process.argv[1]).href===import.meta.url) {
  main().catch(() => { console.error('Check the private APNs configuration.'); process.exitCode=1; });
}
