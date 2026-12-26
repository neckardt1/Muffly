const integer = { type: "integer", minimum: 0 };
const properties = {
  batch_id: { type: "string", format: "uuid" },
  finished_at: { type: "string", format: "date-time" },
  shortlisted: integer, keepers: integer, alternatives: integer,
};

export const photoEvent = {
  name: "photo.batch.ready",
  description: "A camera import has a finished selection. Sends a batch reference and counts only.",
  delivery: ["webhook"],
  inputSchema: { type: "object", properties: {}, additionalProperties: false },
  payloadSchema: { type: "object", properties, required: Object.keys(properties), additionalProperties: false },
};

export function photoSummary(row: Record<string, unknown>) {
  const { batch_id, finished_at, shortlisted, keepers, alternatives } = row;
  if (typeof batch_id !== "string" || !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(batch_id)
      || ![shortlisted, keepers, alternatives].every(n => typeof n === "number" && Number.isSafeInteger(n) && n >= 0))
    throw Error("Invalid photo summary");
  return { batch_id, finished_at, shortlisted, keepers, alternatives };
}
