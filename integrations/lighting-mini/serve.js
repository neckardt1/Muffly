// Hardware stays locked in this build. No network API can change that policy.
import { join, resolve } from "node:path";
import { privateDir, lease } from "./files.js";
import { trusted, update } from "./authorize.js";
import { run } from "./run.js";
import { lanRoute } from "./local-route.js";
import { Pairing } from "./pairing.js";

process.umask(0o077);
const [op, arg, ...rest] = process.argv.slice(2);
if (!process.env.MINI_CONTROLLER) throw Error("Set MINI_CONTROLLER to the isolated controller directory");
const root = resolve(process.env.MINI_CONTROLLER);
const dir = privateDir(join(root, "lighting"));
if (
  (op === "review-storage" && !arg && !rest.length) ||
  (op === "discard-write" && arg && rest.length === 1 && /^\d+$/.test(rest[0]))
) {
  // Operator-only offline recovery. Never import Matter or start the network.
  const unlock = lease(dir);
  try {
    const { Checkpoints } = await import("./checkpoints.js");
    const { restore } = await import("./actions.js");
    const { initial } = await import("./schedule.js");
    const store = new Checkpoints(dir);
    const marker = store.pending();
    if (op === "review-storage") {
      if (marker) console.log("Unresolved write", marker.id, "revision", marker.revision);
      else console.log("No unresolved write");
    } else {
      const raw = store.load();
      const data = restore(
        raw === null ? { revision: 0, savedAt: Date.now(), schedule: initial, run: null } : JSON.parse(raw),
      );
      store.discard(data, arg, Number(rest[0]), Date.now());
      console.log(
        "Uncertain work stopped. Daily routines disabled. Verify readings before issuing a new command.",
      );
    }
  } finally {
    unlock();
  }
} else if (op === "list" && !arg && !rest.length) {
  if (!process.stdout.isTTY) throw Error("Use a private terminal to list approved phones");
  const ids = trusted(dir);
  console.log("Trusted phones", ids.length);
  for (const id of ids) console.log(id);
} else if (op === "approve" && arg && !rest.length) {
  const { approveKnownPhone } = await import("./known-key.js");
  await approveKnownPhone(dir, arg);
} else if (op === "revoke" && !rest.length) {
  update(dir, "revoke", arg);
  console.log("Trusted phones", trusted(dir).length);
} else if (op === "enroll" && arg && !rest.length) {
  if (!process.stdin.isTTY || !process.stdout.isTTY) throw Error("Interactive enrollment only");
  await start({ lan: lanRoute(arg), pairing: new Pairing(dir) });
} else if (op === "serve" && (!arg || arg === "--relay") && !rest.length) {
  if (!trusted(dir).length) throw Error("Run interactive enrollment first");
  await start({ relay: arg === "--relay" });
} else
  throw Error(
    "Expected enroll enN, list, approve PHONE_ID, revoke PHONE_ID, review-storage, discard-write ID REVISION, or serve [--relay]",
  );

async function start(options) {
  const { hardware } = await import("./matter.js");
  await run({
    dir,
    handoff: dir,
    device: hardware(root, false),
    loopback: false,
    port: 47581,
    allowed: (remote) => trusted(dir).includes(remote),
    ...options,
  });
}
