import { Temporal } from "@js-temporal/polyfill";

export const rooms = [
  { id: "bedroom-1", name: "Bedroom 1" },
  { id: "bedroom-2", name: "Bedroom 2" },
  { id: "living-room", name: "Living room" },
  { id: "office", name: "Office" },
];
export const initial = {
  zone: "America/Los_Angeles",
  roomIds: [],
  sunrise: { enabled: false, start: "07:30", durationMin: 30 },
  sunset: { enabled: false, start: "22:00", durationMin: 30 },
};

const events = ["sunrise", "sunset"];
export const enabled = (s) => s.sunrise.enabled || s.sunset.enabled;
export function shape(obj, ...keys) {
  return (
    obj &&
    typeof obj === "object" &&
    !Array.isArray(obj) &&
    Object.keys(obj).length === keys.length &&
    keys.every((k) => Object.hasOwn(obj, k))
  );
}
function minutes(e) {
  return +e.start.slice(0, 2) * 60 + +e.start.slice(3);
}
export function valid(s) {
  if (
    !shape(s, "zone", "roomIds", ...events) ||
    typeof s.zone !== "string" ||
    !/^[a-zA-Z][a-zA-Z_0-9+./-]{0,100}$/.test(s.zone)
  )
    return false;
  try {
    Temporal.Instant.fromEpochMilliseconds(0).toZonedDateTimeISO(s.zone);
  } catch {
    return false;
  }
  if (
    !Array.isArray(s.roomIds) ||
    new Set(s.roomIds).size !== s.roomIds.length ||
    !s.roomIds.every((id) => rooms.some((r) => r.id === id))
  )
    return false;
  for (const k of events) {
    const e = s[k];
    if (
      !shape(e, "enabled", "start", "durationMin") ||
      typeof e.enabled !== "boolean" ||
      typeof e.start !== "string" ||
      !/^([01]\d|2[0-3]):[0-5]\d$/.test(e.start) ||
      !Number.isInteger(e.durationMin) ||
      e.durationMin < 1 ||
      e.durationMin > 180
    )
      return false;
  }
  if (enabled(s) && !s.roomIds.length) return false;
  if (!s.sunrise.enabled || !s.sunset.enabled) return true;
  const gap = (minutes(s.sunset) - minutes(s.sunrise) + 1440) % 1440;
  return gap >= s.sunrise.durationMin && 1440 - gap >= s.sunset.durationMin;
}

export function windows(s, now) {
  const day = Temporal.Instant.fromEpochMilliseconds(now).toZonedDateTimeISO(s.zone).toPlainDate();
  const spans = [];
  for (const delta of [-1, 0, 1, 2]) {
    for (const phase of events) {
      const e = s[phase];
      if (!e.enabled) continue;
      // "compatible" picks the first fold and shifts a nonexistent time by the gap.
      const wall = day.add({ days: delta }).toPlainDateTime(e.start);
      const start = wall.toZonedDateTime(s.zone, { disambiguation: "compatible" }).epochMilliseconds;
      spans.push({ phase, start, end: start + e.durationMin * 60000 });
    }
  }
  return spans.sort((a, b) => a.start - b.start);
}

export const clamp = (x, min, max) => Math.max(min, Math.min(max, x));
export function frame(phase, ratio, base, seconds) {
  const p = clamp(ratio, 0, 1);
  const mix = p * p * (3 - 2 * p);
  const rise = phase === "sunrise";
  // If already lit, avoid a dip to minimum at sunrise.
  const start = rise && !base.on ? 1 : base.level;
  const level = Math.round(start + ((rise ? 254 : 0) - start) * mix);

  const target = {
    level: !rise && p >= 1 ? 0 : clamp(level, 1, 254),
    transition: clamp(Math.round(10 * seconds), 1, 50),
  };
  if (base.temperature && (rise || base.mired !== undefined)) {
    const warm = clamp(454, base.minMired, base.maxMired);
    const from = rise && !base.on ? warm : (base.mired ?? warm);
    const to = rise ? clamp(200, base.minMired, base.maxMired) : warm;
    target.mired = clamp(Math.round(from + (to - from) * mix), base.minMired, base.maxMired);
  }
  return target;
}
