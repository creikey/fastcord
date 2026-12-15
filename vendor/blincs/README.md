# BLINCS

The stateless hash-based signature behind suite v2 (`FEDERATED.md` 16.1): SLINCS-128[BLAKE3], the "BLINCS"
profile, normative revision 2026-12-10-r2. Experimental and unreviewed by outside cryptographers.

- Upstream: https://github.com/servil-software-factory/blincs-paper, commit
  6402297fb4585596a409e9e51740ffdf8d3f365e (2026-12-14), the head of `main` when vendored on 2026-12-15.
  The Rust implementation (https://github.com/servil-software-factory/blincs, commit
  af3e4f933754b762a9dcaf4034ab3b0832946dce) carries an identical `test_vectors/blincs_v2_kat.json`.
- Files, unmodified: `gen_kat_v2.c` (the authors' standalone C11 reference and known-answer generator),
  `blincs_v2_kat.json` (its output, the known answers), and the four licence files.
  - gen_kat_v2.c sha256 e9e08ebe1e25b35c9a91ad589e5b41f4e4f298983f63f40a140f285a8be9e497
  - blincs_v2_kat.json sha256 15a555bb970c699f411782ad925e71001c27ca418f655ac8c0cc1f606b2af8b4
- Licence: MIT, Apache-2.0, TGPPL-1.0 or BOSL-1.0, at the user's choice; we take MIT (`LICENSE-MIT`).

Sizes: verifying key 48 bytes, seed (private key) 64 bytes, signature 6,656 bytes, at most 10^9 signatures per key.
Signing is hedged: the per-signature salt is derived from the secret key, 32 fresh random bytes and the message,
and the specification says unforgeability holds even if those bytes repeat (spec section "Hedged, Secret-Keyed
Signing"), which is what `FEDERATED.md` 16.1 asks for.

Not what `FEDERATED.md` 16.1 first named: there is no BLINCS-144 with 0x5C and 8,912-byte signatures in this
repository any more. The December 2026 rewrite replaced it with this 128-bit profile; the 144-bit and 160-bit
siblings (SLINCS-144, 8,348-byte signatures) are described as informative, "wire encodings outside this
specification", and have no reference code.

`fc_blincs.c` is ours. The reference is a single file of static functions around a main() that writes the known
answers, so the wrapper includes it with `main` renamed, then adds key generation (the layer-2 Merkle tree and
the public key), signing (the generator's per-vector loop, followed by a verification of the result) and
verification. Bound in `src/crypto`; checked by `src/tests/suite2.jai` against all three vectors.

The reference is portable C over BLAKE3's compression function. The specification requires constant time on
secrets; nobody here has audited the reference for it. The indices that steer signing come from the message
digest, which is public, so the exposure is the BLAKE3 calls on the seed.

To update: replace `gen_kat_v2.c` and `blincs_v2_kat.json` with the new revision's, record the commit and
sha256 here, and run `src/tests/suite2.jai`. A new revision is a new algorithm identifier (`FEDERATED.md` 16.1),
never a silent update.
