import { randomInt } from "node:crypto";

const alphabet = Buffer.from("ABCDEFGHJKLMNPQRSTUVWXYZ", "ascii");
const length = 10;

export function generateCode() {
  const bytes = Buffer.alloc(length);
  for (let i = 0; i < length; i++) bytes[i] = alphabet[randomInt(alphabet.length)];
  return bytes;
}

// The caller owns the returned buffer and must clear it after use.
// Check bytes before folding case. Unicode casing and trimming would accept
// lookalikes, non-ASCII whitespace or even a single letter expanding into two.
export function normalizeCode(input) {
  const text = typeof input === "string";
  if (!text && !(input instanceof Uint8Array)) throw Error("Invalid pairing code");
  const bytes = Buffer.alloc(length);
  let used = 0;
  try {
    for (let i = 0; i < input.length; i++) {
      let c = text ? input.charCodeAt(i) : input[i];
      if (c === 0x2d || c === 0x20 || (c >= 9 && c <= 13)) continue;
      if (c >= 0x61 && c <= 0x7a) c -= 0x20;
      if (c > 0x7f || !alphabet.includes(c) || used === length) throw Error("Invalid pairing code");
      bytes[used++] = c;
    }
    if (used !== length) throw Error("Invalid pairing code");
    return bytes;
  } catch (e) {
    bytes.fill(0);
    throw e;
  }
}
