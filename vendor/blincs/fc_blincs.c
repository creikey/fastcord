// fastcord's wrapper over the BLINCS C11 reference (vendor/blincs/gen_kat_v2.c, SLINCS-128[BLAKE3] revision
// 2026-12-10-r2). Bound in src/crypto.
//
// The reference is one file of static functions around a known-answer-test generator, so this file includes it
// whole, with its main() renamed out of the way, and adds the three production entry points the generator
// only has inline: key generation, signing and verifying. Sign follows the specification's Sign_internal
// (BLINCS_SPEC.tex, Algorithm "Sign") and then verifies its own signature before returning.
#include <stdlib.h>
#define main blincs_kat_main
#include "gen_kat_v2.c"
#undef main

#define FC_BLINCS_LEAVES (1u << 14)
#define FC_BLINCS_CACHE_BYTES (2 * FC_BLINCS_LEAVES * 16)

// Builds the layer-2 Merkle tree (5,079,039 compressions) into tree[2 * 16384][16], leaves at 16384.. and the
// root at index 1.
static void fc_blincs_top_tree(const uint32_t SK[8], const uint32_t P[8], uint8_t (*tree)[16]) {
    for (uint32_t li = 0; li < FC_BLINCS_LEAVES; li++) wots_pk(SK, P, 2, 0, li, tree[FC_BLINCS_LEAVES + li]);
    for (uint32_t h = 1; h <= 14; h++) {
        size_t cnt = FC_BLINCS_LEAVES >> h;
        for (size_t ni = 0; ni < cnt; ni++) {
            uint8_t pair[32];
            memcpy(pair, tree[2 * cnt + 2 * ni], 16);
            memcpy(pair + 16, tree[2 * cnt + 2 * ni + 1], 16);
            b3_xof(P, pair, 32, t_ht_node(2, 0, h, ni), tree[cnt + ni], 16);
        }
    }
}

// seed is sk_seed || P, 64 bytes, drawn uniformly by the caller. Writes the 48-byte verifying key and, when
// cache is not NULL, the 524,288-byte layer-2 tree that makes signing fast. Returns 0 on failure.
int fc_blincs_public(const uint8_t seed[64], uint8_t pk[48], uint8_t *cache) {
    uint8_t (*tree)[16] = cache ? (uint8_t (*)[16])cache : (uint8_t (*)[16])malloc(FC_BLINCS_CACHE_BYTES);
    if (!tree) return 0;
    uint32_t SK[8], P[8];
    load_words8(SK, seed);
    load_words8(P, seed + 32);
    fc_blincs_top_tree(SK, P, tree);
    memcpy(pk, seed + 32, 32);
    memcpy(pk + 32, tree[1], 16);
    if (!cache) free(tree);
    return 1;
}

// Signs msg into sig[6656]. opt_rand is 32 fresh random bytes; the signature stays unforgeable if they repeat,
// since the salt also depends on the secret key and the message. cache is fc_blincs_public's, or NULL to
// rebuild the layer-2 tree for this one signature (about 5 million compressions). Returns 0 when pk does not
// belong to seed, the cache does not match, or the self-check of the finished signature fails.
int fc_blincs_sign(const uint8_t seed[64], const uint8_t pk[48], const uint8_t *cache, const uint8_t opt_rand[32],
                   const uint8_t *msg, size_t mlen, uint8_t sig[6656]) {
    if (memcmp(seed + 32, pk, 32) != 0) return 0;
    uint32_t SK[8], P[8];
    load_words8(SK, seed);
    load_words8(P, seed + 32);
    uint8_t (*tree)[16] = (uint8_t (*)[16])cache;
    if (!tree) {
        tree = (uint8_t (*)[16])malloc(FC_BLINCS_CACHE_BYTES);
        if (!tree) return 0;
        fc_blincs_top_tree(SK, P, tree);
    }
    int ok = memcmp(tree[1], pk + 32, 16) == 0;
    if (ok) {
        uint8_t sk_prf[32], K_salt[32], R[32], dmsg[32], dig32[32];
        uint32_t skp_w[8], ksalt_w[8];
        b3_xof(SK, seed + 32, 32, t_simple(DOM_SK_PRF), sk_prf, 32);
        load_words8(skp_w, sk_prf);
        b3_xof(skp_w, opt_rand, 32, t_simple(DOM_KDF_SALT), K_salt, 32);
        load_words8(ksalt_w, K_salt);
        b3_hash_tree(ksalt_w, msg, mlen, KEYED_HASH, R);
        uint16_t fidx[16];
        uint32_t hi;
        h_msg(P, R, msg, mlen, fidx, &hi, dmsg, dig32);
        memcpy(sig, R, 32);
        uint8_t froot[16], r0[16], r1[16];
        fors_sign(SK, P, hi, fidx, sig + 32, froot);
        build_ht_subtree_sig(SK, P, 0, hi >> 8, 8, hi & 0xFFu, froot, sig + 3104, sig + 4128, r0);
        build_ht_subtree_sig(SK, P, 1, hi >> 16, 8, (hi >> 8) & 0xFFu, r0, sig + 4256, sig + 5280, r1);
        uint32_t l2_leaf = hi >> 16;
        wots_sign(SK, P, r1, 2, 0, l2_leaf, sig + 5408);
        uint32_t idx = l2_leaf;
        for (uint32_t h = 0; h < 14; h++) {
            size_t base = FC_BLINCS_LEAVES >> h;
            memcpy(sig + 6432 + 16 * h, tree[base + (idx ^ 1u)], 16);
            idx >>= 1;
        }
        ok = blincs_verify(pk, msg, mlen, sig, 6656);
    }
    if (!cache) free(tree);
    return ok;
}

int fc_blincs_verify(const uint8_t pk[48], const uint8_t *msg, size_t mlen, const uint8_t *sig, size_t slen) {
    return blincs_verify(pk, msg, mlen, sig, slen);
}
