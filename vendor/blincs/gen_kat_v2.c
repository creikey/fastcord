/*
 * BLINCS-128 (SLINCS-128[BLAKE3], Next-Gen Clean-Slate Spec) Standalone C11 Reference & KAT Generator
 * Zero external dependencies. Compiles cleanly with: cc -O3 -std=c11 -Wall -Wextra -Werror gen_kat_v2.c -o gen_kat_v2
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const uint32_t B3_IV[8] = {
    0x6A09E667u, 0xBB67AE85u, 0x3C6EF372u, 0xA54FF53Au,
    0x510E527Fu, 0x9B05688Cu, 0x1F83D9ABu, 0x5BE0CD19u
};
static const uint8_t MSG_PERM[16] = {
    2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8
};

#define CHUNK_START 1u
#define CHUNK_END   2u
#define PARENT      4u
#define ROOT        8u
#define KEYED_HASH  16u
#define FLAGS_SINGLE_XOF (KEYED_HASH | CHUNK_START | CHUNK_END | ROOT)

static uint64_t g_comp_count = 0;

static inline uint32_t rotr32(uint32_t x, unsigned n) {
    return (x >> n) | (x << (32u - n));
}
static inline uint32_t load_le32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static inline void store_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v);
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}
static inline uint64_t load_le64(const uint8_t *p) {
    return (uint64_t)load_le32(p) | ((uint64_t)load_le32(p + 4) << 32);
}
static inline void load_words8(uint32_t out[8], const uint8_t in[32]) {
    for (int i = 0; i < 8; i++) out[i] = load_le32(in + 4 * i);
}

static inline void g_fn(uint32_t s[16], int a, int b, int c, int d, uint32_t mx, uint32_t my) {
    s[a] = s[a] + s[b] + mx; s[d] = rotr32(s[d] ^ s[a], 16);
    s[c] = s[c] + s[d];      s[b] = rotr32(s[b] ^ s[c], 12);
    s[a] = s[a] + s[b] + my; s[d] = rotr32(s[d] ^ s[a], 8);
    s[c] = s[c] + s[d];      s[b] = rotr32(s[b] ^ s[c], 7);
}

static void b3_compress(const uint32_t cv[8], const uint8_t *blk, size_t blk_len,
                        uint64_t counter, uint32_t flags, uint8_t out64[64]) {
    g_comp_count++;
    uint8_t padded[64];
    memset(padded, 0, 64);
    if (blk_len > 0) memcpy(padded, blk, blk_len);
    uint32_t m[16], nm[16];
    for (int i = 0; i < 16; i++) m[i] = load_le32(padded + 4 * i);
    uint32_t s[16] = {
        cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7],
        B3_IV[0], B3_IV[1], B3_IV[2], B3_IV[3],
        (uint32_t)counter, (uint32_t)(counter >> 32),
        (uint32_t)blk_len, flags
    };
    for (int r = 0; r < 7; r++) {
        g_fn(s, 0, 4,  8, 12, m[0],  m[1]);
        g_fn(s, 1, 5,  9, 13, m[2],  m[3]);
        g_fn(s, 2, 6, 10, 14, m[4],  m[5]);
        g_fn(s, 3, 7, 11, 15, m[6],  m[7]);
        g_fn(s, 0, 5, 10, 15, m[8],  m[9]);
        g_fn(s, 1, 6, 11, 12, m[10], m[11]);
        g_fn(s, 2, 7,  8, 13, m[12], m[13]);
        g_fn(s, 3, 4,  9, 14, m[14], m[15]);
        if (r < 6) {
            for (int i = 0; i < 16; i++) nm[i] = m[MSG_PERM[i]];
            memcpy(m, nm, sizeof(m));
        }
    }
    for (int i = 0; i < 8; i++) {
        store_le32(out64 + 4 * i, s[i] ^ s[i + 8]);
        store_le32(out64 + 32 + 4 * i, s[i + 8] ^ cv[i]);
    }
}

static inline void b3_xof(const uint32_t kw[8], const uint8_t *in, size_t in_len,
                          uint64_t t, uint8_t *out, size_t out_len) {
    uint8_t buf[64];
    b3_compress(kw, in, in_len, t, FLAGS_SINGLE_XOF, buf);
    memcpy(out, buf, out_len);
}

static void b3_hash_tree(const uint32_t kw[8], const uint8_t *msg, size_t msg_len,
                         uint32_t base_flag, uint8_t out32[32]) {
    uint8_t buf[64];
    if (msg_len <= 64) {
        b3_compress(kw, msg, msg_len, 0, base_flag | CHUNK_START | CHUNK_END | ROOT, buf);
        memcpy(out32, buf, 32);
        return;
    }
    size_t n_chunks = (msg_len + 1023) / 1024;
    uint8_t stack[64][32];
    size_t sp = 0;
    for (size_t ci = 0; ci < n_chunks; ci++) {
        const uint8_t *ch = msg + ci * 1024;
        size_t ch_len = (ci + 1 == n_chunks) ? (msg_len - ci * 1024) : 1024;
        size_t n_blks = (ch_len + 63) / 64;
        uint32_t cv[8];
        memcpy(cv, kw, sizeof(cv));
        int is_single = (n_chunks == 1);
        for (size_t bi = 0; bi < n_blks; bi++) {
            const uint8_t *blk = ch + bi * 64;
            size_t bl = (bi + 1 == n_blks) ? (ch_len - bi * 64) : 64;
            uint32_t fl = base_flag | (bi == 0 ? CHUNK_START : 0u);
            if (bi + 1 == n_blks) fl |= CHUNK_END | (is_single ? ROOT : 0u);
            b3_compress(cv, blk, bl, (uint64_t)ci, fl, buf);
            if (bi + 1 == n_blks && is_single) { memcpy(out32, buf, 32); return; }
            load_words8(cv, buf);
        }
        uint8_t cv_b[32];
        for (int i = 0; i < 8; i++) store_le32(cv_b + 4 * i, cv[i]);
        size_t total = ci + 1;
        while ((total & 1u) == 0) {
            uint8_t pair[64];
            memcpy(pair, stack[--sp], 32);
            memcpy(pair + 32, cv_b, 32);
            int is_final = (ci + 1 == n_chunks && sp == 0);
            b3_compress(kw, pair, 64, 0, base_flag | PARENT | (is_final ? ROOT : 0u), buf);
            if (is_final) { memcpy(out32, buf, 32); return; }
            memcpy(cv_b, buf, 32);
            total >>= 1;
        }
        memcpy(stack[sp++], cv_b, 32);
    }
    while (sp > 1) {
        uint8_t pair[64];
        memcpy(pair + 32, stack[--sp], 32);
        memcpy(pair, stack[--sp], 32);
        int is_final = (sp == 0);
        b3_compress(kw, pair, 64, 0, base_flag | PARENT | (is_final ? ROOT : 0u), buf);
        if (is_final) { memcpy(out32, buf, 32); return; }
        memcpy(stack[sp++], buf, 32);
    }
    memcpy(out32, stack[0], 32);
}

/* --- Minimal SHA-256 for KAT digest cross-check --- */
static const uint32_t S256_K[64] = {
    0x428a2f98u,0x71374491u,0xb5c0fbcfu,0xe9b5dba5u,0x3956c25bu,0x59f111f1u,0x923f82a4u,0xab1c5ed5u,
    0xd807aa98u,0x12835b01u,0x243185beu,0x550c7dc3u,0x72be5d74u,0x80deb1feu,0x9bdc06a7u,0xc19bf174u,
    0xe49b69c1u,0xefbe4786u,0x0fc19dc6u,0x240ca1ccu,0x2de92c6fu,0x4a7484aau,0x5cb0a9dcu,0x76f988dau,
    0x983e5152u,0xa831c66du,0xb00327c8u,0xbf597fc7u,0xc6e00bf3u,0xd5a79147u,0x06ca6351u,0x14292967u,
    0x27b70a85u,0x2e1b2138u,0x4d2c6dfcu,0x53380d13u,0x650a7354u,0x766a0abbu,0x81c2c92eu,0x92722c85u,
    0xa2bfe8a1u,0xa81a664bu,0xc24b8b70u,0xc76c51a3u,0xd192e819u,0xd6990624u,0xf40e3585u,0x106aa070u,
    0x19a4c116u,0x1e376c08u,0x2748774cu,0x34b0bcb5u,0x391c0cb3u,0x4ed8aa4au,0x5b9cca4fu,0x682e6ff3u,
    0x748f82eeu,0x78a5636fu,0x84c87814u,0x8cc70208u,0x90befffau,0xa4506cebu,0xbef9a3f7u,0xc67178f2u
};
static void sha256(const uint8_t *data, size_t len, uint8_t out[32]) {
    uint32_t h[8] = {
        0x6a09e667u,0xbb67ae85u,0x3c6ef372u,0xa54ff53au,
        0x510e527fu,0x9b05688cu,0x1f83d9abu,0x5be0cd19u
    };
    size_t total = ((len + 9 + 63) / 64) * 64;
    uint8_t *buf = (uint8_t *)calloc(total, 1);
    memcpy(buf, data, len);
    buf[len] = 0x80u;
    uint64_t bits = (uint64_t)len * 8u;
    for (int i = 0; i < 8; i++) buf[total - 1 - i] = (uint8_t)(bits >> (8 * i));
    for (size_t off = 0; off < total; off += 64) {
        uint32_t w[64];
        for (int i = 0; i < 16; i++)
            w[i] = ((uint32_t)buf[off+4*i]<<24)|((uint32_t)buf[off+4*i+1]<<16)|
                   ((uint32_t)buf[off+4*i+2]<<8)|(uint32_t)buf[off+4*i+3];
        for (int i = 16; i < 64; i++) {
            uint32_t s0 = rotr32(w[i-15],7) ^ rotr32(w[i-15],18) ^ (w[i-15]>>3);
            uint32_t s1 = rotr32(w[i-2],17) ^ rotr32(w[i-2],19) ^ (w[i-2]>>10);
            w[i] = w[i-16] + s0 + w[i-7] + s1;
        }
        uint32_t a=h[0],b=h[1],c=h[2],d=h[3],e=h[4],f=h[5],g=h[6],hh=h[7];
        for (int i = 0; i < 64; i++) {
            uint32_t S1 = rotr32(e,6)^rotr32(e,11)^rotr32(e,25);
            uint32_t ch = (e&f)^((~e)&g);
            uint32_t t1 = hh + S1 + ch + S256_K[i] + w[i];
            uint32_t S0 = rotr32(a,2)^rotr32(a,13)^rotr32(a,22);
            uint32_t maj = (a&b)^(a&c)^(b&c);
            uint32_t t2 = S0 + maj;
            hh=g; g=f; f=e; e=d+t1; d=c; c=b; b=a; a=t1+t2;
        }
        h[0]+=a; h[1]+=b; h[2]+=c; h[3]+=d; h[4]+=e; h[5]+=f; h[6]+=g; h[7]+=hh;
    }
    free(buf);
    for (int i = 0; i < 8; i++) {
        out[4*i]=(uint8_t)(h[i]>>24); out[4*i+1]=(uint8_t)(h[i]>>16);
        out[4*i+2]=(uint8_t)(h[i]>>8); out[4*i+3]=(uint8_t)(h[i]);
    }
}

