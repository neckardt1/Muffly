import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { Scheduler } from "../scheduler.js";
import { Fake } from "../fake.js";
import { lease, replace, PublishedError } from "../files.js";
import { initial } from "../schedule.js";
import { Checkpoints } from "../checkpoints.js";

const roomIds = ["bedroom-1"];
const instant = { v: 1, op: "setLights", id: "blind-set", revision: 0, roomIds, brightness: 50 };
const ramp = { v: 1, op: "startRamp", id: "fade", revision: 0, roomIds, phase: "sunrise", durationMin: 5 };
const daily = {
  v: 1,
  op: "setSchedule",
  id: "daily",
  revision: 0,
  schedule: {
    ...initial,
    zone: "UTC",
    roomIds,
    sunrise: { enabled: true, start: "07:00", durationMin: 1 },
  },
};

function setup(t) {
  const root = mkdtempSync(join(tmpdir(), "manual-write-"));
  const dir = join(root, "lighting");
  mkdirSync(dir, { mode: 0o700 });
  const file = join(dir, "schedule.json");
  const device = new Fake();
  let time = Date.parse("2026-01-14T06:59:58Z"),
    moves = 0,
    saves = 0,
    scheduler;
  const move = device.move.bind(device);
  device.move = async (...args) => {
    moves++;
    return move(...args);
  };
  let at = 0,
    stage;
  function write(path, value) {
    ++saves;
    if (saves !== at) return replace(path, value);
    if (stage === "before") throw Error("Simulated write failure");
    return replace(path, value, () => {
      assert.equal(JSON.parse(readFileSync(file)).revision, value.revision);
      throw Error("Simulated directory sync failure");
    });
  }
  function restart() {
    scheduler = new Scheduler({ dir, device, now: () => time, write });
  }
  restart();
  t.after(async () => {
    await scheduler.stop();
    rmSync(root, { recursive: true, force: true });
  });
  return {
    dir,
    file,
    get moves() {
      return moves;
    },
    get state() {
      return scheduler.state();
    },
    fail(n = 1, when = "after") {
      at = saves + n;
      stage = when;
    },
    tick(ms = 0) {
      time += ms;
      return scheduler.tick();
    },
    restart,
    dispatch: (r) => scheduler.dispatch(r),
    operator: (...args) =>
      execFileSync(process.execPath, ["serve.js", ...args], {
        env: { ...process.env, MINI_CONTROLLER: root },
        encoding: "utf8",
        stdio: ["ignore", "pipe", "pipe"],
      }),
  };
}

test("replace distinguishes a visible rename from an unpublished failure", (t) => {
  const h = setup(t);
  const path = join(h.dir, "value.json");
  replace(path, { v: 1 });
  assert.throws(
    () =>
      replace(path, { v: 2 }, () => {
        throw Error("directory open failed");
      }),
    PublishedError,
  );
  assert.equal(JSON.parse(readFileSync(path)).v, 2);
  assert.throws(() => replace(path, { v: 3n }), TypeError);
  assert.equal(JSON.parse(readFileSync(path)).v, 2);
});

test("a failed pre-rename submission leaves the revision and previous job intact", async (t) => {
  const h = setup(t);
  assert.ok(h.dispatch(ramp).ok);
  h.fail(1, "before");
  const set = { ...instant, revision: 1 };
  assert.equal(h.dispatch(set).error.code, "internal");
  assert.equal(h.state.revision, 1);
  assert.equal(h.state.recovery, undefined);
  assert.equal(new Checkpoints(h.dir).pending(), undefined);
  h.restart();
  assert.equal(h.state.lights[0].action.id, ramp.id);
  assert.ok(h.dispatch(set).ok);
  await h.tick();
  assert.equal(h.moves, 1);
});

