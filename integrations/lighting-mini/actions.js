import { Temporal } from "@js-temporal/polyfill";
import { rooms, shape, clamp } from "./schedule.js";

const phases = ["sunrise", "sunset"];
const ids = new Set(rooms.map(({ id }) => id));
const int = (n, low, high) => Number.isInteger(n) && n >= low && n <= high;
export const active = (job) => ["pending", "running", "retrying"].includes(job?.status);

export function validAction(req) {
  const keys = ["v", "op", "revision", "id", "roomIds"];
  if (
    !Number.isSafeInteger(req.revision) ||
    req.revision < 0 ||
    !Array.isArray(req.roomIds) ||
    !req.roomIds.length ||
    req.roomIds.length > ids.size ||
    new Set(req.roomIds).size !== req.roomIds.length ||
    !req.roomIds.every((id) => ids.has(id))
  )
    return false;
  switch (req.op) {
    case "setLights":
      if (!int(req.brightness, 0, 100)) return false;
      if (Object.hasOwn(req, "kelvin")) {
        if (!int(req.kelvin, 1500, 9000)) return false;
        keys.push("kelvin");
      }
      return shape(req, ...keys, "brightness");
    case "startRamp":
      return (
        shape(req, ...keys, "phase", "durationMin") &&
        phases.includes(req.phase) &&
        int(req.durationMin, 1, 180)
      );
    case "cancelRamp":
      return shape(req, ...keys);
    default:
      return false;
  }
}

export function signature(req) {
  // Stable across JSON property order and the order of the selected lights.
  return JSON.stringify([
    req.op,
    req.revision,
    [...req.roomIds].sort(),
    req.brightness,
    req.kelvin,
    req.phase,
    req.durationMin,
  ]);
}

function exception(phase, zone, now) {
  const start = Temporal.Instant.fromEpochMilliseconds(now).toZonedDateTimeISO(zone).startOfDay();
  return {
    phase,
    zone,
    date: start.toPlainDate().toString(),
    from: start.epochMilliseconds,
    until: start.add({ days: 1 }).startOfDay().epochMilliseconds,
  };
}

export function jobFor(id, source, kind, startedAt, endAt) {
  return {
    id,
    source,
    kind,
    startedAt,
    endAt,
    status: "pending",
    message: "Waiting for a fresh reading",
    attempts: 0,
    due: startedAt,
  };
}

export function progress(job, now) {
  if (job.status === "completed") return 1;
  if (job.kind === "set") return 0;
  return clamp(((job.stoppedAt ?? now) - job.startedAt) / (job.endAt - job.startedAt), 0, 1);
}

export function applyAction(data, req, now) {
  const jobs = { ...data.jobs };
  const skips = { ...data.skips };
  const cutoffs = { ...data.cutoffs };
  const change = req.op === "startRamp" ? exception(req.phase, data.schedule.zone, now) : null;
  for (const id of req.roomIds) {
    // Fence off an occurrence that already started even if the clock tick
    // has yet to materialize it. Never suppress a later start by setting a level.
    cutoffs[id] = now;
    if (req.op === "cancelRamp") {
      const old = jobs[id];
      if (active(old) && old.kind !== "set" && now < old.endAt) {
        jobs[id] = {
          ...old,
          stoppedAt: now,
          status: "cancelled",
          message: "Stopped. A short step may finish.",
        };
      }
      continue;
    }
    if (change) {
      // Keep yesterday's exception until any overnight fade is guaranteed over.
      const keep = (skips[id] ?? []).filter(
        (s) =>
          s.until + 180 * 60000 > now &&
          !(s.phase === change.phase && s.from === change.from && s.until === change.until),
      );
      skips[id] = [...keep, change];
      jobs[id] = jobFor(req.id, "manual", req.phase, now, now + req.durationMin * 60000);
    } else {
      // A pending one-shot must expire. Do not apply a stale level hours later.
      jobs[id] = { ...jobFor(req.id, "manual", "set", now, now + 30000), brightness: req.brightness };
      if (req.kelvin !== undefined) jobs[id].kelvin = req.kelvin;
    }
  }
  const receipts = [...data.receipts.slice(-63), { id: req.id, signature: signature(req) }];
  return { ...data, jobs, skips, cutoffs, receipts, revision: data.revision + 1 };
}

export function suppressed(data, id, span) {
  return (data.skips[id] ?? []).some(
    (s) => s.phase === span.phase && s.from <= span.start && span.start < s.until,
  );
}

export function colorCapable(base) {
  return !!base.temperature && int(base.minMired, 1, 1000) && int(base.maxMired, base.minMired, 1000);
}

export function measurement(base, observedAt) {
  if (!base || typeof base.on !== "boolean" || !int(base.level, 0, 254)) throw Error("No reading");
  const temperatureSupported = colorCapable(base);
  const reading = {
    observedAt,
    brightness: base.on ? Math.round((100 * base.level) / 254) : 0,
    temperatureSupported,
  };
  if (temperatureSupported) {
    reading.minKelvin = Math.round(1e6 / base.maxMired);
    reading.maxKelvin = Math.round(1e6 / base.minMired);
    if (int(base.mired, base.minMired, base.maxMired)) reading.kelvin = Math.round(1e6 / base.mired);
  }
  return reading;
}