/* --- 58-bit Counter-Tweak Domains --- */
#define DOM_KMSG      0x1ULL
#define DOM_HMSG_FIN  0x2ULL
#define DOM_KDF_SALT  0x3ULL
#define DOM_FORS_PRF  0x4ULL
#define DOM_FORS_LEAF 0x5ULL
#define DOM_FORS_NODE 0x6ULL
#define DOM_FORS_QUAD 0x7ULL
#define DOM_WOTS_PRF  0x8ULL
#define DOM_WOTS_CH   0x9ULL
#define DOM_WOTS_QUAD 0xAULL
#define DOM_HT_NODE   0xBULL
#define DOM_SK_PRF    0xCULL

static inline uint64_t t_simple(uint64_t dom) { return dom << 54; }
static inline uint64_t t_fors_prf(uint64_t hi, uint64_t ti, uint64_t pair) {
    return (DOM_FORS_PRF << 54) | (hi << 14) | (ti << 10) | pair;
}
static inline uint64_t t_fors_leaf(uint64_t hi, uint64_t ti, uint64_t li) {
    return (DOM_FORS_LEAF << 54) | (hi << 15) | (ti << 11) | li;
}
static inline uint64_t t_fors_node(uint64_t hi, uint64_t ti, uint64_t h, uint64_t ni) {
    return (DOM_FORS_NODE << 54) | (hi << 19) | (ti << 15) | (h << 11) | ni;
}
static inline uint64_t t_fors_quad(uint64_t hi, uint64_t lvl, uint64_t grp) {
    return (DOM_FORS_QUAD << 54) | (hi << 4) | (lvl << 2) | grp;
}
static inline uint64_t t_wots_prf(uint64_t l, uint64_t ti, uint64_t li, uint64_t pair) {
    return (DOM_WOTS_PRF << 54) | (l << 41) | (ti << 19) | (li << 5) | pair;
}
static inline uint64_t t_wots_ch(uint64_t l, uint64_t ti, uint64_t li, uint64_t ci, uint64_t st) {
    return (DOM_WOTS_CH << 54) | (l << 44) | (ti << 22) | (li << 8) | (ci << 2) | st;
}
static inline uint64_t t_wots_quad(uint64_t l, uint64_t ti, uint64_t li, uint64_t lvl, uint64_t grp) {
    return (DOM_WOTS_QUAD << 54) | (l << 42) | (ti << 20) | (li << 6) | (lvl << 4) | grp;
}
static inline uint64_t t_ht_node(uint64_t l, uint64_t ti, uint64_t h, uint64_t ni) {
    return (DOM_HT_NODE << 54) | (l << 40) | (ti << 18) | (h << 14) | ni;
}

