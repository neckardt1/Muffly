import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { Checkpoints } from "../checkpoints.js";
import { restore } from "../actions.js";
import { Fake } from "../fake.js";
import { lease, replace, PublishedError } from "../files.js";
import { Scheduler } from "../scheduler.js";
import { initial } from "../schedule.js";

const epoch = Date.parse("2026-12-28T06:59:59Z");
const request = (enabled, revision = 0, id = "edit") => ({
  v: 1,
  id,
  revision,
  op: "setSchedule",
  schedule: {
    ...initial,
    zone: "UTC",
    roomIds: ["office"],
    sunrise: { enabled, start: "07:00", durationMin: 5 },
  },
});

function setup(t, enabled = false) {
  const root = mkdtempSync(join(tmpdir(), "lighting-daily-"));
  const dir = join(root, "lighting");
  mkdirSync(dir, { mode: 0o700 });
  const device = new Fake();
  device.controlEnabled = enabled;
  const path = join(dir, "schedule.json");
  let moves = 0,
    now = epoch,
    writes = 0,
    fault,
    scheduler;
  device.move = async () => {
    moves++;
  };
  function write(file, value) {
    if (++writes !== fault?.at) return replace(file, value);
    if (fault.before) throw Error("pre-rename");
    replace(file, value, () => {
      assert.equal(JSON.parse(readFileSync(path)).revision, value.revision);
      throw Error("directory sync failure");
    });
  }
  function restart() {
    scheduler = new Scheduler({ dir, device, write, now: () => now });
  }
  restart();
  t.after(async () => {
    await scheduler.stop();
    rmSync(root, { recursive: true, force: true });
  });
  return {
    dir,
    path,
    restart,
    device,
    get moves() {
      return moves;
    },
    fail(n = 1, before = false) {
      fault = { at: writes + n, before };
    },
    get state() {
      return scheduler.dispatch({ v: 1, id: "check", op: "getState" }).state;
    },
    send: (req) => scheduler.dispatch(req),
    tick(ms = 1000) {
      now += ms;
      return scheduler.tick();
    },
    operator: (...args) =>
      execFileSync(process.execPath, ["serve.js", ...args], {
        env: { ...process.env, MINI_CONTROLLER: root },
        stdio: ["ignore", "pipe", "pipe"],
        encoding: "utf8",
      }),
  };
}

test("locked draft survives restart and a pre-rename failure preserves the prior receipt", async (t) => {
  const h = setup(t);
  assert.equal(h.send(request(true)).error.code, "locked");
  assert.equal(h.send(request(false)).state.revision, 1);
  const previous = readFileSync(h.path);
  h.fail(1, true);
  const next = request(false, 1, "next");
  next.schedule.sunrise.start = "08:00";
  assert.equal(h.send(next).error.code, "internal");
  assert.deepEqual(readFileSync(h.path), previous);
  h.restart();
  assert.equal(h.state.revision, 1);
  assert.equal(h.state.recovery, undefined);
  assert.equal(h.send(next).state.revision, 2);
  h.restart();
  assert.equal(h.state.schedule.sunrise.start, "08:00");
  await h.tick();
  assert.equal(h.moves, 0);
});

