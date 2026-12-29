import { join } from "node:path";
import { unlinkSync } from "node:fs";
import { terminal } from "./operator.js";
import { Scheduler } from "./scheduler.js";
import { listen } from "./transport.js";
import { privateDir, replace, lease } from "./files.js";

export async function run({ dir, handoff, allowed, device, loopback, relay, port, ttl, lan, pairing }) {
  process.umask(0o077);
  const unlock = lease(privateDir(dir));
  const path = join(privateDir(handoff), "endpoint.json");
  const scheduler = new Scheduler({ dir, device });
  let server, interval, expiry, closeTerminal;
  try {
    server = await listen({
      dir,
      allowed,
      loopback,
      relay,
      port,
      lan,
      pairing,
      dispatch: (r) => scheduler.dispatch(r),
    });
    const { ticket, endpointId } = server;
    replace(path, { ticket, endpointId, pid: process.pid, mode: device.mode });
    console.log("Ready", device.mode);
    const stop = new Promise((resolve) => {
      process.once("SIGTERM", resolve);
      process.once("SIGINT", resolve);
      if (pairing) closeTerminal = terminal(pairing, resolve);
      if (ttl) expiry = setTimeout(resolve, ttl);
    });
    interval = setInterval(() => scheduler.tick(), 1000);
    await scheduler.tick();
    await Promise.race([stop, server.loop]);
  } finally {
    closeTerminal?.();
    clearInterval(interval);
    clearTimeout(expiry);
    if (server) {
      try {
        unlinkSync(path);
      } catch {}
      await Promise.all([server.close(), scheduler.stop()]);
    }
    await device.close?.();
    unlock();
  }
}
