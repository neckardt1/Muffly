// Single VPS process. Device tokens, provider credentials and payloads stay out of logs and argv.
import {execFileSync} from 'node:child_process';
import {sign} from 'node:crypto';
import {readFileSync, statSync} from 'node:fs';
import {connect} from 'node:http2';
import {homedir} from 'node:os';
import {pathToFileURL} from 'node:url';
import {setTimeout as sleep} from 'node:timers/promises';

const state = homedir() + '/db-release-state/';
function privateFile(file) {
  const path = state + file;
  if (statSync(path).mode & 0o077) throw Error('Private file permissions required');
  return readFileSync(path, 'utf8');
}

function query(sql) {
  const cfg = JSON.parse(privateFile('config.json'));
  return execFileSync('psql', ['-XAtq', '-v', 'ON_ERROR_STOP=1'], {
    input:sql, encoding:'utf8', timeout:30000, stdio:['pipe','pipe','pipe'],
    env:{...process.env,PGHOST:cfg.host,PGPORT:String(cfg.port),PGDATABASE:cfg.database,PGUSER:cfg.user,
      PGPASSFILE:cfg.passfile,PGSSLMODE:'verify-full',PGSSLROOTCERT:state+'root.crt'}
  });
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
      'apns-expiration':dot ? '0' : String(Math.floor(Date.now()/1000)+1800)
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
    const text = dot ? 'You have a new message.' :
      row.kind==='photos' ? 'Your photo edits are ready.' : 'Habit practice is ready.';
    const aps = {alert:{title:'Muffly',body:text},sound:'default'};
    if (dot) aps.badge=row.badge;
    const route = dot ? {dotNotice:row.stamp} : {device:row.installation};
    request.end(JSON.stringify({aps,muffly:row.kind,...route}));
  });
}

const quote = value => "'" + value.replaceAll("'","''") + "'";
const device = row => ' where installation='+quote(row.installation)+' and seen='+quote(row.seen);
const notice = row => ' from muffly_push.dot_pending() d where installation='+quote(row.installation)
  +' and binding='+quote(row.binding)+' and stamp='+quote(row.stamp);

export function acknowledge(row,result) {
  if (result==='retire') return 'delete from muffly_push.devices'+device(row);
  if (result!=='sent') throw Error('No receipt');
  if (row.kind==='dot') return 'insert into muffly_push.dot_accepted(installation,notice) select installation,stamp::uuid'
    +notice(row)+' on conflict do nothing';
  const match = device(row);
  return row.kind==='habits'
    ? 'update muffly_push.devices set reminded='+quote(row.stamp)+match
    : 'update muffly_push.devices set photo_ready=null'+match+' and photo_ready='+quote(row.stamp);
}

export const queue = `select coalesce(json_agg(d),'[]') from (
  select p.*, null::bigint badge, null::uuid binding from muffly_push.pending() p
  union all select * from muffly_push.dot_pending()) d`;

export async function sendDue(row,bearer,run=query,open=connect) {
  // Earlier network requests can take seconds. Discard superseded alerts
  // and get the current badge immediately before contacting APNs.
  if (row.kind==='dot') {
    const current = await run('select row_to_json(d)'+notice(row)+' and seen='+quote(row.seen));
    if (!current.trim()) return;
    row = JSON.parse(current);
  }
  await run(acknowledge(row,await deliver(row,bearer(),open)));
}

async function main() {
  const bearer = provider(JSON.parse(privateFile('apns.json')),privateFile('apns.p8'));
  bearer();
  for (;;) {
    try {
      const rows = JSON.parse(query(queue));
      for (const row of rows) {
        try { await sendDue(row,bearer); }
        catch { console.error('APNs delivery failed. Retrying on the next pass.'); }
      }
    } catch { console.error('Push queue unavailable.'); }
    await sleep(60000);
  }
}
if (process.argv[1] && pathToFileURL(process.argv[1]).href===import.meta.url) {
  main().catch(() => { console.error('Check the private APNs configuration.'); process.exitCode=1; });
}