for (const enabled of [false, true]) {
  test(
    (enabled ? "enabled simulation" : "locked draft") + " stays paused after rename until offline discard",
    async (t) => {
      const h = setup(t, enabled);
      const req = request(enabled);
      h.fail();
      assert.equal(h.send(req).error.code, "unknown");
      assert.equal(statSync(join(h.dir, "schedule-intent.sqlite")).mode & 0o777, 0o600);
      for (let n = 0; n < 2; n++) {
        const state = h.state;
        assert.equal(state.revision, 1);
        assert.deepEqual(state.schedule, req.schedule);
        assert.equal(state.recovery.id, req.id);
        assert.equal(state.recovery.revision, 1);
        assert.equal(state.status.phase, "error");
        assert.equal(state.controlEnabled, false);
        assert.equal(h.send(req).error.code, "unknown");
        assert.equal(h.send(request(false, 1, "another")).error.code, "unknown");
        await h.tick();
        assert.equal(h.moves, 0);
        h.restart();
      }
      const unlock = lease(h.dir);
      try {
        assert.throws(() => h.operator("discard-write", req.id, "1"));
      } finally {
        unlock();
      }
      assert.match(h.operator("review-storage"), /Unresolved write edit revision 1/);
      assert.throws(() => h.operator("discard-write", "wrong", "1"));
      assert.throws(() => h.operator("discard-write", req.id, "0"));
      assert.match(h.operator("discard-write", req.id, "1"), /routines disabled/);
      h.restart();
      assert.equal(h.state.revision, 2);
      assert.equal(h.state.controlEnabled, enabled);
      assert.equal(h.state.recovery, undefined);
      assert.equal(h.state.schedule.sunrise.enabled, false);
      assert.equal(h.state.schedule.sunset.enabled, false);
      assert.equal(h.send(req).error.code, "unknown");
      await h.tick();
      assert.equal(h.moves, 0);
      assert.ok(h.send(request(false, 2, "reviewed")).ok);
    },
  );
}

test("interrupted discard cannot clear the guard even when the first rename rolled back", async (t) => {
  const h = setup(t, true);
  h.fail();
  h.send(request(true));
  rmSync(h.path);
  h.restart();
  assert.equal(h.state.revision, 0);
  assert.equal(h.state.recovery.revision, 1);
  const store = new Checkpoints(h.dir, (path, value) =>
    replace(path, value, () => {
      throw Error("sync");
    }),
  );
  const prior = restore({ revision: 0, schedule: initial, savedAt: epoch, run: null });
  assert.throws(() => store.discard(prior, "edit", 1, epoch), PublishedError);
  h.restart();
  assert.equal(h.state.recovery.id, "edit");
  await h.tick();
  assert.equal(h.moves, 0);
  h.operator("discard-write", "edit", "1");
  h.restart();
  assert.equal(h.state.schedule.sunrise.enabled, false);
  assert.equal(h.state.recovery, undefined);
});

test("loss of the journal cannot silently enable a published schedule", (t) => {
  const h = setup(t, true);
  h.fail();
  h.send(request(true));
  rmSync(join(h.dir, "schedule-intent.sqlite"));
  assert.throws(h.restart, /matching schedule/);
});

test("process exit between rename and sync leaves the new run inert", async (t) => {
  const h = setup(t, true);
  const script = `
    import {replace} from "./files.js";
    import {Scheduler} from "./scheduler.js";
    import {Fake} from "./fake.js";
    const scheduler=new Scheduler({dir:process.argv[1],device:new Fake(),now:()=>${epoch},
      write:(path,value)=>replace(path,value,()=>process.exit(71))});
    scheduler.dispatch(JSON.parse(process.argv[2]));
  `;
  const child = spawnSync(
    process.execPath,
    ["--input-type=module", "-e", script, h.dir, JSON.stringify(request(true))],
    { timeout: 5000 },
  );
  assert.equal(child.status, 71);
  h.restart();
  assert.equal(h.state.recovery.id, "edit");
  await h.tick();
  assert.equal(h.moves, 0);
});

test("a failed baseline checkpoint aborts the active tick and survives restart", async (t) => {
  const h = setup(t, true);
  assert.ok(h.send(request(true)).ok);
  h.fail(2); // Create the run, then save the initial lamp reading.
  await h.tick();
  assert.equal(h.state.status.phase, "error");
  assert.equal(h.state.recovery.id, "daily-" + (epoch + 1000));
  h.restart();
  await h.tick(6000);
  assert.equal(h.moves, 0);
});

test("an uncertain edit cancels an older in-progress read", async (t) => {
  const h = setup(t, true);
  const read = Promise.withResolvers(),
    started = Promise.withResolvers();
  h.device.read = () => {
    started.resolve();
    return read.promise;
  };
  h.send(request(true));
  const work = h.tick();
  await started.promise;
  h.fail();
  assert.equal(h.send(request(false, 1, "disabling")).error.code, "unknown");
  read.resolve({ on: true, level: 180 });
  await work;
  assert.equal(h.state.recovery.id, "disabling");
  assert.equal(h.moves, 0);
});
