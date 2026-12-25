import assert from 'node:assert/strict';
import {generateKeyPairSync,verify} from 'node:crypto';
import {EventEmitter} from 'node:events';
import test from 'node:test';
import {acknowledge,deliver,provider} from './muffly-push.mjs';

test('provider signs, reuses its token and handles delivery receipts',async () => {
  const {privateKey,publicKey}=generateKeyPairSync('ec',{namedCurve:'prime256v1'});
  const token=provider({team:'TEAM',keyId:'KEY'},privateKey);
  const [head,claims,signature]=token().split('.');
  assert.equal(token(),[head,claims,signature].join('.'));
  assert(verify('sha256',Buffer.from(head+'.'+claims),{key:publicKey,dsaEncoding:'ieee-p1363'},Buffer.from(signature,'base64url')));
  for (const kind of ['photos','habits']) for (const status of [200,410,500]) {
    const row={sandbox:kind==='photos',kind,token:'f'.repeat(64),stamp:'stamp',installation:'id',seen:'time'};
    const request=new EventEmitter();
    request.end = data => {
      assert.equal(JSON.parse(data).muffly,kind);
      assert(!data.includes(row.token));
      request.emit('response',{':status':status});
      request.emit('end');
    };
    const mock = url => {
      assert.equal(url.includes('sandbox'),row.sandbox);
      return Object.assign(new EventEmitter(),{setTimeout(){},close(){},request(headers){
        assert.equal(headers['apns-topic'],'com.neckardt.Muffly');
        assert.equal(headers[':path'],'/3/device/'+row.token);
        return request;
      }});
    };
    const send=deliver(row,token(),mock);
    if(status===500) {await assert.rejects(send); continue;}
    const sql=acknowledge(row,await send);
    assert(sql.includes("and seen='time'"));
    assert(!sql.includes(row.token));
    assert(sql.startsWith(status===410?'delete':'update'));
  }
});