/* --- Table-free Bit-Sliced WOTS-MT (w = 5, L = 64, S = 89, 0 B ROM table) --- */
static uint64_t comb_u64(uint32_t n, uint32_t k) {
    if (k > n) return 0;
    if (k > n - k) k = n - k;
    uint64_t res = 1;
    for (uint32_t i = 1; i <= k; i++) {
        res = (res * (uint64_t)(n - k + i)) / (uint64_t)i;
    }
    return res;
}

static void unrank_comb(uint32_t n, uint32_t k, uint64_t r, uint8_t *out_picks) {
    uint32_t top = n - 1;
    for (int j = (int)k - 1; j >= 0; j--) {
        uint32_t m = (uint32_t)(j + 1);
        uint32_t x = top;
        uint64_t c = comb_u64(x, m);
        while (c > r) {
            c = (c * (uint64_t)(x - m)) / (uint64_t)x;
            x--;
        }
        out_picks[j] = (uint8_t)x;
        r -= c;
        top = x - 1;
    }
}

static void wots_mt_unrank(const uint8_t digest16[16], uint8_t digits[64]) {
    static const uint32_t BKTS[4] = {23, 14, 12, 9};
    uint64_t lo = load_le64(digest16);
    uint64_t hi = load_le64(digest16 + 8);
    /* Slice 0: bits [0..56], Slice 1: bits [57..91], Slice 2: bits [92..115], Slice 3: bits [116..127] */
    uint64_t ranks[4];
    ranks[0] = lo & ((1ULL << 57) - 1ULL);
    ranks[1] = ((lo >> 57) | (hi << 7)) & ((1ULL << 35) - 1ULL);
    ranks[2] = (hi >> 28) & ((1ULL << 24) - 1ULL);
    ranks[3] = (hi >> 52) & ((1ULL << 12) - 1ULL);

    uint8_t avail[64];
    uint32_t n_avail = 64;
    for (uint32_t i = 0; i < 64; i++) avail[i] = (uint8_t)i;
    for (uint32_t d = 0; d < 4; d++) {
        uint8_t picks[24];
        uint8_t picked[64];
        memset(picked, 0, sizeof(picked));
        unrank_comb(n_avail, BKTS[d], ranks[d], picks);
        for (uint32_t j = 0; j < BKTS[d]; j++) {
            uint8_t pos = picks[j];
            digits[avail[pos]] = (uint8_t)d;
            picked[pos] = 1;
        }
        uint32_t next_n = 0;
        for (uint32_t i = 0; i < n_avail; i++) {
            if (!picked[i]) avail[next_n++] = avail[i];
        }
        n_avail = next_n;
    }
    for (uint32_t i = 0; i < n_avail; i++) digits[avail[i]] = 4;
}

