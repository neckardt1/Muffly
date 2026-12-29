import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { EndpointTicket } from "@number0/iroh";
import { PAIR, Pairing, context } from "../pairing.js";
import { Botan } from "../botan.js";
import { bind, listen, ALPN } from "../transport.js";
import { privateDir } from "../files.js";
import { trusted } from "../authorize.js";
import { spawn, execFileSync } from "node:child_process";
import { createInterface } from "node:readline";
import { once } from "node:events";
import { setTimeout as wait } from "node:timers/promises";
import { lanRoute } from "../local-route.js";

const decode = (s) => Buffer.from(s, "base64");
const encode = (b) => Buffer.from(b).toString("base64");
const begin = { v: 2, op: "begin" };
const state = { v: 1, op: "getState", id: "state" };
async function rpc(conn, request) {
  const stream = await conn.openBi();
  const tx = stream.send;
  await tx.writeAll(Buffer.from(JSON.stringify(request)));
  await tx.finish();
  return JSON.parse(Buffer.from(await stream.recv.readToEnd(65536)).toString());
}

async function start(phone, addr, code, change) {
  const c = await phone.connect(addr, PAIR);
  const hello = await rpc(c, begin);
  if (!hello.ok) throw Error("Window closed");
  const me = phone.id().toBytes();
  const peer = c.remoteId().toBytes();
  const salt = decode(hello.salt);
  const binding = context(decode(hello.window), salt, me, peer);
  if (change) change(binding);
  const worker = new Botan("prover-test");
  try {
    await worker.password(salt, code);
    await worker.write(binding);
    const share = await worker.read(65);
    const reply = await rpc(c, { v: 2, op: "prove", share: encode(share) });
    if (!reply.ok) throw Error("Share not accepted");
    await worker.write(decode(reply.response));
    const confirmation = encode(
      await worker.read(32).catch(() => {
        throw Error("Prover did not confirm the Mini");
      }),
    );
    return { c, proof: { v: 2, op: "confirm", confirmation } };
  } catch (e) {
    c.close(1n, Buffer.alloc(0));
    throw e;
  } finally {
    worker.close();
  }
}
async function setup(t) {
  const root = mkdtempSync(join(tmpdir(), "muffly-spake-"));
  const dir = privateDir(join(root, "lighting"));
  const phone = await bind();
  let now = 0,
    clock = Date.now();
  let pair, server, addr, code;
  async function restart() {
    await server?.close();
    pair = new Pairing(dir, { now: () => now, wall: () => clock });
    server = await listen({
      dir,
      pairing: pair,
      allowed: (id) => trusted(dir).includes(id),
      dispatch: () => ({ ok: true }),
    });
    addr = EndpointTicket.fromString(server.ticket).endpointAddr();
  }
  await restart();
  t.after(async () => {
    code?.fill(0);
    await phone.close();
    await server.close();
    rmSync(root, { recursive: true });
  });
  return {
    root,
    phone,
    restart,
    get pair() {
      return pair;
    },
    get addr() {
      return addr;
    },
    async open() {
      code?.fill(0);
      await pair.open((b) => {
        code = Buffer.from(b);
      });
    },
    async start(fn) {
      return start(phone, addr, code, fn);
    },
    async wrong() {
      const wrong = Buffer.from(code);
      wrong[0] = wrong[0] === 65 ? 66 : 65;
      try {
        return await start(phone, addr, wrong);
      } finally {
        wrong.fill(0);
      }
    },
    connect: () => phone.connect(addr, ALPN),
    async busy() {
      const conn = await phone.connect(addr, PAIR);
      const response = await rpc(conn, begin);
      // A busy reply arrives before the server sees its final QUIC ACK.
      // Release the pending start before advancing the simulated clock.
      if (!response.ok) await withinDeadline(conn.closed());
      return response;
    },
    tick(ms) {
      now += ms;
      clock += ms;
    },
    advanceWall(ms) {
      clock += ms;
    },
    list() {
      return trusted(dir);
    },
  };
}
test("Botan RFC 9383 Appendix C and synthetic profile fixture", () => {
  const output = execFileSync(".local/vectors", [".local/spake2p.vec"], { encoding: "utf8" });
  assert.ok(output.includes("a6d4b87da1d88d74e54c5ebb85fb8ef6a5cad1451b5da55c771b13bf91347a39"));
});
test(
  "private window, dual confirmation, atomic pin, reconnect, restart, revoke",
  { timeout: 35000 },
  async (t) => {
    const h = await setup(t);
    await assert.rejects(h.busy);
    await assert.rejects(async () => rpc(await h.connect(), state));
    await h.open();
    const { c, proof } = await h.start();
    assert.deepEqual(h.list(), []);
    assert.equal((await h.busy()).error, "busy");
    assert.equal((await rpc(c, proof)).paired, true);
    assert.equal(h.pair.available, false);
    assert.deepEqual(h.list(), [h.phone.id().toString()]);
    await assert.rejects(h.busy);
    assert.equal((await rpc(await h.connect(), state)).ok, true);
    const pin = h.addr.id().toString();
    await h.restart();
    assert.equal(h.addr.id().toString(), pin);
    const conn = await h.connect();
    assert.equal((await rpc(conn, state)).ok, true);
    // Exercise the operator CLI against isolated state while the server is running.
    const env = { ...process.env, MINI_CONTROLLER: h.root };
    const run = (...args) =>
      execFileSync(process.execPath, ["serve.js", ...args], {
        env,
        stdio: ["ignore", "pipe", "pipe"],
        encoding: "utf8",
      });
    assert.throws(() => run("trust", h.phone.id().toString()));
    assert.throws(() => run("enroll", "en0")); // no TTY
    assert.match(run("revoke", h.phone.id().toString()), /Trusted phones 0/);
    assert.deepEqual(h.list(), []);
    await assert.rejects(() => rpc(conn, state));
    await assert.rejects(async () => rpc(await h.connect(), state));
  },
);
test(
  "incorrect code and a mismatched phone or Mini transcript cannot authorize",
  { timeout: 35000 },
  async (t) => {
    const h = await setup(t);
    await h.open();
    await assert.rejects(h.wrong, /Prover did not confirm the Mini/);
    assert.deepEqual(h.list(), []);
    // Rotate the window between independent negative tests.
    for (const i of [55, 87]) {
      await h.open();
      await assert.rejects(
        () =>
          h.start((b) => {
            b[i] ^= 1;
          }),
        /Prover did not confirm the Mini/,
      );
      assert.deepEqual(h.list(), []);
    }
  },
);
test("one-shot proof, failure cooldown and five-attempt close", { timeout: 35000 }, async (t) => {
  const h = await setup(t);
  await h.open();
  let old;
  for (let i = 0; i < 5; i++) {
    const { c, proof } = await h.start();
    const response = await rpc(c, old ?? { v: 2, op: "confirm", confirmation: encode(Buffer.alloc(32)) });
    assert.equal(response.ok, false);
    await withinDeadline(c.closed());
    old = proof;
    assert.deepEqual(h.list(), []);
    if (i < 4) assert.equal((await h.busy()).error, "busy");
    h.tick(2100);
  }
  assert.equal(h.pair.available, false);
  await assert.rejects(h.busy);
});
test(
  "expiry at confirmation, timeout, cancellation and changed windows are fail-closed",
  { timeout: 35000 },
  async (t) => {
    const h = await setup(t);
    for (const action of [
      () => h.tick(30001),
      () => h.advanceWall(181000),
      () => h.pair.cancel(),
      () => h.open(),
      () => h.restart(),
    ]) {
      await h.open();
      const { c, proof } = await h.start();
      await action();
      assert.equal(
        await rpc(c, proof).then(
          (r) => r.ok,
          () => false,
        ),
        false,
      );
      assert.deepEqual(h.list(), []);
    }
  },
);
test(
  "disposable fixture handles enrollment, authenticated all-light writes and disconnected ramps",
  { timeout: 25000 },
  async (t) => {
    const child = spawn("./pair-fixture", ["--fixture-pipe"], { stdio: ["pipe", "pipe", "inherit"] });
    const exited = once(child, "exit");
    const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
    const phone = await bind();
    t.after(async () => {
      child.stdin.end("quit\n");
      await exited;
      await phone.close();
    });
    const hello = JSON.parse((await lines.next()).value);
    const addr = EndpointTicket.fromString(hello.ticket).endpointAddr();
    assert.ok(/^[A-HJ-NP-Z]{10}$/.test(hello.code));
    const typed = hello.code.slice(0, 5).toLowerCase() + "- " + hello.code.slice(5);
    const { c, proof } = await start(phone, addr, typed);
    assert.equal((await rpc(c, proof)).paired, true);
    const conn = await phone.connect(addr, ALPN);
    const s = (await rpc(conn, state)).state;
    assert.equal(s.mode, "fixture");
    assert.equal(s.revision, 0);
    assert.equal(s.schedule.sunrise.enabled, false);
    assert.deepEqual(s.schedule.roomIds, []);
    const roomIds = s.rooms.map((r) => r.id);
    const set = { v: 1, id: "all", op: "setLights", revision: 0, roomIds, brightness: 57, kelvin: 3200 };
    const other = await bind();
    try {
      await assert.rejects(async () => rpc(await other.connect(addr, ALPN), set));
    } finally {
      await other.close();
    }
    assert.equal((await rpc(conn, set)).state.revision, 1);
    const poll = async (connection, check) => {
      for (let i = 0; i < 35; i++) {
        const view = (await rpc(connection, state)).state;
        if (check(view)) return view;
        await wait(125);
      }
      throw Error("Fixture did not reach expected state");
    };
    const done = await poll(conn, (r) => r.lights.every((l) => l.action.status === "completed"));
    assert.equal(done.lights.length, 4);
    assert.ok(done.lights.every((l) => l.brightness === 57 && Math.abs(l.kelvin - 3200) < 10));
    const manual = {
      v: 1,
      id: "one",
      op: "startRamp",
      revision: 1,
      roomIds: ["office"],
      phase: "sunset",
      durationMin: 1,
    };
    const queued = await rpc(conn, manual);
    assert.equal(queued.state.revision, 2);
    conn.close(0n, Buffer.alloc(0));
    await wait(1300);
    const again = await phone.connect(addr, ALPN);
    const office = (s) => s.lights.find((l) => l.id === "office");
    const running = await poll(again, (r) => office(r).action.status === "running");
    assert.ok(office(running).action.progress > 0);
    assert.equal(office(running).skipped[0].phase, "sunset");
    assert.ok(running.lights.filter((l) => l.id !== "office").every((l) => !l.skipped.length));
    const replay = await rpc(again, manual);
    assert.equal(replay.state.revision, 2);
    assert.equal(office(replay.state).action.startedAt, office(queued.state).action.startedAt);
    const cancelled = await rpc(again, {
      v: 1,
      id: "stop",
      op: "cancelRamp",
      revision: 2,
      roomIds: ["office"],
    });
    assert.equal(office(cancelled.state).action.status, "cancelled");
    assert.equal(cancelled.state.revision, 3);
  },
);

