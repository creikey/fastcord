// Authority log check (Federation 1): jai build.jai - run src/tests/authority.jai, then build/authority.exe.
#import "Basic";
#import "Random";
#import "File";
#import "File_Utilities";
authority :: #import "authority";
crypto :: #import "crypto";
keys :: #import "keys";
suite2 :: #import "suite2";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32";
}

failed := 0;
check :: (ok: bool, what: string) {
	if !ok { print("FAIL: %\n", what); failed += 1; }
}

DAY :: 24 * 3600 * 1000;

FIXTURE_DIR :: "tests/data/authority/v1";
FIXTURE_NOW :: 1_800_000_000_000; // Unix ms: the fixture's clock, so it never expires.

main :: () {
	args := get_command_line_arguments();
	if args.count > 1 && args[1] == "make-fixture" { make_fixture(); return; }
	now := to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970);
	later := now + 30 * DAY;
	k := keys.generate("Server");
	log, ok := authority.create(k, later);
	check(ok && log.view.checkpoint.sequence == 1 && log.view.checkpoint.signer == .Recovery, "genesis, signed by the recovery key");

	authority.add(*log, authority.address_entry(4, "203.0.113.7:4433"));
	authority.add(*log, authority.address_entry(6, "[2001:db8::7]:4433"));
	cert: [32]u8;
	cert[0] = 0xCE;
	authority.add(*log, authority.certificate_entry(cert));
	check(authority.sign(*log, k.signing, .Signing, later), "a batch signed by the everyday key");
	authority.add(*log, authority.rotate_entry(.Exchange, k.recovery_pub));
	check(!authority.sign(*log, k.signing, .Signing, later) && log.entries.count == 4, "the everyday key can't sign a rotation, which is dropped");
	authority.add(*log, authority.address_entry(5, "x"));
	check(!authority.sign(*log, k.signing, .Signing, later), "a malformed entry isn't signed");
	authority.add(*log, authority.address_entry(4, "203.0.113.8:4433"));
	check(authority.sign(*log, k.signing, .Signing, later) && log.view.checkpoint.sequence == 3, "a third checkpoint");

	// A follower takes the whole history, and its state is the log's.
	f := authority.follow(k.root);
	r := authority.accept(*f, authority.update(*log, 0), now);
	check(r == .Ok && f.current.checkpoint.sequence == 3 && authority.address(*f.current.state, 4) == "203.0.113.8:4433" && authority.address(*f.current.state, 6) == "[2001:db8::7]:4433", tprint("a follower takes the history (%)", r));
	check(authority.accept(*f, authority.update(*log, 0), now) == .Ok && f.current.checkpoint.sequence == 3, "the same history again changes nothing");
	other := authority.follow(keys.generate("Other").root);
	check(authority.accept(*other, authority.update(*log, 0), now) == .Not_Extending, "a history under another root is refused");

	// State proofs: a value, a wrong one, and an absence.
	root := f.current.checkpoint.state;
	p := authority.state_proof(*f.current.state, "address/4");
	check(authority.verify_state(root, "address/4", xx "203.0.113.8:4433", p), "an address proves");
	check(!authority.verify_state(root, "address/4", xx "203.0.113.7:4433", p), "an old address doesn't");
	check(!authority.verify_state(root, "address/6", xx "203.0.113.8:4433", p), "nor under another name");
	p = authority.state_proof(*f.current.state, "key/signing");
	check(authority.verify_state(root, "key/signing", k.signing_pub, p), "the signing key proves");
	p = authority.state_proof(*f.current.state, "delegation/x");
	check(authority.verify_state(root, "delegation/x", .[], p) && !authority.verify_state(root, "delegation/x", xx "y", p), "an absent name proves absent");

	// A rollback: an older checkpoint offered as the latest.
	old := authority.follow(k.root);
	check(authority.accept(*old, authority.update(*log, 0), now) == .Ok, "second follower");
	two := copy_update(log, 1, 1);
	check(authority.accept(*old, two, now) == .Not_Extending && old.current.checkpoint.sequence == 3, "a rollback is refused");

	// A fork: the same key signs two histories at sequence 4. Whoever saw one refuses the other.
	fork_a, ok_a := authority.load(k.root, authority.update(*log, 0));
	fork_b, ok_b := authority.load(k.root, authority.update(*log, 0));
	check(ok_a && ok_b, "a log loads from its own update");
	authority.add(*fork_a, authority.address_entry(4, "198.51.100.1:4433"));
	authority.add(*fork_b, authority.address_entry(4, "198.51.100.2:4433"));
	check(authority.sign(*fork_a, k.signing, .Signing, later) && authority.sign(*fork_b, k.signing, .Signing, later), "two forks signed");
	check(authority.accept(*f, authority.update(*fork_a, 3), now) == .Ok, "one fork accepted");
	check(authority.accept(*f, authority.update(*fork_b, 3), now) == .Not_Extending && authority.address(*f.current.state, 4) == "198.51.100.1:4433", "the other refused");

	// A stolen everyday key: the thief's checkpoint is accepted (nothing can tell yet), then the recovery key
	// rotates the signing key on a history from before it, which replaces the thief's for everyone.
	thief, _ := authority.load(k.root, authority.update(*log, 0));
	authority.add(*thief, authority.address_entry(4, "192.0.2.66:4433"));
	check(authority.sign(*thief, k.signing, .Signing, later), "the thief signs");
	victim := authority.follow(k.root);
	check(authority.accept(*victim, authority.update(*thief, 0), now) == .Ok && authority.address(*victim.current.state, 4) == "192.0.2.66:4433", "the thief's history is taken");
	new_signing, new_signing_pub := crypto.slhdsa_generate();
	authority.add(*log, authority.rotate_entry(.Signing, new_signing_pub));
	check(authority.sign(*log, k.recovery, .Recovery, later), "the recovery key rotates the signing key");
	r = authority.accept(*victim, authority.update(*log, 1), now);
	check(r == .Overridden && authority.address(*victim.current.state, 4) == "203.0.113.8:4433" && same(victim.current.state.key[0], new_signing_pub), tprint("the recovery key's history replaces the thief's (%)", r));
	authority.add(*thief, authority.address_entry(4, "192.0.2.67:4433"));
	authority.sign(*thief, k.signing, .Signing, later);
	check(authority.accept(*victim, authority.update(*thief, 4), now) == .Not_Extending, "the thief's next checkpoint is refused");
	stolen, _ := authority.load(k.root, authority.update(*log, 0));
	authority.add(*stolen, authority.address_entry(4, "192.0.2.68:4433"));
	check(!authority.sign(*stolen, k.signing, .Signing, later), "the old signing key no longer signs");
	forged := forge(log, k.signing, authority.address_entry(4, "192.0.2.69:4433"), later);
	check(authority.accept(*victim, forged, now) == .Bad_Signature, "a checkpoint under the old signing key is refused");
	authority.add(*log, authority.address_entry(4, "203.0.113.9:4433"));
	check(authority.sign(*log, new_signing, .Signing, later) && authority.accept(*victim, authority.update(*log, 4), now) == .Ok, "the new signing key carries on");

	// The recovery key rotates itself; the old one can't sign again.
	new_recovery, new_recovery_pub := crypto.slhdsa_generate();
	authority.add(*log, authority.rotate_entry(.Recovery, new_recovery_pub));
	check(authority.sign(*log, k.recovery, .Recovery, later) && authority.accept(*victim, authority.update(*log, 5), now) == .Ok, "the recovery key rotates itself");
	authority.add(*log, authority.rotate_entry(.Signing, k.signing_pub));
	check(!authority.sign(*log, k.recovery, .Recovery, later), "the old recovery key signs nothing");
	authority.add(*log, authority.rotate_entry(.Policy, k.policy));
	check(!authority.sign(*log, new_recovery, .Recovery, later), "the policy leaf doesn't rotate");

	// Expiry, and tampering.
	expired := authority.follow(k.root);
	check(authority.accept(*expired, authority.update(*log, 0), later + 1) == .Expired && expired.current.checkpoint.sequence == log.view.checkpoint.sequence, "an expired history is taken, and said to be stale");
	u := authority.update(*log, 0);
	for i: 0..20 {
		t := array_copy(u,, temp);
		t[random_get() % cast(u64) t.count] ^= cast(u8) (1 + random_get() % 255);
		g := authority.follow(k.root);
		check(authority.accept(*g, t, now) != .Ok, tprint("a flipped byte is refused (%)", i));
	}
	for n: 0..u.count - 1 {
		if n % 97 != 0 continue;
		g := authority.follow(k.root);
		check(authority.accept(*g, array_view(u, 0, n), now) == .Malformed, tprint("a truncated update is refused (%)", n));
	}
	random_seed(5);
	for 1..2000 {
		junk := NewArray(cast(int) (random_get() % 300), u8,, temp);
		for * junk it.* = xx (random_get() & 0xFF);
		if junk.count >= 2 { junk[0] = 1; junk[1] = 0; }
		g := authority.follow(k.root);
		authority.accept(*g, junk, now);
		reset_temporary_storage();
	}

	old_formats();
	suite2_logs(now);
	owner_logs(now);
	persistence_and_rotation(now);
	policy(now);
	device_certs(now);
	device_state(now);

	if failed { print("authority: % failed\n", failed); exit(1); }
	print("authority: ok\n");
}

