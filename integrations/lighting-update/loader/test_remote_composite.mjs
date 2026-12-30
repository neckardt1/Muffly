// Only fresh synthetic keys and Fake. Opt-in public N0 publication, never real state.
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, existsSync, rmSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import { setTimeout as delay } from "node:timers/promises";
import { createRequire } from "node:module";
import { bind, ALPN } from "../../lighting-mini/transport.js";
import { PAIR } from "../../lighting-mini/pairing.js";
import { privateDir } from "../../lighting-mini/files.js";
import { trusted, update } from "../../lighting-mini/authorize.js";
import { Fake } from "../../lighting-mini/fake.js";
import { runGuarded } from "./guarded.mjs";
import { ABI, BASELINE, MANAGER } from "./authority.mjs";
const runtime = realpathSync(fileURLToPath(new URL("../../lighting-mini", import.meta.url)));
const require = createRequire(join(runtime, "package.json"));
const { EndpointAddr, EndpointTicket } = require("@number0/iroh");
const pty = join(runtime, "test/approve-pty.py"), serve = join(runtime, "serve.js");
const approve = (root, id, answer) => spawnSync("python3", [pty, process.execPath, serve, root, id, answer],
  { encoding: "utf8", timeout: 16000 });
async function rpc(conn, id) {
  const stream = await conn.openBi();
  await stream.send.writeAll(Buffer.from(JSON.stringify({v:1,id,op:"getState"})));
  await stream.send.finish();
  return JSON.parse(Buffer.from(await stream.recv.readToEnd(65536)).toString());
}
async function until(fn) {
  for (let i=0;i<400;i++) {
    const found = fn();
    if(found) return found;
    await delay(25);
  }
  throw Error("synthetic endpoint timeout");
}
test("integrated guarded service: QR grant, N0 ID-only discovery, live revoke, consent shutdown",
  {skip: process.env.MUFFLY_LIGHTING_REMOTE_TEST !== "1", timeout:120000}, async t => {
    process.umask(0o077);
    const root=mkdtempSync(join(tmpdir(),"muffly-remote-composite-"));
    const dir=privateDir(join(root,"lighting"));
    let phone, second, outsider, run, lost=false;
    const initial={abi:ABI, manager:MANAGER, epoch:"a".repeat(32), nonce:"b".repeat(32),
      phase:"open", target:"runtime",pin:BASELINE,mode:"enabled",job:"fixture"};
    const fake=new Fake();
    fake.close=async()=>{};
    t.after(async()=>{
      lost=true;
      await Promise.allSettled([run,phone?.close(),second?.close(),outsider?.close()]);
      rmSync(root,{recursive:true,force:true});
    });
    phone=await bind({loopback:false,relay:true});
    second=await bind({loopback:false,relay:true});
    outsider=await bind({loopback:false,relay:true});
    const first=approve(root,phone.id().toString(),"APPROVE");
    assert.equal(first.status,0,first.stdout);
    const mini=first.stdout.trim().split(/\s+/).at(-1);
    run=runGuarded({device:fake, allowed:id=>trusted(dir).includes(id),dir,handoff:dir,port:0,
      loopback:false,relay:true},{read:()=>{if(lost)throw Error("withdrawn");return initial;},selected:runtime,runtime});
    const ep=await until(()=>existsSync(join(dir,"endpoint.json"))&&JSON.parse(readFileSync(join(dir,"endpoint.json"),"utf8")));
    assert.equal(ep.endpointId,mini);
    const address=EndpointTicket.fromString(ep.ticket).endpointAddr();
    assert.notEqual(address.relayUrl(),null);
    const pin=new EndpointAddr(address.id(),null,[]);
    await assert.rejects(()=>phone.connect(pin,PAIR));
    const c=await phone.connect(pin,ALPN);
    assert.equal(c.remoteId().toString(),mini);
    assert.equal((await rpc(c,"one")).ok,true);
    const a=approve(root,second.id().toString(),"APPROVE");
    assert.equal(a.status,0,a.stdout);
    assert.equal(a.stdout.trim().split(/\s+/).at(-1),mini);
    const c2=await second.connect(pin,ALPN);
    assert.equal((await rpc(c2,"two")).ok,true);
    const out=await outsider.connect(pin,ALPN);
    await assert.rejects(()=>rpc(out,"outsider"));
    update(dir,"revoke",phone.id().toString());
    await assert.rejects(()=>rpc(c,"revoked"));
    assert.equal((await rpc(c2,"still-granted")).ok,true);
    assert.equal(fake.lights.size,0);
    lost=true;
    await run;
    assert(!existsSync(join(dir,"endpoint.json")));
    assert(!existsSync(join(dir,"loader-status.json")));
  });
