// Test child only. Its sole transport is loopback, and its only renderer is Fake.
import { existsSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as wait } from "node:timers/promises";
import { Fake } from "../../lighting-mini/fake.js";
import { trusted, update } from "../../lighting-mini/authorize.js";
import { authority, check, hash, verifyModules } from "./authority.mjs";
import { runGuarded } from "./guarded.mjs";

const root = realpathSync(process.argv[2]);
const dir = join(root, "data");
const runtime = realpathSync(fileURLToPath(new URL("../../lighting-mini", import.meta.url)));
const read = authority({
  owner: process.getuid(),
  admin: existsSync(join(root, "only-updater")) ? join(root, "only-updater") : root,
  job: join(root, "job"),
  entry: join(root, "entry"),
  spec: { job: hash("fixture job"), pin: hash("fixture entry") },
  mode: "enabled",
});
const grant = read();
const selected = grant.target === "runtime" ? runtime : join(root, grant.target);
verifyModules(selected, process.getuid(), grant.pin);
const device = new Fake();
device.close = async () => {};
const move = device.move.bind(device);
device.move = async (id, target, signal, active) => {
  writeFileSync(join(root, "in-flight"), "1");
  while (existsSync(join(root, "stall")) && !signal.aborted) await wait(10);
  if (active() && !signal.aborted) writeFileSync(join(root, "moved"), "1");
  return move(id, target, signal, active);
};
check(process.getuid() !== 0);
// Force revocation on the first microtask after the complete frame's grant
// check. The first allowlist call is for the connection, the second for its RPC.
let checks = 0;
function allowed(id) {
  const approved = trusted(dir).includes(id);
  if (approved && ++checks === 2 && existsSync(join(root, "revoke-next-turn"))) {
    queueMicrotask(() => {
      update(dir, "revoke", id);
      const file = join(dir, "schedule.json");
      const receipts = existsSync(file) ? JSON.parse(readFileSync(file, "utf8")).receipts : [];
      writeFileSync(join(root, "revoked.json"), JSON.stringify(receipts.map((r) => r.id)));
    });
  }
  return approved;
}
await runGuarded(
  {
    dir,
    handoff: dir,
    device,
    loopback: true,
    port: 0,
    allowed,
  },
  { read, selected, runtime },
);
writeFileSync(join(root, "exited"), "closed");
