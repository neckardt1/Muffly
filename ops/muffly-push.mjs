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
    const client = open('https://'+host);
    const fail = () => { client.destroy(); reject(Error('APNs unavailable')); };
    client.on('error', fail);
    client.setTimeout(15000,fail);
    const request = client.request({
      ':method':'POST', ':path':'/3/device/'+row.token, authorization:'bearer '+bearer,
      'apns-push-type':'alert', 'apns-topic':'com.neckardt.Muffly', 'apns-collapse-id':row.kind,
      'apns-expiration':String(Math.floor(Date.now()/1000)+1800)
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
    const text = row.kind==='photos' ? 'Your photo edits are ready.' : 'Habit practice is ready.';
    request.end(JSON.stringify({aps:{alert:{title:'Muffly',body:text},sound:'default'},muffly:row.kind}));
  });
}

export function acknowledge(row,result) {
  const quote = value => "'" + value.replaceAll("'","''") + "'";
  const match = ' where installation='+quote(row.installation)+' and seen='+quote(row.seen);
  if (result==='retire') return 'delete from muffly_push.devices'+match;
  if (result!=='sent') throw Error('No receipt');
  return row.kind==='habits'
    ? 'update muffly_push.devices set reminded='+quote(row.stamp)+match
    : 'update muffly_push.devices set photo_ready=null'+match+' and photo_ready='+quote(row.stamp);
}

async function main() {
  const bearer = provider(JSON.parse(privateFile('apns.json')),privateFile('apns.p8'));
  bearer();
  for (;;) {
    try {
      const rows = JSON.parse(query("select coalesce(json_agg(d),'[]') from muffly_push.pending() d"));
      for (const row of rows) {
        try { query(acknowledge(row,await deliver(row,bearer()))); }
        catch { console.error('APNs delivery failed. Retrying on the next pass.'); }
      }
    } catch { console.error('Push queue unavailable.'); }
    await sleep(60000);
  }
}
if (process.argv[1] && pathToFileURL(process.argv[1]).href===import.meta.url) {
  main().catch(() => { console.error('Check the private APNs configuration.'); process.exitCode=1; });
}
