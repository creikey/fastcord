// Suite v2 identities (FEDERATED.md 16.2): BLINCS-128 signing and recovery keys, and the certificate a Hello
// carries to tie a signing key to its identity's root.
//
// A native suite v2 identity's root commits to a manifest of three leaves, hashed with BLAKE3 as suite v1's are but
// under contexts of their own, so a v1 root and a v2 root can't be mistaken for each other:
//     root = node(node(Signing, Recovery), Policy)
//     leaf = derive_key(IDENTITY_LEAF_CONTEXT, kind || key), node = derive_key(IDENTITY_NODE_CONTEXT, a || b)
// The Policy leaf holds 32 zero bytes (suite v1's policy). There is no exchange key: every exchange key is ephemeral.
//
// A certificate proves that a BLINCS signing key belongs to a root. Integers are little-endian; each kind has one
// exact length, so a parse is a length check.
//     Native:  1 | signing_pub[48] | recovery_leaf[32] | policy_leaf[32]
//     Rotated: 2 | v1_recovery_pub[32] | proof[2][32] | signing_pub[48] | recovery_pub[48] | slh_sig | signing_sig | recovery_sig
// Rotated is a suite v1 identity's move (16.2). Its SLH-DSA recovery key, proven to the unchanged v1 root by
// proof (keys.proof), signs ROTATE_CONTEXT || root || signing_pub || recovery_pub, and each new key signs the same
// bytes to prove possession. Only an identity with the v1 policy (no tightened policy) can rotate this way.

IDENTITY_LEAF_CONTEXT :: "fastcord 2026-12-16 identity leaf v2";
IDENTITY_NODE_CONTEXT :: "fastcord 2026-12-16 identity node v2";
ROTATE_CONTEXT :: "fastcord 2026-12-16 identity rotate v2";

Leaf :: enum u8 { Signing :: 0; Recovery :: 1; Policy :: 2; }

CERT_NATIVE :: 1;
CERT_ROTATED :: 2;
CERT_NATIVE_BYTES :: 1 + crypto.BLINCS_PUBLIC_BYTES + 32 + 32;
CERT_ROTATED_BYTES :: 1 + 32 + 64 + 2 * crypto.BLINCS_PUBLIC_BYTES + crypto.SLHDSA_SIGNATURE_BYTES + 2 * crypto.BLINCS_SIGNATURE_BYTES;
MAX_CERT_BYTES :: CERT_ROTATED_BYTES;

Cert_Info :: struct {
	root: [32]u8;
	signing_pub: [crypto.BLINCS_PUBLIC_BYTES]u8;
	recovery_leaf: [32]u8; // The Recovery leaf the root commits to, so a stored recovery key can be checked against it.
	rotated: bool;
}

identity_leaf :: (kind: Leaf, key: []u8) -> [32]u8 {
	b := NewArray(1 + key.count, u8, false,, temp);
	b[0] = xx kind;
	memcpy(b.data + 1, key.data, key.count);
	return crypto.blake3_derive(IDENTITY_LEAF_CONTEXT, b);
}

identity_node :: (a: [32]u8, b: [32]u8) -> [32]u8 {
	ab: [64]u8;
	memcpy(ab.data, a.data, 32);
	memcpy(ab.data + 32, b.data, 32);
	return crypto.blake3_derive(IDENTITY_NODE_CONTEXT, ab);
}

native_root :: (signing_pub: []u8, recovery_leaf: [32]u8, policy_leaf: [32]u8) -> [32]u8 {
	return identity_node(identity_node(identity_leaf(.Signing, signing_pub), recovery_leaf), policy_leaf);
}

