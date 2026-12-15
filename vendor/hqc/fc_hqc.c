// fastcord's wrapper over the HQC team's reference implementation (vendor/hqc, release v5.1.0), parameter set
// HQC-5, which is HQC-256. Bound in src/crypto.
//
// The upstream files are one library per parameter set that share static names, so this file includes the HQC-5
// build as one translation unit, supplies the randombytes() the library asks for from BoringSSL's generator, and
// adds the deterministic entry points that a known-answer test and a key kept as its seed need.
#include <string.h>
#include "parameters.h"
// Upstream's BITMASK shifts 1UL, which is 32 bits wide on Windows, so the top word of every 57,637-bit vector would
// be masked wrongly there. The known-answer test catches it; the library files are otherwise unmodified.
#undef BITMASK
#define BITMASK(a, size) ((1ULL << (a % size)) - 1)
#include "fips202.c"
#include "crypto_memset.c"
#include "symmetric.c"
#include "code.c"
#include "gf.c"
#include "gf2x.c"
#include "parsing.c"
#include "vector.c"
#include "reed_muller.c"
#include "reed_solomon.c"
#include "hqc.c"
#include "hqc-kem.c"

void fc_rand_bytes(uint8_t *p, size_t n);

int randombytes(uint8_t *out, size_t outlen) {
    fc_rand_bytes(out, outlen);
    return 0;
}

// Sizes: the encapsulation key 7,237 bytes, the decapsulation key is its 32-byte seed, the ciphertext 14,421 bytes
// and the shared secret 32 bytes. Each returns 0 on success.
int fc_hqc256_keygen(uint8_t ek[CRYPTO_PUBLICKEYBYTES], uint8_t dk[CRYPTO_SECRETKEYBYTES]) { return hqc_kem_keygen(ek, dk); }
int fc_hqc256_encaps(uint8_t ss[CRYPTO_BYTES], uint8_t ct[CRYPTO_CIPHERTEXTBYTES], const uint8_t ek[CRYPTO_PUBLICKEYBYTES]) {
    return hqc_kem_encaps(ss, ct, ek);
}
int fc_hqc256_decaps(uint8_t ss[CRYPTO_BYTES], const uint8_t dk[CRYPTO_SECRETKEYBYTES], const uint8_t ct[CRYPTO_CIPHERTEXTBYTES]) {
    return hqc_kem_decaps(ss, dk, ct);
}

// The same with the randomness given: keygen from the 32-byte seed that is also the decapsulation key, and
// encapsulation from m (32 bytes) and salt (16 bytes). For known-answer tests only; a real caller uses the random ones.
int fc_hqc256_keygen_seeded(uint8_t ek[CRYPTO_PUBLICKEYBYTES], const uint8_t seed[CRYPTO_SECRETKEYBYTES]) {
    uint8_t dk[CRYPTO_SECRETKEYBYTES];
    return hqc_kem_keygen_internal(ek, dk, seed);
}
int fc_hqc256_encaps_seeded(uint8_t ss[CRYPTO_BYTES], uint8_t ct[CRYPTO_CIPHERTEXTBYTES], const uint8_t ek[CRYPTO_PUBLICKEYBYTES],
                            const uint8_t m[32], const uint8_t salt[16]) {
    uint64_t aligned[4];  // The library reads m as 64-bit words.
    memcpy(aligned, m, 32);
    return hqc_kem_encaps_internal(ss, ct, ek, (const uint8_t *)aligned, salt);
}
