import assert from "node:assert/strict";
import { test } from "node:test";
import { createRequire } from "node:module";
import { spawn } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as delay } from "node:timers/promises";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { ABI, BASELINE, MANAGER, hash } from "./authority.mjs";
import { run } from "./entry.mjs";
import { ALPN, bind } from "../../lighting-mini/transport.js";
import { privateDir } from "../../lighting-mini/files.js";
import { update } from "../../lighting-mini/authorize.js";

const runtime = realpathSync(fileURLToPath(new URL("../../lighting-mini", import.meta.url)));
const childPath = fileURLToPath(new URL("fixture.mjs", import.meta.url));
const { EndpointTicket } = createRequire(join(runtime, "package.json"))("@number0/iroh");
const trial = "versions/2-" + "e".repeat(40);
process.umask(0o077);
function put(root, name, value, mode = 0o640) {
  const path = join(root, name);
  writeFileSync(path + ".tmp", typeof value === "string" ? value : JSON.stringify(value));
  chmodSync(path + ".tmp", mode);
  renameSync(path + ".tmp", path);
}
async function until(fn) {
  for (let i = 0; i < 240; i++) {
    const value = fn();
    if (value) return value;
    await delay(25);
  }
  throw Error("Timed out waiting for fixture");
}
function read(dir, name) {
  try {
    return JSON.parse(readFileSync(join(dir, name), "utf8"));
  } catch (e) {
    if (e.code !== "ENOENT") throw e;
  }
}
async function fixture(t, phase = "open", edit = () => {}) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "loader-v2-")));
  const dir = privateDir(join(root, "data"));
  const phone = await bind();
  let child;
  t.after(async () => {
    if (child && child.exitCode === null && child.signalCode === null) {
      child.kill("SIGTERM");
      try {
        await until(() => child.exitCode !== null || child.signalCode);
      } catch {
        child.kill("SIGKILL");
      }
    }
    await phone.close();
    rmSync(root, { recursive: true, force: true });
  });
  update(dir, "trust", phone.id().toString());
  const p = {
    abi: ABI,
    manager: MANAGER,
    epoch: "a".repeat(32),
    mode: "enabled",
    job: hash("fixture job"),
    target: phase === "trial" ? trial : "runtime",
    pin: BASELINE,
    phase,
    nonce: "b".repeat(32),
    until: Date.now() + 80000,
  };
  const receipt = {
    abi: ABI,
    active: "runtime",
    pending: phase === "open" ? null : { target: trial, mode: "enabled" },
  };
  if (phase === "trial") {
    const path = join(root, trial);
    mkdirSync(path, { recursive: true });
    const keys =
      "actions.js authorize.js botan.js checkpoints.js code.js files.js inspect.js known-key.js local-route.js matter.js observations.js operator.js package.json pairing.js pnpm-lock.yaml run.js schedule.js scheduler.js serve.js transport.js";
    for (const k of keys.split(" ")) copyFileSync(join(runtime, k), join(path, k));
    symlinkSync(join(runtime, "node_modules"), join(path, "node_modules"));
  }
  put(root, "job", "fixture job", 0o644);
  put(root, "entry", "fixture entry", 0o440);
  put(root, "admission.json", p);
  put(root, "release-state.json", receipt);
  edit(root, p);
  child = spawn(process.execPath, [childPath, root], {
    stdio: "ignore",
    env: { PATH: "/usr/bin:/bin", TOKIO_WORKER_THREADS: "2" },
  });
  const exited = () => until(() => child.exitCode !== null || child.signalCode);
  const status = () => read(dir, "loader-status.json");
  const ready = async () => {
    await until(() => status()?.nonce === p.nonce || child.exitCode !== null);
    assert.equal(status()?.pid, child.pid);
    const ep = read(dir, "endpoint.json");
    const addr = EndpointTicket.fromString(ep.ticket).endpointAddr();
    const c = await phone.connect(addr, ALPN);
    assert.equal(c.remoteId().toString(), ep.endpointId);
    return c;
  };
  const drain = async () => {
    put(root, "admission.json", { ...p, phase: "drain", nonce: "c".repeat(32) });
    await until(() => status()?.phase === "drain");
    return status().quiet;
  };
  return { root, dir, p, child, exited, ready, drain, status };
}
async function rpc(conn, q, release) {
  const s = await conn.openBi();
  await s.send.writeAll(Buffer.from(JSON.stringify(q)));
  if (release) await release();
  await s.send.finish();
  return JSON.parse(Buffer.from(await s.recv.readToEnd(65536)).toString());
}
const query = { v: 1, op: "getState", id: "check" };
const action = { v: 1, op: "setLights", id: "once", revision: 0, roomIds: ["office"], brightness: 41 };