rotate_message :: (root: [32]u8, signing_pub: []u8, recovery_pub: []u8) -> []u8 {
	m := NewArray(ROTATE_CONTEXT.count + 32 + signing_pub.count + recovery_pub.count, u8, false,, temp);
	memcpy(m.data, ROTATE_CONTEXT.data, ROTATE_CONTEXT.count);
	at := ROTATE_CONTEXT.count;
	memcpy(m.data + at, root.data, 32);
	at += 32;
	memcpy(m.data + at, signing_pub.data, signing_pub.count);
	at += signing_pub.count;
	memcpy(m.data + at, recovery_pub.data, recovery_pub.count);
	return m;
}

to32 :: (b: []u8) -> [32]u8 {
	out: [32]u8;
	assert(b.count == 32);
	memcpy(out.data, b.data, 32);
	return out;
}

// cert_verify reads an untrusted certificate: its exact length, then (for a rotated one) every signature. It
// returns the root the certificate speaks for and the signing key it vouches for; it can't tell whether that
// root is the one the caller expects, so the caller compares.
cert_verify :: (cert: []u8) -> Cert_Info, bool {
	info: Cert_Info;
	if cert.count < 1 return .{}, false;
	if cert[0] == CERT_NATIVE {
		if cert.count != CERT_NATIVE_BYTES return .{}, false;
		memcpy(info.signing_pub.data, cert.data + 1, crypto.BLINCS_PUBLIC_BYTES);
		info.recovery_leaf = to32(array_view(cert, 1 + crypto.BLINCS_PUBLIC_BYTES, 32));
		policy_leaf := to32(array_view(cert, 1 + crypto.BLINCS_PUBLIC_BYTES + 32, 32));
		info.root = native_root(info.signing_pub, info.recovery_leaf, policy_leaf);
		return info, true;
	}
	if cert[0] != CERT_ROTATED || cert.count != CERT_ROTATED_BYTES return .{}, false;
	at := 1;
	take :: (n: int) -> []u8 #expand { v := array_view(`cert, `at, n); `at += n; return v; }
	v1_recovery := take(32);
	sibling := to32(take(32));
	pair := to32(take(32));
	signing_pub := take(crypto.BLINCS_PUBLIC_BYTES);
	recovery_pub := take(crypto.BLINCS_PUBLIC_BYTES);
	slh := take(crypto.SLHDSA_SIGNATURE_BYTES);
	signing_sig := take(crypto.BLINCS_SIGNATURE_BYTES);
	recovery_sig := take(crypto.BLINCS_SIGNATURE_BYTES);
	zero: [32]u8;
	if !crypto.constant_time_equal(sibling, keys.leaf_hash(.Policy, zero)) return .{}, false;
	// keys.verify_proof's walk for the Recovery leaf, run forward: the leaf sits left of the policy leaf, and the pair is the right sibling.
	root := keys.node_hash(pair, keys.node_hash(keys.leaf_hash(.Recovery, to32(v1_recovery)), sibling));
	m := rotate_message(root, signing_pub, recovery_pub);
	if !crypto.slhdsa_verify(v1_recovery, ROTATE_CONTEXT, m, slh) return .{}, false;
	if !crypto.blincs_verify(signing_pub, m, signing_sig) || !crypto.blincs_verify(recovery_pub, m, recovery_sig) return .{}, false;
	info.root = root;
	memcpy(info.signing_pub.data, signing_pub.data, crypto.BLINCS_PUBLIC_BYTES);
	info.recovery_leaf = identity_leaf(.Recovery, recovery_pub);
	info.rotated = true;
	return info, true;
}

// rotated_parts reads a rotated certificate's new keys and their possession signatures, which the authority log's
// Move2 entry carries too. It doesn't verify anything: cert_verify does.
rotated_parts :: (cert: []u8) -> signing_pub: []u8, recovery_pub: []u8, signing_sig: []u8, recovery_sig: []u8, ok: bool {
	if cert.count != CERT_ROTATED_BYTES || cert[0] != CERT_ROTATED return .[], .[], .[], .[], false;
	at := 1 + 32 + 64;
	k := crypto.BLINCS_PUBLIC_BYTES;
	s := crypto.BLINCS_SIGNATURE_BYTES;
	return array_view(cert, at, k), array_view(cert, at + k, k), array_view(cert, at + 2 * k + crypto.SLHDSA_SIGNATURE_BYTES, s), array_view(cert, at + 2 * k + crypto.SLHDSA_SIGNATURE_BYTES + s, s), true;
}

