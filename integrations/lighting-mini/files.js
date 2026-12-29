import {
  closeSync,
  fsyncSync,
  lstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  renameSync,
  writeFileSync,
  unlinkSync,
} from "node:fs";
import { randomUUID } from "node:crypto";
import { dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";

export function privateDir(dir) {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  check(dir, true);
  return dir;
}

function check(path, directory = false) {
  const stat = lstatSync(path);
  if (
    stat.uid !== process.getuid() ||
    stat.mode & 0o077 ||
    !(directory ? stat.isDirectory() : stat.isFile() && stat.nlink === 1)
  ) {
    throw new Error("Expected private, owner-only local storage");
  }
}

export function readPrivate(path) {
  try {
    check(path);
    return readFileSync(path, "utf8");
  } catch (e) {
    if (e.code === "ENOENT") return null;
    throw e;
  }
}

// The new contents are visible even when the parent cannot be synced.
export class PublishedError extends Error {
  constructor(cause) {
    super("Published, durability unknown", { cause });
  }
}

function syncParent(path) {
  const parent = openSync(dirname(path), "r");
  try {
    fsyncSync(parent);
  } finally {
    closeSync(parent);
  }
}

export function replace(path, value, sync = syncParent) {
  const temp = path + "." + randomUUID();
  const fd = openSync(temp, "wx", 0o600);
  try {
    try {
      writeFileSync(fd, JSON.stringify(value) + "\n");
      // Node disables fsync in the restricted fixture process. It still uses atomic rename.
      if (!process.permission) fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
    renameSync(temp, path);
  } catch (e) {
    try {
      unlinkSync(temp);
    } catch {}
    throw e;
  }
  if (process.permission) return;
  try {
    sync(path);
  } catch (e) {
    throw new PublishedError(e);
  }
}

// OS releases this exclusive lease even on an unclean exit. No PID guessing.
export function lease(dir, file = "lease.sqlite") {
  const db = new DatabaseSync(join(dir, file));
  try {
    db.exec("BEGIN EXCLUSIVE");
  } catch {
    db.close();
    throw new Error("A lighting controller is already running");
  }
  return () => db.close();
}
