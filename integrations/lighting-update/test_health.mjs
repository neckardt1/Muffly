// A dedicated loopback listener on an ephemeral port. Never touch host state.
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { ALPN, bind, listen } from "../lighting-mini/transport.js";
import { Scheduler } from "../lighting-mini/scheduler.js";
import { Fake } from "../lighting-mini/fake.js";
import { privateDir, replace } from "../lighting-mini/files.js";
import { update, trusted } from "../lighting-mini/authorize.js";

process.umask(0o077);
const here = dirname(fileURLToPath(import.meta.url));
const runtime = join(here,"../lighting-mini");
const { EndpointTicket } = createRequire(join(runtime,"package.json"))("@number0/iroh");
const root = mkdtempSync(join(tmpdir(),"lighting-health-"));
const dir = privateDir(join(root,"lighting"));
const phone = await bind();
const device = new Fake();
device.controlEnabled = false;
const scheduler = new Scheduler({dir,device});
let requests = 0;
const server = await listen({dir,allowed:id=>trusted(dir).includes(id),dispatch:request=>{
  requests++;
  return scheduler.request(request);
}});
try {
  const local = server.bound.find(a=>a.startsWith("127.0.0.1:"));
  const port = local.split(":")[1];
  assert(port !== "47581");
  update(dir,"trust",phone.id().toString());
  replace(join(dir,"endpoint.json"), {pid:process.pid,mode:"matter",endpointId:server.endpointId,ticket:server.ticket});
  const probe = async (pid) => (await promisify(execFile)(process.execPath,
    [join(here,"health.mjs"),root,String(pid),runtime,port],{timeout:6500})).stdout;
  const pin = await probe(process.pid);
  assert.match(pin,/^[a-f0-9]{64}$/);
  await assert.rejects(probe(process.pid+1));
  assert.equal(requests,0);
  // Only the fixture phone has a grant. The installed probe never does.
  const addr = EndpointTicket.fromString(server.ticket).endpointAddr();
  const conn = await phone.connect(addr,ALPN);
  assert.equal(conn.remoteId().toString(),server.endpointId);
  const rpc = async (request) => {
    const stream = await conn.openBi();
    const tx = stream.send;
    await tx.writeAll(Buffer.from(JSON.stringify(request)));
    await tx.finish();
    const reply = JSON.parse(Buffer.from(await stream.recv.readToEnd(65536)).toString());
    assert.equal(reply.id,request.id);
    assert.equal(reply.ok,true);
    return reply.state;
  };
  const state = await rpc({v:1,id:"read",op:"getState"});
  assert.equal(state.controlEnabled,false);
  assert.deepEqual(state.rooms.map(r=>r.id),["bedroom-1","bedroom-2","living-room","office"]);
  const draft = structuredClone(state.schedule);
  draft.sunrise.start="06:35";
  await rpc({v:1,id:"daily",op:"setSchedule",revision:0,schedule:draft});
  const saved = await rpc({v:1,id:"check",op:"getState"});
  assert.equal(saved.revision,1);
  assert.deepEqual(saved.schedule,draft);
  assert.equal(await probe(process.pid),pin);
  assert.equal(requests,3);
  replace(join(dir,"schedule.json"),{schedule:draft,revision:2,run:null});
  await assert.rejects(probe(process.pid));
  console.log("Real Iroh loopback health probe, authorized read/write/read of a locked draft, stale PID and journal mismatch passed");
} finally {
  await phone.close();
  await scheduler.stop();
  await server.close();
  rmSync(root,{recursive:true,force:true});
}