// A Keys2 is one identity's suite v2 key material. A native identity has only this; a rotated one keeps its
// suite v1 Keypair beside it, under the same root.
Keys2 :: struct {
	root: [32]u8;
	rotated: bool;
	has_recovery: bool; // False once the recovery key is exported and removed.
	signing: [crypto.BLINCS_PRIVATE_BYTES]u8;
	signing_pub: [crypto.BLINCS_PUBLIC_BYTES]u8;
	recovery: [crypto.BLINCS_PRIVATE_BYTES]u8;
	recovery_pub: [crypto.BLINCS_PUBLIC_BYTES]u8;
	cert: []u8;  // In context.allocator.
	cache: []u8; // The signing key's tree (BLINCS_CACHE_BYTES), empty until identity_open fills it.
}

free_keys2 :: (k: *Keys2) {
	array_free(k.cert);
	crypto.zero(k.cache);
	array_free(k.cache);
	crypto.zero(k);
}

// identity_generate makes a native suite v2 identity. It generates two BLINCS keys, several seconds each on this
// laptop: run it off the UI thread. The signing key's tree is kept, as identity_open would.
identity_generate :: () -> Keys2 {
	k: Keys2;
	k.cache = NewArray(crypto.BLINCS_CACHE_BYTES, u8, false);
	k.signing, k.signing_pub = crypto.blincs_generate(k.cache);
	k.recovery, k.recovery_pub = crypto.blincs_generate();
	k.has_recovery = true;
	zero: [32]u8;
	recovery_leaf := identity_leaf(.Recovery, k.recovery_pub);
	policy_leaf := identity_leaf(.Policy, zero);
	k.root = native_root(k.signing_pub, recovery_leaf, policy_leaf);
	cert := NewArray(CERT_NATIVE_BYTES, u8, false);
	cert[0] = CERT_NATIVE;
	memcpy(cert.data + 1, k.signing_pub.data, crypto.BLINCS_PUBLIC_BYTES);
	memcpy(cert.data + 1 + crypto.BLINCS_PUBLIC_BYTES, recovery_leaf.data, 32);
	memcpy(cert.data + 1 + crypto.BLINCS_PUBLIC_BYTES + 32, policy_leaf.data, 32);
	k.cert = cert;
	return k;
}