static void quad_fold_64(const uint32_t P[8], const uint8_t nodes[64][16],
                         uint64_t layer, uint64_t ti, uint64_t li, uint8_t out[16]) {
    uint8_t lvl1[16][16], lvl2[4][16];
    for (uint64_t i = 0; i < 16; i++)
        b3_xof(P, nodes[4 * i], 64, t_wots_quad(layer, ti, li, 0, i), lvl1[i], 16);
    for (uint64_t i = 0; i < 4; i++)
        b3_xof(P, lvl1[4 * i], 64, t_wots_quad(layer, ti, li, 1, i), lvl2[i], 16);
    b3_xof(P, lvl2[0], 64, t_wots_quad(layer, ti, li, 2, 0), out, 16);
}

static void quad_fold_16(const uint32_t P[8], const uint8_t roots[16][16],
                         uint64_t hi, uint8_t out[16]) {
    uint8_t lvl1[4][16];
    for (uint64_t i = 0; i < 4; i++)
        b3_xof(P, roots[4 * i], 64, t_fors_quad(hi, 0, i), lvl1[i], 16);
    b3_xof(P, lvl1[0], 64, t_fors_quad(hi, 1, 0), out, 16);
}

static void wots_pk(const uint32_t SK[8], const uint32_t P[8],
                    uint64_t layer, uint64_t ti, uint64_t li, uint8_t out[16]) {
    uint8_t ep[64][16];
    for (uint64_t p = 0; p < 32; p++) {
        uint8_t raw[32];
        b3_xof(SK, NULL, 0, t_wots_prf(layer, ti, li, p), raw, 32);
        for (uint64_t j = 0; j < 2; j++) {
            uint64_t ci = 2 * p + j;
            uint8_t x[16];
            memcpy(x, raw + 16 * j, 16);
            for (uint64_t s = 0; s < 4; s++)
                b3_xof(P, x, 16, t_wots_ch(layer, ti, li, ci, s), x, 16);
            memcpy(ep[ci], x, 16);
        }
    }
    quad_fold_64(P, ep, layer, ti, li, out);
}

static void wots_sign(const uint32_t SK[8], const uint32_t P[8], const uint8_t dig[16],
                      uint64_t layer, uint64_t ti, uint64_t li, uint8_t *sig_out) {
    uint8_t v[64];
    wots_mt_unrank(dig, v);
    for (uint64_t p = 0; p < 32; p++) {
        uint8_t raw[32];
        b3_xof(SK, NULL, 0, t_wots_prf(layer, ti, li, p), raw, 32);
        for (uint64_t j = 0; j < 2; j++) {
            uint64_t ci = 2 * p + j;
            uint8_t x[16];
            memcpy(x, raw + 16 * j, 16);
            for (uint64_t s = 0; s < (uint64_t)(4 - v[ci]); s++)
                b3_xof(P, x, 16, t_wots_ch(layer, ti, li, ci, s), x, 16);
            memcpy(sig_out + 16 * ci, x, 16);
        }
    }
}

static void wots_verify_pk(const uint32_t P[8], const uint8_t dig[16], const uint8_t *sig,
                           uint64_t layer, uint64_t ti, uint64_t li, uint8_t out[16]) {
    uint8_t v[64], ep[64][16];
    wots_mt_unrank(dig, v);
    for (uint64_t ci = 0; ci < 64; ci++) {
        uint8_t x[16];
        memcpy(x, sig + 16 * ci, 16);
        for (uint64_t s = (uint64_t)(4 - v[ci]); s < 4; s++)
            b3_xof(P, x, 16, t_wots_ch(layer, ti, li, ci, s), x, 16);
        memcpy(ep[ci], x, 16);
    }
    quad_fold_64(P, ep, layer, ti, li, out);
}

static void h_msg(const uint32_t P[8], const uint8_t R[32], const uint8_t *msg, size_t msg_len,
                  uint16_t fors_idx[16], uint32_t *ht_idx, uint8_t D_msg[32], uint8_t dig32[32]) {
    uint8_t K_msg[32];
    uint32_t K_w[8];
    b3_xof(P, R, 32, t_simple(DOM_KMSG), K_msg, 32);
    load_words8(K_w, K_msg);
    b3_hash_tree(K_w, msg, msg_len, KEYED_HASH, D_msg);
    b3_xof(P, D_msg, 32, t_simple(DOM_HMSG_FIN), dig32, 32);
    for (int i = 0; i < 16; i++) {
        uint32_t bit = (uint32_t)(11 * i);
        uint32_t byte_i = bit >> 3, sh = bit & 7u;
        uint32_t v = (uint32_t)dig32[byte_i] | ((uint32_t)dig32[byte_i + 1] << 8) |
                     ((uint32_t)dig32[byte_i + 2] << 16);
        fors_idx[i] = (uint16_t)((v >> sh) & 0x7FFu);
    }
    /* ht_idx = bits [176..205] = bytes [22..25] */
    uint32_t w = load_le32(dig32 + 22);
    *ht_idx = w & ((1u << 30) - 1u);
}