same :: (a: [32]u8, b: [32]u8) -> bool { return memcmp(a.data, b.data, 32) == 0; }

// An identity's log kept beside its key file survives a restart; Rotate through the Keypair changes the
// keys and the log together, and only with the recovery key.
persistence_and_rotation :: (now: s64) {
	later := now + 30 * DAY;
	dir := "build/authority_test";
	delete_directory(dir);
	k := keys.generate("Rot");
	check(keys.save(dir, k), "key saved");
	log, err := authority.open_log(dir, k, now);
	check(!err && log.view.checkpoint.sequence == 1, tprint("first open makes the log (%)", err));
	first_hash := log.view.hash;
	authority.free_log(*log);
	log, err = authority.open_log(dir, k, now);
	check(!err && log.view.checkpoint.sequence == 1 && same(log.view.hash, first_hash), "a restart loads the same log, not a new one");
	f := authority.follow(k.root);
	check(authority.accept(*f, authority.update(*log, 0), now) == .Ok, "a follower takes the stored log");

	// One damaged copy is repaired from the other.
	log_path := tprint("%/%.log", dir, keys.root_hex(k.root));
	write_entire_file(log_path, "garbage");
	authority.free_log(*log);
	log, err = authority.open_log(dir, k, now);
	check(!err && same(log.view.hash, first_hash), "a damaged main log is read from the copy");
	data, rok := read_entire_file(log_path);
	check(rok && data.count > 100, "and rewritten");

	// A log that expires soon is renewed with a new checkpoint.
	soon, _ := authority.open_log(dir, k, now + 380 * DAY);
	check(soon.view.checkpoint.sequence == 2 && soon.view.checkpoint.signer == .Signing && soon.view.checkpoint.size == 1, "a log near expiry is renewed");
	authority.free_log(*soon);
	authority.free_log(*log);
	log, err = authority.open_log(dir, k, now);

	before := k;
	check(authority.rotate(*k, *log, .Signing, later), "the signing key rotates");
	check(k.rotated && !same(k.signing_pub, before.signing_pub) && same(k.recovery_pub, before.recovery_pub) && same(k.root, before.root), "new signing key, same root");
	check(log.view.checkpoint.sequence == 3 && log.view.checkpoint.signer == .Recovery && same(log.view.state.key[0], k.signing_pub), "recorded in a recovery-signed checkpoint");
	check(authority.rotate(*k, *log, .Exchange, later), "the exchange key rotates");
	check(authority.rotate(*k, *log, .Recovery, later) && !same(k.recovery_pub, before.recovery_pub), "the recovery key rotates");
	check(keys.save(dir, k) && authority.save_log(dir, k.root, *log), "saved");
	authority.free_log(*log);

	// A restart: the key file reads back (it no longer makes the root by itself) and the log matches it.
	list := keys.load(dir);
	check(list.count == 1 && list[0].rotated && same(list[0].signing_pub, k.signing_pub), "a rotated key loads");
	log, err = authority.open_log(dir, list[0], now);
	check(!err && log.view.checkpoint.sequence >= 5, tprint("the rotated log loads (%)", err));
	f = authority.follow(k.root);
	check(authority.accept(*f, authority.update(*log, 0), now) == .Ok && same(f.current.state.key[2], k.recovery_pub), "a follower sees the rotations");
	_, err = authority.open_log(dir, before, now);
	check(err != "", "a log that doesn't match the keys is refused");

	// Without the recovery key nothing rotates; the log stays as it was.
	nr := list[0];
	nr.has_recovery = false;
	seq := log.view.checkpoint.sequence;
	check(!authority.rotate(*nr, *log, .Signing, later) && log.view.checkpoint.sequence == seq, "no recovery key, no rotation");
	check(!authority.rotate(*k, *log, .Policy, later), "the policy leaf isn't rotated that way");
	authority.free_log(*log);

	// A rotated identity's missing or damaged log is an error, never made again; an unrotated one is remade.
	write_entire_file(log_path, "garbage");
	write_entire_file(tprint("%/copy/%.log", dir, keys.root_hex(k.root)), "garbage");
	_, err = authority.open_log(dir, list[0], now);
	check(err != "", "a rotated identity's damaged log is an error");
	plain := keys.generate("Plain");
	remade, err2 := authority.open_log(dir, plain, now);
	check(!err2 && remade.view.checkpoint.sequence == 1, "an unrotated identity's missing log is made");
}

