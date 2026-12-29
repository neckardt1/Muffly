// Opt-in cross-binding proof against real public discovery and a synthetic
// scheduler. No real controller path, keys, grants, Matter or user's phones.
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { promisify } from "node:util";
import { execFile } from "node:child_process";
import { EndpointAddr, EndpointTicket, SecretKey } from "@number0/iroh";
import assert from "node:assert/strict";
import { readPrivate } from "../files.js";
import { listen } from "../transport.js";
import { Fake } from "../fake.js";
import { Scheduler } from "../scheduler.js";

if (process.env.MUFFLY_LIGHTING_REMOTE_TEST !== "1") throw Error("Explicit opt-in for public synthetic discovery required");
process.umask(0o077);
const dir = mkdtempSync(join(tmpdir(), "muffly-remote-swift-"));
let scheduler, server, dispatched = 0;
try {
  scheduler = new Scheduler({ dir, device: new Fake() });
  server = await listen({
    dir, loopback: false, relay: true,
    allowed: id => id === readPrivate(join(dir, "phone-id.txt"))?.trim(),
    dispatch: q => { dispatched++; return scheduler.request(q); }
  });
  const addr = EndpointTicket.fromString(server.ticket).endpointAddr();
  assert.notEqual(addr.relayUrl(), null, "Synthetic server must reach real relay");
  const localPort = server.bound.find(a => a.startsWith("0.0.0.0:"))?.split(":").at(-1);
  assert.ok(localPort);
  function ticket(addresses) {
    return EndpointTicket.fromAddr(new EndpointAddr(addr.id(), null, addresses)).toString();
  }
  // Dead localhost port is intentionally not a real peer. The pinned ID is
  // correct, so the stale legacy ticket needs N0 discovery to recover.
  const old = ticket(["127.0.0.1:1"]);
  const direct = ticket(["127.0.0.1:" + localPort]);
  const pin = ticket([]);
  const wrong = EndpointTicket.fromAddr(new EndpointAddr(SecretKey.generate().public(), null, ["127.0.0.1:" + localPort])).toString();
  writeFileSync(join(dir, "remote.json"), JSON.stringify({ direct, old, pin, wrong }), { mode: 0o600 });
  const { stdout } = await promisify(execFile)(resolve(process.argv[2]), [dir], { timeout: 65000 });
  console.log(stdout.trim());
  assert.equal(dispatched, 3, "Exactly one authenticated RPC per pin; no replay");
} finally {
  await server?.close();
  await scheduler?.stop();
  rmSync(dir, { recursive: true });
}