static void fors_sign(const uint32_t SK[8], const uint32_t P[8], uint32_t ht_idx,
                      const uint16_t fidx[16], uint8_t *sig_out, uint8_t root_out[16]) {
    uint8_t roots[16][16];
    uint8_t (*tree)[16] = (uint8_t (*)[16])malloc(4096 * 16);
    for (uint64_t ti = 0; ti < 16; ti++) {
        uint8_t sk_sel[16] = {0};
        for (uint64_t p = 0; p < 1024; p++) {
            uint8_t raw[32];
            b3_xof(SK, NULL, 0, t_fors_prf(ht_idx, ti, p), raw, 32);
            for (uint64_t j = 0; j < 2; j++) {
                uint64_t li = 2 * p + j;
                if (li == fidx[ti]) memcpy(sk_sel, raw + 16 * j, 16);
                b3_xof(P, raw + 16 * j, 16, t_fors_leaf(ht_idx, ti, li), tree[2048 + li], 16);
            }
        }
        for (uint64_t h = 1; h <= 11; h++) {
            uint64_t cnt = 2048ULL >> h;
            uint64_t base = cnt;
            uint64_t cbase = cnt << 1;
            for (uint64_t ni = 0; ni < cnt; ni++) {
                uint8_t pair[32];
                memcpy(pair, tree[cbase + 2 * ni], 16);
                memcpy(pair + 16, tree[cbase + 2 * ni + 1], 16);
                b3_xof(P, pair, 32, t_fors_node(ht_idx, ti, h, ni), tree[base + ni], 16);
            }
        }
        memcpy(roots[ti], tree[1], 16);
        uint8_t *dst = sig_out + ti * 192;
        memcpy(dst, sk_sel, 16);
        uint32_t idx = fidx[ti];
        for (uint64_t h = 0; h < 11; h++) {
            uint64_t base = 2048ULL >> h;
            memcpy(dst + 16 + 16 * h, tree[base + (idx ^ 1u)], 16);
            idx >>= 1;
        }
    }
    free(tree);
    quad_fold_16(P, roots, ht_idx, root_out);
}

static void build_ht_subtree_sig(const uint32_t SK[8], const uint32_t P[8],
                                 uint64_t layer, uint64_t ti, uint32_t height,
                                 uint32_t sig_leaf, const uint8_t dig[16],
                                 uint8_t *wsig_out, uint8_t *apath_out, uint8_t root_out[16]) {
    size_t N = (size_t)1u << height;
    uint8_t (*tree)[16] = (uint8_t (*)[16])malloc(2 * N * 16);
    uint8_t v[64];
    wots_mt_unrank(dig, v);
    for (uint32_t li = 0; li < N; li++) {
        if (li == sig_leaf) {
            uint8_t ep[64][16];
            for (uint64_t p = 0; p < 32; p++) {
                uint8_t raw[32];
                b3_xof(SK, NULL, 0, t_wots_prf(layer, ti, li, p), raw, 32);
                for (uint64_t j = 0; j < 2; j++) {
                    uint64_t ci = 2 * p + j;
                    uint8_t x[16];
                    memcpy(x, raw + 16 * j, 16);
                    uint64_t cut = (uint64_t)(4 - v[ci]);
                    for (uint64_t s = 0; s < 4; s++) {
                        if (s == cut) memcpy(wsig_out + 16 * ci, x, 16);
                        b3_xof(P, x, 16, t_wots_ch(layer, ti, li, ci, s), x, 16);
                    }
                    if (cut == 4) memcpy(wsig_out + 16 * ci, x, 16);
                    memcpy(ep[ci], x, 16);
                }
            }
            quad_fold_64(P, ep, layer, ti, li, tree[N + li]);
        } else {
            wots_pk(SK, P, layer, ti, li, tree[N + li]);
        }
    }
    for (uint32_t h = 1; h <= height; h++) {
        size_t cnt = N >> h;
        for (size_t ni = 0; ni < cnt; ni++) {
            uint8_t pair[32];
            memcpy(pair, tree[2 * cnt + 2 * ni], 16);
            memcpy(pair + 16, tree[2 * cnt + 2 * ni + 1], 16);
            b3_xof(P, pair, 32, t_ht_node(layer, ti, h, ni), tree[cnt + ni], 16);
        }
    }
    memcpy(root_out, tree[1], 16);
    uint32_t idx = sig_leaf;
    for (uint32_t h = 0; h < height; h++) {
        size_t base = N >> h;
        memcpy(apath_out + 16 * h, tree[base + (idx ^ 1u)], 16);
        idx >>= 1;
    }
    free(tree);
}

