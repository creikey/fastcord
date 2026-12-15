// BoringSSL crypto (vendor/boringssl/fc_boringssl.c) as plain procedures on bytes.
#import "Basic";

random_bytes :: (b: []u8) { fc_rand_bytes(b.data, xx b.count); }
// zero wipes secrets in a way the optimizer can't drop.
zero :: (b: []u8) { fc_zero(b.data, xx b.count); }
zero :: (x: *$T) { fc_zero(x, size_of(T)); }
constant_time_equal :: (a: []u8, b: []u8) -> bool {
    return a.count == b.count && fc_compare_constant_time(a.data, b.data, xx a.count) == 1;
}

sha1   :: (data: []u8) -> [20]u8 { out: [20]u8; fc_sha1(data.data, xx data.count, out.data); return out; }
md5    :: (data: []u8) -> [16]u8 { out: [16]u8; fc_md5(data.data, xx data.count, out.data); return out; }
sha256 :: (data: []u8) -> [32]u8 { out: [32]u8; fc_sha256(data.data, xx data.count, out.data); return out; }
// Sha256: SHA-256 over data that arrives in pieces (BoringSSL's SHA256_CTX).
Sha256 :: struct { state: [28]u32; }
sha256_init :: (h: *Sha256) { SHA256_Init(h); }
sha256_update :: (h: *Sha256, data: []u8) { SHA256_Update(h, data.data, xx data.count); }
sha256_final :: (h: *Sha256) -> [32]u8 { out: [32]u8; SHA256_Final(out.data, h); return out; }
hmac_sha256 :: (key: []u8, msg: []u8) -> [32]u8 {
    out: [32]u8;
    fc_hmac_sha256(key.data, xx key.count, msg.data, xx msg.count, out.data);
    return out;
}
// HKDF and PBKDF2 over SHA-256.
hkdf_extract :: (salt: []u8, ikm: []u8) -> [32]u8 {
    out: [32]u8;
    fc_hkdf_extract(salt.data, xx salt.count, ikm.data, xx ikm.count, out.data);
    return out;
}
hkdf_expand :: (prk: []u8, info: []u8, out: []u8) -> bool {
    return fc_hkdf_expand(prk.data, xx prk.count, info.data, xx info.count, out.data, xx out.count) == 1;
}
pbkdf2_sha256 :: (password: []u8, salt: []u8, iterations: u32, out: []u8) -> bool {
    return fc_pbkdf2_sha256(password.data, xx password.count, salt.data, xx salt.count, iterations, out.data, xx out.count) == 1;
}

// scrypt (RFC 7914). It needs about 128 * r * n bytes, so it is false past SCRYPT_MAX_MEM, or for an n that
// isn't a power of two: parameters may come from a file. Slow by design: never on the UI thread.
SCRYPT_MAX_MEM :: 1 << 30;
scrypt :: (password: []u8, salt: []u8, n: int, r: int, p: int, out: []u8) -> bool {
    if n < 2 || n > 1 << 30 || n & (n - 1) || r < 1 || r > 64 || p < 1 || p > 64 || (r < 4 && n >= 1 << (16 * r)) return false;
    mem := 128 * r * (n + p + 2);
    if mem > SCRYPT_MAX_MEM return false;
    return fc_scrypt(password.data, xx password.count, salt.data, xx salt.count, xx n, xx r, xx p, xx (mem + (1 << 16)), out.data, xx out.count) == 1;
}

