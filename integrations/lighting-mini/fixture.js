import { homedir } from "node:os";
import { join } from "node:path";
import { Fake } from "./fake.js";
import { run } from "./run.js";
import { readPrivate } from "./files.js";

const handoff = join(homedir(), "Developer", "MufflyLightingFixture");
const dir = join(handoff, "simulation");
const port = Number(process.env.FIXTURE_PORT ?? 0);
if (!Number.isInteger(port) || port < 0 || port > 65535) throw Error("Invalid fixture port");
await run({
  dir,
  handoff,
  device: new Fake(),
  loopback: true,
  relay: false,
  port,
  ttl: 2 * 3600000,
  allowed: (id) => readPrivate(join(handoff, "phone-id.txt"))?.trim() === id,
});