test("enrollment route permits only direct private addresses on the selected subnet", async () => {
  const interfaces = {
    en9: [
      {
        internal: false,
        family: "IPv4",
        address: "192.168.14.77",
        netmask: "255.255.255.192",
        cidr: "192.168.14.77/26",
      },
    ],
  };
  const route = lanRoute("en9", interfaces);
  assert.equal(route.allows({ kind: "ip", addr: "192.168.14.78:4012" }), true);
  assert.equal(route.allows({ kind: "ip", addr: "192.168.14.33:4012" }), false);
  assert.equal(route.allows({ kind: "relay", addr: "192.168.14.78:4012" }), false);
  assert.equal(route.allows({ kind: "ip", addr: "[::1]:4012" }), false);
  assert.throws(() => lanRoute("lo0", interfaces));
  assert.throws(() => lanRoute("en5", interfaces));
  await assert.rejects(listen({ pairing: {}, loopback: false }), /local-only/);
  await assert.rejects(listen({ pairing: {}, lan: route, relay: true }), /local-only/);
});

test(
  "no claimed ID in JSON, retry after cooldown uses the authenticated connection",
  { timeout: 20000 },
  async (t) => {
    const h = await setup(t);
    await h.open();
    const conn = await h.phone.connect(h.addr, PAIR);
    assert.equal((await rpc(conn, { ...begin, phone: h.phone.id().toString() })).error, "rejected");
    await withinDeadline(conn.closed());
    await assert.rejects(h.busy); // This malformed sender is cooling down.
    h.tick(1100);
    const first = await h.start();
    assert.equal(
      (await rpc(first.c, { ...first.proof, confirmation: encode(Buffer.alloc(32)) })).ok,
      false,
    );
    assert.deepEqual(h.list(), []);
    h.tick(2100);
    const again = await h.start();
    assert.equal((await rpc(again.c, again.proof)).paired, true);
    assert.deepEqual(h.list(), [h.phone.id().toString()]);
  },
);