// HPKE (RFC 9180) base mode, single shot, with X-Wing (X25519 plus ML-KEM-768, so it holds against a
// quantum computer), HKDF-SHA256 and ChaCha20-Poly1305. A sealed message is the encapsulation, the
// ciphertext and the tag: HPKE_OVERHEAD bytes longer than the plaintext.
XWING_PUBLIC_BYTES :: 1216;
XWING_PRIVATE_BYTES :: 32;
HPKE_OVERHEAD :: 1120 + 16;
xwing_generate :: () -> priv: [XWING_PRIVATE_BYTES]u8, pub: [XWING_PUBLIC_BYTES]u8 {
    priv: [XWING_PRIVATE_BYTES]u8;
    pub: [XWING_PUBLIC_BYTES]u8;
    ok := fc_xwing_generate(priv.data, pub.data);
    assert(ok == 1);
    return priv, pub;
}
// xwing_public: the public key of a private key (its seed).
xwing_public :: (priv: [XWING_PRIVATE_BYTES]u8) -> [XWING_PUBLIC_BYTES]u8 {
    pub: [XWING_PUBLIC_BYTES]u8;
    ok := fc_xwing_public(priv.data, pub.data);
    assert(ok == 1);
    return pub;
}
// hpke_seal encrypts plain to pub, in context.allocator. info names the purpose; ad is bound to the message
// but not encrypted. Empty for a public key that isn't a valid X-Wing key.
hpke_seal :: (pub: []u8, info: string, ad: []u8, plain: []u8) -> []u8 {
    if pub.count != XWING_PUBLIC_BYTES return .[];
    out := NewArray(plain.count + HPKE_OVERHEAD, u8, false);
    if fc_hpke_seal(pub.data, xx pub.count, info.data, xx info.count, ad.data, xx ad.count, plain.data, xx plain.count, out.data) != 1 {
        array_free(out);
        return .[];
    }
    return out;
}
// hpke_open decrypts in context.allocator. False for a wrong key, info or ad, or any changed byte.
hpke_open :: (priv: [XWING_PRIVATE_BYTES]u8, info: string, ad: []u8, sealed: []u8) -> []u8, bool {
    if sealed.count < HPKE_OVERHEAD return .[], false;
    out := NewArray(sealed.count - HPKE_OVERHEAD, u8, false);
    if fc_hpke_open(priv.data, info.data, xx info.count, ad.data, xx ad.count, sealed.data, xx sealed.count, out.data) != 1 {
        array_free(out);
        return .[], false;
    }
    return out, true;
}

// AEAD with 16-byte tags kept apart from the ciphertext. AES-GCM picks 128 or 256 from the key size.
Aead_Kind :: enum s32 { AES_GCM :: 0; XCHACHA20_POLY1305 :: 1; CHACHA20_POLY1305 :: 2; }
Aead :: struct { ctx: [72]u64; }  // BoringSSL's EVP_AEAD_CTX (576 bytes, 8-aligned)
aead_init :: (a: *Aead, kind: Aead_Kind, key: []u8) -> bool {
    assert(fc_aead_size() <= size_of(type_of(a.ctx)));
    return fc_aead_init(a.ctx.data, xx kind, key.data, xx key.count) == 1;
}
aead_destroy :: (a: *Aead) { fc_aead_reset(a.ctx.data); }
// seal encrypts pt into dst (same length) and writes the tag.
seal :: (a: *Aead, dst: []u8, tag: []u8, nonce: []u8, aad: []u8, pt: []u8) -> bool {
    return fc_aead_seal(a.ctx.data, dst.data, tag.data, nonce.data, xx nonce.count, aad.data, xx aad.count, pt.data, xx pt.count) == 1;
}
// open decrypts ct into dst (same length); false when the tag doesn't match.
open :: (a: *Aead, dst: []u8, nonce: []u8, aad: []u8, ct: []u8, tag: []u8) -> bool {
    return fc_aead_open(a.ctx.data, dst.data, nonce.data, xx nonce.count, aad.data, xx aad.count, ct.data, xx ct.count, tag.data, xx tag.count) == 1;
}

// aes_ctr XORs src with the AES-CTR keystream starting at a 16-byte iv; dst may be src.
aes_ctr :: (key: []u8, iv: []u8, src: []u8, dst: []u8) {
    assert(iv.count == 16 && dst.count >= src.count);
    fc_aes_ctr(key.data, xx key.count, iv.data, src.data, dst.data, xx src.count);
}

// P-256: private keys are 32-byte scalars, public keys 65-byte uncompressed points.
p256_public :: (priv: [32]u8) -> [65]u8, bool {
    pub: [65]u8;
    ok := fc_p256_public(priv.data, pub.data) == 1;
    return pub, ok;
}
p256_generate :: () -> priv: [32]u8, pub: [65]u8, ok: bool {
    priv: [32]u8;
    pub: [65]u8;
    ok := fc_p256_generate(priv.data, pub.data) == 1;
    return priv, pub, ok;
}
p256_valid_public :: (pub: []u8) -> bool { return pub.count == 65 && fc_p256_valid_public(pub.data, 65) == 1; }
p256_ecdh :: (priv: [32]u8, pub: []u8) -> [32]u8, bool {
    out: [32]u8;
    ok := fc_p256_ecdh(priv.data, pub.data, xx pub.count, out.data) == 1;
    return out, ok;
}
// p256_sign makes an ECDSA-SHA256 DER signature in context.allocator; empty on failure.
p256_sign :: (priv: [32]u8, msg: []u8) -> []u8 {
    sig: [72]u8;
    n := cast(int) fc_p256_sign(priv.data, msg.data, xx msg.count, sig.data);
    out := NewArray(n, u8, false);
    memcpy(out.data, sig.data, n);
    return out;
}
p256_verify :: (pub: []u8, msg: []u8, sig: []u8) -> bool {
    return fc_p256_verify(pub.data, xx pub.count, msg.data, xx msg.count, sig.data, xx sig.count) == 1;
}

