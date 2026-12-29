import { Endpoint, EndpointAddr, EndpointTicket, RelayMode, SecretKey } from "@number0/iroh";
import { join } from "node:path";
import { readPrivate, replace } from "./files.js";

import { PAIR, hint } from "./pairing.js";

export const ALPN = Buffer.from("muffin-lighting/1");
const LIMIT = 65536;
const utf8 = new TextDecoder("utf-8", { fatal: true });

function key(dir) {
  const file = join(dir, "identity.json");
  const saved = readPrivate(file);
  if (saved !== null) {
    const identity = JSON.parse(saved);
    if (!/^[a-f0-9]{64}$/.test(identity)) throw Error("Invalid private identity");
    return SecretKey.fromBytes(Buffer.from(identity, "hex"));
  }
  const id = SecretKey.generate();
  replace(file, Buffer.from(id.toBytes()).toString("hex"));
  return id;
}

export async function bind({ secret, loopback = true, relay = false, port = 0, lan } = {}) {
  const b = Endpoint.builder();
  // Only the enrolled operational service opts in to the native N0 preset:
  // signed endpoint-address publication/lookup, relay rendezvous and direct
  // hole punching. Local fixtures and local enrollment remain offline-only.
  if (relay && (loopback || lan)) throw Error("Remote mode requires the operational service");
  if (relay) b.applyN0();
  else {
    b.applyMinimal();
    b.relayMode(RelayMode.disabled());
  }
  b.bindAddr((loopback ? "127.0.0.1:" : (lan?.address ?? "0.0.0.0") + ":") + port);
  b.bindAddr((loopback || lan ? "[::1]:" : "[::]:") + port);
  b.alpns([ALPN]);
  if (secret) b.secretKey(secret.toBytes());
  return b.bind();
}

async function bounded(task, ms) {
  let timer;
  try {
    return await Promise.race([
      task,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(Error("deadline")), ms);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

export async function listen({
  dir,
  allowed,
  dispatch,
  loopback = true,
  relay = false,
  port = 0,
  pairing,
  lan,
}) {
  if (pairing && (relay || (!loopback && !lan))) throw Error("Enrollment requires a local-only route");
  if (relay && (loopback || lan)) throw Error("Remote mode requires the operational service");
  const ep = await bind({ secret: key(dir), loopback, relay, port, lan });
  if (relay && !loopback) await bounded(ep.online(), 8000).catch(() => {});
  const address = lan
    ? new EndpointAddr(
        ep.id(),
        null,
        ep.boundSockets().filter((a) => a.startsWith(lan.address + ":")),
      )
    : loopback
      ? new EndpointAddr(ep.id(), null, ep.boundSockets())
      : ep.addr();
  const ticket = EndpointTicket.fromAddr(address).toString();
  pairing?.attach({
    self: ep.id(),
    enable: (on) => ep.setAlpns(on ? [ALPN, PAIR] : [ALPN]),
    publish: (ended) => hint(ticket, address.directAddresses()[0].split(":").at(-1), lan?.iface, ended),
  });
  const connections = new Set();
  const jobs = new Set();
  async function serve(incoming) {
    if (lan && !lan.allows(await incoming.remoteAddr())) return incoming.refuse();
    const accepting = await incoming.accept();
    const conn = await bounded(accepting.connect(), 8000);
    connections.add(conn);
    try {
      if (pairing && PAIR.equals(conn.alpn())) {
        conn.setMaxConcurrentUniStreams(0n);
        conn.setMaxConcurrentBiStreams(1n);
        conn.setReceiveWindow(16384n);
        await pairing.serve(conn);
        return;
      }
      const remote = conn.remoteId().toString();
      if (!ALPN.equals(conn.alpn()) || !allowed(remote)) return;
      conn.setMaxConcurrentUniStreams(0n);
      conn.setMaxConcurrentBiStreams(4n);
      conn.setReceiveWindow(262144n);
      for (let n = 0; n < 128; n++) {
        const stream = await bounded(conn.acceptBi(), 60000);
        const bytes = await bounded(stream.recv.readToEnd(LIMIT), 8000);
        // Re-check after every complete request, even on an existing connection.
        if (!allowed(remote)) return;
        let request;
        try {
          request = JSON.parse(utf8.decode(bytes));
        } catch {
          request = null;
        }
        const result = await dispatch(request);
        // A read-only refresh can span revocation. Recheck before releasing state.
        if (!allowed(remote)) return;
        const out = Buffer.from(JSON.stringify(result));
        if (out.length > LIMIT) return;
        const tx = stream.send;
        await bounded(tx.writeAll(out), 5000);
        await bounded(tx.finish(), 5000);
        if (n === 127) await bounded(tx.stopped(), 3000);
      }
    } finally {
      connections.delete(conn);
      conn.close(1n, Buffer.from("closed"));
    }
  }
  const loop = (async () => {
    for (;;) {
      const incoming = await ep.acceptNext();
      if (!incoming) return;
      if (jobs.size >= 16) {
        await incoming.refuse().catch(() => {});
        continue;
      }
      // Malformed, unauthorized, timed-out, or closed streams receive no data.
      const job = serve(incoming)
        .catch(() => {})
        .finally(() => jobs.delete(job));
      jobs.add(job);
    }
  })();
  return {
    ticket,
    endpointId: ep.id().toString(),
    bound: ep.boundSockets(),
    loop,
    async close() {
      pairing?.cancel();
      for (const c of connections) c.close(0n, Buffer.from("shutdown"));
      await ep.close();
      await Promise.allSettled([loop, ...jobs]);
    },
  };
}