test(
  "interface-specific transport accepts direct Iroh on loopback and can refuse a route",
  { timeout: 20000 },
  async (t) => {
    const dir = mkdtempSync(join(tmpdir(), "muffly-interface-"));
    const phone = await bind();
    const pairing = new Pairing(dir);
    let allow = true,
      observed;
    const server = await listen({
      dir,
      pairing,
      loopback: false,
      lan: {
        iface: "lo0",
        address: "127.0.0.1",
        allows(remote) {
          observed = remote;
          return allow && remote.kind === "ip" && remote.addr?.startsWith("127.0.0.1:");
        },
      },
      allowed: (id) => trusted(dir).includes(id),
      dispatch: () => ({ ok: true }),
    });
    let code;
    t.after(async () => {
      code?.fill(0);
      await phone.close();
      await server.close();
      rmSync(dir, { recursive: true });
    });
    const addr = EndpointTicket.fromString(server.ticket).endpointAddr();
    assert.equal(addr.relayUrl(), null);
    assert.equal(addr.directAddresses().length, 1);
    assert.match(addr.directAddresses()[0], /^127\.0\.0\.1:/);
    await pairing.open((b) => {
      code = Buffer.from(b);
    });
    const { c, proof } = await start(phone, addr, code);
    assert.equal((await rpc(c, proof)).paired, true);
    assert.equal(observed.kind, "ip");
    allow = false;
    await assert.rejects(async () => rpc(await phone.connect(addr, ALPN), state));
  },
);