blake3 :: (data: []u8) -> [32]u8 { out: [32]u8; fc_blake3(data.data, xx data.count, out.data); return out; }
// blake3_derive is BLAKE3's derive_key mode. ctx must be a hardcoded, globally unique string, so that
// hashes made for one purpose never collide with another's.
blake3_derive :: (ctx: string, data: []u8) -> [32]u8 {
    out: [32]u8;
    fc_blake3_derive(temp_c_string(ctx), data.data, xx data.count, out.data);
    return out;
}

// SLH-DSA-SHA2-128s (FIPS 205). Signing takes a long time (hundreds of milliseconds): never call it
// on the UI thread. ctx is FIPS 205's context string, at most 255 bytes.
SLHDSA_PUBLIC_BYTES :: 32;
SLHDSA_PRIVATE_BYTES :: 64;
SLHDSA_SIGNATURE_BYTES :: 7856;
slhdsa_generate :: () -> priv: [SLHDSA_PRIVATE_BYTES]u8, pub: [SLHDSA_PUBLIC_BYTES]u8 {
    priv: [SLHDSA_PRIVATE_BYTES]u8;
    pub: [SLHDSA_PUBLIC_BYTES]u8;
    SLHDSA_SHA2_128S_generate_key(pub.data, priv.data);
    return priv, pub;
}
slhdsa_public :: (priv: [SLHDSA_PRIVATE_BYTES]u8) -> [SLHDSA_PUBLIC_BYTES]u8 {
    pub: [SLHDSA_PUBLIC_BYTES]u8;
    SLHDSA_SHA2_128S_public_from_private(pub.data, priv.data);
    return pub;
}
// slhdsa_sign makes a signature in context.allocator; empty when ctx is too long.
slhdsa_sign :: (priv: [SLHDSA_PRIVATE_BYTES]u8, ctx: string, msg: []u8) -> []u8 {
    sig := NewArray(SLHDSA_SIGNATURE_BYTES, u8, false);
    if SLHDSA_SHA2_128S_sign(sig.data, priv.data, msg.data, xx msg.count, ctx.data, xx ctx.count) != 1 {
        array_free(sig);
        return .[];
    }
    return sig;
}
slhdsa_verify :: (pub: []u8, ctx: string, msg: []u8, sig: []u8) -> bool {
    if pub.count != SLHDSA_PUBLIC_BYTES return false;
    return SLHDSA_SHA2_128S_verify(sig.data, xx sig.count, pub.data, msg.data, xx msg.count, ctx.data, xx ctx.count) == 1;
}

