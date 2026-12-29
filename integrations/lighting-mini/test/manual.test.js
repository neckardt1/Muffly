import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, readFileSync, mkdirSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { Scheduler } from "../scheduler.js";
import { Fake } from "../fake.js";
import { initial, rooms } from "../schedule.js";
import { replace } from "../files.js";

const all = rooms.map(({ id }) => id);
const bed = "bedroom-1",
  office = "office";
const minute = 60000;
const day = 1440 * minute;
const fade = (start, durationMin = 2) => ({ enabled: true, start, durationMin });
const routine = (overrides = {}) => ({
  ...structuredClone(initial),
  zone: "UTC",
  roomIds: [bed, office],
  sunrise: fade("07:00"),
  sunset: fade("07:10"),
  ...overrides,
});
const set = (brightness, roomIds = [bed], extra = {}) => ({
  op: "setLights",
  brightness,
  roomIds,
  ...extra,
});
const ramp = (phase, durationMin = 10, roomIds = [bed]) => ({
  op: "startRamp",
  phase,
  durationMin,
  roomIds,
});
const cancel = (roomIds = [bed]) => ({ op: "cancelRamp", roomIds });

function setup(t, start = "2026-01-14T06:59:00Z") {
  const dir = mkdtempSync(join(tmpdir(), "lighting-manual-"));
  const file = join(dir, "schedule.json");
  const device = new Fake();
  const epoch = Date.parse(start);
  const calls = [];
  const move = device.move.bind(device);
  let scheduler,
    now = epoch,
    n = 0;
  device.move = async (id, target, signal, active) => {
    const result = await move(id, target, signal, active);
    calls.push({ id, ...target, at: now - epoch });
    return result;
  };
  function restart() {
    scheduler = new Scheduler({ dir, device, now: () => now });
  }
  function send(op) {
    return scheduler.dispatch({ v: 1, id: "cmd" + ++n, revision: scheduler.state().revision, ...op });
  }
  restart();
  t.after(async () => {
    await scheduler.stop();
    rmSync(dir, { recursive: true, force: true });
  });
  return {
    epoch,
    device,
    calls,
    file,
    restart,
    send,
    get state() {
      return scheduler.state();
    },
    light(id = bed) {
      return scheduler.state().lights.find((l) => l.id === id);
    },
    saved() {
      return JSON.parse(readFileSync(file));
    },
    schedule(schedule = routine()) {
      return send({ op: "setSchedule", schedule });
    },
    at(ms = 0) {
      now = epoch + ms;
      return scheduler.tick();
    },
    change(ms) {
      now = epoch + ms;
    },
  };
}

test("manual requests validate every ID, complete shape, range, revision and hardware lock", async (t) => {
  const h = setup(t);
  for (const bad of [
    set(60, []),
    set(60, ["*"]),
    set(60, ["__proto__"]),
    set(60, ["outside", bed]),
    set(60, [bed, bed]),
    set(-1),
    set(100.1),
    set(101),
    set("50"),
    set(null),
    set(80, [bed], { kelvin: 1499 }),
    set(80, [bed], { kelvin: null }),
    set(80, [bed], { kelvin: 9001 }),
    set(80, [bed], { kelvin: 3000.5 }),
    ramp("sunrise", 181),
    ramp("sunrise", 1.1),
    ramp("sunset", 0),
    ramp("wrong", 10),
    { ...cancel(), phase: "sunset" },
    { ...set(50), enabled: true },
    { ...cancel(), revision: -1 },
    { ...set(80), id: "a/b" },
    { ...set(80), v: 2 },
  ])
    assert.equal(h.send(bad).error.code, "invalid");
  assert.equal(h.send({ ...set(50), revision: 1 }).error.code, "conflict");
  h.device.controlEnabled = false;
  for (const req of [set(55), ramp("sunrise"), cancel()]) assert.equal(h.send(req).error.code, "locked");
  await h.at(1200);
  assert.equal(h.state.revision, 0);
  assert.deepEqual(h.calls, []);
});

