// Run the actual selected modules in fresh processes, with synthetic state and a Fake only.
import assert from "node:assert/strict";
import { readFileSync, realpathSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { idle } from "./checkpoint.mjs";
import { Fake } from "../lighting-mini/fake.js";

process.umask(0o077);
const [, , root, phase, expected] = process.argv;
const stable = join(root, "runtime");
const selected = realpathSync(join(root, "app"));
const from = (file) => import(pathToFileURL(join(selected, file)).href);
const { Scheduler } = await from("scheduler.js");
const { auditBuild } = await from("observations.js");
assert.equal(auditBuild, expected);
const { privateDir } = await from("files.js");
const { trusted, update } = await from("authorize.js");
const { bind } = await from("transport.js");
const dir = privateDir(join(root, "private", "lighting"));
const device = new Fake();
let moves = 0;
const move = device.move.bind(device);
device.move = (...args) => { moves++; return move(...args); };
const now = Date.parse("2026-12-29T14:00:00Z");
const scheduler = new Scheduler({ dir, device, now: () => now });
const command = { v: 1, id: "accepted", revision: 0, op: "setLights", brightness: 65, roomIds: ["office"] };
const checkpoint = () => JSON.parse(readFileSync(join(dir, "schedule.json"), "utf8"));

try {
  if (phase === "first") {
    const phone = await bind();
    try { update(dir, "trust", phone.id().toString()); } finally { await phone.close(); }
    assert.equal(await idle(dir, stable, now), true);
  } else if (phase === "trial") {
    assert.equal(trusted(dir).length, 1);
    assert((await scheduler.request(command)).ok);
    assert.equal(await idle(dir, stable, now), false); // accepted and still pending
    await scheduler.tick();
    assert.equal(moves, 1);
    assert.equal(await idle(dir, stable, now), true);
    assert.equal(checkpoint().receipts[0].id, command.id);
  } else {
    assert.equal(phase, "rollback");
    assert.equal(trusted(dir).length, 1);
    assert.equal(checkpoint().receipts[0].id, command.id);
    assert.equal(scheduler.state().revision, 1);
    assert((await scheduler.request(command)).ok);
    assert.equal((await scheduler.request({ ...command, brightness: 12 })).error.code, "conflict");
    await scheduler.tick();
    assert.equal(scheduler.state().revision, 1);
    assert.equal(moves, 0);
    assert.equal(await idle(dir, stable, now), true);
  }
} finally { await scheduler.stop(); }