// BLINCS (suite v2's signature, FEDERATED.md 16.1): SLINCS-128[BLAKE3], revision 2026-12-10-r2, from the
// authors' C11 reference in vendor/blincs. It is experimental and unreviewed. A private key is its 64-byte
// seed (sk_seed || P), a public key 48 bytes (P || layer-2 root), a signature 6,656 bytes, and a key may sign
// at most a billion messages. It has no context string: callers prefix their own domain (src/suite2 does).
//
// Signing needs the layer-2 Merkle tree, 524,288 bytes. Keep it as long as the key lives: key generation fills
// it when asked, and blincs_cache rebuilds it. Without one every signature rebuilds the tree, which costs as
// much as a key generation (see FEDERATED.md 16.1 for the measured times). Run both off the UI thread.
BLINCS_PUBLIC_BYTES :: 48;
BLINCS_PRIVATE_BYTES :: 64;
BLINCS_SIGNATURE_BYTES :: 6656;
BLINCS_CACHE_BYTES :: 524288;
// blincs_generate draws a fresh seed from the system generator. cache, when it has BLINCS_CACHE_BYTES, is filled.
blincs_generate :: (cache: []u8 = .[]) -> priv: [BLINCS_PRIVATE_BYTES]u8, pub: [BLINCS_PUBLIC_BYTES]u8 {
    priv: [BLINCS_PRIVATE_BYTES]u8;
    random_bytes(priv);
    return priv, blincs_public(priv, cache);
}
// blincs_public derives the public key (and fills cache, as above) from a seed.
blincs_public :: (priv: [BLINCS_PRIVATE_BYTES]u8, cache: []u8 = .[]) -> [BLINCS_PUBLIC_BYTES]u8 {
    pub: [BLINCS_PUBLIC_BYTES]u8;
    fc_blincs_public(priv.data, pub.data, ifx cache.count == BLINCS_CACHE_BYTES then cache.data else null);
    return pub;
}
// blincs_cache makes the cache in context.allocator; free it with array_free.
blincs_cache :: (priv: [BLINCS_PRIVATE_BYTES]u8) -> []u8 {
    cache := NewArray(BLINCS_CACHE_BYTES, u8, false);
    blincs_public(priv, cache);
    return cache;
}
// blincs_sign signs with fresh randomness. The randomness only hides whether two messages are equal: the
// signature stays unforgeable if the generator repeats, because the per-signature salt also depends on the
// secret key and the message. False when pub isn't priv's key or cache doesn't belong to it.
blincs_sign :: (priv: [BLINCS_PRIVATE_BYTES]u8, pub: []u8, msg: []u8, cache: []u8 = .[]) -> sig: [BLINCS_SIGNATURE_BYTES]u8, ok: bool {
    opt_rand: [32]u8;
    random_bytes(opt_rand);
    sig, ok := blincs_sign_with(priv, pub, opt_rand, msg, cache);
    zero(opt_rand);
    return sig, ok;
}
// blincs_sign_with is blincs_sign with the 32 randomness bytes given, for known-answer tests only.
blincs_sign_with :: (priv: [BLINCS_PRIVATE_BYTES]u8, pub: []u8, opt_rand: [32]u8, msg: []u8, cache: []u8 = .[]) -> sig: [BLINCS_SIGNATURE_BYTES]u8, ok: bool {
    sig: [BLINCS_SIGNATURE_BYTES]u8;
    if pub.count != BLINCS_PUBLIC_BYTES || (cache.count != 0 && cache.count != BLINCS_CACHE_BYTES) return sig, false;
    ok := fc_blincs_sign(priv.data, pub.data, ifx cache.count then cache.data else null, opt_rand.data, msg.data, xx msg.count, sig.data) == 1;
    return sig, ok;
}
// blincs_verify takes untrusted input: a wrong length is false. About 20 microseconds.
blincs_verify :: (pub: []u8, msg: []u8, sig: []u8) -> bool {
    if pub.count != BLINCS_PUBLIC_BYTES || sig.count != BLINCS_SIGNATURE_BYTES return false;
    return fc_blincs_verify(pub.data, msg.data, xx msg.count, sig.data, xx sig.count) == 1;
}

// LMS (RFC 8554, LMS_SHA256_M32_H10 with LMOTS_SHA256_N32_W8), the signature of a group chain's messages (FEDERATED.md
// 16.5), from Cisco's hash-sigs in vendor/hash-sigs. A key signs at most LMS_LEAVES messages and must never sign
// two under one leaf, so a chain's key lives in a state file that holds the leaf counter on disk before each
// signature exists: lms_sign returns false, and no signature, when that write fails. A restart resumes at the
// last reservation (up to 15 leaves skipped).
LMS_PUBLIC_BYTES :: 56;
LMS_SIGNATURE_BYTES :: 1452;
LMS_LEAVES :: 1024;
Lms_Error :: enum s32 { Ok :: 0; Missing :: 1; Unreadable :: 2; Other_Install :: 3; Other_Chain :: 4; Used_Up :: 5; }
Lms :: struct { handle: *void; }
// lms_generate makes a chain's key and its state file at path, which holds install (this installation's random ID) and
// chain. Takes seconds: never on the UI thread. install and chain are what lms_open must be given again.
lms_generate :: (path: string, install: [32]u8, chain: [16]u8) -> Lms, pub: [LMS_PUBLIC_BYTES]u8, ok: bool {
    pub: [LMS_PUBLIC_BYTES]u8;
    h := fc_lms_generate(temp_c_string(path), install.data, chain.data, pub.data);
    return .{h}, pub, h != null;
}
// lms_open resumes a chain from its state file; it never resets one it can't use.
lms_open :: (path: string, install: [32]u8, chain: [16]u8) -> Lms, Lms_Error {
    err: s32;
    h := fc_lms_open(temp_c_string(path), install.data, chain.data, *err);
    return .{h}, xx err;
}
lms_close :: (l: *Lms) { fc_lms_close(l.handle); l.handle = null; }
// lms_next is the leaf the next signature will use.
lms_next :: (l: Lms) -> int { return xx fc_lms_next(l.handle); }
lms_sign :: (l: Lms, msg: []u8) -> sig: [LMS_SIGNATURE_BYTES]u8, ok: bool {
    sig: [LMS_SIGNATURE_BYTES]u8;
    ok := fc_lms_sign(l.handle, msg.data, xx msg.count, sig.data) == 1;
    return sig, ok;
}
// lms_verify takes untrusted input: any other length or parameter set is false.
lms_verify :: (pub: []u8, msg: []u8, sig: []u8) -> bool {
    if pub.count != LMS_PUBLIC_BYTES || sig.count != LMS_SIGNATURE_BYTES return false;
    return fc_lms_verify(pub.data, msg.data, xx msg.count, sig.data, xx sig.count) == 1;
}
// lms_leaf is the leaf a signature says it used (its first four bytes), for a receiver's reuse check.
lms_leaf :: (sig: []u8) -> int {
    if sig.count != LMS_SIGNATURE_BYTES return -1;
    return ((cast(int) sig[0]) << 24) | ((cast(int) sig[1]) << 16) | ((cast(int) sig[2]) << 8) | cast(int) sig[3];
}
// hss_verify is hash-sigs's own verifier, for RFC 8554's test vectors (HSS-framed keys and signatures).
hss_verify :: (pub: []u8, msg: []u8, sig: []u8) -> bool {
    return fc_hss_verify(pub.data, msg.data, xx msg.count, sig.data, xx sig.count) == 1;
}
// For the crash tests: the n-th step of the next state writes fails, as if the machine died there (0 is off). The
// step count of what has run since is lms_steps.
lms_set_fault :: (fail_at: int) { fc_lms_set_fault(xx fail_at); }
lms_steps :: () -> int { return xx fc_lms_steps(); }

