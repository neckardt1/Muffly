# LightingPAKE

Lighting uses the public SPAKE2+ prover in [Botan 3.14.1](https://github.com/randombit/botan/tree/01af88c039fcfaedc418b1af4d6d3a139674e591). This package builds the library from a minimized upstream amalgamation for iOS, including the P-256 group and system RNG. The generated header has one trailing space removed. The source and the [BSD license](license.txt) are included so builds need no download or binary signing step for Botan.

* Run `Checks/verify-source` to reproduce the generated files from the pinned upstream commit and compare them byte for byte.
* Run `Checks/run` on macOS to check the first [RFC 9383 Appendix C](https://www.rfc-editor.org/rfc/rfc9383.html#appendix-C) vector from Botan's `src/tests/data/pake/spake2p.vec`, the Mini registration fingerprint, role and window binding, and proof replay rejection. Deterministic vector inputs live outside the library target.

The C ABI only creates a prover, verifies the response and releases the prover. Botan derives the secret from the 10 uppercase ASCII letters (A–Z except I and O), raw salt and role labels using its standard Argon2id profile. The ciphersuite is P256-SHA256 with HKDF-SHA256 and HMAC-SHA256. The session context consists of `muffin-lighting-pair/2` in UTF-8, a zero byte, the raw window and salt (16 bytes each), then the actual Iroh phone and Mini IDs (32 bytes each). No enrollment secret is used as an Iroh credential.
