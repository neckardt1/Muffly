import { createInterface } from "node:readline";
import { writeSync } from "node:fs";

export function displayCode(bytes, expiresAt) {
  if (!process.stdout.isTTY || !process.stdin.isTTY || process.env.TERM === "dumb")
    throw Error("Pairing requires a private interactive terminal");
  const until = new Date(expiresAt * 1000).toLocaleTimeString();
  // Use the terminal's alternate screen. Never convert the code into a JS string.
  writeSync(1, "\x1b[?1049h\x1b[2J\x1b[H" + "Muffly Lighting  ·  valid until " + until + "\r\n\r\n");
  writeSync(1, bytes.subarray(0, 5));
  writeSync(1, "-");
  writeSync(1, bytes.subarray(5));
  writeSync(1, "\r\n\r\nEnter this code only on the intended phone. Type cancel to close.\r\n");
  return () => writeSync(1, "\x1b[2J\x1b[?1049l");
}

export function terminal(pairing, stop) {
  const input = createInterface({ input: process.stdin, terminal: true, historySize: 0 });
  console.log("Enrollment closed. Type open, cancel, or quit.");
  input.on("line", (line) => {
    switch (line.trim()) {
      case "open":
        pairing.open(displayCode).catch(() => console.error("Cannot open pairing window."));
        break;
      case "cancel":
        pairing.cancel();
        break;
      case "quit":
        stop();
        break;
    }
  });
  input.once("close", stop);
  input.once("SIGINT", stop);
  return () => input.close();
}