export function immediate(job, base) {
  const level =
    job.brightness === 0
      ? 0
      : clamp(Math.round((job.brightness * 254) / 100), (base.min ?? 0) + 1, base.max ?? 254);
  const target = { level, transition: 1 };
  let message = level ? "Brightness command accepted" : "Off command accepted";
  if (job.kelvin !== undefined && level) {
    if (colorCapable(base)) {
      const requested = Math.round(1e6 / job.kelvin);
      target.mired = clamp(requested, base.minMired, base.maxMired);
      message =
        target.mired === requested
          ? "Brightness and temperature accepted"
          : "Brightness accepted. Temperature limited to the lamp’s range.";
    } else message = "Brightness accepted. This lamp cannot adjust temperature.";
  }
  return { target, message };
}

export function lightState(data, id, reading, now) {
  const skipped = (data.skips[id] ?? [])
    .filter((s) => s.from <= now && now < s.until)
    .map(({ phase, date, zone }) => ({ phase, date, zone }));
  const light = { id, ...reading, skipped };
  const job = data.jobs[id];
  if (job) {
    const { id, source, kind, status, startedAt, endAt, message, brightness, kelvin } = job;
    light.action = { id, source, kind, status, startedAt, endAt, message, progress: progress(job, now) };
    if (brightness !== undefined) light.action.brightness = brightness;
    if (kelvin !== undefined) light.action.kelvin = kelvin;
  }
  return light;
}

// Upgrade a v1 daily checkpoint without restarting a fade or losing its baseline.
export function restore(data) {
  // Never infer a legacy checkpoint from a missing manual field. Losing
  // jobs must not silently discard receipts or today's schedule exceptions.
  const legacy = Object.hasOwn(data, "run");
  const fields = ["jobs", "skips", "cutoffs", "receipts"];
  const present = fields.filter((key) => Object.hasOwn(data, key)).length;
  if (legacy ? present !== 0 : present !== fields.length)
    throw Error("Incomplete or mixed lighting checkpoint");
  if (legacy) {
    const { run } = data;
    data.jobs = {};
    data.skips = {};
    data.cutoffs = {};
    data.receipts = [];
    if (run !== null) {
      if (
        !run?.lights ||
        typeof run.lights !== "object" ||
        Array.isArray(run.lights) ||
        Object.keys(run.lights).length !== data.schedule.roomIds.length
      )
        throw Error("Invalid daily checkpoint");
      for (const [id, l] of Object.entries(run.lights)) {
        if (!ids.has(id) || !data.schedule.roomIds.includes(id)) throw Error("Unknown checkpoint room");
        const job = jobFor("daily-" + run.start, "schedule", run.phase, run.start, run.end);
        Object.assign(job, { base: l.base, attempts: l.attempts, due: l.due });
        if (l.done) Object.assign(job, { status: "completed", message: "Previous fade finished" });
        else if (run.closed) Object.assign(job, { status: "failed", message: "Previous fade incomplete" });
        data.jobs[id] = job;
      }
    }
    delete data.run;
  }
  const byLight = (obj) =>
    !!obj && typeof obj === "object" && !Array.isArray(obj) && Object.keys(obj).every((id) => ids.has(id));
  if (
    ![data.jobs, data.skips, data.cutoffs].every(byLight) ||
    !Object.values(data.cutoffs).every(Number.isSafeInteger) ||
    !Array.isArray(data.receipts) ||
    data.receipts.length > 64 ||
    !data.receipts.every((r) => r && typeof r.id === "string" && typeof r.signature === "string")
  )
    throw Error("Invalid lighting checkpoint");
  for (const entries of Object.values(data.skips)) {
    if (
      !Array.isArray(entries) ||
      !entries.every(
        (s) =>
          s &&
          phases.includes(s.phase) &&
          typeof s.zone === "string" &&
          typeof s.date === "string" &&
          Number.isSafeInteger(s.from) &&
          Number.isSafeInteger(s.until) &&
          s.from < s.until,
      )
    )
      throw Error("Invalid lighting exception");
  }
  for (const job of Object.values(data.jobs)) {
    if (
      !job ||
      typeof job.id !== "string" ||
      typeof job.message !== "string" ||
      !["manual", "schedule"].includes(job.source) ||
      !["set", ...phases].includes(job.kind) ||
      !Number.isSafeInteger(job.startedAt) ||
      !Number.isSafeInteger(job.endAt) ||
      job.endAt <= job.startedAt ||
      job.endAt - job.startedAt > (job.kind === "set" ? 30000 : 180 * 60000) ||
      !Number.isSafeInteger(job.due) ||
      !Number.isSafeInteger(job.attempts) ||
      (!active(job) && !["completed", "failed", "cancelled"].includes(job.status)) ||
      (job.kind === "set" &&
        (!int(job.brightness, 0, 100) ||
          job.source !== "manual" ||
          (job.kelvin !== undefined && !int(job.kelvin, 1500, 9000))))
    )
      throw Error("Invalid lighting action");
    if (job.base) measurement(job.base, job.startedAt);
  }
  return data;
}
