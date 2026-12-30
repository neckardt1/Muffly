// Install as app/run.js only during the separately reviewed Manual v2 bootstrap.
// No CLI, path overrides, development fallback or mechanism for granting consent.
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { execFileSync } from "node:child_process";
import { ADMIN, BASELINE, CODE, JOB, MODES, STATE, authority, check, verifyModules } from "./authority.mjs";
import { runGuarded } from "./guarded.mjs";

export async function run(options) {
  const uid = process.getuid();
  check(
    process.platform === "darwin" &&
      process.arch === "arm64" &&
      uid >= 400 &&
      uid < 500 &&
      uid === process.getgid() &&
      process.execPath === join(CODE, "bin/node"),
  );
  check(import.meta.url === pathToFileURL(join(CODE, "app/run.js")).href);
  check(
    process.env.MINI_CONTROLLER === STATE &&
      process.env.HOME === STATE &&
      !process.env.NODE_OPTIONS &&
      !process.env.NODE_PATH &&
      !process.execArgv.length,
  );
  check(
    options.dir === join(STATE, "lighting") &&
      options.handoff === options.dir &&
      options.loopback === false &&
      options.port === 47581 &&
      options.device.mode === "matter",
  );
  const mode = options.device.controlEnabled === true ? "enabled" : "locked";
  const spec = MODES[mode];
  const entry = join(CODE, "app", spec.entry);
  check(process.argv[1] === entry);
  const runtime = join(ADMIN, "runtime");
  verifyModules(runtime, 0, BASELINE);
  if (options.pairing) {
    check(
      mode === "locked" &&
        !options.relay &&
        options.lan &&
        process.argv.length === 4 &&
        process.argv[2] === "enroll" &&
        process.argv[3] === "en6" &&
        process.stdin.isTTY &&
        process.stdout.isTTY,
    );
    const baseline = await import(pathToFileURL(join(runtime, "run.js")).href);
    return baseline.run(options);
  }
  check(
    !options.lan &&
      options.relay === true &&
      !options.ttl &&
      (mode === "enabled"
        ? process.argv.length === 2
        : process.argv.length === 4 && process.argv[2] === "serve" && process.argv[3] === "--relay"),
  );
  const read = authority({ owner: 0, admin: ADMIN, job: JOB, entry, spec, mode });
  const receipt = read();
  // Choose under the publisher's separate live POSIX lock. A stale pending
  // journal alone is never enough to import a candidate on boot.
  const target = execFileSync(join(ADMIN,"python","bin","python3.9"), ["-ISB", join(ADMIN, "selector.py")], {
    cwd: ADMIN,
    env: { PATH: "/usr/bin:/bin" },
    timeout: 4000,
    maxBuffer: 256,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
  }).trim();
  check(target === receipt.target);
  const selected = join(ADMIN, target);
  verifyModules(selected, 0, receipt.pin);
  read();
  await runGuarded(options, { read, selected, runtime });
}
