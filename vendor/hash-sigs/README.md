# hash-sigs

Cisco's C implementation of the Leighton-Micali Signature scheme (RFC 8554) with its HSS hierarchy, used for the
LMS signatures on group messages (`FEDERATED.md` 16.5). One level, LMS_SHA256_M32_H10 with LMOTS_SHA256_N32_W8:
public key 56 bytes, signature 1,452 bytes, 1,024 signatures per key.

- Upstream: https://github.com/cisco/hash-sigs, commit 77688282cbfc0070f5355efeae8d2ea2f57b9168.
- Files, unmodified: every `.c` and `.h` of the upstream root except the tests (`test_*`) and `demo.c`, plus
  `license.txt`, `README`, `read.me`, `programming.notes` and `ACVP Definition.txt`.
  - sha256 over the sorted `sha256sum` lines of `*.c *.h license.txt` (without `fc_lms.c`):
    `3822f299506286dc8d1ff85d6f3ee26ab6a13c8060842df45547aa4cf3579d06`.
  - license.txt ef55485635827980b6063e62bb49c675431e4b310e5f7fd862f5b74b2f432dd6
- Licence: Cisco's BSD-style licence (`license.txt`).
- Not compiled: `hss_thread_pthread.c` (the single-threaded `hss_thread_single.c` is used, since fastcord never
  asks hash-sigs for threads).
- Hashing: upstream's `sha256.h` defaults to `USE_OPENSSL`, so the SHA-256 is BoringSSL's (`-Ivendor/boringssl/include`).

`fc_lms.c` is ours (`fc_lms.sources` lists the files `build.jai` compiles, `fc_lms.cflags` the flags). It strips
HSS's framing so the wire forms are plain RFC 8554 LMS, and it owns the durable state file that hash-sigs's
private-key update callback writes: a temporary file is written and flushed, renamed over the old one, and its
folder flushed, before any signature is released. `FEDERATED.md` 16.5 describes the format and the checks.
Bound in `src/crypto`; checked by `src/tests/lms.jai` against RFC 8554 Appendix F (`tests/data/lms/rfc8554.txt`),
with a crash at every step of the write.

Update: replace the files from a new upstream commit, change the commit and sums here, and run `src/tests/lms.jai`.
