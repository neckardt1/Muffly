import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { EndpointAddr, EndpointTicket } from "@number0/iroh";
import { bind, listen, ALPN } from "../transport.js";
import { PAIR } from "../pairing.js";

async function rpc(conn) {
  const stream = await conn.openBi();
  await stream.send.writeAll(Buffer.from(JSON.stringify({ v: 1, id: "test", op: "getState" })));
  await stream.send.finish();
  return JSON.parse(Buffer.from(await stream.recv.readToEnd(65536)).toString());
}

test("public discovery cannot be enabled for a fixture or enrollment listener", async () => {
  await assert.rejects(bind({ relay: true }), /operational service/);
  await assert.rejects(bind({ relay: true, loopback: false, lan: { address: "192.168.1.2" } }),
    /operational service/);
  // Reject before reading a controller directory or opening any sockets.
  await assert.rejects(listen({ relay: true, loopback: false, pairing: {} }), /local-only route/);
});

// This deliberately publishes only fresh disposable identities to N0's
// actual address-lookup service. It is opt-in: ordinary CI stays offline.
test("real signed discovery resolves an ID-only ticket and retains authorization",
  { skip: process.env.MUFFLY_LIGHTING_REMOTE_TEST !== "1", timeout: 120000 }, async (t) => {
    const dir = mkdtempSync(join(tmpdir(), "muffly-remote-test-"));
    let phone, outsider, server;
    let approved = true, requests = 0;
    t.after(async () => {
      await Promise.all([phone?.close(), outsider?.close(), server?.close()]);
      rmSync(dir, { recursive: true });
    });
    phone = await bind({ loopback: false, relay: true });
    outsider = await bind({ loopback: false, relay: true });
    server = await listen({
      dir, loopback: false, relay: true,
      allowed: id => approved && phone.id().toString() === id,
      dispatch: request => { requests++; return { ok: true, id: request.id }; },
    });
    const published = EndpointTicket.fromString(server.ticket).endpointAddr();
    assert.notEqual(published.relayUrl(), null, "Synthetic server must reach its real N0 relay");
    const target = new EndpointAddr(published.id(), null, []);
    const pin = EndpointTicket.fromString(EndpointTicket.fromAddr(target).toString()).endpointAddr();
    assert.equal(pin.id().toString(), server.endpointId);
    assert.equal(pin.relayUrl(), null);
    assert.deepEqual(pin.directAddresses(), []);
    // Native address lookup receives no direct coordinate or relay URL here.
    await assert.rejects(() => phone.connect(pin, PAIR), "Operational relay must not advertise pairing ALPN");
    const conn = await phone.connect(pin, ALPN);
    assert.equal(conn.remoteId().toString(), server.endpointId);
    assert.deepEqual(await rpc(conn), { ok: true, id: "test" });
    console.log("Authenticated synthetic ID-only path", conn.paths().map(p => ({ relay: p.isRelay, selected: p.isSelected })));
    const rejected = await outsider.connect(pin, ALPN);
    await assert.rejects(() => rpc(rejected));
    approved = false;
    await assert.rejects(() => rpc(conn));
    const revoked = await phone.connect(pin, ALPN);
    await assert.rejects(() => rpc(revoked));
    assert.equal(requests, 1);
  });
