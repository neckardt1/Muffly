// Use a private temporary home so the integration test cannot enroll a phone on the shared fixture.
import { mkdtempSync, rmSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { promisify } from "node:util";
import { execFile, spawn } from "node:child_process";
import { once } from "node:events";
import { setTimeout as wait } from "node:timers/promises";
import assert from "node:assert/strict";
import { readPrivate } from "../files.js";

process.umask(0o077);
const dir = mkdtempSync(join(tmpdir(), "swift-iroh-"));
const handoff = join(dir, "Developer", "MufflyLightingFixture");
const endpoint = join(handoff, "endpoint.json");
const child = spawn("./fixture", [], {
  env: { ...process.env, HOME: dir, FIXTURE_PORT: "0" },
  stdio: ["ignore", "ignore", "inherit"],
});
const exit = once(child, "exit");
try {
  for (let n = 0; n < 200 && !existsSync(endpoint) && child.exitCode === null; n++) await wait(50);
  assert.equal(JSON.parse(readPrivate(endpoint))?.pid, child.pid, "Fixture did not start");
  const { stdout } = await promisify(execFile)(resolve(process.argv[2]), [handoff], { timeout: 20000 });
  console.log(stdout.trim());
  const saved = JSON.parse(readPrivate(join(handoff, "simulation", "schedule.json")));
  assert.equal(saved.revision, 4);
  assert.equal(saved.jobs.office.status, "cancelled");
} finally {
  child.kill("SIGTERM");
  await exit;
  rmSync(dir, { recursive: true });
}
