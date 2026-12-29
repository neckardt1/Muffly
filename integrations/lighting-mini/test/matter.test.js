import { test } from "node:test";
import assert from "node:assert/strict";
import { normalize, transitions } from "../matter.js";
import { frame } from "../schedule.js";
import { hardware } from "../matter.js";
import { mkdtempSync, mkdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { replace } from "../files.js";
import { update, trusted } from "../authorize.js";
import { SecretKey } from "@number0/iroh";

function sandbox(t) {
  const dir = mkdtempSync(join(tmpdir(), "fake-controller-"));
  t.after(() => rmSync(dir, { recursive: true }));
  return dir;
}

test("actual Matter encoders, temperature clipping and fallback, no device I/O", () => {
  const a = {
    on: true,
    level: 200,
    minMired: 230,
    maxMired: 400,
    mired: 333,
    commands: [10],
    features: 16,
  };
  const base = normalize(a);
  const target = frame("sunrise", 1, base, 4);
  assert.deepEqual(target, { level: 254, mired: 230, transition: 40 });
  const reqs = transitions(base, target);
  assert.deepEqual(
    reqs.map((r) => r.invokeRequests[0].commandPath),
    [
      { endpointId: 1, clusterId: 8, commandId: 4 },
      { endpointId: 1, clusterId: 768, commandId: 10 },
    ],
  );
  assert.ok(reqs.every((r) => r.requireExistingSession && r.batchDuration === false));
  assert.throws(() => transitions(base, { ...target, level: 255 }));
  assert.throws(() => transitions(base, { ...target, transition: 300 }));
  assert.throws(() => transitions(base, { ...target, mired: 900 }));
  assert.throws(() => normalize({ on: false, level: null }));
  assert.equal(transitions(normalize({ ...a, commands: [] }), target).length, 1);
  assert.equal(transitions(base, frame("sunset", 1, base, 4)).length, 1);
  assert.equal(frame("sunrise", 0, base, 4).level, 200);
  assert.equal(frame("sunset", 0, normalize({ ...a, mired: null }), 4).mired, undefined);
});

test("default real adapter rejects commands before opening a controller", async (t) => {
  const dir = sandbox(t);
  mkdirSync(join(dir, "storage", "mini-lamp"), { mode: 0o700, recursive: true });
  replace(join(dir, "rooms.json"), {
    "bedroom-1": { peer: "a" },
    "bedroom-2": { peer: "b" },
    "living-room": { peer: "c" },
    office: { peer: "d" },
  });
  const adapter = hardware(dir);
  assert.equal(adapter.controlEnabled, false);
  await assert.rejects(adapter.move("office", { level: 100 }), /locked/);
  await adapter.close();
});

test("operator allowlist is empty until explicit local approval", (t) => {
  const dir = sandbox(t);
  const id = SecretKey.generate().public().toString();
  assert.deepEqual(trusted(dir), []);
  assert.throws(() => update(dir, "trust", "anything"));
  update(dir, "trust", id);
  update(dir, "trust", id);
  assert.deepEqual(trusted(dir), [id]);
  update(dir, "revoke", id);
  assert.deepEqual(trusted(dir), []);
});
