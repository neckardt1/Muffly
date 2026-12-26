const uuid = { type: "string", format: "uuid" };
const properties = {
  work_id: uuid, kind: { type: "string" }, reference: uuid,
  created_at: { type: "string", format: "date-time" },
};

export const workEvent = {
  name: "muffly.work.ready",
  description: "A private decision or requested follow-up is ready, including photo previews and edits. References only.",
  delivery: ["webhook"],
  inputSchema: { type: "object", properties: {}, additionalProperties: false },
  payloadSchema: { type: "object", properties, required: Object.keys(properties), additionalProperties: false },
};

export function workSummary(row: Record<string, unknown>) {
  const { work_id, kind, reference, finished_at } = row;
  const valid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
  if (typeof work_id !== "string" || !valid.test(work_id) ||
      typeof kind !== "string" || !/^[a-z][a-z0-9_.-]{0,62}$/.test(kind) ||
      typeof reference !== "string" || !valid.test(reference)) throw Error("Invalid work reference");
  return { work_id, kind, reference, created_at: finished_at };
}