static int blincs_verify(const uint8_t pk[48], const uint8_t *msg, size_t msg_len,
                         const uint8_t *sig, size_t sig_len) {
    if (sig_len != 6656) return 0;
    uint32_t P[8];
    load_words8(P, pk);
    uint16_t fidx[16];
    uint32_t hi;
    uint8_t dmsg[32], dig32[32];
    h_msg(P, sig, msg, msg_len, fidx, &hi, dmsg, dig32);
    uint8_t froots[16][16], cur[16];
    for (uint64_t ti = 0; ti < 16; ti++) {
        const uint8_t *ch = sig + 32 + ti * 192;
        uint32_t idx = fidx[ti];
        uint8_t node[16];
        b3_xof(P, ch, 16, t_fors_leaf(hi, ti, idx), node, 16);
        for (uint64_t h = 1; h <= 11; h++) {
            uint8_t pair[32];
            const uint8_t *sib = ch + 16 + 16 * (h - 1);
            if (idx & 1u) { memcpy(pair, sib, 16); memcpy(pair + 16, node, 16); }
            else          { memcpy(pair, node, 16); memcpy(pair + 16, sib, 16); }
            idx >>= 1;
            b3_xof(P, pair, 32, t_fors_node(hi, ti, h, idx), node, 16);
        }
        memcpy(froots[ti], node, 16);
    }
    quad_fold_16(P, froots, hi, cur);
    static const uint32_t H[3] = {8, 8, 14};
    size_t pos = 32 + 3072;
    uint32_t rem = hi;
    for (uint32_t ell = 0; ell < 3; ell++) {
        uint32_t li = rem & ((1u << H[ell]) - 1u);
        uint32_t ti = rem >> H[ell];
        uint8_t node[16];
        wots_verify_pk(P, cur, sig + pos, ell, ti, li, node);
        pos += 1024;
        uint32_t idx = li;
        for (uint32_t h = 1; h <= H[ell]; h++) {
            uint8_t pair[32];
            const uint8_t *sib = sig + pos + 16 * (h - 1);
            if (idx & 1u) { memcpy(pair, sib, 16); memcpy(pair + 16, node, 16); }
            else          { memcpy(pair, node, 16); memcpy(pair + 16, sib, 16); }
            idx >>= 1;
            b3_xof(P, pair, 32, t_ht_node(ell, ti, h, idx), node, 16);
        }
        pos += 16 * H[ell];
        memcpy(cur, node, 16);
        rem = ti;
    }
    uint8_t diff = 0;
    for (int i = 0; i < 16; i++) diff |= (uint8_t)(cur[i] ^ pk[32 + i]);
    return diff == 0;
}

static void fprint_hex(FILE *f, const uint8_t *b, size_t n) {
    for (size_t i = 0; i < n; i++) fprintf(f, "%02x", b[i]);
}