// The policy leaf: zero is v1; the recovery key can only move to a stricter policy.
policy :: (now: s64) {
	later := now + 30 * DAY;
	k := keys.generate("Pol");
	log, ok := authority.create(k, later);
	_, a := crypto.slhdsa_generate();
	_, b := crypto.slhdsa_generate();
	none: [32]u8;
	check(same(log.view.state.key[3], none) && log.view.state.policy_m == 1, "genesis holds the v1 policy");
	check(authority.tighten_policy(*k, *log, 2, .[a, b], later) && !same(k.policy, none) && log.view.state.policy_m == 2, "2-of-3 is stricter than v1");
	seq := log.view.checkpoint.sequence;
	check(!authority.tighten_policy(*k, *log, 2, .[a, b], later) && log.view.checkpoint.sequence == seq, "the same policy again isn't stricter");
	check(!authority.tighten_policy(*k, *log, 1, .[a, b], later), "a lower threshold is refused");
	check(!authority.tighten_policy(*k, *log, 4, .[a, b], later), "more required than keys is refused");
	check(authority.tighten_policy(*k, *log, 3, .[a, b], later) && log.view.state.policy_m == 3, "3-of-3 is stricter again");
	f := authority.follow(k.root);
	check(authority.accept(*f, authority.update(*log, 0), now) == .Ok && same(f.current.state.key[3], k.policy), "a follower takes the policy");

	// The everyday key can't set one, and a policy must keep the current recovery key in it.
	k2 := keys.generate("Pol2");
	l2, _ := authority.create(k2, later);
	authority.add(*l2, authority.policy_entry(2, .[k2.recovery_pub, a]));
	check(!authority.sign(*l2, k2.signing, .Signing, later) && l2.entries.count == 1, "the everyday key can't tighten the policy");
	authority.add(*l2, authority.policy_entry(2, .[a, b]));
	check(!authority.sign(*l2, k2.recovery, .Recovery, later), "a policy without the recovery key is refused");
	authority.add(*l2, authority.policy_entry(2, .[k2.recovery_pub, a]));
	check(authority.sign(*l2, k2.recovery, .Recovery, later) && l2.view.state.policy_m == 2, "the recovery key tightens it");

	// A genesis that already carries a policy hash can't be tightened: its document isn't known.
	k3 := keys.generate("Pol3");
	k3.policy[0] = 0x42;
	k3.root = keys.root_of(keys.leaves(k3));
	l3, ok3 := authority.create(k3, later);
	check(ok3 && l3.view.state.policy_m == 255 && !authority.tighten_policy(*k3, *l3, 2, .[a, b], later), "an opaque genesis policy stays as it is");
}

device_certs :: (now: s64) {
	k := keys.generate("Dev");
	dev_priv, dev_pub := crypto.slhdsa_generate();
	caps: u32 = authority.CAP_LOGIN | authority.CAP_SIGN_MESSAGES;
	cert := authority.issue_device_cert(k, .SLH_DSA_SHA2_128S, dev_pub, caps, now);
	c, r := authority.verify_device_cert(cert, k.root, k.signing_pub, now);
	check(r == .Ok && c.capabilities == caps && c.expiry == now + authority.DEVICE_DEFAULT_LIFETIME && memcmp(c.device_key.data, dev_pub.data, 32) == 0, tprint("a certificate verifies (%)", r));
	_, r = authority.verify_device_cert(cert, k.root, k.signing_pub, now + 29 * DAY);
	check(r == .Expired, "it expires");
	_, r = authority.verify_device_cert(cert, k.root, k.signing_pub, now - 3600 * 1000);
	check(r == .Not_Yet, "not before it is issued");
	_, r = authority.verify_device_cert(cert, keys.generate("X").root, k.signing_pub, now);
	check(r == .Wrong_Identity, "another identity's root is refused");
	_, r = authority.verify_device_cert(cert, k.root, keys.generate("X").signing_pub, now);
	check(r == .Bad_Signature, "another signing key is refused");

	for forbidden: int.[authority.CAP_ADD_DEVICES, authority.CAP_ROTATE, authority.CAP_TRANSFER, 0, 1 << 3, authority.CAP_LOGIN | authority.CAP_ROTATE] {
		check(authority.issue_device_cert(k, .SLH_DSA_SHA2_128S, dev_pub, cast(u32) forbidden, now).count == 0, tprint("capabilities % aren't issued", forbidden));
	}
	check(authority.issue_device_cert(k, .SLH_DSA_SHA2_128S, dev_pub, caps, now, authority.DEVICE_MAX_LIFETIME + 1).count == 0, "no more than 56 days");
	check(authority.issue_device_cert(k, .None, dev_pub, caps, now).count == 0, "an unknown algorithm isn't issued");

	// A certificate someone edited to carry a forbidden capability, or another algorithm, is refused.
	t := array_copy(cert,, temp);
	t[36 + 32 + 3] |= 0x20; // The top byte of the capabilities holds bit 29.
	_, r = authority.verify_device_cert(t, k.root, k.signing_pub, now);
	check(r == .Forbidden, tprint("an added forbidden capability (%)", r));
	t = array_copy(cert,, temp);
	t[33] = 9;
	_, r = authority.verify_device_cert(t, k.root, k.signing_pub, now);
	check(r == .Unknown_Algorithm, "an algorithm this client doesn't know");
	t[33] = 2;
	_, r = authority.verify_device_cert(t, k.root, k.signing_pub, now);
	check(r == .Malformed || r == .Bad_Signature, tprint("a BLINCS algorithm byte on an SLH-DSA certificate (%)", r));
	random_seed(11);
	for 1..40 {
		t = array_copy(cert,, temp);
		t[random_get() % cast(u64) t.count] ^= cast(u8) (1 + random_get() % 255);
		_, r = authority.verify_device_cert(t, k.root, k.signing_pub, now);
		check(r != .Ok, "a flipped byte is refused");
	}
	for n: int.[0, 1, 35, 36, 100, cert.count - 1] {
		_, r = authority.verify_device_cert(array_view(cert, 0, n), k.root, k.signing_pub, now);
		check(r != .Ok, tprint("a truncated certificate is refused (%)", n));
	}

	// Renewal: not before it is due, then the same device and capabilities for a new term.
	check(authority.renew_device_cert(k, cert, now + 10 * DAY).data == cert.data, "not due yet: unchanged");
	late := now + 20 * DAY;
	renewed := authority.renew_device_cert(k, cert, late);
	c2, r2 := authority.verify_device_cert(renewed, k.root, k.signing_pub, late);
	check(r2 == .Ok && c2.expiry == late + authority.DEVICE_DEFAULT_LIFETIME && c2.capabilities == caps && memcmp(c2.device_key.data, dev_pub.data, 32) == 0, "renewed for the same device and capabilities");
	check(authority.renew_device_cert(k, cert, now + 30 * DAY).count == 0, "an expired certificate isn't renewed");

	// A rotated signing key: certificates the old one signed no longer verify, and are reissued by the owner.
	log, _ := authority.create(k, now + 30 * DAY);
	old_pub := k.signing_pub;
	check(authority.rotate(*k, *log, .Signing, now + 30 * DAY), "rotated");
	_, r = authority.verify_device_cert(cert, k.root, k.signing_pub, now);
	check(r == .Bad_Signature, "the old signing key's certificate is dead after a rotation");
	_, r = authority.verify_device_cert(cert, k.root, old_pub, now);
	check(r == .Ok, "but verifies against the key it was signed under");
}

