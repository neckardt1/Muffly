import { randomBytes } from "node:crypto";
import { fileURLToPath } from "node:url";
import { spawn } from "node:child_process";
import { performance } from "node:perf_hooks";
import { generateCode } from "./code.js";
import { Botan } from "./botan.js";
import { update } from "./authorize.js";
import { shape } from "./schedule.js";

export const PAIR = Buffer.from("muffin-lighting-pair/2");
const base64 = (b) => Buffer.from(b).toString("base64");
function decode(s, n) {
  if (typeof s !== "string") throw Error("Malformed");
  const result = Buffer.from(s, "base64");
  if (result.length !== n || base64(result) !== s) throw Error("Malformed");
  return result;
}

export function context(window, salt, phone, mini) {
  if (window.length !== 16 || salt.length !== 16 || phone.length !== 32 || mini.length !== 32)
    throw Error("Invalid binding");
  return Buffer.concat([PAIR, Buffer.of(0), window, salt, phone, mini]);
}

export function hint(ticket, port, iface, ended) {
  const child = spawn(
    fileURLToPath(new URL("./.local/bonjour-v2", import.meta.url)),
    [iface ?? "lo0", String(port), "Muffly Mini " + randomBytes(3).toString("hex")],
    { stdio: ["pipe", "pipe", "ignore"], env: {} },
  );
  const ready = new Promise((resolve, reject) => {
    const fail = () => reject(Error("Bonjour unavailable"));
    child.once("error", fail);
    child.stdin.on("error", fail);
    child.once("exit", () => {
      fail();
      ended();
    });
    child.stdout.once("data", (chunk) => {
      if (chunk[0] === 49) resolve();
      else fail();
    });
  });
  child.stdin.write(ticket + "\n");
  return {
    ready,
    stop: () => {
      child.stdin.destroy();
      child.kill();
    },
  };
}

// Local, immediately sent control frames. A reader that withholds credit must
// not keep the shared Iroh accept loop's 16 jobs occupied.
const MAX_SESSIONS = 4;
const BEGIN_MS = 2000;
const RESPONSE_MS = 2000;
const INVALID_BACKOFF_MS = 1000;

async function bounded(promise, ms, signal) {
  let timer, cancel;
  try {
    return await Promise.race([
      promise,
      new Promise((_, fail) => {
        cancel = () => fail(Error("Pairing closed"));
        if (signal?.aborted) return cancel();
        signal?.addEventListener("abort", cancel, { once: true });
        timer = setTimeout(() => fail(Error("Pairing timeout")), ms);
      }),
    ]);
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener("abort", cancel);
  }
}

const decoder = new TextDecoder("utf-8", { fatal: true });
async function readRequest(conn, signal) {
  const stream = await conn.acceptBi();
  signal.throwIfAborted();
  const raw = await stream.recv.readToEnd(4096);
  return { send: stream.send, body: JSON.parse(decoder.decode(raw)) };
}

async function respond(send, result, final, signal) {
  signal.throwIfAborted();
  await send.writeAll(Buffer.from(JSON.stringify({ v: 2, ...result })));
  signal.throwIfAborted();
  await send.finish();
  signal.throwIfAborted();
  if (final) await send.stopped();
}

export class Pairing {
  #dir;
  #now;
  #wall;
  #window;
  #transport;
  #opening = false;
  #sessions = new Set();
  constructor(dir, { now = () => performance.now(), wall = Date.now } = {}) {
    this.#dir = dir;
    this.#now = now;
    this.#wall = wall;
  }

