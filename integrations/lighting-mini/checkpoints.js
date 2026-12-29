import { randomUUID } from "node:crypto";
import { closeSync, constants, fstatSync, openSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { PublishedError, readPrivate, replace } from "./files.js";
import { active } from "./actions.js";

// The intent is committed separately BEFORE replacing the JSON. A crash or
// directory sync failure cannot make an unconfirmed JSON snapshot runnable.
// The controller lease serializes writers, including offline recovery.
export class Checkpoints {
  #path;
  #journal;
  #write;
  constructor(dir, write = replace) {
    this.#path = join(dir, "schedule.json");
    this.#journal = join(dir, "schedule-intent.sqlite");
    this.#write = write;
    // A private parent directory is required by the controller.
    const fd = openSync(this.#journal, constants.O_CREAT | constants.O_RDWR | constants.O_NOFOLLOW, 0o600);
    try {
      const file = fstatSync(fd);
      if (!file.isFile() || file.nlink !== 1 || file.mode & 0o077 || file.uid !== process.getuid())
        throw Error("Expected a private intent journal");
    } finally {
      closeSync(fd);
    }
    this.#withDb((db) =>
      db.exec(
        `CREATE TABLE IF NOT EXISTS checkpoint (
          slot INTEGER PRIMARY KEY CHECK(slot=1), id TEXT, revision INTEGER, committed TEXT
        );
        INSERT OR IGNORE INTO checkpoint (slot) VALUES (1);`,
      ),
    );
  }

  #withDb(fn) {
    const db = new DatabaseSync(this.#journal);
    try {
      db.exec("PRAGMA synchronous=FULL; PRAGMA fullfsync=ON");
      return fn(db);
    } finally {
      db.close();
    }
  }

  load() {
    const raw = readPrivate(this.#path);
    const row = this.#withDb((db) => db.prepare("SELECT id, committed FROM checkpoint WHERE slot=1").get());
    // Older JSON has no token until its first journaled write. A partial
    // restore of a new checkpoint must never turn an old job into fresh work.
    if (row.id === null && (JSON.parse(raw)?.checkpoint ?? null) !== row.committed)
      throw Error("Restore the matching schedule and intent journal together");
    return raw;
  }

  pending() {
    return this.#withDb((db) =>
      db.prepare("SELECT id, revision FROM checkpoint WHERE slot=1 AND id IS NOT NULL").get(),
    );
  }

  save(data, id) {
    const revision = data.revision;
    const checkpoint = randomUUID();
    const result = this.#withDb((db) =>
      db.prepare("UPDATE checkpoint SET id=?,revision=? WHERE slot=1 AND id IS NULL").run(id, revision),
    );
    if (result.changes !== 1) throw Error("An earlier write needs review");
    try {
      this.#write(this.#path, { ...data, checkpoint });
    } catch (e) {
      if (!(e instanceof PublishedError)) this.#clear(id, revision);
      throw e;
    }
    this.#clear(id, revision, checkpoint);
  }

  #clear(id, revision, checkpoint = null) {
    try {
      const result = this.#withDb((db) =>
        db
          .prepare(
            `UPDATE checkpoint SET id=NULL, revision=NULL, committed=coalesce(?,committed)
                  WHERE slot=1 AND id=? AND revision=?`,
          )
          .run(checkpoint, id, revision),
      );
      if (result.changes !== 1) throw Error("Unexpected checkpoint intent");
    } catch (cause) {
      throw new PublishedError(cause);
    }
  }

  // Local only, with the service stopped. Never run or reissue pending work.
  // Repeating recovery after an interrupted cleanup is safe.
  discard(data, id, revision, now) {
    const intent = this.pending();
    if (!intent || intent.id !== id || intent.revision !== revision)
      throw Error("Review the current pending write first");
    const safe = structuredClone(data);
    safe.schedule.sunrise.enabled = false;
    safe.schedule.sunset.enabled = false;
    safe.savedAt = now;
    safe.revision = Math.max(safe.revision, revision) + 1;
    for (const job of Object.values(safe.jobs)) {
      if (active(job) || job.inFlight || job.id === id) {
        Object.assign(job, {
          status: "failed",
          stoppedAt: now,
          message: "Stopped during recovery. Verify the lamp before retrying.",
        });
        delete job.inFlight;
      }
    }
    for (const receipt of safe.receipts) {
      if (receipt.id === id) receipt.uncertain = true;
    }
    // Even if the rename rolled back, fence the old request ID and revision.
    safe.discarded = { id, revision };
    safe.checkpoint = randomUUID();
    this.#write(this.#path, safe);
    this.#clear(id, revision, safe.checkpoint);
  }
}