// A computer's device state: made on first use, left alone while fresh, renewed before it expires, remade for
// the same device key after it expired or the signing key rotated, and a damaged file is set aside and remade.
device_state :: (now: s64) {
	dir := "build/authority_device_test";
	delete_directory(dir);
	k := keys.generate("Dev");
	c, err := authority.open_device(dir, k, now);
	check(!err && c.device_alg == .ED25519 && c.device_key_count == 32 && c.expiry == now + authority.DEVICE_DEFAULT_LIFETIME, tprint("first start issues a certificate (%)", err));
	path := tprint("%/device/%.dev", dir, keys.root_hex(k.root));
	before, _ := read_entire_file(path);
	c2, err2 := authority.open_device(dir, k, now + 5 * DAY);
	after, _ := read_entire_file(path);
	check(!err2 && c2.expiry == c.expiry && before == after, tprint("a fresh certificate is left alone (%, %, %, %)", err2, c2.expiry - c.expiry, before.count, after.count));
	c3, err3 := authority.open_device(dir, k, now + 20 * DAY);
	check(!err3 && c3.expiry == now + 20 * DAY + authority.DEVICE_DEFAULT_LIFETIME && memcmp(c3.device_key.data, c.device_key.data, 32) == 0, tprint("renewed before it expires, for the same device key (%)", err3));
	c4, err4 := authority.open_device(dir, k, now + 100 * DAY);
	check(!err4 && c4.issued == now + 100 * DAY && memcmp(c4.device_key.data, c.device_key.data, 32) == 0, tprint("an expired one is remade for the same device key (%)", err4));
	log, _ := authority.create(k, now + 400 * DAY);
	check(authority.rotate(*k, *log, .Signing, now + 400 * DAY), "rotated");
	c5, err5 := authority.open_device(dir, k, now + 101 * DAY);
	check(!err5 && memcmp(c5.device_key.data, c.device_key.data, 32) == 0 && c5.issued == now + 101 * DAY, "after a rotation the certificate is reissued");
	write_entire_file(path, "junk");
	c6, err6 := authority.open_device(dir, k, now + 102 * DAY);
	check(!err6 && memcmp(c6.device_key.data, c.device_key.data, 32) != 0, tprint("a damaged file is replaced by a new device (%)", err6));
}

// copy_update is update(log, after) cut to `count` checkpoints.
copy_update :: (log: authority.Log, after: u64, count: int) -> []u8 {
	short := log;
	short.signed.count = cast(int) after + count;
	return authority.update(*short, after);
}

// forge signs entry after log's latest checkpoint with priv, whether or not priv may sign there.
forge :: (log: authority.Log, priv: [crypto.SLHDSA_PRIVATE_BYTES]u8, entry: []u8, expiry: s64) -> []u8 {
	v := log.view;
	c := authority.Checkpoint.{root = v.checkpoint.root, sequence = v.checkpoint.sequence + 1, previous = v.hash, expiry = expiry, signer = .Signing};
	// The roots an Address entry for IPv4 gives, worked out here as a follower would.
	state := v.state;
	memcpy(state.address[0].data, entry.data + 3, entry[2]);
	state.address_count[0] = entry[2];
	peaks := v.peaks;
	size := v.checkpoint.size;
	cur := crypto.blake3_derive(authority.LEAF_CONTEXT, entry);
	n := 0;
	for 0..63 if size & (cast(u64) 1 << it) n += 1;
	sz := size;
	while sz & 1 { n -= 1; cur = node(peaks[n], cur); sz >>= 1; }
	peaks[n] = cur;
	c.size = size + 1;
	c.history, c.state = authority.history_root(peaks, c.size), authority.state_root(*state);
	b := authority.encode_checkpoint(c);
	sig := crypto.slhdsa_sign(priv, authority.SIGNATURE_CONTEXT, b,, temp);
	out: [..]u8;
	out.allocator = temp;
	array_add(*out, ..u8.[1, 0]);
	array_add(*out, ..b);
	array_add(*out, ..sig);
	array_add(*out, ..u8.[1, 0, xx entry.count, 0]);
	array_add(*out, ..entry);
	return out;
}

node :: (a: [32]u8, b: [32]u8) -> [32]u8 {
	ab: [64]u8;
	memcpy(ab.data, a.data, 32);
	memcpy(ab.data + 32, b.data, 32);
	return crypto.blake3_derive(authority.NODE_CONTEXT, ab);
}

