import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Scheduler } from "../scheduler.js";
import { rooms } from "../schedule.js";

const query = { v: 1, id: "query", op: "getState" };
const office = "office";
const set = {
  v: 1,
  id: "setting",
  op: "setLights",
  roomIds: [office],
  brightness: 80,
  kelvin: 3300,
  revision: 0,
};
function setup(t, controlEnabled = false) {
  const dir = mkdtempSync(join(tmpdir(), "readback-"));
  let now = Date.parse("2026-12-29T08:00Z");
  const values = new Map(
    rooms.map(({ id }) => [
      id,
      {
        on: true,
        level: 127,
        temperature: true,
        mired: 300,
        minMired: 153,
        maxMired: 500,
      },
    ]),
  );
  const reads = [],
    moves = [];
  // A synthetic adapter with Matter semantics. No snapshot shortcut and
  // move() acknowledges only. Physical state can change independently.
  const device = {
    mode: "matter",
    controlEnabled,
    async read(id, signal) {
      signal.throwIfAborted();
      reads.push(id);
      return { ...values.get(id) };
    },
    async move(id, target, signal, active) {
      signal.throwIfAborted();
      assert.ok(active());
      moves.push({ id, target });
    },
  };
  const scheduler = new Scheduler({ device, dir, now: () => now, readTimeout: 100 });
  t.after(async () => {
    await scheduler.stop();
    rmSync(dir, { recursive: true, force: true });
  });
  return {
    device,
    values,
    scheduler,
    reads,
    moves,
    now: () => now,
    time(delta) {
      now += delta;
    },
    request: () => scheduler.request(query),
    lamp: (id = office) => scheduler.state().lights.find((l) => l.id === id),
  };
}

test("idle getState reads without actuation, coalesces readers and reflects an external change", async (t) => {
  const h = setup(t);
  assert.equal(h.lamp().observation, "pending");
  assert.equal(h.lamp().brightness, undefined);
  assert.equal((await h.scheduler.request({ ...query, extra: true })).error.code, "invalid");
  assert.equal(h.reads.length, 0);
  const replies = await Promise.all(Array.from({ length: 8 }, h.request));
  assert.ok(replies.every((r) => r.ok && !r.state.controlEnabled));
  assert.equal(h.reads.length, 4);
  assert.equal(h.lamp().brightness, 50);
  assert.equal(h.lamp().observation, "fresh");
  const sampled = h.lamp().observedAt;
  h.values.get(office).level = 254;
  h.time(4999);
  await h.request();
  assert.equal(h.reads.length, 4);
  assert.equal(h.lamp().observedAt, sampled);
  h.time(1);
  await h.request();
  assert.equal(h.lamp().brightness, 100);
  assert.equal(h.lamp().observedAt, sampled + 5000);
  h.time(15000);
  assert.equal(h.lamp().observation, "stale");
  assert.equal(h.scheduler.dispatch(set).error.code, "locked");
  assert.deepEqual(h.moves, []);
});

test("accepted command has an independent measured readback, including after the transition", async (t) => {
  const h = setup(t, true);
  const baseline = h.device.read.bind(h.device);
  h.device.read = async (id, signal) => {
    if (h.moves.length) h.values.get(id).level = 101;
    return baseline(id, signal);
  };
  const queued = await h.scheduler.request(set);
  assert.equal(queued.state.lights.at(-1).action.status, "pending");
  assert.equal(h.lamp().brightness, undefined);
  await h.scheduler.tick();
  assert.equal(h.lamp().action.status, "completed");
  assert.equal(h.lamp().action.brightness, 80);
  assert.equal(h.lamp().action.kelvin, 3300);
  assert.equal(h.lamp().brightness, 40);
  assert.equal(h.lamp().kelvin, 3333);
  assert.equal(h.reads.length, 2);
  h.device.read = baseline;
  h.values.get(office).level = 202;
  h.time(1000);
  await h.scheduler.tick();
  assert.equal(h.lamp().observedAt, h.now());
  assert.equal(h.lamp().brightness, 80);
  assert.equal(h.moves.length, 1);
  assert.deepEqual(h.reads, [office, office, office]);
});

test("failed post-command read is historical, never fabricates requested values or repeats a write", async (t) => {
  const h = setup(t, true);
  const read = h.device.read.bind(h.device);
  h.device.read = async (id, sig) => {
    if (h.moves.length && id === office) throw Error("offline");
    return read(id, sig);
  };
  const before = h.now();
  h.scheduler.dispatch(set);
  await h.scheduler.tick();
  assert.equal(h.lamp().observedAt, before);
  assert.equal(h.lamp().brightness, 50);
  assert.equal(h.lamp().action.brightness, 80);
  assert.equal(h.lamp().action.status, "completed");
  assert.equal(h.lamp().observation, "unavailable");
  assert.ok(h.lamp().observationError);
  h.time(2000);
  await h.scheduler.tick();
  assert.equal(h.lamp().attemptedAt, h.now());
  assert.equal(h.lamp().observedAt, before);
  assert.equal(h.scheduler.dispatch(set).state.revision, 1);
  h.device.read = read;
  h.values.get(office).on = false;
  h.time(6000);
  await h.request();
  assert.equal(h.lamp().observation, "fresh");
  assert.equal(h.lamp().brightness, 0);
  assert.equal(h.lamp().observationError, undefined);
  assert.equal(h.moves.length, 1);
});

test(
  "one stuck lamp times out without hiding healthy peers or accepting a late response",
  { timeout: 4000 },
  async (t) => {
    const h = setup(t);
    const read = h.device.read.bind(h.device);
    const wait = Promise.withResolvers();
    let abort;
    h.device.read = async (id, signal) => {
      if (id === office) {
        abort = signal;
        return wait.promise;
      }
      return read(id, signal);
    };
    const result = await h.request();
    assert.ok(result.ok);
    assert.equal(abort.aborted, true);
    assert.equal(h.lamp().observation, "unavailable");
    assert.equal(h.lamp().observedAt, undefined);
    assert.equal(h.lamp().attemptedAt, h.now());
    assert.equal(h.lamp("bedroom-1").observation, "fresh");
    h.device.read = read;
    h.time(6000);
    await h.request();
    wait.resolve({ on: true, level: 1 });
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(h.lamp().brightness, 50);
    assert.equal(h.lamp().observation, "fresh");
  },
);

test("a new command cancels an older idle read before it can overwrite new observations", async (t) => {
  const h = setup(t, true);
  const read = h.device.read.bind(h.device);
  const waiting = Promise.withResolvers();
  let signal;
  h.device.read = (id, s) => {
    if (id === office && !signal) {
      signal = s;
      return waiting.promise;
    }
    return read(id, s);
  };
  const pending = h.request();
  h.scheduler.dispatch(set);
  await h.scheduler.tick();
  await pending;
  assert.ok(signal.aborted);
  waiting.resolve({ on: true, level: 1 });
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(h.lamp().brightness, 50);
  assert.equal(h.moves.length, 1);
});