// The Node binding cannot reduce the initial receive credit before a handshake.
// Stall the exact send promise it would block on. Connections, streams, shared
// job accounting, PAKE and close notifications still use the real loopback stack.
function holdSend(pair, match, step) {
  const original = pair.serve.bind(pair);
  const entered = Promise.withResolvers();
  const release = Promise.withResolvers();
  const calls = [];
  pair.serve = (conn) =>
    original({
      remoteId: () => conn.remoteId(),
      async acceptBi() {
        const { recv, send } = await conn.acceptBi();
        let selected = false;
        const wrapped = {};
        for (const name of ["writeAll", "finish", "stopped"]) {
          wrapped[name] = (...args) => {
            if (name === "writeAll") selected = match(JSON.parse(args[0]));
            if (selected) {
              calls.push(name);
              if (step === name) {
                entered.resolve();
                return release.promise;
              }
            }
            return send[name](...args);
          };
        }
        return { recv, send: wrapped };
      },
    });
  return {
    reached: entered.promise,
    async release() {
      const before = [...calls];
      release.resolve();
      await new Promise((resolve) => setImmediate(resolve));
      assert.deepEqual(calls, before, "a late I/O completion must not resume a closed stream");
    },
  };
}

async function withinDeadline(task, ms = 4000) {
  let timer;
  try {
    return await Promise.race([
      task,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(Error("Connection did not close in time")), ms);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

test(
  "blocked busy write and rejection finish release real QUIC connections",
  { timeout: 18000 },
  async (t) => {
    const h = await setup(t);
    const other = await bind();
    t.after(() => other.close());
    await h.open();
    const { c, proof } = await h.start();
    const write = holdSend(h.pair, (r) => r.error === "busy", "writeAll");
    const finish = holdSend(h.pair, (r) => r.error === "rejected", "finish");
    const busy = await h.phone.connect(h.addr, PAIR);
    const bad = await other.connect(h.addr, PAIR);
    const jobs = [
      assert.rejects(() => rpc(busy, begin)),
      assert.rejects(() => rpc(bad, { ...begin, extra: true })),
    ];
    await withinDeadline(Promise.all([write.reached, finish.reached]));
    await withinDeadline(Promise.all([busy.closed(), bad.closed(), ...jobs]));
    await write.release();
    await finish.release();
    assert.deepEqual(h.list(), []);
    assert.equal((await rpc(c, proof)).paired, true);
    assert.equal((await rpc(await h.connect(), state)).ok, true);
  },
);

test(
  "a stalled receipt after the pin closes and the authorized phone can reconnect",
  { timeout: 15000 },
  async (t) => {
    const h = await setup(t);
    await h.open();
    const hold = holdSend(h.pair, (r) => r.paired, "writeAll");
    const { c, proof } = await h.start();
    const receipt = assert.rejects(() => rpc(c, proof));
    await withinDeadline(hold.reached);
    assert.equal(h.pair.available, false);
    await withinDeadline(Promise.all([c.closed(), receipt]));
    await hold.release();
    assert.deepEqual(h.list(), [h.phone.id().toString()]);
    assert.equal((await rpc(await h.connect(), state)).ok, true);
  },
);

test(
  "window expiry and operator cancellation release active, silent and stalled sessions",
  { timeout: 20000 },
  async (t) => {
    const h = await setup(t);
    const silent = await bind();
    t.after(() => silent.close());
    const hold = holdSend(h.pair, (r) => r.error === "busy", "stopped");
    for (const expire of [true, false]) {
      await h.open();
      const { c, proof } = await h.start();
      const waiting = await silent.connect(h.addr, PAIR);
      const busy = await h.phone.connect(h.addr, PAIR);
      assert.equal((await rpc(busy, begin)).error, "busy");
      await withinDeadline(hold.reached);
      assert.equal(busy.closeReason(), null);
      assert.equal(waiting.closeReason(), null);
      if (expire) {
        h.advanceWall(181000);
        await assert.rejects(() => rpc(c, proof));
      } else {
        h.pair.cancel();
      }
      // Do not wait for the longer response and pre-begin timeouts.
      await withinDeadline(Promise.all([c.closed(), busy.closed(), waiting.closed()]), 1200);
      assert.equal(h.pair.available, false);
      assert.deepEqual(h.list(), []);
    }
    await hold.release();
  },
);

test(
  "silent pre-begin has a short deadline and a peer-specific cooldown",
  { timeout: 15000 },
  async (t) => {
    const h = await setup(t);
    const other = await bind();
    t.after(() => other.close());
    await h.open();
    const silent = await other.connect(h.addr, PAIR);
    const { c, proof } = await h.start();
    await withinDeadline(silent.closed());
    await assert.rejects(async () => rpc(await other.connect(h.addr, PAIR), begin));
    h.tick(1100);
    assert.equal((await rpc(await other.connect(h.addr, PAIR), begin)).error, "busy");
    assert.equal((await rpc(c, proof)).paired, true);
  },
);

test(
  "pairing cap leaves existing grants usable and cancellation frees all waiting jobs",
  { timeout: 18000 },
  async (t) => {
    const h = await setup(t);
    await h.open();
    const { c, proof } = await h.start();
    assert.equal((await rpc(c, proof)).paired, true);
    await h.open();
    const peers = await Promise.all(Array.from({ length: 4 }, () => bind()));
    t.after(() => Promise.all(peers.map((p) => p.close())));
    const accepted = Promise.withResolvers();
    let count = 0;
    const original = h.pair.serve.bind(h.pair);
    h.pair.serve = (conn) => {
      const job = original(conn);
      if (++count === 4) accepted.resolve();
      return job;
    };
    const waiting = await Promise.all(peers.map((p) => p.connect(h.addr, PAIR)));
    await withinDeadline(accepted.promise);
    await assert.rejects(h.busy);
    assert.equal((await rpc(await h.connect(), state)).ok, true);
    assert.ok(waiting.every((conn) => conn.closeReason() === null));
    h.pair.cancel();
    await withinDeadline(Promise.all(waiting.map((conn) => conn.closed())), 1200);
    await h.open();
    const second = await h.start();
    assert.equal((await rpc(second.c, second.proof)).paired, true);
    assert.equal((await rpc(await h.connect(), state)).ok, true);
  },
);

test("version 2 requires the new ALPN and rejects a version 1 begin", { timeout: 16000 }, async (t) => {
  const h = await setup(t);
  await h.open();
  assert.equal(PAIR.toString(), "muffin-lighting-pair/2");
  await assert.rejects(() => h.phone.connect(h.addr, Buffer.from("muffin-lighting-pair/1")));
  const conn = await h.phone.connect(h.addr, PAIR);
  const rejected = await rpc(conn, { v: 1, op: "begin" });
  assert.deepEqual(rejected, { v: 2, ok: false, error: "rejected" });
  await withinDeadline(conn.closed());
  assert.deepEqual(h.list(), []);
  h.tick(1100);
  const { c, proof } = await h.start();
  const receipt = await rpc(c, proof);
  assert.deepEqual(receipt, { v: 2, ok: true, paired: true });
  assert.equal((await rpc(await h.connect(), state)).ok, true);
});