// old_formats: a log, a state root and a device certificate that the format wrote before suite v2 entries
// existed (make_fixture, run once) still load, follow and verify byte for byte.
old_formats :: () {
	read :: (name: string) -> []u8 { d, ok := read_entire_file(tprint("%/%", FIXTURE_DIR, name)); check(ok, tprint("fixture % reads", name)); return cast([]u8) d; }
	now := cast(s64) FIXTURE_NOW;
	root: [32]u8;
	hex := cast(string) read("root.hex");
	for 0..31 root[it] = xx ((hex_digit(hex[2 * it]) << 4) | hex_digit(hex[2 * it + 1]));
	update := read("update.bin");
	f := authority.follow(root);
	check(authority.accept(*f, update, now) == .Ok && f.current.checkpoint.sequence == 6, "an old log follows");
	check(keys.root_hex(f.current.checkpoint.state) == cast(string) read("state.hex"), "an old log's state root is unchanged");
	log, ok := authority.load(root, update);
	check(ok && log.view.checkpoint.sequence == 6 && cast(string) authority.update(*log, 0) == cast(string) update, "an old log loads and writes the same bytes");
	signing := read("signing.bin");
	check(f.current.state.key[0][0] == signing[0] && memcmp(f.current.state.key[0].data, signing.data, 32) == 0, "its signing key is the fixture's");
	c, r := authority.verify_device_cert(read("device_cert.bin"), root, f.current.state.key[0], now + 3600);
	check(r == .Ok && c.device_alg == .ED25519, tprint("an old Ed25519 device certificate verifies (%)", r));
}

// suite2_logs: BLINCS keys in the log. A native identity's genesis, a suite v1 identity (already rotated in Settings)
// moving to BLINCS keys through the log, who may sign when, a recovery rotation, tampered entries, persistence, and
// device certificates under a BLINCS key beside old Ed25519 ones.
suite2_logs :: (now: s64) {
	later := now + 30 * DAY;
	// A native identity.
	k2 := suite2.identity_generate();
	log, ok := authority.create2(*k2, later);
	check(ok && log.view.checkpoint.sequence == 1 && log.view.checkpoint.signer == .Signing2 && log.view.state.native && log.view.state.has2, "a native log's genesis, signed by a BLINCS key");
	f := authority.follow(k2.root);
	check(authority.accept(*f, authority.update(*log, 0), now) == .Ok && memcmp(f.current.state.key2[0].data, k2.signing_pub.data, 48) == 0, "a follower takes a native log");
	authority.add(*log, authority.address_entry(4, "203.0.113.7:4433"));
	check(authority.sign2(*log, k2.signing, k2.signing_pub, k2.cache, .Signing2, later) && authority.accept(*f, authority.update(*log, 1), now) == .Ok, "the BLINCS signing key signs an address");
	p := authority.state_proof(*f.current.state, "key2/signing");
	v: [49]u8;
	v[0] = xx authority.Alg.BLINCS_128;
	memcpy(v.data + 1, k2.signing_pub.data, 48);
	check(authority.verify_state(f.current.checkpoint.state, "key2/signing", v, p), "a BLINCS key proves from the state root");
	p = authority.state_proof(*f.current.state, "key/signing");
	check(authority.verify_state(f.current.checkpoint.state, "key/signing", .[], p), "a native identity has no suite v1 key");
	slh, slh_pub := crypto.slhdsa_generate();
	authority.add(*log, authority.address_entry(4, "203.0.113.9:4433"));
	check(!authority.sign(*log, slh, .Signing, later), "an SLH-DSA key can't sign a native log");
	authority.add(*log, authority.rotate2_entry(true, k2.recovery_pub));
	check(!authority.sign2(*log, k2.signing, k2.signing_pub, k2.cache, .Signing2, later), "the everyday key can't rotate");
	new_priv, new_pub := crypto.blincs_generate();
	authority.add(*log, authority.rotate2_entry(true, new_pub));
	check(authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later) && authority.accept(*f, authority.update(*log, 2), now) == .Ok && memcmp(f.current.state.key2[1].data, new_pub.data, 48) == 0, "the BLINCS recovery key rotates itself");
	authority.add(*log, authority.rotate2_entry(true, k2.recovery_pub));
	check(!authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later), "the old recovery key signs nothing");
	other := keys.generate("Other");
	g := authority.follow(other.root);
	check(authority.accept(*g, authority.update(*log, 0), now) == .Not_Extending, "a native log under another root is refused");
	bad_root := suite2.identity_generate();
	foreign, _ := authority.create2(*bad_root, later);
	h := authority.follow(k2.root);
	check(authority.accept(*h, authority.update(*foreign, 0), now) == .Not_Extending, "another native identity's genesis isn't this root's");
	suite2.free_keys2(*bad_root);
	authority.free_log(*foreign);
	authority.free_log(*log);
	suite2.free_keys2(*k2);

	// A suite v1 identity, rotated in Settings, moves through its log.
	k := keys.generate("Mover");
	log, ok = authority.create(k, later);
	genesis_signing := k.signing_pub;
	check(ok && authority.rotate(*k, *log, .Signing, later) && authority.rotate(*k, *log, .Exchange, later), "a v1 identity rotated twice");
	leaves, lok := authority.genesis_leaves(*log);
	check(lok && memcmp(leaves[0].data, genesis_signing.data, 32) == 0, "its genesis keys are in its log");
	_, err := suite2.identity_rotate(k);
	check(err != "", "a rotated identity can't move without its genesis keys");
	k2, err = suite2.identity_rotate(k, *leaves);
	check(err == "" && k2.rotated && same(k2.root, k.root), tprint("it moves with them (%)", err));
	info, cok := suite2.cert_verify(k2.cert);
	check(cok && same(info.root, k.root), "its certificate proves the root");
	check(authority.move_to_suite2(*log, k, k2, later) && log.view.state.has2 && !log.view.state.native && log.view.checkpoint.signer == .Recovery, "the move is logged, signed by the SLH-DSA recovery key");
	f = authority.follow(k.root);
	r := authority.accept(*f, authority.update(*log, 0), now);
	check(r == .Ok && memcmp(f.current.state.key2[0].data, k2.signing_pub.data, 48) == 0 && f.current.state.has2, tprint("a follower takes it (%)", r));
	authority.add(*log, authority.address_entry(4, "203.0.113.10:4433"));
	check(!authority.sign(*log, k.signing, .Signing, later), "the SLH-DSA signing key signs nothing after the move");
	authority.add(*log, authority.address_entry(4, "203.0.113.10:4433"));
	check(authority.sign2(*log, k2.signing, k2.signing_pub, k2.cache, .Signing2, later) && authority.accept(*f, authority.update(*log, 3), now) == .Ok, "the new signing key carries on");
	authority.add(*log, authority.rotate_entry(.Signing, genesis_signing));
	check(!authority.sign(*log, k.recovery, .Recovery, later) && !authority.rotate(*k, *log, .Signing, later), "a v1 rotation is refused after the move");
	authority.add(*log, authority.move2_entry(k2.signing_pub, k2.recovery_pub, authority_zero_sig(), authority_zero_sig()));
	check(!authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later), "a second move is refused");
	check(authority.move_to_suite2(*log, k, k2, later) == false, "and so is moving twice");

	// Persistence, and sync_log2 making the move from a stored v1 log.
	dir := "build/authority_suite2_test";
	delete_directory(dir);
	k3 := keys.generate("Syncer");
	check(keys.save(dir, k3), "key saved");
	slog, serr := authority.open_log(dir, k3, now);
	check(serr == "", "a v1 log opens");
	k3b, err3 := suite2.identity_rotate(k3);
	check(err3 == "", tprint("a plain v1 identity moves (%)", err3));
	serr = authority.sync_log2(dir, *slog, k3, *k3b, now);
	check(serr == "" && slog.view.state.has2, tprint("sync_log2 logs the move (%)", serr));
	authority.free_log(*slog);
	rlog, st := authority.read_log(dir, k3.root);
	check(st == .Ok && rlog.view.state.has2 && rlog.view.checkpoint.sequence == 2, "the moved log reads back");
	slog2, serr2 := authority.open_log(dir, k3, now);
	check(serr2 == "" && slog2.view.state.has2, "open_log opens a moved log and doesn't sign it with the old key");
	check(authority.sync_log2(dir, *slog2, k3, *k3b, now + 400 * DAY - 10 * DAY) == "" && slog2.view.checkpoint.sequence == 3 && slog2.view.checkpoint.signer == .Signing2, "a moved log renews with the BLINCS key");
	fresh_log := authority.follow(k3.root);
	check(authority.accept(*fresh_log, authority.update(*slog2, 0), now) == .Ok, "a follower takes the renewed log");

	// Tampering with the move: every region of the Move2 entry matters.
	u := authority.update(*log, 0);
	moved_at := -1;
	for i: 0..u.count - 60 if u[i] == xx authority.Kind.Move2 && u[i + 1] == xx authority.Alg.BLINCS_128 && memcmp(u.data + i + 2, k2.signing_pub.data, 48) == 0 { moved_at = i; break; }
	check(moved_at > 0, "the move entry is in the update");
	if moved_at > 0 for off: int.[0, 1, 2, 60, 100, 2 + 96 + 10, 2 + 96 + 6656 + 10, 2 + 96 + 2 * 6656 - 1] {
		t := array_copy(u,, temp);
		t[moved_at + off] ^= 0x40;
		tg := authority.follow(k.root);
		check(authority.accept(*tg, t, now) != .Ok, tprint("a changed byte % of the move entry is refused", off));
	}

	// Device certificates under a BLINCS key, beside old ones.
	ddir := "build/authority_device2_test";
	delete_directory(ddir);
	dc, derr := authority.open_device(ddir, k3, now);
	check(derr == "" && dc.device_alg == .ED25519, "an old-style device certificate is made without BLINCS keys");
	dc2, derr2 := authority.open_device(ddir, k3, now, *k3b);
	check(derr2 == "" && dc2.device_alg == .BLINCS_128 && dc2.signature_alg == .BLINCS_128 && dc2.device_key_count == 48, tprint("with BLINCS keys a new device is BLINCS (%)", derr2));
	path := tprint("%/device/%.dev", ddir, keys.root_hex(k3.root));
	before, _ := read_entire_file(path);
	dc3, derr3 := authority.open_device(ddir, k3, now + DAY, *k3b);
	after, _ := read_entire_file(path);
	check(derr3 == "" && before == after && memcmp(dc3.device_key.data, dc2.device_key.data, 48) == 0, "a fresh BLINCS certificate is left alone");
	dc4, derr4 := authority.open_device(ddir, k3, now + 20 * DAY, *k3b);
	check(derr4 == "" && dc4.issued == now + 20 * DAY && memcmp(dc4.device_key.data, dc2.device_key.data, 48) == 0, tprint("and renewed for the same device key (%)", derr4));
	dc5, derr5 := authority.open_device(ddir, k3, now + 21 * DAY);
	check(derr5 == "" && dc5.device_alg == .BLINCS_128, "without the keys a BLINCS device is returned as it is");
	cert_bytes := authority.issue_device_cert2(*k3b, .BLINCS_128, array_view(dc2.device_key, 0, 48), authority.CAP_ALLOWED, now);
	_, cr := authority.verify_device_cert_state(cert_bytes, k3.root, *slog2.view.state, now + 60);
	check(cr == .Ok, tprint("a BLINCS certificate verifies against the log's state (%)", cr));
	cert_bytes[200] ^= 1;
	_, cr = authority.verify_device_cert_state(cert_bytes, k3.root, *slog2.view.state, now + 60);
	check(cr != .Ok, "a changed one doesn't");
	old_dc := authority.issue_device_cert(k3, .ED25519, array_view(dc.device_key, 0, 32), authority.CAP_ALLOWED, now);
	_, cr = authority.verify_device_cert_state(old_dc, k3.root, *slog2.view.state, now + 60);
	check(cr == .Ok, "an Ed25519 certificate signed by the SLH-DSA key still verifies against a moved log");
	suite2.free_keys2(*k2);
	suite2.free_keys2(*k3b);
}