// HQC-256 (HQC-5), the code-based key exchange of suite v2 (FEDERATED.md 16.3), from the HQC team's v5.1.0
// reference in vendor/hqc. NIST has selected HQC but FIPS 207 is unpublished, so this is the team's own
// specification, not a standard. The private key is a 32-byte seed. A wrong ciphertext doesn't fail: it
// yields a pseudorandom secret (implicit rejection), as with ML-KEM.
HQC256_PUBLIC_BYTES :: 7237;
HQC256_PRIVATE_BYTES :: 32;
HQC256_CIPHERTEXT_BYTES :: 14421;
hqc256_generate :: () -> priv: [HQC256_PRIVATE_BYTES]u8, pub: [HQC256_PUBLIC_BYTES]u8 {
    priv: [HQC256_PRIVATE_BYTES]u8;
    random_bytes(priv);
    return priv, hqc256_public(priv);
}
hqc256_public :: (priv: [HQC256_PRIVATE_BYTES]u8) -> [HQC256_PUBLIC_BYTES]u8 {
    pub: [HQC256_PUBLIC_BYTES]u8;
    fc_hqc256_keygen_seeded(pub.data, priv.data);
    return pub;
}
// hqc256_encap is false when pub has the wrong length.
hqc256_encap :: (pub: []u8) -> ct: [HQC256_CIPHERTEXT_BYTES]u8, secret: [32]u8, ok: bool {
    ct: [HQC256_CIPHERTEXT_BYTES]u8;
    ss: [32]u8;
    if pub.count != HQC256_PUBLIC_BYTES return ct, ss, false;
    ok := fc_hqc256_encaps(ss.data, ct.data, pub.data) == 0;
    return ct, ss, ok;
}
hqc256_decap :: (priv: [HQC256_PRIVATE_BYTES]u8, ct: []u8) -> [32]u8, bool {
    ss: [32]u8;
    if ct.count != HQC256_CIPHERTEXT_BYTES return ss, false;
    ok := fc_hqc256_decaps(ss.data, priv.data, ct.data) == 0;
    return ss, ok;
}
// hqc256_encap_with is hqc256_encap with m (32 bytes) and salt (16 bytes) given, for known-answer tests only.
hqc256_encap_with :: (pub: []u8, m: []u8, salt: []u8) -> ct: [HQC256_CIPHERTEXT_BYTES]u8, secret: [32]u8, ok: bool {
    ct: [HQC256_CIPHERTEXT_BYTES]u8;
    ss: [32]u8;
    if pub.count != HQC256_PUBLIC_BYTES || m.count != 32 || salt.count != 16 return ct, ss, false;
    ok := fc_hqc256_encaps_seeded(ss.data, ct.data, pub.data, m.data, salt.data) == 0;
    return ct, ss, ok;
}

