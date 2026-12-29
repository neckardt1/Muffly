import assert from "node:assert/strict";
import { test } from "node:test";
import { generateCode, normalizeCode } from "../code.js";
import { Botan } from "../botan.js";

const allowed = "ABCDEFGHJKLMNPQRSTUVWXYZ";
const known = "ABCDEFGHJK";

test("ten independent alphabet draws have the intended 24-letter domain", () => {
  const seen = new Set();
  const valid = Buffer.from(allowed);
  for (let n = 0; n < 256; n++) {
    const code = generateCode();
    try {
      assert.equal(code.length, 10);
      for (const c of code) {
        assert.ok(valid.includes(c));
        seen.add(c);
      }
    } finally {
      code.fill(0);
    }
  }
  assert.equal(seen.size, 24);
});

test("ASCII folding and separators produce exactly ten canonical bytes", () => {
  const raw = Buffer.from(known);
  for (const input of [known, "abcde-Fghjk", "a b-c\td\ne\vf\fg\rhjk", Buffer.from("AbcDE-fghjK")]) {
    assert.deepEqual(normalizeCode(input), raw);
  }
  for (const c of allowed) {
    assert.equal(normalizeCode(c.toLowerCase().repeat(10)).toString(), c.repeat(10));
  }
});

test("wrong lengths, digits, excluded letters and Unicode are rejected before Botan", () => {
  for (const input of [
    "",
    "----------",
    "abcde",
    known + "A",
    known.slice(1),
    "0".repeat(12),
    "1".repeat(10),
    ...["I", "i", "O", "o", "0", "1", "_", "/", "K", "ſ", "Ａ", "а", "💡"].map(
      (c) => known.slice(0, 9) + c,
    ),
    ...["\0", "\u00a0", "\u200b", "\u2028", "\ufeff", "‑", "–", "—", "́"].map((c) => c + known),
    "ßABCDEFGH",
    "ﬀABCDEFGH",
    Buffer.from([0xff, ...Buffer.from(known)]),
    null,
    1,
    {},
  ])
    assert.throws(() => normalizeCode(input), /Invalid pairing code/);
});

test("native verifier accepts canonical bytes only", { timeout: 10000 }, async () => {
  for (const invalid of ["aBCDEFGHJK", "I" + known.slice(1), "O" + known.slice(1), "0".repeat(10)]) {
    const worker = new Botan();
    try {
      await worker.write(Buffer.concat([Buffer.alloc(16), Buffer.from(invalid)]));
      await assert.rejects(() => worker.accept());
    } finally {
      worker.close();
    }
  }
});