int main(int argc, char **argv) {
    const char *out_path = (argc > 1) ? argv[1] : "blincs_v2_kat.json";
    FILE *f = fopen(out_path, "w");
    if (!f) { perror("fopen"); return 1; }

    /* Shared fixtures for domain and chunk KATs */
    uint8_t K_dom[32], K_msg_fix[32], B16[16], B32[32], B64[64];
    uint8_t M3[3] = {0x00, 0x80, 0xFF};
    for (int i = 0; i < 32; i++) { K_dom[i] = (uint8_t)i; K_msg_fix[i] = (uint8_t)(0x80 + i); }
    for (int i = 0; i < 16; i++) B16[i] = (uint8_t)(0x10 + i);
    for (int i = 0; i < 32; i++) B32[i] = (uint8_t)(0x20 + i);
    for (int i = 0; i < 64; i++) B64[i] = (uint8_t)(0x40 + i);
    uint32_t Kdom_w[8], Kmsg_w[8];
    load_words8(Kdom_w, K_dom);
    load_words8(Kmsg_w, K_msg_fix);

    fprintf(f, "{\n  \"suite\": \"SLINCS-128[BLAKE3]\",\n  \"revision\": \"2026-12-10-r2\",\n  \"domain_kats\": [\n");
    struct {
        const char *dom; const char *name; const char *mode;
        const uint8_t *key; const uint32_t *kw; uint64_t t;
        const uint8_t *in; size_t in_len; size_t out_len;
    } dtests[14] = {
        {"0x1", "K_MSG",      "xof",   K_dom,     Kdom_w, t_simple(DOM_KMSG),                   B32, 32, 32},
        {"0x2", "H_MSG_FIN",  "xof",   K_dom,     Kdom_w, t_simple(DOM_HMSG_FIN),               B32, 32, 32},
        {"0x3", "KDF_SALT",   "xof",   K_dom,     Kdom_w, t_simple(DOM_KDF_SALT),               B32, 32, 32},
        {"0x4", "FORS_PRF",   "xof",   K_dom,     Kdom_w, t_fors_prf(0x12345678ULL, 5, 600),    NULL, 0, 32},
        {"0x5", "FORS_LEAF",  "xof",   K_dom,     Kdom_w, t_fors_leaf(0x12345678ULL, 5, 1234),  B16, 16, 16},
        {"0x6", "FORS_NODE",  "xof",   K_dom,     Kdom_w, t_fors_node(0x12345678ULL, 5, 3, 77), B32, 32, 16},
        {"0x7", "FORS_QUAD",  "xof",   K_dom,     Kdom_w, t_fors_quad(0x12345678ULL, 0, 2),     B64, 64, 16},
        {"0x8", "WOTS_PRF",   "xof",   K_dom,     Kdom_w, t_wots_prf(1, 1000, 123, 23),         NULL, 0, 32},
        {"0x9", "WOTS_CHAIN", "xof",   K_dom,     Kdom_w, t_wots_ch(1, 1000, 123, 42, 2),       B16, 16, 16},
        {"0xA", "WOTS_QUAD",  "xof",   K_dom,     Kdom_w, t_wots_quad(1, 1000, 123, 1, 3),      B64, 64, 16},
        {"0xB", "HT_NODE",    "xof",   K_dom,     Kdom_w, t_ht_node(2, 0, 4, 500),              B32, 32, 16},
        {"0xC", "SK_PRF",     "xof",   K_dom,     Kdom_w, t_simple(DOM_SK_PRF),                 B32, 32, 32},
        {"raw", "H_SALT",     "keyed", K_dom,     Kdom_w, 0,                                    M3,   3, 32},
        {"raw", "H_MSG",      "keyed", K_msg_fix, Kmsg_w, 0,                                    M3,   3, 32}
    };
    for (int i = 0; i < 14; i++) {
        uint8_t out[64];
        if (strcmp(dtests[i].mode, "xof") == 0)
            b3_xof(dtests[i].kw, dtests[i].in, dtests[i].in_len, dtests[i].t, out, dtests[i].out_len);
        else
            b3_hash_tree(dtests[i].kw, dtests[i].in, dtests[i].in_len, KEYED_HASH, out);
        fprintf(f, "    {\"dom\": \"%s\", \"name\": \"%s\", \"mode\": \"%s\", \"key\": \"",
                dtests[i].dom, dtests[i].name, dtests[i].mode);
        fprint_hex(f, dtests[i].key, 32);
        fprintf(f, "\", \"counter_t_hex\": \"0x%015llx\", \"input\": \"", (unsigned long long)dtests[i].t);
        fprint_hex(f, dtests[i].in, dtests[i].in_len);
        fprintf(f, "\", \"out_len\": %zu, \"output\": \"", dtests[i].out_len);
        fprint_hex(f, out, dtests[i].out_len);
        fprintf(f, "\"}%s\n", (i == 13) ? "" : ",");
    }
    fprintf(f, "  ],\n  \"chunk_kats\": [\n");
    size_t clens[5] = {0, 64, 65, 1024, 1025};
    for (int i = 0; i < 5; i++) {
        uint8_t *mb = (uint8_t *)malloc(clens[i] ? clens[i] : 1);
        for (size_t j = 0; j < clens[i]; j++) mb[j] = (uint8_t)(j % 251);
        uint8_t out[32];
        g_comp_count = 0;
        b3_hash_tree(Kdom_w, mb, clens[i], KEYED_HASH, out);
        fprintf(f, "    {\"msg_len\": %zu, \"compressions\": %llu, \"key\": \"",
                clens[i], (unsigned long long)g_comp_count);
        fprint_hex(f, K_dom, 32);
        fprintf(f, "\", \"output\": \"");
        fprint_hex(f, out, 32);
        fprintf(f, "\"}%s\n", (i == 4) ? "" : ",");
        free(mb);
    }
    fprintf(f, "  ],\n");

    /* WOTS-MT CNS unrank KAT */
    uint8_t wdig[16] = {0x00,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xAA,0xBB,0xCC,0xDD,0xEE,0xFF};
    uint8_t wv[64];
    wots_mt_unrank(wdig, wv);
    fprintf(f, "  \"wots_mt_kat\": {\"digest16\": \"");
    fprint_hex(f, wdig, 16);
    fprintf(f, "\", \"digits\": [");
    for (int i = 0; i < 64; i++) fprintf(f, "%u%s", (unsigned)wv[i], (i == 63) ? "" : ",");
    fprintf(f, "]},\n");

    /* Shared 64-byte indivisible keypair_seed = SK_seed (32 B) || P (32 B) */
    uint8_t kp_seed[64];
    for (int i = 0; i < 32; i++) kp_seed[i] = (uint8_t)(0x2A + i);
    for (int i = 0; i < 32; i++) kp_seed[32 + i] = (uint8_t)(0xA0 + i);
    uint32_t SK_w[8], P_w[8];
    load_words8(SK_w, kp_seed);
    load_words8(P_w, kp_seed + 32);

    uint8_t SK_prf[32];
    b3_xof(SK_w, kp_seed + 32, 32, t_simple(DOM_SK_PRF), SK_prf, 32);
    uint32_t SKp_w[8];
    load_words8(SKp_w, SK_prf);

    /* Full 16,384-leaf Layer-2 KeyGen */
    size_t N2 = 1u << 14;
    uint8_t (*top_tree)[16] = (uint8_t (*)[16])malloc(2 * N2 * 16);
    g_comp_count = 0;
    for (uint32_t li = 0; li < N2; li++) wots_pk(SK_w, P_w, 2, 0, li, top_tree[N2 + li]);
    for (uint32_t h = 1; h <= 14; h++) {
        size_t cnt = N2 >> h;
        for (size_t ni = 0; ni < cnt; ni++) {
            uint8_t pair[32];
            memcpy(pair, top_tree[2 * cnt + 2 * ni], 16);
            memcpy(pair + 16, top_tree[2 * cnt + 2 * ni + 1], 16);
            b3_xof(P_w, pair, 32, t_ht_node(2, 0, h, ni), top_tree[cnt + ni], 16);
        }
    }
    uint64_t kg_comps = g_comp_count;
    if (kg_comps != 5079039ULL) {
        fprintf(stderr, "KeyGen comp count mismatch: %llu\n", (unsigned long long)kg_comps);
        return 2;
    }
    uint8_t pk[48];
    memcpy(pk, kp_seed + 32, 32);
    memcpy(pk + 32, top_tree[1], 16);

    fprintf(f, "  \"keypair_seed\": \""); fprint_hex(f, kp_seed, 64); fprintf(f, "\",\n");
    fprintf(f, "  \"sk_seed\": \"");      fprint_hex(f, kp_seed, 32); fprintf(f, "\",\n");
    fprintf(f, "  \"P\": \"");            fprint_hex(f, kp_seed + 32, 32); fprintf(f, "\",\n");
    fprintf(f, "  \"sk_prf\": \"");       fprint_hex(f, SK_prf, 32); fprintf(f, "\",\n");
    fprintf(f, "  \"root\": \"");         fprint_hex(f, top_tree[1], 16); fprintf(f, "\",\n");
    fprintf(f, "  \"pk\": \"");           fprint_hex(f, pk, 48); fprintf(f, "\",\n");
    fprintf(f, "  \"l2_leaf0\": \"");     fprint_hex(f, top_tree[N2], 16); fprintf(f, "\",\n");
    fprintf(f, "  \"l2_leaf1\": \"");     fprint_hex(f, top_tree[N2 + 1], 16); fprintf(f, "\",\n");
    fprintf(f, "  \"keygen_comps\": %llu,\n  \"vectors\": [\n", (unsigned long long)kg_comps);

    /* Three End-to-End Vectors: 0 B, 28 B ASCII, 1,025 B multi-chunk (0xEE) */
    uint8_t m2[1025];
    memset(m2, 0xEE, sizeof(m2));
    const char *m1_str = "BLINCS-128 SLINCS-v2 vectors";
    const uint8_t *msgs[3] = {(const uint8_t *)"", (const uint8_t *)m1_str, m2};
    size_t mlens[3] = {0, strlen(m1_str), 1025};
    uint8_t opt_base[3] = {0x35, 0x6A, 0x9F};

    for (int vid = 0; vid < 3; vid++) {
        uint8_t opt[32], K_salt[32], R[32], dmsg[32], dig32[32], sig[6656];
        for (int i = 0; i < 32; i++) opt[i] = (uint8_t)(opt_base[vid] + i);
        g_comp_count = 0;
        /* Include DOM_SK_PRF derivation for exact stateless keypair_seed count */
        uint8_t skp_tmp[32];
        uint32_t skp_w_tmp[8], ksalt_w[8];
        b3_xof(SK_w, kp_seed + 32, 32, t_simple(DOM_SK_PRF), skp_tmp, 32);
        load_words8(skp_w_tmp, skp_tmp);
        b3_xof(skp_w_tmp, opt, 32, t_simple(DOM_KDF_SALT), K_salt, 32);
        load_words8(ksalt_w, K_salt);
        b3_hash_tree(ksalt_w, msgs[vid], mlens[vid], KEYED_HASH, R);
        uint16_t fidx[16];
        uint32_t hi;
        h_msg(P_w, R, msgs[vid], mlens[vid], fidx, &hi, dmsg, dig32);
        memcpy(sig, R, 32);
        uint8_t froot[16], r0[16], r1[16];
        fors_sign(SK_w, P_w, hi, fidx, sig + 32, froot);
        build_ht_subtree_sig(SK_w, P_w, 0, hi >> 8, 8, hi & 0xFFu, froot, sig + 3104, sig + 4128, r0);
        build_ht_subtree_sig(SK_w, P_w, 1, hi >> 16, 8, (hi >> 8) & 0xFFu, r0, sig + 4256, sig + 5280, r1);
        uint32_t l2_leaf = hi >> 16;
        wots_sign(SK_w, P_w, r1, 2, 0, l2_leaf, sig + 5408);
        uint32_t idx = l2_leaf;
        for (uint32_t h = 0; h < 14; h++) {
            size_t base = N2 >> h;
            memcpy(sig + 6432 + 16 * h, top_tree[base + (idx ^ 1u)], 16);
            idx >>= 1;
        }
        uint64_t sign_comps = g_comp_count;

        g_comp_count = 0;
        int ok = blincs_verify(pk, msgs[vid], mlens[vid], sig, sizeof(sig));
        uint64_t ver_comps = g_comp_count;
        if (!ok) { fprintf(stderr, "Verify FAILED on vector %d!\n", vid); return 3; }

        uint8_t sb3[32], ss256[32];
        b3_hash_tree(B3_IV, sig, sizeof(sig), 0, sb3);
        sha256(sig, sizeof(sig), ss256);

        fprintf(f, "    {\n      \"id\": %d, \"msg_len\": %zu, \"msg_hex\": \"", vid, mlens[vid]);
        fprint_hex(f, msgs[vid], mlens[vid]);
        fprintf(f, "\",\n      \"opt_rand\": \""); fprint_hex(f, opt, 32);
        fprintf(f, "\",\n      \"R\": \"");        fprint_hex(f, R, 32);
        fprintf(f, "\",\n      \"D_msg\": \"");    fprint_hex(f, dmsg, 32);
        fprintf(f, "\",\n      \"digest32\": \""); fprint_hex(f, dig32, 32);
        fprintf(f, "\",\n      \"ht_idx\": %u, \"fors_indices\": [", (unsigned)hi);
        for (int i = 0; i < 16; i++) fprintf(f, "%u%s", (unsigned)fidx[i], (i == 15) ? "" : ",");
        fprintf(f, "],\n      \"fors_root\": \""); fprint_hex(f, froot, 16);
        fprintf(f, "\", \"l0_root\": \"");         fprint_hex(f, r0, 16);
        fprintf(f, "\", \"l1_root\": \"");         fprint_hex(f, r1, 16);
        fprintf(f, "\",\n      \"sign_comps\": %llu, \"verify_comps\": %llu,\n",
                (unsigned long long)sign_comps, (unsigned long long)ver_comps);
        fprintf(f, "      \"sig_blake3\": \"");    fprint_hex(f, sb3, 32);
        fprintf(f, "\",\n      \"sig_sha256\": \""); fprint_hex(f, ss256, 32);
        fprintf(f, "\",\n      \"sig_hex\": \"");  fprint_hex(f, sig, sizeof(sig));
        fprintf(f, "\"\n    }%s\n", (vid == 2) ? "" : ",");
    }
    fprintf(f, "  ]\n}\n");
    fclose(f);
    free(top_tree);
    printf("[PASS] C11 gen_kat_v2 wrote %s (KeyGen=%llu comps exact, 3/3 E2E verified!)\n",
           out_path, (unsigned long long)kg_comps);
    return 0;
}