// identity_rotate moves a suite v1 identity to BLINCS keys under its root (16.2). It needs the SLH-DSA recovery
// key (a v1 identity whose recovery key was exported must bring it back first) and the v1 policy. It makes two
// BLINCS keys and signs three times, so it takes tens of seconds: run it off the UI thread. v1 is not changed,
// and none of its keys is deleted. The error is a plain sentence.
//
// An identity whose everyday or exchange key was rotated in Settings > Keys (v1.rotated) no longer has keys that make
// its root, so it passes original, the four public keys its authority log's genesis entry holds. Moving still needs the
// recovery key to be the root's own: one rotated away can't prove the root yet.
identity_rotate :: (v1: keys.Keypair, original: *[4][32]u8 = null) -> Keys2, string {
	if !v1.has_recovery return .{}, "This identity's recovery key is stored elsewhere: bring it back to move to the new keys.";
	zero: [32]u8;
	if !crypto.constant_time_equal(v1.policy, zero) return .{}, "This identity's policy was tightened: it can't move to the new keys yet.";
	proven := v1;
	if v1.rotated {
		if !original || !crypto.constant_time_equal(original.*[keys.Leaf.Recovery], v1.recovery_pub) || !crypto.constant_time_equal(original.*[keys.Leaf.Policy], zero)
			return .{}, "This identity's recovery key was changed before: it can't move to the new keys yet.";
		proven.signing_pub, proven.exchange_pub = original.*[keys.Leaf.Signing], original.*[keys.Leaf.Exchange];
		proven.recovery_pub, proven.policy = original.*[keys.Leaf.Recovery], original.*[keys.Leaf.Policy];
	}
	k: Keys2;
	k.rotated = true;
	k.has_recovery = true;
	k.root = v1.root;
	k.cache = NewArray(crypto.BLINCS_CACHE_BYTES, u8, false);
	k.signing, k.signing_pub = crypto.blincs_generate(k.cache);
	recovery_cache := NewArray(crypto.BLINCS_CACHE_BYTES, u8, false);
	defer array_free(recovery_cache);
	k.recovery, k.recovery_pub = crypto.blincs_generate(recovery_cache);
	m := rotate_message(v1.root, k.signing_pub, k.recovery_pub);
	slh := crypto.slhdsa_sign(v1.recovery, ROTATE_CONTEXT, m);
	defer array_free(slh);
	signing_sig, ok1 := crypto.blincs_sign(k.signing, k.signing_pub, m, k.cache);
	recovery_sig, ok2 := crypto.blincs_sign(k.recovery, k.recovery_pub, m, recovery_cache);
	if !slh.count || !ok1 || !ok2 { free_keys2(*k); return .{}, "Signing the move failed."; }
	p := keys.proof(proven, .Recovery);
	cert := NewArray(CERT_ROTATED_BYTES, u8, false);
	at := 0;
	put :: (b: []u8) #expand { memcpy(`cert.data + `at, b.data, b.count); `at += b.count; }
	cert[0] = CERT_ROTATED;
	at = 1;
	put(v1.recovery_pub);
	put(p[0]);
	put(p[1]);
	put(k.signing_pub);
	put(k.recovery_pub);
	put(slh);
	put(signing_sig);
	put(recovery_sig);
	assert(at == CERT_ROTATED_BYTES);
	k.cert = cert;
	info, ok := cert_verify(cert);
	if !ok || !crypto.constant_time_equal(info.root, v1.root) { free_keys2(*k); return .{}, "The move didn't verify."; }
	return k, "";
}

// identity_open fills k.cache from the signing key and checks that the key makes signing_pub: key generation's
// cost again, a few seconds, so do it in the background at startup. Signing before it is done is a mistake.
identity_open :: (k: *Keys2) -> bool {
	if k.cache.count != crypto.BLINCS_CACHE_BYTES {
		array_free(k.cache);
		k.cache = NewArray(crypto.BLINCS_CACHE_BYTES, u8, false);
	}
	pub := crypto.blincs_public(k.signing, k.cache);
	return crypto.constant_time_equal(pub, k.signing_pub);
}

// The file format, v1: "fcs2key1", flags (bit 0: recovery private key present, bit 1: rotated), root[32], the
// signing and recovery seeds (64 each; the recovery one zeros when absent), the recovery public key (48), the
// certificate (u32 length, then it), and BLAKE3 of everything before. Stored as <dir>/<root>.key2 and a copy in
// <dir>/copy/, wrapped to this OS user as suite v1's key files are (keys.wrap_secret).
KEYS2_MAGIC :: "fcs2key1";

identity_encode :: (k: Keys2) -> []u8 {
	n := 8 + 1 + 32 + 64 + 64 + crypto.BLINCS_PUBLIC_BYTES + 4 + k.cert.count + 32;
	out := NewArray(n, u8, false);
	p := out.data;
	put :: (src: *void, count: int) #expand { memcpy(`p, src, count); `p += count; }
	put(KEYS2_MAGIC.data, 8);
	p[0] = xx ((ifx k.has_recovery then 1 else 0) | (ifx k.rotated then 2 else 0));
	p += 1;
	put(k.root.data, 32);
	put(k.signing.data, 64);
	put(k.recovery.data, 64);
	put(k.recovery_pub.data, crypto.BLINCS_PUBLIC_BYTES);
	for 0..3 { p[0] = xx ((k.cert.count >> (8 * it)) & 0xFF); p += 1; }
	put(k.cert.data, k.cert.count);
	h := crypto.blake3(.{p - out.data, out.data});
	put(h.data, 32);
	return out;
}

