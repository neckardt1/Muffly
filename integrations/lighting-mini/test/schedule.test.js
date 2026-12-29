import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, statSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { initial, valid, windows, frame } from "../schedule.js";
import { Scheduler } from "../scheduler.js";
import { Fake } from "../fake.js";
import { lease } from "../files.js";

function settings(delta = {}) {
  return {
    ...structuredClone(initial),
    zone: "UTC",
    roomIds: ["bedroom-1"],
    sunrise: { start: "07:00", durationMin: 1, enabled: true },
    ...delta,
  };
}
function harness(t) {
  const dir = mkdtempSync(join(tmpdir(), "muffly-lighting-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const epoch = Date.parse("2026-01-14T07:00:00Z");
  const device = new Fake();
  const calls = [];
  let time = epoch - 1000;
  const move = device.move.bind(device);
  device.move = async (...args) => {
    calls.push({ id: args[0], at: time - epoch, ...args[1] });
    await move(...args);
  };
  let scheduler;
  function restart() {
    scheduler = new Scheduler({ dir, device, now: () => time });
  }
  restart();
  return {
    dir,
    device,
    calls,
    restart,
    at(ms) {
      time = epoch + ms;
      return scheduler.tick();
    },
    get state() {
      return scheduler.state();
    },
    set(schedule = settings(), revision = scheduler.state().revision) {
      return scheduler.dispatch({ v: 1, id: "test", op: "setSchedule", revision, schedule });
    },
  };
}

test("initial, locked and invalid schedules cannot move a light", async (t) => {
  const h = harness(t);
  assert.equal(h.state.status.phase, "idle");
  assert.equal(valid(initial), true);
  for (const bad of [
    { zone: "Invalid/zone" },
    { roomIds: [] },
    { roomIds: ["*"] },
    { roomIds: ["office", "office"] },
    { extra: true },
    { sunrise: { enabled: true, start: "24:00", durationMin: 1 } },
    { sunrise: { enabled: true, start: "08:30", durationMin: 181 } },
    { sunrise: { enabled: 1, start: "08:30", durationMin: 2 } },
    { sunrise: { enabled: true, start: "08:30", durationMin: 1.5 } },
  ]) {
    assert.equal(h.set(settings(bad)).error.code, "invalid");
  }
  const midnight = settings({
    sunrise: { enabled: true, start: "00:05", durationMin: 5 },
    sunset: { enabled: true, start: "23:55", durationMin: 15 },
  });
  assert.equal(valid(midnight), false);
  midnight.sunrise.start = "00:10";
  assert.equal(valid(midnight), true);
  h.device.controlEnabled = false;
  assert.equal(h.set().error.code, "locked");
  assert.equal(h.set(initial).ok, true);
  await h.at(30000);
  assert.deepEqual(h.calls, []);
});

test("absolute elapsed ramp, selection, persisted revision and restart", async (t) => {
  const h = harness(t);
  h.device.lights.set("bedroom-1", {
    on: false,
    level: 170,
    temperature: true,
    minMired: 153,
    maxMired: 500,
    mired: 333,
  });
  assert.equal(h.set().state.revision, 1);
  assert.equal(h.set(settings(), 0).error.code, "conflict");
  assert.equal(statSync(join(h.dir, "schedule.json")).mode & 0o777, 0o600);
  await h.at(0);
  assert.ok(h.calls[0].level <= 5);
  await h.at(1000);
  assert.equal(h.calls.length, 1);
  h.restart();
  await h.at(26000);
  assert.equal(h.calls.length, 2);
  assert.ok(Math.abs(h.calls[1].level - 128) <= 1);
  assert.ok(h.calls[1].mired < h.calls[0].mired);
  assert.equal(h.state.revision, 1);
  await h.at(56000);
  assert.equal(h.calls[2].level, 254);
  await h.at(60000);
  assert.equal(h.state.status.phase, "scheduled");
  assert.ok(h.calls.every((x) => x.id === "bedroom-1" && x.transition <= 50));
});

test("sunset uses the original baseline, skips off bulbs and ends at zero across midnight", async (t) => {
  const h = harness(t);
  const s = settings({
    roomIds: ["bedroom-1", "office"],
    sunrise: initial.sunrise,
    sunset: { enabled: true, start: "23:59", durationMin: 2 },
  });
  h.device.lights.set("office", { on: false, level: 10 });
  h.set(s);
  const start = (17 * 60 - 1) * 60000;
  await h.at(start);
  h.restart();
  await h.at(start + 56000);
  assert.equal(h.calls.at(-1).level, 90);
  await h.at(start + 116000);
  assert.equal(h.calls.at(-1).level, 0);
  assert.ok(h.calls.every((x) => x.id === "bedroom-1"));
});

test("cancellation during pending read and while active", async (t) => {
  const h = harness(t);
  h.set();
  await h.at(0);
  h.set(initial);
  await h.at(8000);
  assert.equal(h.calls.length, 1);
  const { promise, resolve } = Promise.withResolvers();
  h.device.read = () => promise;
  h.set();
  const task = h.at(86400000);
  h.set(initial);
  resolve({ on: true, level: 100 });
  await task;
  assert.equal(h.calls.length, 1);
  assert.equal(h.state.status.phase, "idle");
});

test("retry is per room, backs off and never replays an expired window", async (t) => {
  const h = harness(t);
  h.set(settings({ roomIds: ["bedroom-1", "office"] }));
  let tries = 0;
  const read = h.device.read.bind(h.device);
  h.device.read = async (id) => {
    if (id === "office" && ++tries === 1) throw Error("offline");
    return read(id);
  };
  await h.at(0);
  assert.equal(h.state.status.phase, "retrying");
  await h.at(1000);
  assert.equal(tries, 1);
  await h.at(2000);
  assert.equal(h.state.status.phase, "sunrise");
  assert.equal(h.calls.length, 2);
  h.restart();
  await h.at(120000);
  assert.equal(h.calls.length, 2);
  assert.equal(h.state.status.phase, "error");
});

test("a late save skips the current window, a missed day never bursts", async (t) => {
  const h = harness(t);
  await h.at(2000);
  h.set();
  await h.at(5000);
  h.restart();
  await h.at(86400000 + 61000);
  assert.equal(h.calls.length, 0);
});

test("DST folds once, gaps shift and duration stays elapsed", () => {
  const s = settings({ zone: "America/Los_Angeles" });
  const check = (wall, start) => {
    s.sunrise = { enabled: true, start: wall, durationMin: 90 };
    const list = windows(s, Date.parse(start));
    assert.equal(list.length, 4);
    assert.equal(list[1].start, Date.parse(start));
    assert.equal(list[1].end - list[1].start, 5400000);
  };
  check("01:30", "2026-11-01T08:30:00Z");
  check("02:30", "2026-03-08T10:30:00Z");
});

test("bounded smooth steps and brightness-only fallback", () => {
  assert.deepEqual(frame("sunrise", 1, { temperature: false }, 10), { level: 254, transition: 50 });
  const base = { level: 205, temperature: true, minMired: 250, maxMired: 390, mired: 302 };
  for (const phase of ["sunrise", "sunset"]) {
    let prev;
    for (let i = 0; i <= 100; i++) {
      const step = frame(phase, i / 100, base, 4);
      assert.ok(step.mired >= 250 && step.mired <= 390);
      if (prev) assert.ok(phase === "sunrise" ? step.level >= prev.level : step.level <= prev.level);
      prev = step;
    }
  }
});

test("only one scheduler can own a state directory", (t) => {
  const h = harness(t);
  const unlock = lease(h.dir);
  assert.throws(() => lease(h.dir));
  unlock();
  lease(h.dir)();
});
