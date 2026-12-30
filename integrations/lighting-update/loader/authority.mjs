// This module and entry.mjs are fixed bootstrap inputs, never release payloads.
import { constants, openSync, closeSync, fstatSync, lstatSync, readFileSync, realpathSync } from "node:fs";
import { createHash } from "node:crypto";
import { join } from "node:path";

export const CODE = "/Library/Application Support/MufflyLighting";
export const ADMIN = CODE + "Updater";
export const JOB = "/Library/LaunchDaemons/com.muffly.lighting.plist";
export const STATE = "/private/var/db/muffly-lighting/controller";
export const ABI = "macos-arm64/node24.22.3/manual-remote-v3";
export const MANAGER = "d860c94061abe0bb23fa24b8d0f091547415d8ba0b1e48945045345d143dee49";
export const BASELINE = "77c3f64809664b72fe7c84bea955a5da67e9bd613b1c2d5f97371834184fb9e6";
export const MODES = Object.freeze({
  locked: Object.freeze({
    job: "56c575388244e2e008968de37baa985c7d1708bd2ae10b6ab5403bc52ecb93ab",
    entry: "serve.js",
    pin: "0deae63fda95ff085bb1dc2d9ca8528901be042cce4bc7785096819d089cc2f7",
  }),
  enabled: Object.freeze({
    job: "832dc36e81d0264d920cc3615bc06aba85660cf71c06f7824c8b6d901b357ccf",
    entry: "controlled.mjs",
    pin: "2c34c195cdf57fb896400dcc3277250f9c1b9ae0e42438b3eb941cd399c43f43",
  }),
});
const FIXED = "f8c8b24a51ab0eb93e0b748eb5d93671d71f82d2112bd5a136782a1937d782ed";
const FILES = (
  "actions.js authorize.js botan.js checkpoints.js code.js files.js inspect.js known-key.js local-route.js " +
  "matter.js observations.js operator.js package.json pairing.js pnpm-lock.yaml run.js schedule.js " +
  "scheduler.js serve.js transport.js"
).split(" ");
const hex = (s, n) => typeof s === "string" && s.length === n && /^[0-9a-f]+$/.test(s);
export const hash = (data) => createHash("sha256").update(data).digest("hex");
export function check(ok) {
  if (!ok) throw new Error("Lighting authorization or version mismatch");
}

export function readFixed(path, owner, mode, max = 8192) {
  const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const st = fstatSync(fd);
    check(st.isFile() && st.uid === owner && st.nlink === 1 && st.size > 0 && st.size <= max);
    check(mode === null ? (st.mode & 0o022) === 0 : (st.mode & 0o7777) === mode);
    const data = readFileSync(fd);
    check(data.length === st.size);
    return data;
  } finally {
    closeSync(fd);
  }
}

export function verifyModules(path, owner, pin) {
  const info = lstatSync(path);
  check(info.isDirectory() && info.uid === owner && !(info.mode & 0o022) && realpathSync(path) === path);
  const all = {};
  for (const key of FILES) all[key] = hash(readFixed(join(path, key), owner, null, 512 * 1024));
  check(hash(JSON.stringify(all)) === pin);
  delete all["scheduler.js"];
  delete all["observations.js"];
  check(hash(JSON.stringify(all)) === FIXED);
}

// The administrator installs a short public receipt outside the private controller.
// A change to the approval generation permanently invalidates this process.
export function authority({ owner, admin, job, entry, spec, mode }) {
  let initial;
  let draining;
  let deadline;
  function sample() {
    check(hash(readFixed(job, owner, 0o644)) === spec.job);
    check(hash(readFixed(entry, owner, null, 98304)) === spec.pin);
    const read = (name) => JSON.parse(readFixed(join(admin, name), owner, 0o640));
    const p = read("admission.json");
    check(p.abi === ABI && p.manager === MANAGER && p.mode === mode && p.job === spec.job);
    check(hex(p.epoch, 32) && hex(p.nonce, 32) && hex(p.pin, 64));
    check(
      typeof p.target === "string" && /^(runtime|versions\/[1-9][0-9]{0,15}-[a-f0-9]{40})$/.test(p.target),
    );
    check(p.target !== "runtime" || p.pin === BASELINE);
    check(["open", "trial", "recovery", "drain"].includes(p.phase));
    if (!initial) {
      check(p.phase !== "drain");
      initial = p;
      if (p.phase === "trial" || p.phase === "recovery") {
        const ttl = p.until - Date.now();
        check(Number.isSafeInteger(p.until) && ttl > 0 && ttl <= 120000);
        deadline = performance.now() + ttl;
      }
    }
    check(p.epoch === initial.epoch && p.target === initial.target && p.pin === initial.pin);
    if (p.phase === "drain") {
      check(initial.phase === "open" && p.nonce !== initial.nonce);
      draining ??= p.nonce;
      check(draining === p.nonce);
    } else {
      check(!draining && p.phase === initial.phase && p.nonce === initial.nonce);
    }
    const journal = read("release-state.json");
    check(journal.abi === ABI && !journal.hold);
    if (p.phase === "trial" || p.phase === "recovery") {
      check(journal.pending?.mode === mode);
      check((p.phase === "trial" ? journal.pending.target : journal.active) === p.target);
      check(p.until === initial.until && p.until > Date.now() && performance.now() < deadline);
    } else {
      check(journal.active === p.target && (p.phase === "drain" || journal.pending === null));
    }
    return p;
  }
  return sample;
}