test("all lights then one, clamped Kelvin, brightness-only fallback, zero and unselected lights", async (t) => {
  const h = setup(t);
  h.device.lights.set(office, { on: true, level: 80, temperature: false });
  const reply = h.send(set(60, all, { kelvin: 9000 }));
  assert.ok(reply.ok);
  assert.ok(reply.state.lights.every((l) => l.action.status === "pending"));
  assert.equal(h.calls.length, 0);
  await h.at();
  assert.equal(h.calls.length, 4);
  assert.equal(h.light().brightness, 60);
  assert.equal(h.light().kelvin, h.light().maxKelvin);
  assert.equal(h.light().action.status, "completed");
  assert.match(h.light().action.message, /limited/);
  assert.equal(h.light(office).temperatureSupported, false);
  assert.match(h.light(office).action.message, /cannot adjust/);
  assert.equal(h.calls.find((c) => c.id === office).mired, undefined);
  assert.ok(h.send(set(0, [bed], { kelvin: 2400 })).ok);
  await h.at(1000);
  assert.equal(h.calls.at(-1).level, 0);
  assert.equal(h.calls.at(-1).mired, undefined);
  assert.equal(h.light().brightness, 0);
  assert.equal(h.light(office).brightness, 60);
  h.send(set(100, [bed], { kelvin: 1500 }));
  await h.at(2000);
  assert.equal(h.light().kelvin, h.light().minKelvin);
  assert.equal(h.light().brightness, 100);
  assert.deepEqual(h.light().skipped, []);
});

test("receipt survives reconnect, duplicate cannot restart a ramp or replace a newer action", async (t) => {
  const h = setup(t);
  const first = { ...ramp("sunset", 20, [bed, office]), revision: 0, id: "original" };
  assert.equal(h.send(first).state.revision, 1);
  await h.at();
  h.restart();
  h.change(2 * minute);
  assert.equal(h.send({ ...first, roomIds: [office, bed] }).state.revision, 1);
  assert.equal(h.light().action.startedAt, h.epoch);
  assert.equal(h.send({ ...first, durationMin: 5 }).error.code, "conflict");
  assert.equal(h.send(set(50)).state.revision, 2);
  assert.equal(h.send(first).state.revision, 2);
  assert.equal(h.light().action.kind, "set");
  assert.equal(h.light(office).action.kind, "sunset");
  assert.equal(h.saved().receipts.length, 2);
  assert.equal(h.send({ ...first, id: "another" }).error.code, "conflict");
});

test("manual sunrise suppresses only that day, direction and lamp, opposite start wins", async (t) => {
  const h = setup(t);
  h.schedule();
  h.send(ramp("sunrise", 30));
  await h.at();
  h.restart();
  await h.at(minute);
  assert.deepEqual(h.light().skipped, [{ phase: "sunrise", date: "2026-01-14", zone: "UTC" }]);
  assert.equal(h.light().action.source, "manual");
  assert.equal(h.light(office).action.source, "schedule");
  assert.deepEqual(h.light(office).skipped, []);
  await h.at(11 * minute);
  assert.equal(h.light().action.kind, "sunset");
  assert.equal(h.light().action.source, "schedule");
  await h.at(day + minute);
  assert.equal(h.light().action.source, "schedule");
  assert.equal(h.light().action.kind, "sunrise");
  assert.deepEqual(h.light().skipped, []);
});

test("an immediate value interrupts only the current occurrence and does not cancel future starts", async (t) => {
  const h = setup(t);
  h.schedule();
  h.send(set(30));
  await h.at();
  await h.at(minute);
  assert.equal(h.light().action.kind, "sunrise");
  h.send(set(42));
  await h.at(minute + 1000);
  h.restart();
  await h.at(minute + 10000);
  assert.equal(h.light().brightness, 42);
  assert.equal(h.light().action.kind, "set");
  assert.deepEqual(h.light().skipped, []);
  assert.equal(h.light(office).action.kind, "sunrise");
  await h.at(11 * minute);
  assert.equal(h.light().action.kind, "sunset");
  assert.equal(h.light().action.source, "schedule");
});

test("manual progress uses independent measured baselines across restart and daily edits", async (t) => {
  const h = setup(t);
  h.device.lights.set(bed, { on: true, level: 200, temperature: false });
  h.device.lights.set(office, { on: true, level: 100, temperature: false });
  h.send(ramp("sunset", 2, [bed, office]));
  await h.at();
  h.restart();
  h.schedule(routine({ roomIds: [], sunrise: initial.sunrise, sunset: initial.sunset }));
  await h.at(56000);
  assert.equal(h.device.lights.get(bed).level, 100);
  assert.equal(h.device.lights.get(office).level, 50);
  assert.ok(h.calls.every((c) => c.mired === undefined));
  h.change(60000);
  assert.equal(h.light().action.progress, 0.5);
  h.send(cancel([bed]));
  h.restart();
  await h.at(116000);
  assert.equal(h.light().action.status, "cancelled");
  assert.equal(h.light().action.progress, 0.5);
  assert.equal(h.device.lights.get(bed).level, 100);
  assert.equal(h.device.lights.get(office).level, 0);
  await h.at(120000);
  assert.equal(h.light(office).action.status, "completed");
  assert.equal(h.light().skipped.length, 1);
});

