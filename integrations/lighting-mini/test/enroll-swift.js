// Keep the disposable code in a direct pipe from the simulated Mini to the Swift test client.
import { spawn } from "node:child_process";
import { once } from "node:events";
import { resolve } from "node:path";
const server = spawn("./pair-fixture", ["--fixture-pipe"], { stdio: ["pipe", "pipe", "inherit"] });
const done = once(server, "exit");
const swift = spawn(resolve(process.argv[2]), [], {
  stdio: ["pipe", "inherit", "inherit"],
  timeout: 50000,
});
const client = once(swift, "exit");
swift.stdin.on("error", () => {});
const timeout = setTimeout(() => server.kill("SIGTERM"), 60000);
try {
  // Forward the first line without making a JS string, argument, or file.
  for await (const chunk of server.stdout.iterator({ destroyOnReturn: false })) {
    const nl = chunk.indexOf(10);
    if (nl < 0) swift.stdin.write(chunk);
    else {
      swift.stdin.end(chunk.subarray(0, nl));
      break;
    }
  }
  const [code] = await client;
  if (code !== 0) throw Error("Swift integration check failed");
} finally {
  clearTimeout(timeout);
  server.stdin.end("quit\n");
  await done;
}
