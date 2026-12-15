// Suite v2 primitives check: jai build.jai - run src/tests/suite2.jai, then build/suite2.exe.
// Known answers for BLINCS (vendor/blincs/blincs_v2_kat.json) and HQC-256 (vendor/hqc/kats/hqc5_kat.txt), then the
// prekey set and the combiner, and the time of every operation. Reads only vendor/; writes nothing.
#import "Basic";
#import "File";
#import "String";
crypto :: #import "crypto";
suite2 :: #import "suite2";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32"; // BoringSSL's socket BIOs come in with the AEADs.
}

failed := 0;
check :: (ok: bool, what: string, loc := #caller_location) {
	if !ok { print("FAIL: % (line %)\n", what, loc.line_number); failed += 1; }
}

hex_value :: (c: u8) -> int {
	if c >= #char "0" && c <= #char "9" return c - #char "0";
	if c >= #char "a" && c <= #char "f" return c - #char "a" + 10;
	if c >= #char "A" && c <= #char "F" return c - #char "A" + 10;
	return -1;
}
from_hex :: (s: string) -> []u8 {
	out := NewArray(s.count / 2, u8, false);
	for 0..out.count - 1 out[it] = xx (hex_value(s[2 * it]) * 16 + hex_value(s[2 * it + 1]));
	return out;
}
// The quoted or bare value after the first `key` at or after pos in a JSON or "key = value" text; moves pos past it.
value_after :: (text: string, key: string, pos: *s64) -> string {
	i := find_index_from_left(text, key, pos.*);
	if i < 0 return "";
	start := i + key.count;
	end := start;
	while end < text.count && text[end] != #char "\"" && text[end] != #char "\n" && text[end] != #char "\r" && text[end] != #char "," end += 1;
	pos.* = end;
	return slice(text, start, end - start);
}
same :: (a: []u8, b: []u8) -> bool { return crypto.constant_time_equal(a, b); }
ms :: (t0: Apollo_Time) -> float64 { return to_float64_seconds(current_time_monotonic() - t0) * 1000; }

test_blincs :: () {
	text, ok := read_entire_file("vendor/blincs/blincs_v2_kat.json");
	check(ok, "read the BLINCS known answers");
	pos: s64;
	seed := from_hex(value_after(text, "\"keypair_seed\": \"", *pos));
	pk := from_hex(value_after(text, "\"pk\": \"", *pos));
	check(seed.count == 64 && pk.count == 48, "KAT sizes");
	priv: [crypto.BLINCS_PRIVATE_BYTES]u8;
	memcpy(priv.data, seed.data, 64);

	cache := NewArray(crypto.BLINCS_CACHE_BYTES, u8, false);
	t0 := current_time_monotonic();
	got := crypto.blincs_public(priv, cache);
	print("blincs keygen: % ms\n", ms(t0));
	check(same(got, pk), "public key from the KAT seed");

	for v: 0..2 {
		msg := from_hex(value_after(text, "\"msg_hex\": \"", *pos));
		opt_rand := from_hex(value_after(text, "\"opt_rand\": \"", *pos));
		want := from_hex(value_after(text, "\"sig_hex\": \"", *pos));
		check(want.count == crypto.BLINCS_SIGNATURE_BYTES && opt_rand.count == 32, tprint("vector % sizes", v));
		r: [32]u8;
		memcpy(r.data, opt_rand.data, 32);
		t0 = current_time_monotonic();
		sig, sok := crypto.blincs_sign_with(priv, pk, r, msg, cache);
		if v == 0 print("blincs sign with the tree cached: % ms\n", ms(t0));
		check(sok && same(sig, want), tprint("vector % signature matches", v));
		check(crypto.blincs_verify(pk, msg, want), tprint("vector % verifies", v));
		if v == 1 {
			t0 = current_time_monotonic();
			sig2, ok2 := crypto.blincs_sign_with(priv, pk, r, msg);
			print("blincs sign, tree rebuilt: % ms\n", ms(t0));
			check(ok2 && same(sig2, want), "signing without a cache gives the same signature");
		}
		// Every kind of damage is refused.
		bad := array_copy(want);
		for at: int.[0, 31, 32, 3000, 3104, 4200, 5300, 6431, 6432, 6655] {
			bad[at] ^= 0x40;
			check(!crypto.blincs_verify(pk, msg, bad), tprint("vector % flipped byte % refused", v, at));
			bad[at] ^= 0x40;
		}
		other: [..]u8;
		array_add(*other, ..msg);
		array_add(*other, 0);
		check(!crypto.blincs_verify(pk, other, want), "another message refused");
		check(!crypto.blincs_verify(pk, msg, array_view(want, 0, want.count - 1)), "short signature refused");
		check(!crypto.blincs_verify(pk, msg, array_view(want, 1, want.count - 1)), "shifted signature refused");
		wrong_key := array_copy(pk);
		wrong_key[40] ^= 1;
		check(!crypto.blincs_verify(wrong_key, msg, want), "another key refused");
	}

	// Signing must survive a generator that repeats: the same randomness for two messages still gives two valid
	// signatures with different salts (the first 32 bytes), and the same message and randomness the same one.
	r: [32]u8;
	a := cast([]u8) "first";
	b := cast([]u8) "second";
	sa, oka := crypto.blincs_sign_with(priv, pk, r, a, cache);
	sb, okb := crypto.blincs_sign_with(priv, pk, r, b, cache);
	check(oka && okb && crypto.blincs_verify(pk, a, sa) && crypto.blincs_verify(pk, b, sb), "repeated randomness still verifies");
	check(!same(array_view(sa, 0, 32), array_view(sb, 0, 32)), "the salt depends on the message");
	sa2, _ := crypto.blincs_sign_with(priv, pk, r, a, cache);
	check(same(sa, sa2), "same message and randomness repeat the signature");
	fresh1, _ := crypto.blincs_sign(priv, pk, a, cache);
	fresh2, _ := crypto.blincs_sign(priv, pk, a, cache);
	check(!same(fresh1, fresh2) && crypto.blincs_verify(pk, a, fresh1), "fresh randomness changes the signature");
	_, bad_ok := crypto.blincs_sign_with(priv, wrong_pk(pk), r, a, cache);
	check(!bad_ok, "a key that isn't this seed's is refused");
	wrong_cache := array_copy(cache);
	wrong_cache[16] ^= 1; // Node 1, the root.
	_, cache_ok := crypto.blincs_sign_with(priv, pk, r, a, wrong_cache);
	check(!cache_ok, "a cache with the wrong root is refused");

	t0 = current_time_monotonic();
	N :: 2000;
	for 1..N crypto.blincs_verify(pk, a, sa);
	print("blincs verify: % us\n", ms(t0) * 1000 / N);
}
wrong_pk :: (pk: []u8) -> []u8 { p := array_copy(pk); p[0] ^= 1; return p; }

