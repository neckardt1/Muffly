import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, statSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { Scheduler } from "../lighting-mini/scheduler.js";
import { trusted } from "../lighting-mini/authorize.js";
import { Fake } from "../lighting-mini/fake.js";
import { privateDir } from "../lighting-mini/files.js";
import { listen } from "../lighting-mini/transport.js";
import { run } from "./client.mjs";

test("unpaired CLI identity is persistent, private and does not imply a pin", (t) => {
  const home = mkdtempSync(join(tmpdir(), "dot-cli-"));
  t.after(() => rmSync(home, { recursive: true }));
  const file = fileURLToPath(new URL("client.mjs", import.meta.url));
  const cli = (...args) => execFileSync(process.execPath, [file, ...args], {
    env: { ...process.env, HOME: home }, stdio: "pipe", encoding: "utf8",
  });
  const result = JSON.parse(cli("identity"));
  assert.deepEqual(Object.keys(result), ["publicID"]);
  assert.match(result.publicID, /^[a-f0-9]{64}$/);
  assert.deepEqual(JSON.parse(cli("identity")), result);
  const dir = join(home, "Library/Application Support/MufflyLightingAgent");
  assert.equal(statSync(dir).mode & 0o777, 0o700);
  assert.equal(statSync(join(dir, "agent.json")).mode & 0o777, 0o600);
  assert.throws(() => cli("status"), /Pin the operator-confirmed/);
});

test("real loopback Iroh, fixture authority, reads, writes, replay and revocation", { timeout: 35000 }, async (t) => {
  const root = mkdtempSync(join(tmpdir(), "dot-peer-"));
  const dir = privateDir(join(root, "lighting"));
  const client = join(root, "agent");
  const source = name => fileURLToPath(new URL("../lighting-mini/" + name, import.meta.url));
  const device = new Fake();
  let now = Date.now();
  const scheduler = new Scheduler({ dir, device, now: () => now });
  const requests = [];
  const server = await listen({
    dir, allowed: (id) => trusted(dir).includes(id),
    dispatch(q) { requests.push(q.op); return scheduler.request(q); },
  });
  t.after(async () => {
    await server.close();
    await scheduler.stop();
    rmSync(root, { recursive: true });
  });
  const port = Number(server.bound.find(s => s.startsWith("127.0.0.1:")).split(":").at(-1));
  assert.ok(port > 0 && port !== 47581);
  const call = (...args) => run(client, port, args);
  const apply = (q) => run(client, port, ["apply"], [Buffer.from(JSON.stringify({ v: 1, ...q }))]);
  const { publicID } = await call("identity");
  const pin = () => call("pin", server.endpointId);
  await assert.rejects(pin, /No authenticated state/);
  assert.equal(existsSync(join(client, "mini.json")), false);
  assert.deepEqual(requests, []);
  const approval = execFileSync("python3", [source("test/approve-pty.py"), process.execPath,
    source("serve.js"), root, publicID, "APPROVE"], { encoding: "utf8", timeout: 16000 });
  assert.equal(approval.trim().split(/\s+/).at(-1), server.endpointId);
  const { state } = await pin();
  assert.equal(state.mode, "fixture");
  assert.equal(state.lights.length, 4);
  assert.ok(state.lights.every(lamp => lamp.current && lamp.observedAt === now));
  await assert.rejects(call("pin", publicID), /mismatch/);
  await assert.rejects(apply({ id: "x", op: "approve" }), /Invalid lighting/);
  await assert.rejects(apply({ id: "x", op: "setLights", revision: 0, roomIds: ["office"], brightness: 150 }), /Invalid lighting/);
  await assert.rejects(run(client, port, ["apply"], [Buffer.alloc(65537)]), /too large/);
  assert.deepEqual(requests, ["getState"]);
  const schedule = state.schedule;
  // Keep the synthetic daily start outside the current time window.
  schedule.zone = new Date(now).getUTCHours() < 12 ? "UTC" : "Etc/GMT+12";
  schedule.roomIds = state.rooms.map(r => r.id);
  schedule.sunset.enabled = true;
  schedule.sunset.start = "22:00";
  await apply({ id: "daily", op: "setSchedule", revision: 0, schedule });
  assert.deepEqual((await call("status")).state.schedule, schedule);
  const set = { id: "office-set", op: "setLights", revision: 1, brightness: 70, roomIds: ["office"] };
  const office = result => result.state.lights.find(lamp => lamp.id === "office");
  await assert.rejects(apply({ ...set, revision: 0 }), /conflict/);
  assert.equal(office(await apply(set)).action.status, "pending");
  assert.equal(device.lights.size, 0);
  await scheduler.tick();
  const done = office(await call("status"));
  assert.equal(done.action.status, "completed");
  assert.equal(done.brightness, 70);
  assert.equal((await apply(set)).state.revision, 2);
  await assert.rejects(apply({ ...set, brightness: 71 }), /conflict/);
  await apply({ id: "fade", op: "startRamp", revision: 2, roomIds: ["office"], phase: "sunrise", durationMin: 10 });
  const stopped = await apply({ id: "stop", op: "cancelRamp", revision: 3, roomIds: ["office"] });
  assert.equal(office(stopped).action.status, "cancelled");
  assert.equal(stopped.state.revision, 4);
  now += 16000;
  device.read = async () => { throw Error("Offline"); };
  const offline = office(await call("status"));
  assert.equal(offline.current, false);
  assert.equal(offline.observation, "unavailable");
  assert.ok(offline.observationError);
  assert.ok(offline.observedAt < offline.attemptedAt);
  assert.equal(offline.brightness, 70);
  device.controlEnabled = false;
  await assert.rejects(apply({ ...set, revision: 4, id: "locked" }), /locked/);
  const before = requests.length;
  execFileSync(process.execPath, [source("serve.js"), "revoke", publicID],
    { env: { ...process.env, MINI_CONTROLLER: root }, stdio: "pipe" });
  await assert.rejects(call("status"), /No authenticated state/);
  await assert.rejects(apply({ ...set, revision: 4, id: "after" }), /uncertain/);
  assert.equal(requests.length, before);
});
