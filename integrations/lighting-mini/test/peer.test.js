import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, statSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { EndpointTicket } from "@number0/iroh";
import { bind, listen, ALPN } from "../transport.js";
import { Scheduler } from "../scheduler.js";
import { replace } from "../files.js";
import { Fake } from "../fake.js";

export async function rpc(c, request) {
  const stream = await c.openBi();
  const tx = stream.send;
  await tx.writeAll(Buffer.isBuffer(request) ? request : Buffer.from(JSON.stringify(request)));
  await tx.finish();
  const bytes = await stream.recv.readToEnd(65536);
  return JSON.parse(Buffer.from(bytes).toString());
}

test(
  "Iroh direct, authenticated streams, persistence, revocation and bounds",
  { timeout: 20000 },
  async (t) => {
    const dir = mkdtempSync(join(tmpdir(), "lighting-"));
    const phone = await bind(),
      outsider = await bind();
    const device = new Fake();
    let id = phone.id().toString(),
      dispatches = 0;
    let scheduler, server;
    async function restart() {
      if (server) await server.close();
      scheduler = new Scheduler({ dir, device });
      server = await listen({
        dir,
        allowed: (p) => id === p,
        dispatch: (q) => {
          dispatches++;
          return scheduler.dispatch(q);
        },
      });
      return EndpointTicket.fromString(server.ticket).endpointAddr();
    }
    t.after(async () => {
      await Promise.all([phone.close(), outsider.close(), server?.close()]);
      rmSync(dir, { recursive: true });
    });
    const addr = await restart();
    assert.equal(addr.relayUrl(), null);
    assert.ok(server.bound.every((a) => a.startsWith("127.0.0.1:") || a.startsWith("[::1]:")));
    const q = { v: 1, id: "test", op: "getState" };
    await assert.rejects(async () => rpc(await outsider.connect(addr, ALPN), q));
    assert.equal(dispatches, 0);
    const conn = await phone.connect(addr, ALPN);
    assert.equal(conn.remoteId().toString(), server.endpointId);
    const r = await rpc(conn, q);
    assert.equal(r.state.revision, 0);
    assert.equal(r.state.mode, "fixture");
    const schedule = r.state.schedule;
    schedule.roomIds = ["bedroom-1"];
    schedule.sunrise.enabled = true;
    const put = { v: 1, id: "set", op: "setSchedule", revision: 0, schedule };
    assert.equal((await rpc(conn, put)).state.revision, 1);
    assert.equal((await rpc(conn, put)).error.code, "conflict");
    assert.equal((await rpc(conn, Buffer.from([0xff]))).error.code, "invalid");
    id = "";
    await assert.rejects(() => rpc(conn, q));
    assert.equal(dispatches, 4);
    id = phone.id().toString();
    const addr2 = await restart();
    assert.equal(addr.id().toString(), addr2.id().toString());
    assert.equal(statSync(join(dir, "identity.json")).mode & 0o777, 0o600);
    const conn2 = await phone.connect(addr2, ALPN);
    assert.deepEqual((await rpc(conn2, q)).state.schedule, schedule);
    await assert.rejects(() => rpc(conn2, Buffer.alloc(65537, 32)));
    assert.equal(dispatches, 5);
  },
);

test("revocation during an asynchronous read prevents the response", { timeout: 12000 }, async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "lighting-observe-"));
  const phone = await bind();
  const waiting = Promise.withResolvers();
  const entered = Promise.withResolvers();
  let approved = true;
  const server = await listen({
    dir,
    allowed: (id) => approved && id === phone.id().toString(),
    dispatch: async () => {
      entered.resolve();
      await waiting.promise;
      return { ok: true };
    },
  });
  t.after(async () => {
    waiting.resolve();
    await phone.close();
    await server.close();
    rmSync(dir, { recursive: true });
  });
  const addr = EndpointTicket.fromString(server.ticket).endpointAddr();
  const c = await phone.connect(addr, ALPN);
  const outcome = assert.rejects(() => rpc(c, { v: 1, op: "getState", id: "read" }));
  await entered.promise;
  approved = false;
  waiting.resolve();
  await outcome;
});

test(
  "authenticated RPC exposes the paused receipt without replaying a published change",
  { timeout: 12000 },
  async (t) => {
    const dir = mkdtempSync(join(tmpdir(), "lighting-receipt-"));
    const phone = await bind();
    const scheduler = new Scheduler({
      dir,
      device: new Fake(),
      write: (file, value) =>
        replace(file, value, () => {
          throw Error("simulated directory failure");
        }),
    });
    const server = await listen({
      dir,
      allowed: (id) => id === phone.id().toString(),
      dispatch: (req) => scheduler.request(req),
    });
    t.after(async () => {
      await phone.close();
      await server.close();
      await scheduler.stop();
      rmSync(dir, { recursive: true });
    });
    const addr = EndpointTicket.fromString(server.ticket).endpointAddr();
    assert.equal(addr.relayUrl(), null);
    const c = await phone.connect(addr, ALPN);
    const set = { v: 1, op: "setLights", id: "queued", revision: 0, roomIds: ["office"], brightness: 77 };
    assert.equal((await rpc(c, set)).error.code, "unknown");
    await scheduler.tick();
    assert.equal((await rpc(c, set)).error.code, "unknown");
    const { state } = await rpc(c, { v: 1, op: "getState", id: "check" });
    assert.equal(state.recovery.id, set.id);
    assert.equal(state.recovery.revision, state.revision);
    assert.equal(state.controlEnabled, false);
    assert.equal(state.lights.at(-1).action.status, "failed");
    assert.equal(state.lights.at(-1).observation, "fresh");
    assert.notEqual(state.lights.at(-1).brightness, set.brightness);
  },
);
