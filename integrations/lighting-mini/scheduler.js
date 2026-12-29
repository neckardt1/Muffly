import { PublishedError } from "./files.js";
import { Checkpoints } from "./checkpoints.js";
import { enabled, rooms, shape, valid, windows, frame, clamp } from "./schedule.js";

const status = (phase, message, progress = 0) => ({ phase, message, progress });
const roomName = (id) => rooms.find((r) => r.id === id).name;
const step = 4000;
export class Scheduler {
  #data;
  #store;
  #recovery;
  #now;
  #device;
  #task;
  #session;
  #cache;
  #initialized = new Set();
  constructor({ dir, device, now = Date.now, write }) {
    this.#store = new Checkpoints(dir, write);
    this.#now = now;
    this.#device = device;
    this.#data = this.#store.load(now());
    this.#session = new AbortController();
    this.status = this.#idle();
    const intent = this.#store.pending();
    if (intent) this.#pause(intent);
  }

  #pause(intent) {
    this.#session.abort();
    const message = "Lighting paused. Review the uncertain write on the Mini before making another change.";
    this.#recovery = { ...intent, message };
    this.status = status("error", message);
  }

  #save(data, requestId) {
    const id = requestId ?? "daily-" + data.revision;
    try {
      this.#store.save(data, id);
    } catch (error) {
      let intent;
      try {
        intent = this.#store.pending();
      } catch {
        intent = { id, revision: data.revision };
      }
      if (intent || error instanceof PublishedError) {
        this.#pause(intent ?? { id, revision: data.revision });
        try {
          this.#data = this.#store.load(this.#now());
        } catch {
          // Keep the last readable state disarmed until local recovery.
        }
      } else if (!requestId) {
        // A progress checkpoint failed before publication. Abort all active
        // lamp work so this cannot be mistaken for an ordinary device retry.
        this.#session.abort();
        this.status = status("error", "Check Mini storage and restart before continuing.");
      }
      throw error;
    }
  }

  #idle() {
    if (!this.#device.controlEnabled) return status("idle", "Hardware control locked on the Mini");
    if (!enabled(this.#data.schedule)) return status("idle", "No routines enabled");
    return status("scheduled", "Waiting for the next start");
  }

  state() {
    const { schedule, revision } = this.#data;
    return {
      revision,
      mode: this.#device.mode,
      controlEnabled: this.#device.controlEnabled && !this.#session.signal.aborted,
      ...(this.#recovery && { recovery: { ...this.#recovery } }),
      rooms,
      schedule,
      status: this.status,
    };
  }

  dispatch(req) {
    const id = typeof req?.id === "string" && /^[A-Za-z0-9._-]{1,64}$/.test(req.id) ? req.id : "";
    const error = (code, message) => ({ v: 1, id, ok: false, error: { code, message } });
    const invalid = () => error("invalid", "Check rooms, time zone, times and non-overlapping durations.");
    if (!id || req.v !== 1) return invalid();
    if (req.op === "setSchedule") {
      if (
        !shape(req, "v", "id", "op", "revision", "schedule") ||
        !Number.isSafeInteger(req.revision) ||
        !valid(req.schedule)
      )
        return invalid();
      const unknown = () =>
        error("unknown", "Schedule outcome uncertain. Refresh and review the Mini before saving again.");
      if (this.#recovery || this.#data.discarded?.id === id) return unknown();
      if (this.#session.signal.aborted || !Number.isSafeInteger(req.revision + 1))
        return error("internal", "Check Mini storage and restart before saving.");
      if (this.#data.revision !== req.revision) return error("conflict", "Reload the latest schedule.");
      if (!this.#device.controlEnabled && enabled(req.schedule))
        return error("locked", "Hardware control is locked on the Mini.");
      const next = {
        revision: req.revision + 1,
        savedAt: this.#now(),
        schedule: structuredClone(req.schedule),
        run: null,
      };
      try {
        this.#save(next, id);
      } catch {
        return this.#recovery ? unknown() : error("internal", "The schedule was not published.");
      }
      this.#session.abort();
      this.#session = new AbortController();
      this.#data = next;
      this.#cache = null;
      this.#initialized.clear();
      this.status = this.#idle();
    } else if (req.op !== "getState" || !shape(req, "v", "id", "op")) return invalid();
    return { v: 1, id, ok: true, state: this.state() };
  }

  tick() {
    if (!this.#task) {
      const signal = this.#session.signal;
      this.#task = this.#advance(signal)
        .catch(() => {
          if (!signal.aborted) this.status = status("error", "Scheduler unavailable. Check local storage.");
        })
        .finally(() => {
          this.#task = null;
        });
    }
    return this.#task;
  }

  async stop() {
    this.#session.abort();
    await this.#task;
  }

  async #advance(signal) {
    const data = this.#data;
    if (signal.aborted || !this.#device.controlEnabled || !enabled(data.schedule)) return;
    const now = this.#now();
    // This list includes yesterday and two future days. Rebuild on clock jumps.
    if (!this.#cache || now < this.#cache.at || now - this.#cache.at >= 3600000)
      this.#cache = { at: now, windows: windows(data.schedule, now) };
    const spans = this.#cache.windows.filter(
      (w) => w.start > data.savedAt && w.start <= now && now < w.end,
    );
    // A DST gap can bring two otherwise disjoint events together. Only the later one wins.
    const span = spans.at(-1);
    if (!span || (data.run && span.start < data.run.start)) {
      if (data.run && !data.run.closed && now >= data.run.end) {
        data.run.closed = true;
        this.#save(data);
      }
      if (data.run?.closed && Object.values(data.run.lights).some((l) => !l.done))
        this.status = status("error", "Last run incomplete. No missed commands replayed.");
      else this.status = this.#idle();
      return;
    }
    if (data.run?.start !== span.start) {
      this.#initialized.clear();
      data.run = {
        ...span,
        lights: Object.fromEntries(data.schedule.roomIds.map((id) => [id, { attempts: 0, due: 0 }])),
      };
      this.#save(data);
    }
    const run = data.run;
    if (
      run.phase !== span.phase ||
      run.end !== span.end ||
      Object.keys(run.lights).length !== data.schedule.roomIds.length ||
      !data.schedule.roomIds.every((id) => Object.hasOwn(run.lights, id))
    )
      throw Error("Invalid checkpoint");
    if (run.closed) return;
    const ratio = (t) => clamp((t - span.start) / (span.end - span.start), 0, 1);
    const progress = ratio(now);
    const active = () =>
      !signal.aborted && this.#device.controlEnabled && this.#now() >= span.start && this.#now() < span.end;
    this.status = status(span.phase, "Transition in progress", progress);
    let dirty = false;
    await Promise.all(
      Object.entries(run.lights).map(async ([id, l]) => {
        if (l.done || now < l.due || !active()) return;
        try {
          if (!this.#initialized.has(id)) {
            const base = await this.#device.read(id, signal);
            if (!active()) return;
            // A fresh process needs capabilities, but retains the original ramp baseline.
            l.base ??= base;
            if (span.phase === "sunset" && !base.on) l.done = true;
            // Persist the sunset starting point before issuing the first transition.
            this.#save(data);
            this.#initialized.add(id);
            if (l.done) return;
          }
          if (!active()) return;
          const start = this.#now();
          const end = Math.min(span.end, start + step);
          const target = frame(span.phase, ratio(end), l.base, (end - start) / 1000);
          const deadline = AbortSignal.any([signal, AbortSignal.timeout(end - start)]);
          await this.#device.move(id, target, deadline, () => active() && this.#now() < end);
          if (signal.aborted) return;
          dirty = true;
          l.due = end;
          l.attempts = 0;
          l.done = end === span.end;
        } catch {
          if (signal.aborted) return;
          dirty = true;
          this.#initialized.delete(id);
          l.attempts++;
          l.due = this.#now() + Math.min(30000, 1000 * 2 ** Math.min(5, l.attempts));
        }
      }),
    );
    if (signal.aborted) return;
    if (dirty) this.#save(data);
    const failed = Object.keys(run.lights).filter((id) => run.lights[id].attempts);
    if (failed.length)
      this.status = status("retrying", "Retrying " + failed.map(roomName).join(", "), progress);
  }
}
