import { hardware } from "./matter.js";
import { rooms } from "./schedule.js";
import { lease, privateDir } from "./files.js";
import { join, resolve } from "node:path";

process.umask(0o077);
if (!process.env.MINI_CONTROLLER) throw Error("Set MINI_CONTROLLER");
const root = resolve(process.env.MINI_CONTROLLER);
const unlock = lease(privateDir(join(root, "lighting")));
const device = hardware(root, false);
try {
  for (const { id } of rooms) {
    try {
      console.log(id, await device.read(id, new AbortController().signal));
    } catch (e) {
      console.error(id, e.name);
      process.exitCode = 1;
    }
  }
} finally {
  await device.close();
  unlock();
}