test("replacement uses a new baseline, and cancellation never revives a matching daily start", async (t) => {
  const h = setup(t);
  h.schedule();
  h.send(ramp("sunrise", 2));
  await h.at();
  h.change(12000);
  h.send(ramp("sunset", 2));
  const before = h.device.lights.get(bed).level;
  await h.at(12000);
  assert.equal(h.saved().jobs[bed].base.level, before);
  h.send(cancel());
  h.restart();
  await h.at(minute);
  await h.at(11 * minute);
  assert.equal(h.light().action.status, "cancelled");
  assert.deepEqual(
    h.light().skipped.map((s) => s.phase),
    ["sunrise", "sunset"],
  );
  assert.equal(h.calls.filter((x) => x.id === bed).length, 2);
  assert.equal(h.light(office).action.source, "schedule");
});

test("cross-midnight suppression covers an overnight occurrence, then expires on local midnight", async (t) => {
  const h = setup(t, "2026-01-14T23:58:00Z");
  h.schedule(routine({ sunrise: initial.sunrise, sunset: fade("23:59", 8) }));
  h.send(ramp("sunset", 5));
  await h.at();
  h.restart();
  await h.at(3 * minute);
  assert.equal(h.light().action.source, "manual");
  assert.equal(h.light().action.progress, 0.6);
  assert.deepEqual(h.light().skipped, []);
  assert.equal(h.light(office).action.source, "schedule");
  await h.at(5 * minute - 4000);
  await h.at(6 * minute);
  assert.equal(h.light().action.status, "completed");
  await h.at(day + minute);
  assert.equal(h.light().action.source, "schedule");
});

test("spring and fall DST exceptions last one local calendar day, ramps use elapsed time", async (t) => {
  for (const [date, start, hours] of [
    ["2026-03-08", "2026-03-08T09:59:00Z", 23],
    ["2026-11-01", "2026-11-01T08:59:00Z", 25],
  ]) {
    const h = setup(t, start);
    h.schedule(routine({ zone: "America/Los_Angeles", sunrise: fade("06:30"), sunset: initial.sunset }));
    h.send(ramp("sunrise", 10));
    await h.at();
    h.restart();
    await h.at(5 * minute);
    const skip = h.saved().skips[bed][0];
    assert.equal(skip.date, date);
    assert.equal(skip.until - skip.from, hours * 3600000);
    assert.equal(h.light().action.progress, 0.5);
    assert.equal(h.light().action.endAt, h.epoch + 10 * minute);
    await h.at(skip.until - h.epoch);
    assert.deepEqual(h.light().skipped, []);
  }
});

test("offline light retries independently and expired commands never fire late", async (t) => {
  const h = setup(t);
  const read = h.device.read.bind(h.device);
  h.device.read = async (id) => {
    if (id === office) throw Error("offline");
    return read(id);
  };
  h.send(set(25, [bed, office]));
  await h.at();
  assert.equal(h.light().action.status, "completed");
  assert.equal(h.light(office).action.status, "retrying");
  assert.equal(h.light(office).brightness, 71);
  assert.equal(h.state.status.phase, "retrying");
  h.restart();
  h.device.read = read;
  await h.at(31000);
  assert.equal(h.light(office).action.status, "failed");
  assert.equal(h.calls.length, 1);
  h.send(ramp("sunset", 1, [office]));
  h.restart();
  await h.at(92000);
  assert.equal(h.light(office).action.status, "failed");
  assert.equal(h.calls.length, 1);
});

test("pending reads are fenced on a single lamp while another keeps making progress", async (t) => {
  const h = setup(t);
  const waiting = Promise.withResolvers();
  const read = h.device.read.bind(h.device);
  h.device.read = async (id) => (id === office ? waiting.promise : read(id));
  h.send(ramp("sunrise", 2, [bed, office]));
  const first = h.at();
  await new Promise((resolve) => setImmediate(resolve));
  h.change(5000);
  h.send(set(40, [office]));
  const second = h.at(5000);
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(h.calls.length, 2);
  assert.ok(h.calls.every((c) => c.id === bed));
  waiting.resolve({ on: true, level: 150 });
  await Promise.all([first, second]);
  assert.equal(h.calls.length, 2);
  h.device.read = read;
  await h.at(6000);
  assert.equal(h.light(office).brightness, 40);
  assert.equal(h.calls.at(-1).id, office);
});

