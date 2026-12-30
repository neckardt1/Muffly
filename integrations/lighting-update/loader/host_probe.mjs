// Fixed unprivileged host probe. Never imports Matter, accepts no device RPC.
import { constants, openSync, fstatSync, closeSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { createRequire } from "node:module";
import { join } from "node:path";
import { idle } from "./checkpoint.mjs";

const STATE = "/private/var/db/muffly-lighting/controller/lighting";
const RUNTIME = "/Library/Application Support/MufflyLightingUpdater/runtime";
function check(ok) {
  if (!ok) throw Error("Unverified Lighting worker");
}
function load(file) {
  const fd = openSync(join(STATE, file), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const st = fstatSync(fd);
    check(st.isFile() && st.uid === process.getuid() && st.nlink === 1 &&
      (st.mode & 0o077) === 0 && st.size > 0 && st.size < 65536);
    return JSON.parse(readFileSync(fd, "utf8"));
  } finally { closeSync(fd); }
}
check(process.getuid() >= 400 && process.getuid() < 500 && process.getuid() === process.getgid());
const [op, arg] = process.argv.slice(2);
if (op === "ack" && arg === undefined) {
  const a = load("loader-status.json");
  const result = Object.fromEntries(["abi", "epoch", "nonce", "phase", "target", "pin", "mode", "pid", "quiet"]
    .map((k) => [k, a[k]]));
  process.stdout.write(JSON.stringify(result));
} else if (op === "idle" && arg === undefined) {
  process.stdout.write(await idle(STATE, RUNTIME) ? "yes" : "no");
} else if (op === "identity" && /^[1-9][0-9]*$/.test(arg)) {
  const ep = load("endpoint.json");
  const peers = load("peers.json");
  check(ep.pid === Number(arg) && ep.mode === "matter" && Array.isArray(peers) &&
    peers.length > 0 && peers.every((id) => /^[a-f0-9]{64}$/.test(id)));
  const require = createRequire(join(RUNTIME, "package.json"));
  const { Endpoint, EndpointAddr, EndpointTicket, RelayMode, SecretKey } = require("@number0/iroh");
  const address = EndpointTicket.fromString(ep.ticket).endpointAddr();
  const pin = SecretKey.fromBytes(Buffer.from(load("identity.json"), "hex")).public().toString();
  check(address.id().toString() === pin && ep.endpointId === pin);
  const b = Endpoint.builder();
  b.applyMinimal();
  b.relayMode(RelayMode.disabled());
  b.bindAddr("127.0.0.1:0");
  b.bindAddr("[::1]:0");
  const client = await b.bind();
  try {
    const target = new EndpointAddr(address.id(), null, ["127.0.0.1:47581"]);
    const conn = await client.connect(target, Buffer.from("muffin-lighting/1"));
    check(conn.remoteId().toString() === pin);
  } finally { await client.close(); }
  process.stdout.write(createHash("sha256").update(pin).digest("hex"));
} else process.exit(2);
