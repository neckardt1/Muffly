// Pure preflight using the fixed Manual v2 readers, never the proposed update.
// The adapter must fence new RPCs and get a quiet snapshot before invoking it.
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

export async function idle(dir, runtime, now = Date.now()) {
  const load = (name) => import(pathToFileURL(join(runtime, name)).href);
  const { valid, windows } = await load("schedule.js");
  const { restore, active } = await load("actions.js");
  const db = new DatabaseSync(join(dir, "schedule-intent.sqlite"), { readOnly: true });
  try {
    db.exec("BEGIN");
    const row = db.prepare("SELECT id, revision, committed FROM checkpoint WHERE slot=1").get();
    assert(row && row.id === null && row.revision === null);
    let raw;
    try {
      raw = readFileSync(join(dir, "schedule.json"), "utf8");
    } catch (error) {
      if (error.code === "ENOENT" && row.committed === null) return true;
      throw error;
    }
    const data = JSON.parse(raw);
    // Migration from the daily format belongs only to the offline manager.
    assert(!Object.hasOwn(data, "run") && typeof data.checkpoint === "string" &&
      data.checkpoint.length > 0 && data.checkpoint === row.committed);
    assert(Number.isSafeInteger(data.revision) && data.revision >= 0 && Number.isSafeInteger(data.savedAt));
    assert(valid(data.schedule));
    const { jobs, receipts } = restore(data);
    if (Object.values(jobs).some((j) => active(j) || j.inFlight) || receipts.some((r) => r.uncertain))
      return false;
    // Includes overnight and DST spans. Allow ten minutes for both restart legs.
    return !windows(data.schedule, now).some(({ start, end }) => start <= now + 600000 && end > now);
  } finally {
    db.close();
  }
}
