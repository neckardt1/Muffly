// A local Iroh peer. No access to the service directory, Matter or the updater.
import { randomUUID } from "node:crypto";
import { createRequire } from "node:module";
import { homedir } from "node:os";
import { join } from "node:path";
import { ALPN, bind } from "../lighting-mini/transport.js";
import { lease, privateDir, readPrivate, replace } from "../lighting-mini/files.js";
import { validAction } from "../lighting-mini/actions.js";
import { shape, valid } from "../lighting-mini/schedule.js";

const require = createRequire(new URL("../lighting-mini/package.json", import.meta.url));
const { EndpointAddr, EndpointId, SecretKey } = require("@number0/iroh");
const hex = (s) => typeof s === "string" && /^[a-f0-9]{64}$/.test(s);
const limit = 65536;
class ClientError extends Error {}
function check(ok, message) {
  if (!ok) throw new ClientError(message);
}

async function mutation(input) {
  const chunks = [];
  let size = 0;
  for await (const chunk of input) {
    size += chunk.length;
    check(size <= limit, "Request too large");
    chunks.push(chunk);
  }
  let q;
  try {
    q = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks)));
  } catch {
    throw new ClientError("Expected one JSON command on stdin");
  }
  check(q?.v === 1 && typeof q.id === "string" && /^[A-Za-z0-9._-]{1,64}$/.test(q.id) &&
    (q.op === "setSchedule"
      ? shape(q, "v", "id", "op", "revision", "schedule") && Number.isSafeInteger(q.revision) &&
        q.revision >= 0 && valid(q.schedule)
      : validAction(q)), "Invalid lighting command");
  return q;
}

async function bounded(promise, ms) {
  let timer;
  try {
    return await Promise.race([promise, new Promise((_, reject) => {
      timer = setTimeout(() => reject(Error("timeout")), ms);
    })]);
  } finally {
    clearTimeout(timer);
  }
}

async function rpc(conn, q) {
  const stream = await conn.openBi();
  await stream.send.writeAll(Buffer.from(JSON.stringify(q)));
  await stream.send.finish();
  const raw = await stream.recv.readToEnd(limit);
  const reply = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(raw));
  if (reply?.id !== q.id || reply.v !== 1) throw Error("Unmatched response");
  if (reply.ok === false && ["invalid", "conflict", "locked", "unknown", "internal"].includes(reply.error?.code))
    throw new ClientError(q.id + ": " + reply.error.code + ". Check status before any further change.");
  const state = reply.state;
  if (reply.ok !== true || !Number.isSafeInteger(state?.revision) || !valid(state.schedule))
    throw Error("Invalid state");
  const receivedAt = Date.now();
  for (const lamp of state.lights ?? []) {
    const age = receivedAt - lamp.observedAt;
    lamp.current = lamp.observation === "fresh" && Number.isSafeInteger(lamp.observedAt) &&
      age >= 0 && age < 15000;
  }
  return { id: q.id, receivedAt, state };
}

export async function run(dir, port, args, input) {
  const [op, peer] = args;
  check((args.length === 1 && ["identity", "status", "apply"].includes(op)) ||
    (args.length === 2 && op === "pin" && hex(peer)),
    "Use identity, pin MINI_PUBLIC_ID, status or apply < command.json");
  const q = op === "apply" ? await mutation(input) : { v: 1, id: randomUUID(), op: "getState" };
  const release = lease(privateDir(dir));
  try {
    const keyFile = join(dir, "agent.json");
    const pinFile = join(dir, "mini.json");
    const saved = readPrivate(keyFile);
    const pin = readPrivate(pinFile);
    if (saved === null) {
      check(op === "identity" && pin === null, "Missing identity. Check enrollment first.");
      replace(keyFile, Buffer.from(SecretKey.generate().toBytes()).toString("hex"));
    }
    const value = JSON.parse(saved ?? readPrivate(keyFile));
    check(hex(value), "Invalid local identity");
    const secret = SecretKey.fromBytes(Buffer.from(value, "hex"));
    if (op === "identity") return { publicID: secret.public().toString() };
    const target = pin === null ? peer : JSON.parse(pin);
    check(hex(target), "Pin the operator-confirmed Mini public ID first");
    check(!peer || peer === target, "Mini pin mismatch. Refusing replacement.");
    const address = new EndpointAddr(EndpointId.fromString(target), null, ["127.0.0.1:" + port]);
    const ep = await bind({ secret });
    let conn;
    try {
      conn = await bounded(ep.connect(address, ALPN), 15000);
      check(conn.remoteId().toString() === target && ALPN.equals(conn.alpn()), "Unexpected peer");
      const result = await bounded(rpc(conn, q), 10000);
      if (pin === null) replace(pinFile, target);
      return result;
    } catch (error) {
      if (error instanceof ClientError) throw error;
      throw new ClientError(op === "apply" ? q.id + ": outcome uncertain. Check status before retrying."
        : "No authenticated state. Check service, public ID and approval.");
    } finally {
      await ep.close();
    }
  } finally {
    release();
  }
}

if (import.meta.main) {
  process.umask(0o077);
  const dir = join(homedir(), "Library", "Application Support", "MufflyLightingAgent");
  try {
    console.log(JSON.stringify(await run(dir, 47581, process.argv.slice(2), process.stdin)));
  } catch (error) {
    console.error(error instanceof ClientError ? error.message : "Check local client storage and public ID.");
    process.exitCode = 1;
  }
}
