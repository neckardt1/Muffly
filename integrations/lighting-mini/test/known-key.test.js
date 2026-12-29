import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { EndpointTicket } from "@number0/iroh";
import { bind, listen, ALPN } from "../transport.js";
import { privateDir, readPrivate } from "../files.js";
import { trusted, update } from "../authorize.js";

const serve = fileURLToPath(new URL("../serve.js", import.meta.url));
const pty = fileURLToPath(new URL("./approve-pty.py", import.meta.url));
const approve = (root, id, answer) => spawnSync("python3", [pty, process.execPath, serve, root, id, answer],
  { encoding: "utf8", timeout: 16000 });
async function state(endpoint, address) {
  const connection = await endpoint.connect(address, ALPN);
  const stream = await connection.openBi();
  await stream.send.writeAll(Buffer.from(JSON.stringify({ v: 1, id: "test", op: "getState" })));
  await stream.send.finish();
  return { connection, response: JSON.parse(Buffer.from(await stream.recv.readToEnd(65536)).toString()) };
}

test("known-phone operator approval requires TTY and explicit exact confirmation", { timeout: 30000 }, async t => {
  const root = mkdtempSync(join(tmpdir(), "lighting-known-key-"));
  const dir = privateDir(join(root, "lighting"));
  const phone = await bind();
  t.after(async () => { await phone.close(); rmSync(root, { recursive: true }); });
  const id = phone.id().toString();
  const noninteractive = spawnSync(process.execPath, [serve, "approve", id],
    { input: "APPROVE\n", env: { ...process.env, MINI_CONTROLLER: root }, encoding: "utf8", timeout: 10000 });
  assert.notEqual(noninteractive.status, 0);
  assert.match(noninteractive.stderr, /interactive terminal/);
  assert.deepEqual(trusted(dir), []);
  assert.equal(readPrivate(join(dir, "identity.json")), null);
  const rejected = approve(root, id, "CANCEL");
  assert.equal(rejected.status, 0, rejected.stdout);
  assert.match(rejected.stdout, /Cancelled/);
  assert.deepEqual(trusted(dir), []);
  assert.equal(readPrivate(join(dir, "identity.json")), null);
  const invalid = approve(root, "wrong", "APPROVE");
  assert.notEqual(invalid.status, 0);
  assert.deepEqual(trusted(dir), []);
  const accepted = approve(root, id, "APPROVE");
  assert.equal(accepted.status, 0, accepted.stdout);
  assert.deepEqual(trusted(dir), [id]);
  const miniKey = accepted.stdout.trim().split(/\s+/).at(-1);
  assert.match(miniKey, /^[a-f0-9]{64}$/);
  assert.notEqual(miniKey, id);
  assert.ok(!accepted.stdout.includes(JSON.parse(readPrivate(join(dir, "identity.json")))));
  const duplicate = approve(root, id, "APPROVE");
  assert.equal(duplicate.status, 0, duplicate.stdout);
  assert.equal(duplicate.stdout.trim().split(/\s+/).at(-1), miniKey);
  assert.deepEqual(trusted(dir), [id]);
  const server = await listen({ dir, allowed: () => false, dispatch: () => ({ ok: true }) });
  try { assert.equal(server.endpointId, miniKey); }
  finally { await server.close(); }
});

test("two known Iroh peers gain only their explicit grants and revocation closes existing access",
  { timeout: 35000 }, async t => {
    const root = mkdtempSync(join(tmpdir(), "lighting-known-peer-"));
    const dir = privateDir(join(root, "lighting"));
    const one = await bind(), two = await bind(), outsider = await bind();
    const server = await listen({ dir, allowed: id => trusted(dir).includes(id),
      dispatch: () => ({ ok: true, state: { revision: 0 } }) });
    const addr = EndpointTicket.fromString(server.ticket).endpointAddr();
    t.after(async () => {
      await Promise.all([one.close(), two.close(), outsider.close(), server.close()]);
      rmSync(root, { recursive: true });
    });
    await assert.rejects(() => state(one, addr));
    const a = approve(root, one.id().toString(), "APPROVE");
    assert.equal(a.status, 0, a.stdout);
    assert.equal(a.stdout.trim().split(/\s+/).at(-1), server.endpointId);
    const { connection, response } = await state(one, addr);
    assert.equal(response.state.revision, 0);
    await assert.rejects(() => state(two, addr));
    const b = approve(root, two.id().toString(), "APPROVE");
    assert.equal(b.status, 0, b.stdout);
    assert.deepEqual(trusted(dir), [one.id().toString(), two.id().toString()]);
    assert.equal((await state(two, addr)).response.state.revision, 0);
    await assert.rejects(() => state(outsider, addr));
    update(dir, "revoke", one.id().toString());
    await assert.rejects(async () => {
      const stream = await connection.openBi();
      await stream.send.writeAll(Buffer.from(JSON.stringify({v: 1, id: "again", op: "getState"})));
      await stream.send.finish();
      const bytes = await stream.recv.readToEnd(65536);
      JSON.parse(Buffer.from(bytes).toString());
    });
    await assert.rejects(() => state(one, addr));
    assert.equal((await state(two, addr)).response.state.revision, 0);
    assert.deepEqual(trusted(dir), [two.id().toString()]);
  });