// approve_v1 is an SLH-DSA identity's approval of an Owner or Rotate2Owned entry, as owner_message says.
approve_v1 :: (owner: keys.Keypair, server_root: [32]u8, sequence: u64, kind: authority.Kind, body: []u8) -> []u8 {
	m := authority.owner_message(server_root, sequence, kind, body);
	return crypto.slhdsa_sign(owner.signing, authority.OWNER_CONTEXT, m,, temp);
}

// forge_rotate2 is record plus a checkpoint the recovery key signs, adding a plain Rotate2 entry the way sign2 would if
// it didn't refuse: what a server that accepted the rotation without the owner would publish.
forge_rotate2 :: (log: authority.Log, recovery: [crypto.BLINCS_PRIVATE_BYTES]u8, recovery_pub: []u8, new_pub: []u8) -> []u8 {
	entry := authority.rotate2_entry(false, new_pub);
	v := log.view;
	c := authority.Checkpoint.{root = v.checkpoint.root, sequence = v.checkpoint.sequence + 1, previous = v.hash, expiry = v.checkpoint.expiry, signer = .Recovery2};
	state := v.state;
	memcpy(state.key2[0].data, new_pub.data, authority.BLINCS_KEY);
	peaks := v.peaks;
	size := v.checkpoint.size;
	cur := crypto.blake3_derive(authority.LEAF_CONTEXT, entry);
	n := 0;
	for 0..63 if size & (cast(u64) 1 << it) n += 1;
	sz := size;
	while sz & 1 { n -= 1; cur = node(peaks[n], cur); sz >>= 1; }
	peaks[n] = cur;
	c.size = size + 1;
	c.history, c.state = authority.history_root(peaks, c.size), authority.state_root(*state);
	sig, sok := crypto.blincs_sign(recovery, recovery_pub, authority.checkpoint_message(c), .[]);
	if !sok return .[];
	b := authority.encode_checkpoint(c);
	bytes := NewArray(authority.CHECKPOINT_BYTES + authority.BLINCS_SIG, u8,, temp);
	memcpy(bytes.data, b.data, authority.CHECKPOINT_BYTES);
	memcpy(bytes.data + authority.CHECKPOINT_BYTES, sig.data, authority.BLINCS_SIG);
	copy := log;
	memset(*copy.entries, 0, size_of(type_of(copy.entries)));
	memset(*copy.signed, 0, size_of(type_of(copy.signed)));
	for log.entries array_add(*copy.entries, it);
	for log.signed array_add(*copy.signed, it);
	authority.add(*copy, entry);
	array_add(*copy.signed, bytes);
	return authority.update(*copy, 0);
}

