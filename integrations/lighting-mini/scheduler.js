import { PublishedError } from "./files.js";
import { Checkpoints } from "./checkpoints.js";
import { Observations } from "./observations.js";
import { initial, enabled, rooms, shape, valid, windows, frame } from "./schedule.js";
import {
  active,
  applyAction,
  colorCapable,
  immediate,
  jobFor,
  lightState,
  progress,
  restore,
  signature,
  suppressed,
  validAction,
} from "./actions.js";

const status = (phase, message, progress = 0) => ({ phase, message, progress });
const roomName = (id) => rooms.find((r) => r.id === id).name;
const step = 4000;
export class Scheduler {
  #data;
  #store;
  #recovery;
  #now;
  #device;
  #cache;
  #work = new Map();
  #initialized = new WeakSet();
  #readings;
  #stopped = false;
  #storageError = false;

  constructor({ dir, device, now = Date.now, write, readTimeout }) {
    this.#store = new Checkpoints(dir, write);
    this.#now = now;
    this.#device = device;
    const saved = this.#store.load();
    this.#data = restore(
      saved === null ? { revision: 0, schedule: initial, savedAt: now(), run: null } : JSON.parse(saved),
    );
    const { revision, schedule, savedAt } = this.#data;
    if (
      !valid(schedule) ||
      !Number.isSafeInteger(revision) ||
      revision < 0 ||
      !Number.isSafeInteger(savedAt)
    )
      throw Error("Schedule file invalid");
    this.#readings = new Observations(device, now, readTimeout);
    const pending = this.#store.pending();
    if (pending) this.#pause(pending);
    for (const job of Object.values(this.#data.jobs)) {
      // A crash after dispatch and before saving completion must not resend
      // even when the last known snapshot was fully durable.
      if (job.inFlight) {
        Object.assign(job, {
          status: "failed",
          message: "Delivery uncertain. Check the lamp before requesting another change.",
        });
        delete job.inFlight;
        const receipt = this.#data.receipts.find((r) => r.id === job.id);
        if (receipt) receipt.uncertain = true;
      }
    }
  }

