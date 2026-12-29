import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { once } from "node:events";
import { normalizeCode } from "./code.js";

// A private child holds one Botan registration record. No secret is serialized
// to disk or placed in argv, process titles, environment variables, or logs.
export class Botan {
  #child;
  #closed = false;
  get closed() {
    return this.#closed;
  }
  constructor(role = "verifier") {
    this.#child = spawn(fileURLToPath(new URL("./.local/worker-v2", import.meta.url)), [role], {
      stdio: ["pipe", "pipe", "ignore"],
      env: {},
    });
    this.#child.on("error", () => this.#child.stdout.destroy());
    this.#child.stdin.on("error", () => this.#child.stdout.destroy());
  }
  async write(bytes) {
    try {
      await new Promise((ok, fail) => this.#child.stdin.write(bytes, (e) => (e ? fail(e) : ok())));
    } catch (e) {
      this.close();
      throw e;
    }
  }
  async read(n) {
    try {
      return await this.#readExact(n);
    } catch (e) {
      // A truncated or late reply can never be consumed by another attempt.
      this.close();
      throw e;
    }
  }
  async #readExact(n) {
    const stream = this.#child.stdout;
    const deadline = AbortSignal.timeout(10000);
    for (;;) {
      const data = stream.read(n);
      if (data) {
        if (data.length !== n) throw Error("Incomplete Botan response");
        return data;
      }
      if (stream.readableEnded || stream.destroyed || !stream.readable) throw Error("Botan unavailable");
      const events = new AbortController();
      const signal = AbortSignal.any([deadline, events.signal]);
      const end = () => {
        throw Error("Botan stopped");
      };
      try {
        await Promise.race([
          once(stream, "readable", { signal }),
          once(stream, "end", { signal }).then(end),
          once(stream, "close", { signal }).then(end),
        ]);
      } finally {
        events.abort();
      }
    }
  }
  async password(salt, code) {
    const canonical = normalizeCode(code);
    try {
      await this.write(salt);
      await this.write(canonical);
    } finally {
      canonical.fill(0);
    }
  }
  async ready(salt, code) {
    await this.password(salt, code);
    await this.accept();
  }
  async accept() {
    if ((await this.read(1))[0] !== 1) throw Error("Rejected");
  }
  async challenge(context, share) {
    await this.write(Buffer.concat([Buffer.from("P"), context, share]));
    await this.accept();
    return this.read(97);
  }
  async verify(proof) {
    await this.write(Buffer.concat([Buffer.from("C"), proof]));
    await this.accept();
  }
  close() {
    if (this.#closed) return;
    this.#closed = true;
    this.#child.stdin.destroy();
    this.#child.stdout.destroy();
    this.#child.kill();
  }
}
