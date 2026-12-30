import { join } from "node:path";
import { unlinkSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { check } from "./authority.mjs";
import { idle } from "../checkpoint.mjs";

const load = (path, name) => import(pathToFileURL(join(path, name)).href);
const blocked = Object.freeze({
  v: 1,
  id: "",
  ok: false,
  error: { code: "internal", message: "Lighting paused" },
});

// Every worker starts closed. Once fenced, it can never reopen. On deferral or
// commit the supervisor starts a fresh process, so queued streams cannot survive.
export async function runGuarded(options, { read, runtime, selected }) {
  const { device, allowed, dir, handoff, port, loopback, relay = false } = options;
  const initial = read();
  const { privateDir, lease, replace } = await load(runtime, "files.js");
  const { listen } = await load(runtime, "transport.js");
  const { Scheduler } = await load(selected, "scheduler.js");
  const end = Promise.withResolvers();
  const pending = new Set();
  let timer,
    tick,
    watchdog,
    server,
    scheduler,
    drain,
    closing,
    live = false,
    stopped = false;
  const endpoint = join(privateDir(handoff), "endpoint.json");
  const status = join(handoff, "loader-status.json");
  const unlock = lease(privateDir(dir));
  function stop() {
    if (stopped) return;
    live = false;
    stopped = true;
    // A hung event loop must also be supervised separately by the host.
    watchdog = setTimeout(() => process.exit(70), 8000);
    end.resolve();
  }
  function admitted() {
    if (!live || stopped) return false;
    try {
      if (read().phase === "open") return true;
      live = false;
    } catch {
      stop();
    }
    return false;
  }
  async function work(fn) {
    if (!admitted()) return blocked;
    // The transport just authenticated this complete request. Start dispatch
    // in the same turn so a queued revocation cannot overtake the write.
    const task = Promise.resolve(fn());
    pending.add(task);
    try {
      return await task;
    } finally {
      pending.delete(task);
    }
  }
  function ack(p, quiet) {
    const { abi, epoch, nonce, phase, target, pin, mode } = p;
    replace(status, { abi, epoch, nonce, phase, target, pin, mode, pid: process.pid, quiet });
  }
  function close() {
    // Stop accepting streams and cancel renderer work before reporting quiescence.
    return (closing ??= (async () => {
      live = false;
      clearInterval(tick);
      await Promise.all([server?.close(), scheduler?.stop(), Promise.allSettled([...pending])]);
      await device.close();
    })());
  }
  function observe() {
    if (stopped) return;
    try {
      const p = read();
      if (p.phase !== "drain" || drain) return;
      live = false;
      drain = (async () => {
        await close();
        const quiet = await idle(dir, runtime);
        check(read().nonce === p.nonce && !stopped);
        ack(p, quiet);
      })().catch(stop);
    } catch {
      stop();
    }
  }
  process.once("SIGINT", stop);
  process.once("SIGTERM", stop);
  try {
    const guard = {
      mode: device.mode,
      controlEnabled: initial.phase === "open" && device.controlEnabled,
      read(...args) {
        check(admitted());
        return device.read(...args);
      },
      move(id, target, signal, current) {
        check(device.controlEnabled && admitted() && current());
        // Matter calls this predicate before every individual cluster command.
        return device.move(id, target, signal, () => admitted() && current());
      },
    };
    check(read().nonce === initial.nonce);
    scheduler = new Scheduler({ dir, device: guard });
    server = await listen({
      dir,
      port,
      loopback,
      relay,
      allowed: (id) => admitted() && allowed(id),
      dispatch: (req) => work(() => scheduler.request(req)),
    });
    const { ticket, endpointId } = server;
    check(read().nonce === initial.nonce && !stopped);
    replace(endpoint, { ticket, endpointId, pid: process.pid, mode: device.mode });
    ack(initial, false);
    live = initial.phase === "open";
    timer = setInterval(observe, 125);
    if (live) {
      const render = () => work(() => scheduler.tick()).catch(stop);
      tick = setInterval(render, 1000);
      render();
    }
    server.loop.then(() => {
      if (!closing) stop();
    }, stop);
    await end.promise;
  } finally {
    stop();
    clearInterval(timer);
    try {
      await close();
      await drain;
      for (const path of [endpoint, status]) {
        try {
          unlinkSync(path);
        } catch (error) {
          if (error.code !== "ENOENT") throw error;
        }
      }
    } finally {
      clearTimeout(watchdog);
      process.removeListener("SIGINT", stop);
      process.removeListener("SIGTERM", stop);
      unlock();
    }
  }
}
