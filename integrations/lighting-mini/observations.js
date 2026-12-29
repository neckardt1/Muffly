import { measurement } from "./actions.js";
import { rooms } from "./schedule.js";

const pollInterval = 5000;
const maxAge = 15000;

// Only successful reads populate measured values. A failed or late read must
// never fabricate a value from a command, erase history or reissue the move.
export class Observations {
  #device;
  #now;
  #timeout;
  #values = new Map();
  #polls = new Map();
  #settle = new Map();
  constructor(device, now, timeout = 2500) {
    this.#device = device;
    this.#now = now;
    this.#timeout = timeout;
    if (device.mode === "fixture" && device.snapshot) {
      for (const { id } of rooms) this.record(id, device.snapshot(id));
    }
  }
  view(id) {
    const value = this.#values.get(id);
    if (!value) return { observation: "pending" };
    const age = this.#now() - value.observedAt;
    if (value.observation === "fresh" && (age < 0 || age >= maxAge))
      return { ...value, observation: "stale" };
    return value;
  }
  record(id, base) {
    const now = this.#now();
    this.#values.set(id, { ...measurement(base, now), attemptedAt: now, observation: "fresh" });
  }
  failed(id, message = "Could not read this lamp. Any previous reading is historical.") {
    this.#values.set(id, {
      ...this.#values.get(id),
      attemptedAt: this.#now(),
      observation: "unavailable",
      observationError: message,
    });
  }
  invalidate(id) {
    this.#polls.get(id)?.controller.abort();
    this.#polls.delete(id);
    this.#settle.delete(id);
    this.#values.set(id, { ...this.#values.get(id), observation: "pending", observationError: undefined });
  }

  async refresh(busy, dueOnly = false) {
    const now = this.#now();
    await Promise.all(
      rooms.map(({ id }) => {
        if (busy.has(id)) return;
        const due = this.#settle.get(id);
        if (due !== undefined && due <= now) {
          this.#settle.delete(id);
          return this.#poll(id);
        }
        if (dueOnly) return;
        const age = now - this.#values.get(id)?.attemptedAt;
        if (age >= 0 && age < pollInterval) return;
        return this.#poll(id);
      }),
    );
  }

  afterMove(id, settlesAt, signal) {
    this.invalidate(id);
    this.#settle.set(id, settlesAt);
    return this.#poll(id, signal);
  }

  #poll(id, parent) {
    const old = this.#polls.get(id);
    if (old) return old.task;
    const controller = new AbortController();
    const entry = { controller };
    this.#polls.set(id, entry);
    entry.task = this.#read(id, entry, parent).finally(() => {
      if (this.#polls.get(id) === entry) this.#polls.delete(id);
    });
    return entry.task;
  }

  async #read(id, entry, parent) {
    const timer = setTimeout(() => entry.controller.abort(), this.#timeout);
    const signal = parent ? AbortSignal.any([parent, entry.controller.signal]) : entry.controller.signal;
    let stop;
    try {
      signal.throwIfAborted();
      const interrupt = new Promise((_, reject) => {
        stop = () => reject(Error("Read interrupted"));
        signal.addEventListener("abort", stop, { once: true });
      });
      const base = await Promise.race([this.#device.read(id, signal), interrupt]);
      if (this.#polls.get(id) === entry && !signal.aborted) this.record(id, base);
    } catch {
      if (this.#polls.get(id) === entry && !parent?.aborted) this.failed(id);
    } finally {
      clearTimeout(timer);
      if (stop) signal.removeEventListener("abort", stop);
    }
  }

  stop() {
    const pending = [...this.#polls.values()];
    for (const { controller } of pending) controller.abort();
    this.#polls.clear();
    return Promise.all(pending.map((p) => p.task));
  }
}