// owner_logs: a server's log names its owner (the recovery key's word, once), and from then on a rotation needs the
// owner's approval, checked by whoever follows the log: signed over the sequence and the new key, with the owner's own
// log as proof of the signing key. Transfers and clearing need it too; everything else still reads as before.
owner_logs :: (now: s64) {
	later := now + 30 * DAY;
	k2 := suite2.identity_generate();
	log, ok := authority.create2(*k2, later);
	owner := keys.generate("Owner");
	olog, _ := authority.create(owner, later);
	oproof := array_copy(authority.update(*olog, 0));
	thief := keys.generate("Thief");
	tlog, _ := authority.create(thief, later);
	tproof := array_copy(authority.update(*tlog, 0));
	f := authority.follow(k2.root);
	check(ok && authority.accept(*f, authority.update(*log, 0), now) == .Ok, "owner: a native log");

	// Before an owner is named, a rotation is the recovery key's alone, as it was.
	_, spub := crypto.blincs_generate();
	authority.add(*log, authority.rotate2_owned_entry(false, spub, oproof, authority_zero_sig()));
	check(!authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later), "owner: an approval with no owner named is refused");

	// Naming the owner: the recovery key only, and only once.
	authority.add(*log, authority.owner_entry(owner.root));
	check(!authority.sign2(*log, k2.signing, k2.signing_pub, k2.cache, .Signing2, later), "owner: the everyday key can't name an owner");
	authority.add(*log, authority.owner_entry(owner.root));
	check(authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later) && same(log.view.state.owner, owner.root), "owner: the recovery key names the owner");
	check(authority.accept(*f, authority.update(*log, 1), now) == .Ok && same(f.current.state.owner, owner.root), "owner: a follower takes it");
	p := authority.state_proof(*f.current.state, "owner");
	check(authority.verify_state(f.current.checkpoint.state, "owner", owner.root, p), "owner: the owner proves from the state root");
	authority.add(*log, authority.owner_entry(thief.root));
	check(!authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later), "owner: another owner without the first one's approval is refused");

	// A plain rotation is refused while an owner is named, by the signer and, if one forges it, by the follower.
	new_priv, new_pub := crypto.blincs_generate();
	authority.add(*log, authority.rotate2_entry(false, new_pub));
	check(!authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later), "owner: a plain rotation is refused");
	forged := forge_rotate2(log, k2.recovery, k2.recovery_pub, new_pub);
	check(forged.count > 0 && authority.accept(*f, forged, now) == .Malformed, "owner: a forged plain rotation is refused by a follower");
	fresh := authority.follow(k2.root);
	check(authority.accept(*fresh, forged, now) == .Malformed, "owner: and by a client that never saw the log");

	// Approvals: right, then each way to get it wrong.
	seq := log.view.checkpoint.sequence + 1;
	body := authority.owner_body_rotate(false, new_pub);
	good := approve_v1(owner, k2.root, seq, .Rotate2Owned, body);
	attempt :: (sig: []u8, proof: []u8, pub: []u8) -> bool #expand {
		authority.add(*`log, authority.rotate2_owned_entry(false, pub, proof, sig));
		return authority.sign2(*`log, `k2.recovery, `k2.recovery_pub, .[], .Recovery2, `later);
	}
	bad := array_copy(good,, temp);
	bad[100] ^= 1;
	check(!attempt(bad, oproof, new_pub), "owner: a damaged signature is refused");
	check(!attempt(good, tproof, new_pub), "owner: a proof of another identity is refused");
	check(!attempt(good, .[], new_pub), "owner: no proof is refused");
	check(!attempt(good, array_view(oproof, 0, oproof.count - 1), new_pub), "owner: a cut proof is refused");
	check(!attempt(approve_v1(thief, k2.root, seq, .Rotate2Owned, body), oproof, new_pub), "owner: another key's signature is refused");
	check(!attempt(approve_v1(owner, k2.root, seq + 1, .Rotate2Owned, body), oproof, new_pub), "owner: an approval for another checkpoint is refused");
	check(!attempt(approve_v1(owner, k2.root, seq, .Owner, body), oproof, new_pub), "owner: an approval of another kind of entry is refused");
	check(!attempt(approve_v1(owner, keys.generate("Elsewhere").root, seq, .Rotate2Owned, body), oproof, new_pub), "owner: an approval for another server is refused");
	_, other_pub := crypto.blincs_generate();
	check(!attempt(good, oproof, other_pub), "owner: an approval of another key is refused");
	_, proof_ok := authority.load_proof(k2.root, authority.update(*log, 0));
	check(!proof_ok, "owner: a log with an owner can't be a proof");
	_, oproof_ok := authority.load_proof(owner.root, oproof);
	check(oproof_ok, "owner: the owner's log loads as a proof");
	check(authority.verify_owner_sig(owner.root, oproof, good, authority.owner_message(k2.root, seq, .Rotate2Owned, body)), "owner: the approval verifies alone");
	check(attempt(good, oproof, new_pub), "owner: the owner's approval rotates the signing key");
	check(authority.accept(*f, authority.update(*log, 0), now) == .Ok && memcmp(f.current.state.key2[0].data, new_pub.data, 48) == 0 && same(f.current.state.owner, owner.root), "owner: a follower takes the rotation");
	check(!attempt(good, oproof, new_pub), "owner: the same approval doesn't rotate again");

	// A new owner takes over with the old one's approval; the old one then approves nothing.
	seq = log.view.checkpoint.sequence + 1;
	authority.add(*log, authority.owner_change_entry(thief.root, tproof, approve_v1(thief, k2.root, seq, .Owner, thief.root)));
	check(!authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later), "owner: the new owner can't take over by herself");
	authority.add(*log, authority.owner_change_entry(thief.root, oproof, approve_v1(owner, k2.root, seq, .Owner, thief.root)));
	check(authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later) && same(log.view.state.owner, thief.root), "owner: a transfer the owner approved");
	check(authority.accept(*f, authority.update(*log, 0), now) == .Ok && same(f.current.state.owner, thief.root), "owner: a follower takes the transfer");
	seq = log.view.checkpoint.sequence + 1;
	_, p3 := crypto.blincs_generate();
	check(!attempt(approve_v1(owner, k2.root, seq, .Rotate2Owned, authority.owner_body_rotate(false, p3)), oproof, p3), "owner: the old owner no longer approves a rotation");
	check(attempt(approve_v1(thief, k2.root, seq, .Rotate2Owned, authority.owner_body_rotate(false, p3)), tproof, p3), "owner: the new one does");

	// A BLINCS identity owns a server too, and a released server rotates without one.
	o2 := suite2.identity_generate();
	o2log, _ := authority.create2(*o2, later);
	o2proof := array_copy(authority.update(*o2log, 0));
	seq = log.view.checkpoint.sequence + 1;
	authority.add(*log, authority.owner_change_entry(o2.root, tproof, approve_v1(thief, k2.root, seq, .Owner, thief.root)));
	check(!authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later), "owner: an approval of another transfer is refused");
	authority.add(*log, authority.owner_change_entry(o2.root, tproof, approve_v1(thief, k2.root, seq, .Owner, o2.root)));
	check(authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later) && same(log.view.state.owner, o2.root), "owner: a transfer to a BLINCS identity");
	seq = log.view.checkpoint.sequence + 1;
	_, p4 := crypto.blincs_generate();
	m := authority.owner_message(k2.root, seq, .Rotate2Owned, authority.owner_body_rotate(false, p4));
	bsig, bok := crypto.blincs_sign(o2.signing, o2.signing_pub, m, o2.cache);
	check(bok && attempt(bsig, o2proof, p4), "owner: a BLINCS owner approves a rotation");
	seq = log.view.checkpoint.sequence + 1;
	zero: [32]u8;
	m = authority.owner_message(k2.root, seq, .Owner, zero);
	bsig, bok = crypto.blincs_sign(o2.signing, o2.signing_pub, m, o2.cache);
	authority.add(*log, authority.owner_change_entry(zero, o2proof, bsig));
	check(bok && authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later) && same(log.view.state.owner, zero), "owner: the owner releases the server");
	_, p5 := crypto.blincs_generate();
	authority.add(*log, authority.rotate2_entry(false, p5));
	check(authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later), "owner: a released server rotates on the recovery key's word again");
	check(authority.accept(*f, authority.update(*log, 0), now) == .Ok && memcmp(f.current.state.key2[0].data, p5.data, 48) == 0, "owner: a follower takes all of it");

	// The floor: what the server speaks, which only rises.
	authority.add(*log, authority.floor_entry(2));
	check(authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later) && log.view.state.floor == 2, "floor: a floor is set");
	check(authority.accept(*f, authority.update(*log, 0), now) == .Ok && f.current.state.floor == 2, "floor: a follower takes it");
	fb: [1]u8;
	fb[0] = 2;
	check(authority.verify_state(f.current.checkpoint.state, "floor", fb, authority.state_proof(*f.current.state, "floor")), "floor: it proves from the state root");
	for v: int.[1, 2, 0] {
		authority.add(*log, authority.floor_entry(v));
		check(!authority.sign2(*log, k2.recovery, k2.recovery_pub, .[], .Recovery2, later), tprint("floor: % doesn't lower or repeat it", v));
	}

	// A suite v1 log has no place for an owner.
	v1 := keys.generate("V1");
	v1log, _ := authority.create(v1, later);
	authority.add(*v1log, authority.owner_entry(owner.root));
	check(!authority.sign(*v1log, v1.recovery, .Recovery, later), "owner: a suite 1 log takes no owner");
	suite2.free_keys2(*o2);
	suite2.free_keys2(*k2);
}

authority_zero_sig :: () -> []u8 { return NewArray(6656, u8,, temp); }

hex_digit :: (c: u8) -> u8 { return ifx c >= #char "a" then c - #char "a" + 10 else c - #char "0"; }

// make_fixture writes a suite 1 log and device certificate made by the format as it shipped, once, so
// old_formats keeps checking that what an earlier build wrote still verifies: never rerun it to change them.
make_fixture :: () {
	make_directory_if_it_does_not_exist(FIXTURE_DIR, recursive = true);
	now := cast(s64) FIXTURE_NOW;
	later := now + 300 * DAY;
	k := keys.generate("Fixture");
	log, ok := authority.create(k, later);
	authority.add(*log, authority.address_entry(4, "203.0.113.7:4433"));
	authority.add(*log, authority.address_entry(6, "[2001:db8::7]:4433"));
	cert: [32]u8;
	cert[0] = 0xCE;
	authority.add(*log, authority.certificate_entry(cert));
	ok &&= authority.sign(*log, k.signing, .Signing, later);
	ok &&= authority.rotate(*k, *log, .Signing, later);
	authority.add(*log, authority.address_entry(4, "203.0.113.8:4433"));
	ok &&= authority.sign(*log, k.signing, .Signing, later);
	ok &&= authority.rotate(*k, *log, .Exchange, later);
	_, extra_pub := crypto.slhdsa_generate();
	ok &&= authority.tighten_policy(*k, *log, 2, .[extra_pub], later);
	dev, dev_pub := crypto.ed25519_generate();
	dc := authority.issue_device_cert(k, .ED25519, dev_pub, authority.CAP_ALLOWED, now);
	ok &&= dc.count > 0;
	write_entire_file(tprint("%/root.hex", FIXTURE_DIR), keys.root_hex(k.root));
	write_entire_file(tprint("%/update.bin", FIXTURE_DIR), cast(string) authority.update(*log, 0));
	write_entire_file(tprint("%/state.hex", FIXTURE_DIR), keys.root_hex(log.view.checkpoint.state));
	write_entire_file(tprint("%/signing.bin", FIXTURE_DIR), k.signing_pub.data, 32);
	write_entire_file(tprint("%/device_cert.bin", FIXTURE_DIR), cast(string) dc);
	print("authority fixture: % (sequence %)\n", ifx ok then "written" else "FAILED", log.view.checkpoint.sequence);
}