test_hqc :: () {
	text, ok := read_entire_file("vendor/hqc/kats/hqc5_kat.txt");
	check(ok, "read the HQC known answers");
	pos: s64;
	entries := 0;
	while true {
		i := find_index_from_left(text, "count = ", pos);
		j := find_index_from_left(text, "\nintermediate", pos);
		if i < 0 || (j >= 0 && j < i) break;
		pos = i;
		value_after(text, "count = ", *pos);
		value_after(text, "seed = ", *pos);
		pk := from_hex(value_after(text, "pk = ", *pos));
		sk := from_hex(value_after(text, "sk = ", *pos));
		ct := from_hex(value_after(text, "ct = ", *pos));
		ss := from_hex(value_after(text, "ss = ", *pos));
		check(pk.count == crypto.HQC256_PUBLIC_BYTES && sk.count == 32 && ct.count == crypto.HQC256_CIPHERTEXT_BYTES && ss.count == 32, "HQC KAT sizes");
		priv: [crypto.HQC256_PRIVATE_BYTES]u8;
		memcpy(priv.data, sk.data, 32);
		check(same(crypto.hqc256_public(priv), pk), tprint("entry % public key from the seed", entries));
		got, dok := crypto.hqc256_decap(priv, ct);
		check(dok && same(got, ss), tprint("entry % decapsulates the official ciphertext", entries));
		entries += 1;
	}
	check(entries == 3, "three HQC entries read");

	pos = find_index_from_left(text, "\nintermediate", 0);
	seed := from_hex(value_after(text, "seed_dk = ", *pos));
	m := from_hex(value_after(text, "m = ", *pos));
	salt := from_hex(value_after(text, "salt = ", *pos));
	ek := from_hex(value_after(text, "ek = ", *pos));
	ct := from_hex(value_after(text, "ct = ", *pos));
	ss := from_hex(value_after(text, "ss = ", *pos));
	priv: [crypto.HQC256_PRIVATE_BYTES]u8;
	memcpy(priv.data, seed.data, 32);
	// seed_dk in intermediates_values is an internal seed, not the 32-byte decapsulation key, so only the encapsulation
	// from m and salt is checked here.
	gct, gss, eok := crypto.hqc256_encap_with(ek, m, salt);
	check(eok && same(gct, ct) && same(gss, ss), "intermediate vector: encapsulation");

	// Round trips, a forged ciphertext, and sizes.
	t0 := current_time_monotonic();
	rpriv, rpub := crypto.hqc256_generate();
	print("hqc256 keygen: % ms\n", ms(t0));
	t0 = current_time_monotonic();
	rct, rss, rok := crypto.hqc256_encap(rpub);
	print("hqc256 encaps: % ms\n", ms(t0));
	t0 = current_time_monotonic();
	rdss, dok2 := crypto.hqc256_decap(rpriv, rct);
	print("hqc256 decaps: % ms\n", ms(t0));
	check(rok && dok2 && same(rss, rdss), "HQC round trip");
	forged := rct;
	forged[100] ^= 1;
	fss, fok := crypto.hqc256_decap(rpriv, forged);
	check(fok && !same(fss, rss), "a forged HQC ciphertext decapsulates to another secret");
	_, shortok := crypto.hqc256_decap(rpriv, array_view(rct, 0, rct.count - 1));
	check(!shortok, "short HQC ciphertext refused");
	_, _, sok := crypto.hqc256_encap(array_view(rpub, 0, rpub.count - 1));
	check(!sok, "short HQC public key refused");
	print("sizes: hqc public % ciphertext %, blincs public % private % signature %\n", crypto.HQC256_PUBLIC_BYTES, crypto.HQC256_CIPHERTEXT_BYTES,
	      crypto.BLINCS_PUBLIC_BYTES, crypto.BLINCS_PRIVATE_BYTES, crypto.BLINCS_SIGNATURE_BYTES);
}

