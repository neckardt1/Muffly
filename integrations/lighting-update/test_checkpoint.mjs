// Read-only upgrade preflight against synthetic v2 receipts and checkpoint intents.
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { DatabaseSync } from "node:sqlite";
import { Checkpoints } from "../lighting-mini/checkpoints.js";
import { initial } from "../lighting-mini/schedule.js";
import { idle } from "./checkpoint.mjs";

process.umask(0o077);
const dir = mkdtempSync(join(tmpdir(), "manual-maintenance-"));
const runtime = fileURLToPath(new URL("../lighting-mini", import.meta.url));
const now = Date.parse("2026-12-29T14:00:00Z");
const journal = new Checkpoints(dir);
const draft = { revision: 1, savedAt: now, schedule: initial, jobs: {}, skips: {}, cutoffs: {}, receipts: [] };
const check = () => idle(dir, runtime, now);
try {
  journal.save(draft, "draft");
  assert(await check());
  for (const field of ["jobs", "skips", "cutoffs", "receipts"]) {
    const broken = structuredClone(draft);
    delete broken[field];
    journal.save(broken, "broken");
    await assert.rejects(check());
  }
  journal.save({ ...draft, run: null }, "mixed");
  await assert.rejects(check());
  journal.save({revision: 1, savedAt: now, schedule: initial, run: null}, "legacy");
  await assert.rejects(check());
  journal.save({ ...draft, receipts: [{ id: "old", signature: "test", uncertain: true }] }, "uncertain");
  assert.equal(await check(), false);
  for (const [start, safe] of [["13:55", false], ["14:09", false], ["14:11", true]]) {
    const schedule = { ...initial, zone: "UTC", roomIds: ["office"], sunrise: { enabled: true, start, durationMin: 10 } };
    journal.save({ ...draft, schedule }, "routine");
    assert.equal(await check(), safe);
  }
  const db = new DatabaseSync(join(dir, "schedule-intent.sqlite"));
  db.exec("UPDATE checkpoint SET id='pending',revision=2 WHERE slot=1");
  await assert.rejects(check());
  db.exec("UPDATE checkpoint SET id=NULL,revision=NULL,committed='other' WHERE slot=1");
  await assert.rejects(check());
  db.close();
  console.log("Manual preflight passed for schema, intent, uncertainty, token mismatch and routine windows");
} finally { rmSync(dir, { recursive: true, force: true }); }
