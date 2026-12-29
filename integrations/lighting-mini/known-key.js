import { EndpointId, SecretKey } from "@number0/iroh";
import { join } from "node:path";
import { createInterface } from "node:readline/promises";
import { lease, readPrivate, replace } from "./files.js";
import { trusted, update } from "./authorize.js";

function canonical(id) {
  if (typeof id !== "string" || !/^[a-f0-9]{64}$/.test(id) || EndpointId.fromString(id).toString() !== id)
    throw Error("Expected the exact lowercase iPhone public key");
  return id;
}

function publicID(saved) {
  const hex = JSON.parse(saved);
  if (typeof hex !== "string" || !/^[a-f0-9]{64}$/.test(hex)) throw Error("Invalid private identity");
  return SecretKey.fromBytes(Buffer.from(hex, "hex")).public().toString();
}

// Use the same existing key and private storage as transport.js; a fresh
// Mini can create its identity only while holding the controller lease.
function miniPublicID(dir) {
  const file = join(dir, "identity.json");
  const saved = readPrivate(file);
  if (saved !== null) return publicID(saved);
  const unlock = lease(dir);
  try {
    const latest = readPrivate(file);
    if (latest !== null) return publicID(latest);
    const identity = SecretKey.generate();
    replace(file, Buffer.from(identity.toBytes()).toString("hex"));
    return identity.public().toString();
  } finally {
    unlock();
  }
}

// Local OS-authorized operator only. Never called by transport/RPC, not a
// network enrollment mechanism, and no operator grant before confirmation.
export async function approveKnownPhone(dir, inputID) {
  if (!process.stdin.isTTY || !process.stdout.isTTY)
    throw Error("Approval requires a private interactive terminal");
  const id = canonical(inputID);
  console.log("Confirm the following iPhone public key using your trusted conversation:");
  console.log(id);
  console.log("Approving lets its matching device control the Mini's lights and schedules.");
  const terminal = createInterface({ input: process.stdin, output: process.stdout, terminal: true, historySize: 0 });
  let answer;
  try {
    answer = await terminal.question("Type APPROVE to grant access, or anything else to cancel: ");
  } finally {
    terminal.close();
  }
  if (answer !== "APPROVE") {
    console.log("Cancelled; no grant changed.");
    return;
  }
  const mini = miniPublicID(dir);
  if (id === mini) throw Error("The iPhone key must be distinct from the Mini key");
  update(dir, "trust", id);
  console.log("Approved iPhone. Trusted phones:", trusted(dir).length);
  console.log("Share this Mini public key with the intended phone through a trusted channel:");
  console.log(mini);
}
