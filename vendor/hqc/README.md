# HQC

The code-based key exchange in suite v2 (`FEDERATED.md` 16.3), parameter set HQC-5 (HQC-256, NIST level 5). NIST
selected HQC in 2025, but its standard (FIPS 207) is unpublished, so the specification followed is the HQC
team's own, version 5.1.0.

- Upstream: https://gitlab.com/pqc-hqc/hqc, tag v5.1.0, commit 06567ccbad10580d78dd7863b15d23f41076d57f
  (2026-10-26), the team's own reference implementation, as `liboqs` 0.17 also uses. Not PQClean's HQC, which is the
  2023 submission and has known timing leaks.
- Files, unmodified: `src/common/*`, `src/ref/*` (the portable implementation, no SIMD), `lib/fips202/*`
  (public-domain SHA-3 from PQClean), `LICENSE`, `CHANGELOG`.
- Licence: public domain (`LICENSE`).
- `kats/hqc5_kat.txt` is ours, extracted from upstream's `kats/ref/hqc-5/`: the first 3 of
  `PQCkemKAT_32.rsp`'s 100 entries unchanged (the full file, 4.3 MB, has sha256
  708b510bca06b3fc414307570029d6d978efcc05e9b8782d3224d30238e32c48), and one deterministic encapsulation
  vector from `intermediates_values` (sha256
  19e566362d2989f1a23b1bea5c512265ea9ab77429828eb5eeb2934a3f811561).

Sizes: encapsulation key 7,237 bytes, decapsulation key a 32-byte seed, ciphertext 14,421 bytes, shared secret 32 bytes.

Constant time: liboqs's metadata for this implementation (spec v5.1.0) claims no secret-dependent branching, and
the team's release replaced the 2023 submission's leaky decoder. Nobody here has audited it; a timing check
with valgrind or dudect is an open item in `TODO.md`.

`fc_hqc.c` is ours. Upstream builds one library per parameter set, so the wrapper includes the HQC-5 sources as a
single translation unit, supplies the `randombytes()` they ask for from BoringSSL's generator, and adds
`fc_hqc256_keygen_seeded` and `fc_hqc256_encaps_seeded` (the deterministic internals, for the known-answer test).
It redefines upstream's `BITMASK`, which shifts `1UL`: that is 32 bits wide on Windows, so the top word of every
57,637-bit vector would be masked wrongly there. `fc_hqc.cflags` gives the include paths. Bound in `src/crypto`;
checked by `src/tests/suite2.jai`.

To update: replace the upstream files, record the tag, commit and sha256 here, regenerate `kats/hqc5_kat.txt` from
the new release's KATs, and run `src/tests/suite2.jai`.