for (const input of [instant, ramp, daily]) {
  test(
    input.op + " after-rename failure fences disk receipt, retries and startup until local discard",
    async (t) => {
      const h = setup(t);
      h.fail();
      assert.equal(h.dispatch(input).error.code, "unknown");
      assert.equal(JSON.parse(readFileSync(h.file)).revision, 1);
      assert.equal(statSync(join(h.dir, "schedule-intent.sqlite")).mode & 0o777, 0o600);
      for (let i = 0; i < 2; i++) {
        assert.equal(h.state.revision, 1);
        assert.equal(h.state.recovery.id, input.id);
        assert.equal(h.state.controlEnabled, false);
        assert.equal(h.state.status.phase, "error");
        assert.equal(h.dispatch(input).error.code, "unknown");
        assert.equal(h.dispatch({ ...instant, id: "different", revision: 1 }).error.code, "unknown");
        await h.tick(3000);
        assert.equal(h.moves, 0);
        h.restart();
      }
      const unlock = lease(h.dir);
      try {
        assert.throws(() => h.operator("discard-write", input.id, "1"));
      } finally {
        unlock();
      }
      assert.match(h.operator("review-storage"), /Unresolved write/);
      assert.throws(() => h.operator("discard-write", input.id, "0"));
      assert.throws(() => h.operator("discard-write", "different", "1"));
      assert.match(h.operator("discard-write", input.id, "1"), /Daily routines disabled/);
      h.restart();
      assert.equal(h.state.recovery, undefined);
      assert.equal(h.state.schedule.sunrise.enabled, false);
      assert.equal(h.state.revision, 2);
      assert.equal(h.dispatch(input).error.code, "unknown");
      await h.tick(1000);
      assert.equal(h.moves, 0);
      assert.ok(h.dispatch({ ...instant, id: "explicit-replacement", revision: 2 }).ok);
      await h.tick();
      assert.equal(h.moves, 1);
    },
  );
}

test("lost completion write does not replay an already delivered one-shot", async (t) => {
  for (const stage of ["before", "after"]) {
    const h = setup(t);
    assert.ok(h.dispatch(instant).ok);
    h.fail(2, stage); // baseline with inFlight, then adapter result
    await h.tick();
    assert.equal(h.moves, 1);
    assert.equal(h.dispatch(instant).error.code, "unknown");
    h.restart();
    await h.tick(1000);
    assert.equal(h.moves, 1);
    assert.equal(h.dispatch(instant).error.code, "unknown");
    assert.equal(h.state.recovery?.id, stage === "after" ? instant.id : undefined);
  }
});

test("a second directory sync failure during discard retains the guard", async (t) => {
  const h = setup(t);
  h.fail();
  h.dispatch(instant);
  const store = new Checkpoints(h.dir, (path, v) =>
    replace(path, v, () => {
      throw Error("io");
    }),
  );
  assert.throws(() => store.discard(JSON.parse(store.load()), instant.id, 1, Date.now()), PublishedError);
  assert.equal(store.pending().id, instant.id);
  h.restart();
  assert.equal(h.state.controlEnabled, false);
  await h.tick(2000);
  assert.equal(h.moves, 0);
});

test("missing journal or restoring an old snapshot alone cannot replay pending jobs", async (t) => {
  const h = setup(t);
  h.dispatch(instant);
  const old = readFileSync(h.file);
  await h.tick();
  assert.equal(h.moves, 1);
  writeFileSync(h.file, old);
  assert.throws(h.restart, /matching schedule/);
  const other = setup(t);
  other.fail();
  assert.equal(other.dispatch(ramp).error.code, "unknown");
  rmSync(join(other.dir, "schedule-intent.sqlite"));
  assert.throws(other.restart, /matching schedule/);
  assert.equal(other.moves, 0);
});

test("a lost rename leaves a guard even when the new file is missing", async (t) => {
  const h = setup(t);
  h.fail();
  h.dispatch(instant);
  rmSync(h.file);
  h.restart();
  assert.equal(h.state.controlEnabled, false);
  assert.equal(h.state.recovery.id, instant.id);
  assert.equal(h.dispatch(instant).error.code, "unknown");
  h.operator("discard-write", instant.id, "1");
  h.restart();
  assert.equal(h.state.revision, 2);
  assert.equal(h.dispatch(instant).error.code, "unknown");
  await h.tick();
  assert.equal(h.moves, 0);
});

test("process exit after rename and before directory sync leaves work inert", async (t) => {
  const h = setup(t);
  const code = `
    import { replace } from "./files.js";
    import { Scheduler } from "./scheduler.js";
    import { Fake } from "./fake.js";
    const scheduler = new Scheduler({
      dir: process.argv[1],
      now: () => Date.parse("2026-01-14T06:59:58Z"),
      device: new Fake(),
      write: (path, value) => replace(path, value, () => process.exit(71)),
    });
    scheduler.dispatch(JSON.parse(process.argv[2]));
  `;
  const child = spawnSync(
    process.execPath,
    ["--input-type=module", "-e", code, h.dir, JSON.stringify(instant)],
    { timeout: 5000 },
  );
  assert.equal(child.status, 71);
  h.restart();
  assert.equal(h.state.recovery.id, instant.id);
  assert.equal(h.dispatch(instant).error.code, "unknown");
  await h.tick(1000);
  assert.equal(h.moves, 0);
});