// identity_decode checks the hash, the certificate and that it makes the stored root. It doesn't derive the
// signing key's public half (that is identity_open's few seconds), so a decoded key isn't ready to sign yet.
identity_decode :: (b: []u8) -> Keys2, bool {
	k: Keys2;
	FIXED :: 8 + 1 + 32 + 64 + 64 + crypto.BLINCS_PUBLIC_BYTES + 4;
	if b.count < FIXED + 32 || to_string(b.data, 8) != KEYS2_MAGIC return .{}, false;
	if !crypto.constant_time_equal(crypto.blake3(.{b.count - 32, b.data}), array_view(b, b.count - 32, 32)) return .{}, false;
	p := b.data + 8;
	k.has_recovery = (p[0] & 1) != 0;
	k.rotated = (p[0] & 2) != 0;
	p += 1;
	take :: (dst: *void, count: int) #expand { memcpy(dst, `p, count); `p += count; }
	take(k.root.data, 32);
	take(k.signing.data, 64);
	take(k.recovery.data, 64);
	take(k.recovery_pub.data, crypto.BLINCS_PUBLIC_BYTES);
	n := 0;
	for 0..3 n |= (cast(int) p[it]) << (8 * it);
	p += 4;
	if n < 0 || n > MAX_CERT_BYTES || b.count != FIXED + n + 32 return .{}, false;
	cert := array_view(b, FIXED, n);
	info, ok := cert_verify(cert);
	if !ok || !crypto.constant_time_equal(info.root, k.root) || info.rotated != k.rotated return .{}, false;
	if k.has_recovery && !crypto.constant_time_equal(identity_leaf(.Recovery, k.recovery_pub), info.recovery_leaf) return .{}, false;
	k.signing_pub = info.signing_pub;
	k.cert = array_copy(cert);
	return k, true;
}

// identity_save writes both copies, each durably (keys.write_durable). dir is the keys folder.
identity_save :: (dir: string, k: Keys2) -> bool {
	plain := identity_encode(k);
	defer { crypto.zero(plain); array_free(plain); }
	data, wrapped := keys.wrap_secret(plain);
	defer if data.data != plain.data { crypto.zero(data); array_free(data); }
	if !wrapped return false;
	name := tprint("%.key2", keys.root_hex(k.root));
	ok := true;
	for sub: string.["", "/copy"] {
		d := tprint("%1%2", dir, sub);
		make_directory_if_it_does_not_exist(d, recursive = true);
		ok &&= keys.write_durable(tprint("%/%", d, name), data);
	}
	return ok;
}

// identity_load reads root's suite v2 keys from either copy. found is false when neither file exists; a file
// that exists but won't open is a problem (a sentence), never a reason to make new keys.
identity_load :: (dir: string, root: [32]u8) -> k: Keys2, found: bool, problem: string {
	name := tprint("%.key2", keys.root_hex(root));
	found := false;
	for path: string.[tprint("%/%", dir, name), tprint("%/copy/%", dir, name)] {
		if !file_exists(path) continue;
		found = true;
		data, ok := read_entire_file(path, log_errors = false);
		if !ok continue;
		defer { crypto.zero(cast([]u8) data); free(data); }
		plain, uok := keys.unwrap_secret(cast([]u8) data);
		if !uok continue;
		defer if plain.data != data.data { crypto.zero(plain); array_free(plain); }
		k, kok := identity_decode(plain);
		if kok && crypto.constant_time_equal(k.root, root) return k, true, "";
		free_keys2(*k);
	}
	if found return .{}, true, "The suite v2 key file can't be opened: it is damaged, or this computer user can't unlock it.";
	return .{}, false, "";
}