test_hash :: () {
	abc := crypto.sha512(cast([]u8) "abc");
	check(same(abc, from_hex("ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")), "SHA-512 of abc");
	secrets: suite2.Secrets;
	for 0..31 { secrets.x25519[it] = xx it; secrets.mlkem[it] = xx (32 + it); secrets.hqc[it] = xx (64 + it); }
	// Computed independently with Python's hmac and hashlib.
	want := from_hex("412a04cb32bd762b4eff96ddac19a7b552593fd09d4edc38dbf50a7b28679ad87417da5d1103ee4f89f448b2cbdb1dd8aaac8b0b18b1f08b2439dbdbf71960c0");
	sk := suite2.session_key(*secrets, cast([]u8) "transcript");
	check(same(sk, want), "session key matches the independent computation");
	check(secrets.x25519[1] == 0 && secrets.hqc[31] == 0, "the secrets are wiped after combining");
}

test_mlkem :: () {
	t0 := current_time_monotonic();
	seed, pub := crypto.mlkem1024_generate();
	print("mlkem1024 keygen: % ms\n", ms(t0));
	t0 = current_time_monotonic();
	ct, ss, ok := crypto.mlkem1024_encap(pub);
	print("mlkem1024 encaps: % ms\n", ms(t0));
	t0 = current_time_monotonic();
	dss, dok := crypto.mlkem1024_decap(seed, ct);
	print("mlkem1024 decaps: % ms\n", ms(t0));
	check(ok && dok && same(ss, dss) && crypto.mlkem1024_valid_public(pub), "ML-KEM-1024 round trip");
	bad := pub;
	bad[0] = 0xFF; bad[1] = 0xFF; bad[2] = 0xFF; // Two coefficients of 4095, above q = 3329.
	check(!crypto.mlkem1024_valid_public(bad), "an unreduced ML-KEM-1024 key is refused");
	_, _, bok := crypto.mlkem1024_encap(bad);
	check(!bok, "encapsulating to it is refused");
}

