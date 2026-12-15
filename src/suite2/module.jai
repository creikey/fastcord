/// Suite v2's key exchange pieces (FEDERATED.md 16.3): signed prekey sets and the three-way key combiner.
/// No packets, sessions or identities: whoever wires suite v2 in supplies the transcript and the signer key.
#import "Basic";
#import "File";
#import "File_Utilities";
#import "String";
crypto :: #import "crypto";
keys :: #import "keys";
#load "identity.jai";

SUITE_BYTE :: 2;
SET_CONTEXT :: "fc e2e v2 prekey set";
SESSION_CONTEXT :: "fc e2e v2 session";

// One ephemeral share of each kind. It is single use: Bob deletes the Prekey_Private after the exchange.
Prekey_Set :: struct {
	owner_root: [32]u8; // The identity root whose BLINCS key (or certified device key) signs the set.
	set_id: u64;
	expires: s64;       // Unix seconds; a set is good through this second.
	x25519: [32]u8;
	mlkem: [crypto.MLKEM1024_PUBLIC_BYTES]u8;
	hqc: [crypto.HQC256_PUBLIC_BYTES]u8;
}
Prekey_Private :: struct {
	x25519: [32]u8;
	mlkem: [64]u8; // The ML-KEM-1024 seed.
	hqc: [crypto.HQC256_PRIVATE_BYTES]u8;
}

// The set on the wire is its body, then the signer's BLINCS signature over SET_CONTEXT || body:
//     body = suite byte (2) | owner_root (32) | set_id (u64 LE) | expires (s64 LE) | x25519 (32) | mlkem (1568) | hqc (7237)
// Every field has one fixed length, so a parse is a length check and four copies.
PREKEY_SET_BYTES :: 1 + 32 + 8 + 8 + 32 + crypto.MLKEM1024_PUBLIC_BYTES + crypto.HQC256_PUBLIC_BYTES;
SIGNED_PREKEY_SET_BYTES :: PREKEY_SET_BYTES + crypto.BLINCS_SIGNATURE_BYTES;

// prekey_set_generate makes a fresh set and its private halves from the system generator. Fast enough for a
// batch of them: HQC's key generation is the slow part.
prekey_set_generate :: (owner_root: [32]u8, set_id: u64, expires: s64) -> Prekey_Set, Prekey_Private {
	set: Prekey_Set;
	priv: Prekey_Private;
	set.owner_root = owner_root;
	set.set_id = set_id;
	set.expires = expires;
	priv.x25519, set.x25519 = crypto.x25519_generate();
	priv.mlkem, set.mlkem = crypto.mlkem1024_generate();
	priv.hqc, set.hqc = crypto.hqc256_generate();
	return set, priv;
}

prekey_set_body :: (set: *Prekey_Set) -> [PREKEY_SET_BYTES]u8 {
	b: [PREKEY_SET_BYTES]u8;
	b[0] = SUITE_BYTE;
	at := 1;
	put :: (src: *u8, n: int) #expand { memcpy(`b.data + `at, src, n); `at += n; }
	put(set.owner_root.data, 32);
	for 0..7 { b[at] = xx (set.set_id >> (8 * it)); at += 1; }
	for 0..7 { b[at] = xx ((cast(u64) set.expires) >> (8 * it)); at += 1; }
	put(set.x25519.data, 32);
	put(set.mlkem.data, crypto.MLKEM1024_PUBLIC_BYTES);
	put(set.hqc.data, crypto.HQC256_PUBLIC_BYTES);
	assert(at == PREKEY_SET_BYTES);
	return b;
}

set_message :: (body: []u8) -> []u8 {
	m := NewArray(SET_CONTEXT.count + body.count, u8, false);
	memcpy(m.data, SET_CONTEXT.data, SET_CONTEXT.count);
	memcpy(m.data + SET_CONTEXT.count, body.data, body.count);
	return m;
}

// prekey_set_sign returns the signed set, SIGNED_PREKEY_SET_BYTES long, in context.allocator. False when the
// BLINCS key doesn't match (see crypto.blincs_sign). cache is the key's, or empty to rebuild it.
prekey_set_sign :: (set: *Prekey_Set, priv: [crypto.BLINCS_PRIVATE_BYTES]u8, pub: []u8, cache: []u8 = .[]) -> []u8, bool {
	body := prekey_set_body(set);
	sig, ok := crypto.blincs_sign(priv, pub, set_message(body,, temp), cache);
	if !ok return .[], false;
	out := NewArray(SIGNED_PREKEY_SET_BYTES, u8, false);
	memcpy(out.data, body.data, PREKEY_SET_BYTES);
	memcpy(out.data + PREKEY_SET_BYTES, sig.data, crypto.BLINCS_SIGNATURE_BYTES);
	return out, true;
}

// prekey_set_parse reads untrusted bytes: exactly SIGNED_PREKEY_SET_BYTES, the suite byte, a nonnegative expiry, a
// valid ML-KEM-1024 key (FIPS 203's check) and an X25519 key that isn't all zero. It does not check the signature or
// the time. A rejected input returns false and a zero set.
prekey_set_parse :: (b: []u8) -> Prekey_Set, bool {
	set: Prekey_Set;
	if b.count != SIGNED_PREKEY_SET_BYTES || b[0] != SUITE_BYTE return set, false;
	at := 1;
	take :: (dst: *u8, n: int) #expand { memcpy(dst, `b.data + `at, n); `at += n; }
	take(set.owner_root.data, 32);
	for 0..7 { set.set_id |= (cast(u64) b[at]) << (8 * it); at += 1; }
	expires: u64;
	for 0..7 { expires |= (cast(u64) b[at]) << (8 * it); at += 1; }
	if expires >> 63 != 0 return .{}, false;
	set.expires = cast(s64) expires;
	take(set.x25519.data, 32);
	take(set.mlkem.data, crypto.MLKEM1024_PUBLIC_BYTES);
	take(set.hqc.data, crypto.HQC256_PUBLIC_BYTES);
	zero := true;
	for set.x25519 if it != 0 zero = false;
	if zero || !crypto.mlkem1024_valid_public(set.mlkem) return .{}, false;
	return set, true;
}