  attach(transport) {
    this.#transport = transport;
  }
  get available() {
    return this.#live(this.#window);
  }
  #live(w) {
    return !!w && w === this.#window && this.#now() < w.deadline && this.#wall() < w.expiresAt * 1000;
  }

  cancel() {
    this.#retire();
  }

  #retire(receipt) {
    // Only a final receipt can outlive consumption, for at most RESPONSE_MS.
    // Explicit cancel, expiry, shutdown or a new window closes even that one.
    for (const session of this.#sessions) {
      if (session !== receipt) session.abort();
    }
    const w = this.#window;
    if (!w) return;
    this.#window = null;
    clearTimeout(w.timer);
    w.discovery?.stop();
    w.botan.close();
    this.#transport.enable(false);
    try {
      w.clearDisplay?.();
    } catch {
      /* Terminal may have disconnected. */
    }
  }

  async open(present) {
    if (!this.#transport || this.#opening) throw Error("Unavailable");
    this.#opening = true;
    this.cancel();
    const code = generateCode();
    const w = {
      salt: randomBytes(16),
      window: randomBytes(16),
      botan: new Botan(),
      count: 0,
      again: 0,
      conn: null,
      pending: new Map(),
      retry: new Map(),
    };
    this.#window = w;
    try {
      await w.botan.ready(w.salt, code);
      if (w !== this.#window) throw Error("Cancelled");
      w.expiresAt = Math.floor(this.#wall() / 1000) + 180;
      w.deadline = this.#now() + 180000;
      w.timer = setTimeout(() => {
        if (this.#window === w) this.cancel();
      }, 180000);
      w.discovery = this.#transport.publish(() => {
        if (this.#window === w) this.cancel();
      });
      await bounded(w.discovery.ready, 5000);
      if (!this.#live(w)) throw Error("Window unavailable");
      this.#transport.enable(true);
      const clear = await present(code, w.expiresAt);
      if (typeof clear === "function") {
        if (w === this.#window) w.clearDisplay = clear;
        else clear();
      }
    } catch (e) {
      if (w === this.#window) this.cancel();
      throw e;
    } finally {
      code.fill(0);
      this.#opening = false;
    }
  }

  async serve(conn) {
    const w = this.#window;
    if (!this.#live(w) || this.#sessions.size >= MAX_SESSIONS) return;
    const remote = conn.remoteId();
    const id = remote.toString();
    if (w.pending.has(id) || this.#now() < (w.retry.get(id) ?? 0)) return;
    const session = new AbortController();
    this.#sessions.add(session);
    w.pending.set(id, session);
    try {
      await this.#exchange(w, session, conn, remote, id);
    } finally {
      if (w.pending.get(id) === session) w.pending.delete(id);
      this.#sessions.delete(session);
      // Interrupt any pending continuation. transport.serve's finally closes
      // the native connection and frees its job even if stream I/O never settles.
      session.abort();
    }
  }

  async #exchange(w, session, conn, remote, id) {
    const { signal } = session;
    const stop = Math.min(w.deadline, this.#now() + 30000);
    const remaining = () => Math.min(stop - this.#now(), w.expiresAt * 1000 - this.#wall());
    const live = () => !signal.aborted && this.#window === w && remaining() > 0;
    const check = () => {
      if (!live()) throw Error("Expired");
    };
    let tx,
      started = false,
      began = false;
    async function next(op, ...fields) {
      const limit = op === "begin" ? BEGIN_MS : 30000;
      const r = await bounded(readRequest(conn, signal), Math.min(limit, remaining()), signal);
      tx = r.send;
      check();
      if (!shape(r.body, "v", "op", ...fields) || r.body.op !== op || r.body.v !== 2)
        throw Error("Invalid");
      return r.body;
    }
    const reply = async (result, final = false) => {
      const send = tx;
      tx = null; // Never retry an interrupted write on the same stream.
      const ms = Math.min(RESPONSE_MS, remaining());
      if (ms <= 0) throw Error("Expired");
      // One total deadline across writeAll, finish and stopped, including
      // busy, rejection and the receipt sent after a durable local pin.
      await bounded(respond(send, result, final, signal), ms, signal);
    };
    try {
      await next("begin");
      check();
      began = true;
      if (w.conn || this.#now() < w.again || w.count >= 5) {
        await reply({ ok: false, error: "busy" }, true);
        return;
      }
      // Only a valid begin acquires the single verifier slot. No await
      // separates the admission check from reserving it.
      w.pending.delete(id);
      w.conn = conn;
      w.count++;
      started = true;
      await reply({ ok: true, window: base64(w.window), salt: base64(w.salt), expiresAt: w.expiresAt });
      const share = decode((await next("prove", "share")).share, 65);
      check();
      const binding = context(w.window, w.salt, remote.toBytes(), this.#transport.self.toBytes());
      const response = await w.botan.challenge(binding, share);
      check();
      await reply({ ok: true, response: base64(response) });
      const proof = decode((await next("confirm", "confirmation")).confirmation, 32);
      check();
      await w.botan.verify(proof);
      check();
      // No await between final expiry check, consumption, and atomic local pin.
      this.#retire(session);
      update(this.#dir, "trust", id);
      await reply({ ok: true, paired: true }, true);
    } catch {
      const notify = tx && live();
      if (this.#window === w) {
        if (!began && live()) {
          // Malformed/silent clients do not burn a guess or penalize a
          // different phone. Keep the per-window retry table bounded.
          if (w.retry.size >= 64) w.retry.delete(w.retry.keys().next().value);
          w.retry.set(id, this.#now() + INVALID_BACKOFF_MS);
        }
        if (started) {
          w.conn = null;
          w.again = this.#now() + 2000;
        }
        if (!this.#live(w) || w.botan.closed) this.cancel();
        else if (started && w.count >= 5) this.#retire(notify ? session : null);
      }
      if (notify && !signal.aborted) {
        await reply({ ok: false, error: "rejected" }, true).catch(() => {});
      }
    }
  }
}
