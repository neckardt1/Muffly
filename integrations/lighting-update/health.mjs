// Frozen bootstrap helper, always run unprivileged. No Matter, pairing or device commands.
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { idle } from "./checkpoint.mjs";
import { join } from "node:path";
import { createRequire } from "node:module";

const check = (ok) => { if (!ok) process.exit(1); };
const dir = join(process.argv[2], "lighting");
const load = (name) => JSON.parse(readFileSync(join(dir, name), "utf8"));
const endpoint = load("endpoint.json");
check(endpoint.pid === Number(process.argv[3]) && endpoint.mode === "matter");
const peers = load("peers.json");
check(Array.isArray(peers) && peers.length > 0 && peers.every(id => /^[a-f0-9]{64}$/.test(id)));
check(await idle(dir, process.argv[4]));
// Confirm the listening transport, including the public identity. The ephemeral
// probe never sends an RPC or obtains a grant. No peer material leaves this UID.
const require = createRequire(join(process.argv[4], "package.json"));
const { Endpoint, EndpointAddr, EndpointTicket, RelayMode, SecretKey } = require("@number0/iroh");
const address = EndpointTicket.fromString(endpoint.ticket).endpointAddr();
const pin = address.id().toString();
// A temporary N0 outage must not prevent local rollback or service availability.
check(pin === endpoint.endpointId);
const key = SecretKey.fromBytes(Buffer.from(load("identity.json"), "hex"));
check(key.public().toString() === pin);
const builder = Endpoint.builder();
builder.applyMinimal();
builder.relayMode(RelayMode.disabled());
builder.bindAddr("127.0.0.1:0");
builder.bindAddr("[::1]:0");
const ep = await builder.bind();
try {
  const target = new EndpointAddr(address.id(), null, ["127.0.0.1:" + process.argv[5]]);
  const conn = await ep.connect(target, Buffer.from("muffin-lighting/1"));
  check(conn.remoteId().toString() === pin);
} finally { await ep.close(); }
process.stdout.write(createHash("sha256").update(pin).digest("hex"));