// prekey_set_verify is the whole check a session starter makes on a set from the network: parse, expiry against now
// (Unix seconds), and the signature against signer, the owner's BLINCS public key. The caller has already tied
// signer to set.owner_root (the identity's key proof, or a device certificate); this module knows nothing of that.
prekey_set_verify :: (signed: []u8, signer: []u8, now: s64) -> Prekey_Set, bool {
	set, ok := prekey_set_parse(signed);
	if !ok || now > set.expires return .{}, false;
	body := array_view(signed, 0, PREKEY_SET_BYTES);
	sig := array_view(signed, PREKEY_SET_BYTES, crypto.BLINCS_SIGNATURE_BYTES);
	if !crypto.blincs_verify(signer, set_message(body,, temp), sig) return .{}, false;
	return set, true;
}

// What the starting side sends: its ephemeral X25519 public key and the ML-KEM-1024 and HQC-256 ciphertexts.
// SHARES_BYTES long on the wire, in this order.
Shares :: struct {
	x25519: [32]u8;
	mlkem: [crypto.MLKEM1024_CIPHERTEXT_BYTES]u8;
	hqc: [crypto.HQC256_CIPHERTEXT_BYTES]u8;
}
SHARES_BYTES :: 32 + crypto.MLKEM1024_CIPHERTEXT_BYTES + crypto.HQC256_CIPHERTEXT_BYTES;

// The three shared secrets, before they are combined.
Secrets :: struct {
	x25519: [32]u8;
	mlkem: [32]u8;
	hqc: [32]u8;
}

// exchange_start is Alice's step 2 of FEDERATED.md 16.3, on a set already checked with prekey_set_verify. It makes her
// ephemeral X25519 key and encapsulates to the other two. False when any share fails its check (an X25519 result of
// all zeros, an invalid ML-KEM key); no secret is returned then.
exchange_start :: (set: *Prekey_Set) -> Shares, Secrets, bool {
	shares: Shares;
	secrets: Secrets;
	priv, pub := crypto.x25519_generate();
	shares.x25519 = pub;
	x, ok := crypto.x25519(priv, set.x25519);
	crypto.zero(priv);
	if !ok return .{}, .{}, false;
	secrets.x25519 = x;
	ct, ss, ok2 := crypto.mlkem1024_encap(set.mlkem);
	if !ok2 return .{}, .{}, false;
	shares.mlkem = ct;
	secrets.mlkem = ss;
	hct, hss, ok3 := crypto.hqc256_encap(set.hqc);
	if !ok3 return .{}, .{}, false;
	shares.hqc = hct;
	secrets.hqc = hss;
	return shares, secrets, true;
}

// exchange_finish is Bob's side: his private halves and Alice's shares. The ML-KEM and HQC decapsulations never fail
// on a forged ciphertext (they return an unrelated secret), so a forgery shows up as a session key that doesn't
// match, which is why Alice's signature over the transcript is checked before the key is used.
exchange_finish :: (priv: *Prekey_Private, shares: *Shares) -> Secrets, bool {
	secrets: Secrets;
	x, ok := crypto.x25519(priv.x25519, shares.x25519);
	if !ok return .{}, false;
	secrets.x25519 = x;
	m, ok2 := crypto.mlkem1024_decap(priv.mlkem, shares.mlkem);
	if !ok2 return .{}, false;
	secrets.mlkem = m;
	h, ok3 := crypto.hqc256_decap(priv.hqc, shares.hqc);
	if !ok3 return .{}, false;
	secrets.hqc = h;
	return secrets, true;
}

SESSION_KEY_BYTES :: 64;
// session_key is 16.3's combiner:
//     SK = HKDF-SHA-512(salt = 64 zero bytes, IKM = ss_x25519 || ss_mlkem || ss_hqc, info = "fc e2e v2 session" || SHA-512(transcript))
// The transcript is whatever the caller has framed unambiguously (transcript_field helps); this module doesn't
// choose its fields. Secrets are wiped.
session_key :: (secrets: *Secrets, transcript: []u8) -> [SESSION_KEY_BYTES]u8 {
	ikm: [96]u8;
	memcpy(ikm.data, secrets.x25519.data, 32);
	memcpy(ikm.data + 32, secrets.mlkem.data, 32);
	memcpy(ikm.data + 64, secrets.hqc.data, 32);
	info: [SESSION_CONTEXT.count + 64]u8;
	memcpy(info.data, SESSION_CONTEXT.data, SESSION_CONTEXT.count);
	h := crypto.sha512(transcript);
	memcpy(info.data + SESSION_CONTEXT.count, h.data, 64);
	salt: [64]u8;
	sk: [SESSION_KEY_BYTES]u8;
	ok := crypto.hkdf_sha512(salt, ikm, info, sk);
	assert(ok);
	crypto.zero(ikm);
	crypto.zero(secrets);
	return sk;
}

// transcript_field appends one field with a 4-byte little-endian length in front, so that no two different lists
// of fields make the same transcript.
transcript_field :: (t: *[..]u8, field: []u8) {
	n := field.count;
	for 0..3 array_add(t, xx (n >> (8 * it)));
	array_add(t, ..field);
}