test("uninstalled entry rejects ambient authority", async () => {
  await assert.rejects(run({}));
});
test("approved phone, real sealed transport, queued frame fenced before dispatch", async (t) => {
  const f = await fixture(t);
  const conn = await f.ready();
  assert.equal((await rpc(conn, query)).state.controlEnabled, true);
  let quiet;
  await assert.rejects(
    rpc(conn, action, async () => {
      quiet = await f.drain();
    }),
  );
  assert.equal(quiet, true);
  assert.equal(read(f.dir, "schedule.json"), undefined);
  put(f.root, "admission.json", f.p);
  await f.exited();
  assert(!existsSync(join(f.root, "moved")));
});
test("the authorized mutation commits before a queued phone revocation", async (t) => {
  const f = await fixture(t);
  put(f.root, "revoke-next-turn", "1");
  const conn = await f.ready();
  // No response may escape after revocation. Check the actual receipt order,
  // since observing an aborted stream alone cannot distinguish a late write.
  await assert.rejects(rpc(conn, action));
  await until(() => existsSync(join(f.root, "revoked.json")));
  assert.deepEqual(read(f.dir, "peers.json"), []);
  assert.deepEqual(
    read(f.dir, "schedule.json").receipts.map((r) => r.id),
    [action.id],
  );
  assert.deepEqual(read(f.root, "revoked.json"), [action.id]);
});
test("revocation before the frame finishes prevents the write", async (t) => {
  const f = await fixture(t);
  const conn = await f.ready();
  assert((await rpc(conn, query)).ok);
  const [id] = read(f.dir, "peers.json");
  let revoked = false;
  await assert.rejects(
    rpc(conn, action, () => {
      update(f.dir, "revoke", id);
      revoked = true;
    }),
  );
  assert(revoked);
  assert.deepEqual(read(f.dir, "peers.json"), []);
  assert.equal(read(f.dir, "schedule.json"), undefined);
  assert(!existsSync(join(f.root, "moved")));
});
test("a blocked device operation cannot cross the drain barrier", async (t) => {
  const f = await fixture(t);
  put(f.root, "stall", "1");
  const conn = await f.ready();
  assert((await rpc(conn, action)).ok);
  await until(() => existsSync(join(f.root, "in-flight")));
  await f.drain();
  assert(!existsSync(join(f.root, "moved")));
  assert.equal(read(f.dir, "schedule.json").receipts[0].id, action.id);
});
for (const phase of ["trial", "recovery"]) {
  test(phase + " rejects approved mutations and stops on consent loss", async (t) => {
    const f = await fixture(t, phase);
    const conn = await f.ready();
    await assert.rejects(rpc(conn, action));
    unlinkSync(join(f.root, "job"));
    await f.exited();
    assert.equal(f.child.exitCode, 0);
    assert.equal(read(f.dir, "schedule.json"), undefined);
    assert.equal(f.status(), undefined);
  });
}
for (const [label, change] of Object.entries({
  "wrong mode": (root, p) => put(root, "admission.json", { ...p, mode: "locked" }),
  "wrong entry": (root) => put(root, "entry", "modified"),
  "job bytes": (root) => put(root, "job", "fixture job ", 0o644),
  "unsafe job mode": (root) => chmodSync(join(root, "job"), 0o666),
  "expired trial": (root, p) => put(root, "admission.json", { ...p, until: 0 }),
  "unapproved module": (root) => put(join(root, trial), "scheduler.js", "throw Error('not trusted');"),
  "different manager": (root, p) => put(root, "admission.json", { ...p, manager: "0".repeat(64) }),
  "missing pending receipt": (root) =>
    put(root, "release-state.json", { abi: ABI, active: "runtime", pending: null }),
}))
  test(label + " rejected before ready", async (t) => {
    const f = await fixture(t, "trial", change);
    await f.exited();
    assert.notEqual(f.child.exitCode, 0);
    assert.equal(f.status(), undefined);
  });