// Ed25519 (RFC 8032): a group member's per-device signing key (E2E 8). priv is BoringSSL's 64 bytes.
ed25519_generate :: () -> priv: [64]u8, pub: [32]u8 {
    priv: [64]u8;
    pub: [32]u8;
    ED25519_keypair(pub.data, priv.data);
    return priv, pub;
}
ed25519_sign :: (priv: [64]u8, msg: []u8) -> [64]u8 {
    sig: [64]u8;
    ok := ED25519_sign(sig.data, msg.data, xx msg.count, priv.data);
    assert(ok == 1);
    return sig;
}
ed25519_verify :: (pub: []u8, msg: []u8, sig: []u8) -> bool {
    return pub.count == 32 && sig.count == 64 && ED25519_verify(msg.data, xx msg.count, sig.data, pub.data) == 1;
}

x25519_generate :: () -> priv: [32]u8, pub: [32]u8 {
    priv, pub: [32]u8;
    X25519_keypair(pub.data, priv.data);
    return priv, pub;
}
x25519_public :: (priv: [32]u8) -> [32]u8 {
    pub: [32]u8;
    X25519_public_from_private(pub.data, priv.data);
    return pub;
}

// x25519 is false for a low-order peer key, whose shared secret is all zeros.
x25519 :: (priv: [32]u8, pub: []u8) -> [32]u8, bool {
    out: [32]u8;
    if pub.count != 32 return out, false;
    ok := X25519(out.data, priv.data, pub.data) == 1;
    return out, ok;
}

MLKEM768_PUBLIC_BYTES :: 1184;
MLKEM768_CIPHERTEXT_BYTES :: 1088;
// The private key is its 64-byte seed.
mlkem768_generate :: () -> seed: [64]u8, pub: [MLKEM768_PUBLIC_BYTES]u8 {
    seed: [64]u8;
    pub: [MLKEM768_PUBLIC_BYTES]u8;
    fc_mlkem768_generate(pub.data, seed.data);
    return seed, pub;
}
// mlkem768_encap is false for a public key that isn't validly encoded.
mlkem768_encap :: (pub: []u8) -> ct: [MLKEM768_CIPHERTEXT_BYTES]u8, secret: [32]u8, ok: bool {
    ct: [MLKEM768_CIPHERTEXT_BYTES]u8;
    ss: [32]u8;
    if pub.count != MLKEM768_PUBLIC_BYTES return ct, ss, false;
    ok := fc_mlkem768_encap(pub.data, ct.data, ss.data) == 1;
    return ct, ss, ok;
}
// A wrong ciphertext doesn't fail: ML-KEM returns a pseudorandom secret instead (implicit rejection).
mlkem768_decap :: (seed: [64]u8, ct: []u8) -> [32]u8, bool {
    ss: [32]u8;
    if ct.count != MLKEM768_CIPHERTEXT_BYTES return ss, false;
    ok := fc_mlkem768_decap(seed.data, ct.data, ss.data) == 1;
    return ss, ok;
}

MLKEM1024_PUBLIC_BYTES :: 1568;
MLKEM1024_CIPHERTEXT_BYTES :: 1568;
// As ML-KEM-768 above; the private key is its 64-byte seed.
mlkem1024_generate :: () -> seed: [64]u8, pub: [MLKEM1024_PUBLIC_BYTES]u8 {
    seed: [64]u8;
    pub: [MLKEM1024_PUBLIC_BYTES]u8;
    fc_mlkem1024_generate(pub.data, seed.data);
    return seed, pub;
}
// mlkem1024_valid_public is FIPS 203's encapsulation key check (length and every coefficient reduced).
mlkem1024_valid_public :: (pub: []u8) -> bool {
    return pub.count == MLKEM1024_PUBLIC_BYTES && fc_mlkem1024_valid_public(pub.data) == 1;
}
// mlkem1024_encap is false for a public key that isn't validly encoded.
mlkem1024_encap :: (pub: []u8) -> ct: [MLKEM1024_CIPHERTEXT_BYTES]u8, secret: [32]u8, ok: bool {
    ct: [MLKEM1024_CIPHERTEXT_BYTES]u8;
    ss: [32]u8;
    if pub.count != MLKEM1024_PUBLIC_BYTES return ct, ss, false;
    ok := fc_mlkem1024_encap(pub.data, ct.data, ss.data) == 1;
    return ct, ss, ok;
}
mlkem1024_decap :: (seed: [64]u8, ct: []u8) -> [32]u8, bool {
    ss: [32]u8;
    if ct.count != MLKEM1024_CIPHERTEXT_BYTES return ss, false;
    ok := fc_mlkem1024_decap(seed.data, ct.data, ss.data) == 1;
    return ss, ok;
}