test("daily checkpoints require their own run field, including an explicit idle null", (t) => {
  const h = setup(t);
  const daily = { revision: 5, schedule: routine(), savedAt: h.epoch };
  replace(h.file, daily);
  assert.throws(h.restart, /checkpoint/);
  replace(h.file, { ...daily, run: false });
  assert.throws(h.restart, /checkpoint/);
  replace(h.file, { ...daily, run: null });
  h.restart();
  assert.equal(h.state.revision, 5);
  assert.deepEqual(h.calls, []);
});

test("partial or mixed manual checkpoints never reset exceptions or receipts", (t) => {
  const h = setup(t);
  assert.ok(h.send(ramp("sunset")).ok);
  const saved = h.saved();
  assert.ok(saved.jobs[bed] && saved.skips[bed].length && saved.cutoffs[bed] && saved.receipts.length);
  for (const key of ["jobs", "skips", "cutoffs", "receipts"]) {
    const incomplete = structuredClone(saved);
    delete incomplete[key];
    for (const invalid of [incomplete, { ...incomplete, run: null }]) {
      replace(h.file, invalid);
      assert.throws(h.restart, /checkpoint/);
      assert.deepEqual(h.saved(), invalid);
    }
  }
  replace(h.file, { ...saved, run: null });
  assert.throws(h.restart, /checkpoint/);
  replace(h.file, saved);
  h.restart();
  assert.equal(h.light().skipped[0].phase, "sunset");
  assert.deepEqual(h.saved(), saved);
  assert.deepEqual(h.calls, []);
});

test("existing daily checkpoint migrates with the original baseline", async (t) => {
  const h = setup(t);
  const schedule = routine({ roomIds: [bed], sunrise: fade("07:00", 2) });
  replace(h.file, {
    revision: 9,
    schedule,
    savedAt: h.epoch,
    run: {
      start: h.epoch + minute,
      end: h.epoch + 3 * minute,
      phase: "sunrise",
      lights: {
        [bed]: {
          base: { on: true, level: 60, temperature: false },
          attempts: 0,
          due: h.epoch + minute + 4000,
        },
      },
    },
  });
  h.restart();
  await h.at(minute + 56000);
  assert.equal(h.state.revision, 9);
  assert.equal(h.calls[0].level, 157);
  assert.equal(h.light().action.source, "schedule");
});

test("a partial write failure keeps the other lamp live and retries from the saved baseline", async (t) => {
  const h = setup(t);
  const send = h.device.move.bind(h.device);
  let first = true;
  h.device.move = async (id, ...args) => {
    if (id === office && first) {
      first = false;
      throw Error("offline");
    }
    return send(id, ...args);
  };
  h.send(ramp("sunset", 1, [bed, office]));
  await h.at();
  assert.equal(h.light().action.status, "running");
  assert.equal(h.light(office).action.status, "retrying");
  h.device.lights.set(office, { on: true, level: 10, temperature: false });
  h.restart();
  await h.at(26000);
  assert.equal(h.light(office).action.status, "running");
  assert.equal(h.calls.filter((c) => c.id === office)[0].level, 90);
  assert.equal(h.calls.filter((c) => c.id === office)[0].mired, undefined);
});

test("cancel during a daily fade holds current level for only the selected lamp", async (t) => {
  const h = setup(t);
  h.schedule();
  await h.at(minute);
  h.send(cancel());
  h.restart();
  await h.at(minute + 10000);
  assert.equal(h.calls.filter((c) => c.id === bed).length, 1);
  assert.equal(h.light().action.status, "cancelled");
  assert.equal(h.light(office).action.status, "running");
  await h.at(11 * minute);
  assert.equal(h.light().action.kind, "sunset");
});

test("unrecognized persisted targets fail closed and a failed durable write cannot queue work", async (t) => {
  const h = setup(t);
  h.send(set(24));
  const saved = h.saved();
  saved.jobs.outside = saved.jobs[bed];
  replace(h.file, saved);
  assert.throws(() => h.restart(), /checkpoint/);
  rmSync(h.file);
  mkdirSync(h.file);
  assert.equal(h.send(set(75, [office])).error.code, "internal");
  assert.equal(h.state.revision, 1);
  await h.at();
  assert.equal(h.state.status.phase, "error");
  assert.equal(h.light().action.status, "failed");
  assert.deepEqual(h.calls, []);
});
