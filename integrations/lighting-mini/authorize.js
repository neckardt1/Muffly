import { EndpointId } from "@number0/iroh";
import { join } from "node:path";
import { readPrivate, replace, lease } from "./files.js";

export function trusted(dir) {
  const file = join(dir, "peers.json");
  const ids = JSON.parse(readPrivate(file) ?? "[]");
  if (!Array.isArray(ids) || !ids.every((s) => typeof s === "string" && /^[a-f0-9]{64}$/.test(s))) {
    throw Error("Invalid allowlist");
  }
  return ids;
}

// Trust requires confirmed PAKE or explicit local public-key approval. Revoke is local to the operator.
export function update(dir, op, id) {
  if (
    !["trust", "revoke"].includes(op) ||
    !/^[a-f0-9]{64}$/.test(id) ||
    EndpointId.fromString(id).toString() !== id
  )
    throw Error("Invalid endpoint ID");
  const release = lease(dir, "enrollment.sqlite");
  try {
    const ids = new Set(trusted(dir));
    if (op === "trust") ids.add(id);
    else ids.delete(id);
    replace(join(dir, "peers.json"), [...ids]);
  } finally {
    release();
  }
}
