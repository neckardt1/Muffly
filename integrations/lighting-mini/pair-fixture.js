// Completely separate from the live device adapter and the original manual test harness.
import { mkdtempSync, rmSync, fstatSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { displayCode } from "./operator.js";
import { Pairing } from "./pairing.js";
import { Fake } from "./fake.js";
import { listen } from "./transport.js";
import { Scheduler } from "./scheduler.js";
import { trusted } from "./authorize.js";

process.umask(0o077);
const pipe = process.argv.length === 3 && process.argv[2] === "--fixture-pipe";
function privatePipe(fd) {
  const s = fstatSync(fd);
  return s.isFIFO() || s.isSocket();
}
if (pipe ? !privatePipe(1) || !privatePipe(0) : !process.stdin.isTTY || !process.stdout.isTTY)
  throw Error("Use a private terminal, or connect both anonymous test pipes.");
const dir = mkdtempSync(join(tmpdir(), "muffly-test-"));
const pairing = new Pairing(dir);
const scheduler = new Scheduler({ dir, device: new Fake() });
const server = await listen({
  dir,
  pairing,
  allowed: (id) => trusted(dir).includes(id),
  dispatch: (r) => scheduler.dispatch(r),
});
const { ticket, endpointId } = server;
const input = createInterface({ input: process.stdin, terminal: false });
const stop = () => input.close();
const timer = setInterval(() => scheduler.tick(), 1000);
const ttl = setTimeout(stop, 30 * 60000);
process.once("SIGINT", stop);
process.once("SIGTERM", stop);
process.stdout.on("error", stop);
async function open() {
  await pairing.open(async (code, expiresAt) => {
    if (!pipe) return displayCode(code, expiresAt);
    const header =
      JSON.stringify({ ticket, endpointId, expiresAt, pid: process.pid }).slice(0, -1) + ',"code":"';
    const data = Buffer.concat([Buffer.from(header), code, Buffer.from('"}\n')]);
    try {
      await new Promise((ok, fail) => process.stdout.write(data, (err) => (err ? fail(err) : ok())));
    } finally {
      data.fill(0);
    }
  });
}
try {
  const commands = input[Symbol.asyncIterator]();
  await open();
  for await (const cmd of commands) {
    if (cmd === "quit") break;
    if (cmd === "cancel") pairing.cancel();
    if (cmd === "open") await open();
  }
} finally {
  clearInterval(timer);
  clearTimeout(ttl);
  input.close();
  process.stdin.pause();
  await Promise.all([server.close(), scheduler.stop()]);
  rmSync(dir, { recursive: true, force: true });
}