sha512 :: (data: []u8) -> [64]u8 { out: [64]u8; fc_sha512(data.data, xx data.count, out.data); return out; }
// hkdf_sha512 is RFC 5869's extract and expand in one call. False when out is longer than 255 * 64 bytes.
hkdf_sha512 :: (salt: []u8, ikm: []u8, info: []u8, out: []u8) -> bool {
    return fc_hkdf_sha512(salt.data, xx salt.count, ikm.data, xx ikm.count, info.data, xx info.count, out.data, xx out.count) == 1;
}

#scope_file
bssl :: #library,no_dll "../../build/fc_vendor";
X25519 :: (out: *u8, priv: *u8, pub: *u8) -> s32 #foreign bssl;
fc_mlkem768_generate :: (pub: *u8, seed: *u8) #foreign bssl;
fc_mlkem768_encap :: (pub: *u8, ct: *u8, ss: *u8) -> s32 #foreign bssl;
fc_mlkem768_decap :: (seed: *u8, ct: *u8, ss: *u8) -> s32 #foreign bssl;
fc_mlkem1024_generate :: (pub: *u8, seed: *u8) #foreign bssl;
fc_mlkem1024_valid_public :: (pub: *u8) -> s32 #foreign bssl;
fc_mlkem1024_encap :: (pub: *u8, ct: *u8, ss: *u8) -> s32 #foreign bssl;
fc_mlkem1024_decap :: (seed: *u8, ct: *u8, ss: *u8) -> s32 #foreign bssl;
fc_sha512 :: (p: *u8, n: u64, out: *u8) #foreign bssl;
fc_hkdf_sha512 :: (salt: *u8, slen: u64, ikm: *u8, ilen: u64, info: *u8, infolen: u64, out: *u8, olen: u64) -> s32 #foreign bssl;
fc_blincs_public :: (seed: *u8, pk: *u8, cache: *u8) -> s32 #foreign bssl;
fc_blincs_sign :: (seed: *u8, pk: *u8, cache: *u8, opt_rand: *u8, msg: *u8, mlen: u64, sig: *u8) -> s32 #foreign bssl;
fc_blincs_verify :: (pk: *u8, msg: *u8, mlen: u64, sig: *u8, slen: u64) -> s32 #foreign bssl;
fc_lms_generate :: (path: *u8, install: *u8, chain: *u8, pub: *u8) -> *void #foreign bssl;
fc_lms_open :: (path: *u8, install: *u8, chain: *u8, err: *s32) -> *void #foreign bssl;
fc_lms_close :: (h: *void) #foreign bssl;
fc_lms_next :: (h: *void) -> u32 #foreign bssl;
fc_lms_sign :: (h: *void, msg: *u8, n: u64, sig: *u8) -> s32 #foreign bssl;
fc_lms_verify :: (pub: *u8, msg: *u8, n: u64, sig: *u8, slen: u64) -> s32 #foreign bssl;
fc_hss_verify :: (pub: *u8, msg: *u8, n: u64, sig: *u8, slen: u64) -> s32 #foreign bssl;
fc_lms_set_fault :: (fail_at: s32) #foreign bssl;
fc_lms_steps :: () -> s32 #foreign bssl;
fc_hqc256_keygen_seeded ::(ek: *u8, seed: *u8) -> s32 #foreign bssl;
fc_hqc256_encaps :: (ss: *u8, ct: *u8, ek: *u8) -> s32 #foreign bssl;
fc_hqc256_decaps :: (ss: *u8, dk: *u8, ct: *u8) -> s32 #foreign bssl;
fc_hqc256_encaps_seeded :: (ss: *u8, ct: *u8, ek: *u8, m: *u8, salt: *u8) -> s32 #foreign bssl;
fc_blake3 :: (p: *void, n: u64, out: *u8) #foreign bssl;
fc_blake3_derive :: (ctx: *u8, p: *void, n: u64, out: *u8) #foreign bssl;
SLHDSA_SHA2_128S_generate_key :: (pub: *u8, priv: *u8) #foreign bssl;
SLHDSA_SHA2_128S_public_from_private :: (pub: *u8, priv: *u8) #foreign bssl;
SLHDSA_SHA2_128S_sign :: (sig: *u8, priv: *u8, msg: *u8, mlen: u64, ctx: *u8, clen: u64) -> s32 #foreign bssl;
ED25519_keypair :: (pub: *u8, priv: *u8) #foreign bssl;
ED25519_sign :: (sig: *u8, msg: *u8, len: u64, priv: *u8) -> s32 #foreign bssl;
ED25519_verify :: (msg: *u8, len: u64, sig: *u8, pub: *u8) -> s32 #foreign bssl;
SLHDSA_SHA2_128S_verify :: (sig: *u8, slen: u64, pub: *u8, msg: *u8, mlen: u64, ctx: *u8, clen: u64) -> s32 #foreign bssl;
X25519_keypair :: (pub: *u8, priv: *u8) #foreign bssl;
X25519_public_from_private :: (pub: *u8, priv: *u8) #foreign bssl;
fc_rand_bytes :: (p: *u8, n: u64) #foreign bssl;
fc_zero :: (p: *void, n: u64) #foreign bssl;
fc_compare_constant_time :: (a: *u8, b: *u8, n: u64) -> s32 #foreign bssl;
fc_sha1 :: (p: *u8, n: u64, out: *u8) #foreign bssl;
fc_md5 :: (p: *u8, n: u64, out: *u8) #foreign bssl;
fc_sha256 :: (p: *u8, n: u64, out: *u8) #foreign bssl;
SHA256_Init :: (h: *Sha256) -> s32 #foreign bssl;
SHA256_Update :: (h: *Sha256, p: *void, n: u64) -> s32 #foreign bssl;
SHA256_Final :: (out: *u8, h: *Sha256) -> s32 #foreign bssl;
fc_hmac_sha256 :: (key: *u8, klen: u64, msg: *u8, mlen: u64, out: *u8) #foreign bssl;
fc_hkdf_extract :: (salt: *u8, slen: u64, ikm: *u8, ilen: u64, out: *u8) -> s32 #foreign bssl;
fc_hkdf_expand :: (prk: *u8, plen: u64, info: *u8, ilen: u64, out: *u8, olen: u64) -> s32 #foreign bssl;
fc_pbkdf2_sha256 :: (pass: *u8, plen: u64, salt: *u8, slen: u64, iters: u32, out: *u8, olen: u64) -> s32 #foreign bssl;
fc_scrypt :: (pass: *u8, plen: u64, salt: *u8, slen: u64, n: u64, r: u64, p: u64, max_mem: u64, out: *u8, olen: u64) -> s32 #foreign bssl;
fc_xwing_generate :: (priv: *u8, pub: *u8) -> s32 #foreign bssl;
fc_xwing_public :: (priv: *u8, pub: *u8) -> s32 #foreign bssl;
fc_hpke_seal :: (pub: *u8, pub_len: u64, info: *u8, ilen: u64, ad: *u8, adlen: u64, in: *u8, inlen: u64, out: *u8) -> s32 #foreign bssl;
fc_hpke_open :: (priv: *u8, info: *u8, ilen: u64, ad: *u8, adlen: u64, in: *u8, inlen: u64, out: *u8) -> s32 #foreign bssl;
fc_aead_size :: () -> u64 #foreign bssl;
fc_aead_init :: (ctx: *void, kind: s32, key: *u8, klen: u64) -> s32 #foreign bssl;
fc_aead_reset :: (ctx: *void) #foreign bssl;
fc_aead_seal :: (ctx: *void, out: *u8, tag: *u8, nonce: *u8, nlen: u64, ad: *u8, adlen: u64, in: *u8, inlen: u64) -> s32 #foreign bssl;
fc_aead_open :: (ctx: *void, out: *u8, nonce: *u8, nlen: u64, ad: *u8, adlen: u64, in: *u8, inlen: u64, tag: *u8, tlen: u64) -> s32 #foreign bssl;
fc_aes_ctr :: (key: *u8, klen: u64, iv: *u8, in: *u8, out: *u8, n: u64) #foreign bssl;
fc_p256_public :: (priv: *u8, pub: *u8) -> s32 #foreign bssl;
fc_p256_generate :: (priv: *u8, pub: *u8) -> s32 #foreign bssl;
fc_p256_valid_public :: (pub: *u8, n: u64) -> s32 #foreign bssl;
fc_p256_ecdh :: (priv: *u8, pub: *u8, pub_len: u64, out: *u8) -> s32 #foreign bssl;
fc_p256_sign :: (priv: *u8, msg: *u8, mlen: u64, sig: *u8) -> u64 #foreign bssl;
fc_p256_verify :: (pub: *u8, pub_len: u64, msg: *u8, mlen: u64, sig: *u8, slen: u64) -> s32 #foreign bssl;