test_prekeys :: () {
	root: [32]u8;
	for 0..31 root[it] = xx (it + 1);
	t0 := current_time_monotonic();
	cache := NewArray(crypto.BLINCS_CACHE_BYTES, u8, false);
	bpriv, bpub := crypto.blincs_generate(cache);
	print("blincs generate with cache: % ms\n", ms(t0));
	NOW :: 1_800_000_000;
	set, priv := suite2.prekey_set_generate(root, 77, NOW + 1000);
	t0 = current_time_monotonic();
	signed, ok := suite2.prekey_set_sign(*set, bpriv, bpub, cache);
	print("prekey set sign: % ms\n", ms(t0));
	check(ok && signed.count == suite2.SIGNED_PREKEY_SET_BYTES, "signed set size");
	print("signed prekey set: % bytes (body %)\n", signed.count, suite2.PREKEY_SET_BYTES);

	t0 = current_time_monotonic();
	got, vok := suite2.prekey_set_verify(signed, bpub, NOW);
	print("prekey set verify: % ms\n", ms(t0));
	check(vok && got.set_id == 77 && got.expires == NOW + 1000 && same(got.owner_root, root) && same(got.hqc, set.hqc) && same(got.mlkem, set.mlkem) && same(got.x25519, set.x25519), "verify returns the set");
	_, e1 := suite2.prekey_set_verify(signed, bpub, NOW + 1000);
	_, e2 := suite2.prekey_set_verify(signed, bpub, NOW + 1001);
	check(e1 && !e2, "good through its expiry second, refused after");
	other_priv, other_pub := crypto.blincs_generate();
	_, wk := suite2.prekey_set_verify(signed, other_pub, NOW);
	check(!wk, "another signer's key refused");

	// Every field is covered by the signature, and the parser refuses what it can see without it.
	for at: int.[0, 1, 32, 33, 40, 41, 48, 49, 80, 81, 1000, 1648, 1649, 5000, 8885, 8886, 8887, 12000, 15541] {
		bad := array_copy(signed);
		bad[at] ^= 0x01;
		_, bok := suite2.prekey_set_verify(bad, bpub, NOW);
		check(!bok, tprint("flipped byte % refused", at));
	}
	_, pk1 := suite2.prekey_set_parse(array_view(signed, 0, signed.count - 1));
	extra: [..]u8;
	array_add(*extra, ..signed);
	array_add(*extra, 0);
	_, pk2 := suite2.prekey_set_parse(extra);
	_, pk3 := suite2.prekey_set_parse(.[]);
	check(!pk1 && !pk2 && !pk3, "wrong lengths refused");
	neg := array_copy(signed);
	neg[48] = 0xFF; // Expiry's top byte, so its sign bit is set.
	_, pk4 := suite2.prekey_set_parse(neg);
	check(!pk4, "a negative expiry refused");
	zero_x := array_copy(signed);
	for 0..31 zero_x[1 + 32 + 16 + it] = 0;
	_, pk5 := suite2.prekey_set_parse(zero_x);
	check(!pk5, "an all-zero X25519 key refused");
	bad_kem := array_copy(signed);
	bad_kem[1 + 32 + 16 + 32] = 0xFF; bad_kem[1 + 32 + 16 + 33] = 0xFF; bad_kem[1 + 32 + 16 + 34] = 0xFF;
	_, pk6 := suite2.prekey_set_parse(bad_kem);
	check(!pk6, "an unreduced ML-KEM key refused");

	// The exchange: both sides reach the same key; a forged share or transcript does not.
	t0 = current_time_monotonic();
	shares, a_secrets, sok := suite2.exchange_start(*got);
	print("exchange start (X25519 + ML-KEM-1024 + HQC-256 encaps): % ms\n", ms(t0));
	t0 = current_time_monotonic();
	b_secrets, fok := suite2.exchange_finish(*priv, *shares);
	print("exchange finish (three decaps): % ms\n", ms(t0));
	check(sok && fok, "exchange runs");
	print("shares: % bytes\n", suite2.SHARES_BYTES);
	transcript: [..]u8;
	suite2.transcript_field(*transcript, cast([]u8) "alice");
	suite2.transcript_field(*transcript, signed);
	b_check := b_secrets;
	a_key := suite2.session_key(*a_secrets, transcript);
	b_key := suite2.session_key(*b_secrets, transcript);
	check(same(a_key, b_key), "both sides derive the same session key");
	other := array_copy(transcript);
	other[5] ^= 1;
	k2 := suite2.session_key(*b_check, other);
	check(!same(k2, a_key), "another transcript gives another key");
	for which: 0..2 {
		forged := shares;
		if which == 0 forged.x25519[3] ^= 1;
		if which == 1 forged.mlkem[200] ^= 1;
		if which == 2 forged.hqc[9000] ^= 1;
		fsec, fok2 := suite2.exchange_finish(*priv, *forged);
		if fok2 {
			fk := suite2.session_key(*fsec, transcript);
			check(!same(fk, a_key), tprint("forged share % gives another key", which));
		}
	}
	low := shares;
	for 0..31 low.x25519[it] = 0;
	_, lok := suite2.exchange_finish(*priv, *low);
	check(!lok, "an all-zero X25519 share refused");
	bad_set := got;
	for 0..31 bad_set.x25519[it] = 0;
	_, _, bsok := suite2.exchange_start(*bad_set);
	check(!bsok, "starting against an all-zero X25519 key refused");
}

main :: () {
	test_hash();
	test_mlkem();
	test_hqc();
	test_blincs();
	test_prekeys();
	print("suite2: % failed\n", failed);
	exit(xx ifx failed then 1 else 0);
}