  #summary(now) {
    if (this.#storageError)
      return status("error", this.#recovery?.message ?? "Check Mini storage. Lighting paused.");
    if (!this.#device.controlEnabled) return status("idle", "Hardware control locked on the Mini");
    const entries = Object.entries(this.#data.jobs);
    const names = (state) => entries.filter(([, j]) => j.status === state).map(([id]) => roomName(id));
    const retry = names("retrying");
    const failed = names("failed");
    const running = entries.map(([, j]) => j).filter(active);
    const ramp = running.find((j) => j.kind !== "set");
    if (retry.length)
      return status("retrying", "Retrying " + retry.join(", "), ramp ? progress(ramp, now) : 0);
    if (failed.length) return status("error", "Incomplete for " + failed.join(", "));
    if (ramp) return status(ramp.kind, "Transition in progress", progress(ramp, now));
    if (running.length) return status("idle", "Applying light settings");
    if (!enabled(this.#data.schedule)) return status("idle", "No routines enabled");
    return status("scheduled", "Waiting for the next start");
  }

  state() {
    const { schedule, revision } = this.#data;
    const now = this.#now();
    return {
      revision,
      mode: this.#device.mode,
      controlEnabled: this.#device.controlEnabled && !this.#storageError,
      ...(this.#recovery && { recovery: { ...this.#recovery } }),
      rooms,
      schedule,
      status: this.#summary(now),
      lights: rooms.map(({ id }) => lightState(this.#data, id, this.#readings.view(id), now)),
    };
  }

  // Authenticated RPC entry. Keep writes synchronous through the durable
  // receipt. Only getState may wait for bounded, coalesced read-only work.
  async request(req) {
    if (req?.op === "getState" && this.dispatch(req).ok && !this.#stopped)
      await this.#readings.refresh(this.#work);
    return this.dispatch(req);
  }

  dispatch(req) {
    const id = typeof req?.id === "string" && /^[A-Za-z0-9._-]{1,64}$/.test(req.id) ? req.id : "";
    const error = (code, message) => ({ v: 1, id, ok: false, error: { code, message } });
    const invalid = () => error("invalid", "Check lights, values, durations and schedule.");
    const conflict = () => error("conflict", "Reload the latest schedule.");
    const locked = () => error("locked", "Hardware control is locked on the Mini.");
    const ok = () => ({ v: 1, id, ok: true, state: this.state() });
    if (!id || req.v !== 1) return invalid();
    if (req.op === "getState") return shape(req, "v", "id", "op") ? ok() : invalid();
    const unknown = () =>
      error("unknown", "Outcome uncertain. Refresh and review the Mini before submitting a new change.");
    const data = this.#data;
    if (this.#recovery || data.discarded?.id === id) return unknown();
    const daily = req.op === "setSchedule";
    if (daily) {
      if (
        !shape(req, "v", "id", "op", "revision", "schedule") ||
        !Number.isSafeInteger(req.revision) ||
        !valid(req.schedule)
      )
        return invalid();
      if (!this.#device.controlEnabled && enabled(req.schedule)) return locked();
    } else {
      if (!validAction(req)) return invalid();
      if (!this.#device.controlEnabled) return locked();
      const prior = data.receipts.find((r) => r.id === id);
      if (prior)
        return prior.signature !== signature(req)
          ? conflict()
          : prior.uncertain || this.#storageError
            ? unknown()
            : ok();
    }
    if (req.revision !== data.revision) return conflict();
    if (this.#stopped || this.#storageError || !Number.isSafeInteger(data.revision + 1))
      return error("internal", "Mini unavailable. Check local storage.");
    try {
      const now = this.#now();
      if (daily) {
        const jobs = Object.fromEntries(Object.entries(data.jobs).filter(([, j]) => j.source === "manual"));
        this.#commit(
          {
            ...data,
            revision: data.revision + 1,
            schedule: structuredClone(req.schedule),
            jobs,
            savedAt: now,
          },
          id,
        );
        this.#cache = null;
      } else this.#commit(applyAction(data, req, now), id);
    } catch {
      if (this.#recovery) return unknown();
      return error("internal", "The change was not published.");
    }
    return ok();
  }

  #save(next, id) {
    try {
      this.#store.save(next, id);
    } catch (error) {
      // A directory failure leaves a visible snapshot with an unresolved
      // receipt. Follow what is actually on disk and disarm before returning.
      let intent;
      try {
        intent = this.#store.pending();
      } catch {
        intent = { id, revision: next.revision };
      }
      if (intent || error instanceof PublishedError) {
        try {
          this.#data = restore(JSON.parse(this.#store.load()));
        } catch {
          /* keep last readable state */
        }
        this.#pause(intent ?? { id, revision: next.revision });
      }
      throw error;
    }
  }

  #commit(next, id = "daily-" + next.revision) {
    this.#save(next, id);
    this.#data = next;
    for (const [id, worker] of this.#work) {
      if (next.jobs[id] !== worker.job) worker.controller.abort();
    }
  }

  #pause(intent) {
    if (intent)
      this.#recovery = {
        ...intent,
        message: "Lighting paused. Review the uncertain write on the Mini before making another change.",
      };
    this.#storageError = true;
    for (const w of this.#work.values()) w.controller.abort();
    for (const job of Object.values(this.#data.jobs)) {
      if (active(job))
        Object.assign(job, {
          status: "failed",
          stoppedAt: this.#now(),
          message: "Storage error. Outcome uncertain.",
        });
    }
  }

  #plan(now) {
    const data = this.#data;
    const jobs = { ...data.jobs };
    let changed = false;
    for (const [id, job] of Object.entries(jobs)) {
      if (!active(job) || now < job.endAt) continue;
      jobs[id] = {
        ...job,
        status: job.final ? "completed" : "failed",
        message: job.final
          ? "Final transition accepted"
          : "Expired before completion. No late commands sent.",
      };
      changed = true;
    }
    if (enabled(data.schedule)) {
      if (!this.#cache || now < this.#cache.at || now - this.#cache.at >= 3600000)
        this.#cache = { at: now, windows: windows(data.schedule, now) };
      const current = this.#cache.windows.filter(
        (w) => w.start > data.savedAt && w.start <= now && now < w.end,
      );
      for (const id of data.schedule.roomIds) {
        // On a DST overlap, use the latest eligible start. Once superseded a
        // previous action cannot resume after the new one finishes.
        const span = current.findLast((w) => !suppressed(data, id, w));
        if (
          !span ||
          span.start <= (data.cutoffs[id] ?? -Infinity) ||
          span.start <= (jobs[id]?.startedAt ?? -Infinity)
        )
          continue;
        jobs[id] = jobFor("daily-" + span.start, "schedule", span.phase, span.start, span.end);
        changed = true;
      }
    }
    if (changed) this.#commit({ ...data, jobs });
  }

  async tick() {
    if (this.#stopped || this.#storageError || !this.#device.controlEnabled) return;
    try {
      const now = this.#now();
      this.#plan(now);
      const tasks = [];
      for (const [id, job] of Object.entries(this.#data.jobs)) {
        if (!active(job) || now < job.due || now < job.startedAt || job.final) continue;
        // One flight per lamp. A slow or offline lamp cannot stall others.
        const existing = this.#work.get(id);
        if (existing) {
          tasks.push(existing.task);
          continue;
        }
        const worker = { job, controller: new AbortController() };
        this.#work.set(id, worker);
        worker.task = this.#render(id, job, worker.controller.signal)
          .catch(() => this.#pause())
          .finally(() => this.#work.delete(id));
        tasks.push(worker.task);
      }
      tasks.push(this.#readings.refresh(this.#work, true));
      await Promise.all(tasks);
    } catch {
      this.#pause();
    }
  }

  async stop() {
    this.#stopped = true;
    for (const w of this.#work.values()) w.controller.abort();
    await Promise.all([this.#readings.stop(), ...[...this.#work.values()].map((w) => w.task)]);
  }

  async #render(id, job, signal) {
    const current = () =>
      !signal.aborted &&
      this.#device.controlEnabled &&
      this.#data.jobs[id] === job &&
      this.#now() >= job.startedAt &&
      this.#now() < job.endAt;
    const retry = (message) => {
      if (!current()) return;
      this.#initialized.delete(job);
      this.#readings.failed(id, message);
      delete job.inFlight;
      job.attempts++;
      job.due = this.#now() + Math.min(30000, 1000 * 2 ** Math.min(5, job.attempts));
      job.status = "retrying";
      job.message = "Lamp unavailable. Retrying until the deadline.";
      this.#save(this.#data, job.id);
    };
    if (!this.#initialized.has(job)) {
      let reading;
      this.#readings.invalidate(id);
      try {
        reading = await this.#device.read(id, signal);
        if (!current()) return;
        this.#readings.record(id, reading);
      } catch {
        return retry();
      }
      // Re-read current capabilities on reconnect. Preserve the original
      // measured ramp start across restarts and retries.
      job.base = {
        ...reading,
        on: job.base?.on ?? reading.on,
        level: job.base?.level ?? reading.level,
        mired: job.base?.mired ?? reading.mired,
        temperature: colorCapable(reading),
      };
      if (job.kind === "sunset" && !reading.on) {
        job.status = "completed";
        job.message = "Already off";
      }
      if (job.kind === "set") job.inFlight = true;
      this.#save(this.#data, job.id);
      this.#initialized.add(job);
      if (!active(job)) return;
    }
    if (!current()) return;
    const start = this.#now();
    const end = Math.min(job.endAt, start + step);
    if (end <= start) return;
    const oneShot = job.kind === "set";
    const { target, message } = oneShot
      ? immediate(job, job.base)
      : { target: frame(job.kind, progress(job, end), job.base, (end - start) / 1000), message: "Fading" };
    const deadline = AbortSignal.any([signal, AbortSignal.timeout(end - start)]);
    let measured;
    this.#readings.invalidate(id);
    try {
      measured = await this.#device.move(id, target, deadline, () => current() && this.#now() < end);
    } catch {
      return retry("Could not confirm delivery. Any previous reading is historical.");
    }
    if (signal.aborted || this.#data.jobs[id] !== job) return;
    delete job.inFlight;
    job.due = end;
    job.attempts = 0;
    job.final = end === job.endAt;
    job.status = oneShot ? "completed" : "running";
    job.message = message;
    this.#save(this.#data, job.id);
    // Acceptance and observation are independent. A failed readback never
    // enters the write-retry path. Matter returns no measurement from move.
    if (measured) {
      try {
        this.#readings.record(id, measured);
      } catch {
        this.#readings.failed(id);
      }
    } else await this.#readings.afterMove(id, this.#now() + target.transition * 100, signal);
  }
}
