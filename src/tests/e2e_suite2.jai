// Suite v2 wiring check: jai build.jai - run src/tests/e2e_suite2.jai, then build/e2e_suite2.exe. Writes only under
// build/e2e_suite2_test. BLINCS key generation takes seconds, so four identities are made once and shared: a native
// suite v2 identity (A), two suite v1 identities that moved to suite v2 under their old roots (C and E) and one that
// never did (V).
#import "Basic";
#import "File";
#import "File_Utilities";
#import "Random";
#import "String";
auth :: #import "authority";
crypto :: #import "crypto";
e2e :: #import "e2e";
keys :: #import "keys";
suite2 :: #import "suite2";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32"; // BoringSSL's socket BIOs come in with the AEADs.
}

failed := 0;
check :: (ok: bool, what: string, loc := #caller_location) {
	if !ok { print("FAIL: % (line %)\n", what, loc.line_number); failed += 1; }
}
wait :: (j: *e2e.Job) { while !e2e.is_done(j) sleep_milliseconds(1); }
stop :: (d: *e2e.Db) {
	e2e.stop(d);
	while !e2e.stopped(d) sleep_milliseconds(1);
	e2e.destroy(d);
}
same :: (a: []u8, b: []u8) -> bool { return crypto.constant_time_equal(a, b); }
ms_since :: (t: Apollo_Time) -> float64 { return to_float64_seconds(current_time_monotonic() - t) * 1000; }

// The shared identities. Keys2 values live here so the identities' cache and certificate slices stay valid.
key_a, key_c, key_e: suite2.Keys2;
v1_c, v1_e, v1_v: keys.Keypair;

main :: () {
	dir := "build/e2e_suite2_test";
	delete_directory(dir);
	make_directory_if_it_does_not_exist(dir, recursive = true);

	t0 := current_time_monotonic();
	key_a = suite2.identity_generate();
	print("native identity: % ms\n", ms_since(t0));
	v1_c, v1_e, v1_v = keys.generate("C"), keys.generate("E"), keys.generate("V");
	t0 = current_time_monotonic();
	err: string;
	key_c, err = suite2.identity_rotate(v1_c);
	check(err == "", tprint("rotate C: %", err));
	print("rotate: % ms\n", ms_since(t0));
	key_e, err = suite2.identity_rotate(v1_e);
	check(err == "", tprint("rotate E: %", err));
	if failed { print("e2e_suite2: setup failed\n"); exit(1); }

	identities(dir);
	handshake();
	sessions(dir);
	settings_rotation(dir);
	upgrade(dir);
	groups(dir);
	if failed { print("e2e_suite2: % failed\n", failed); exit(1); }
	print("e2e_suite2: ok\n");
}

identities :: (dir: string) {
	// A native root commits to its manifest; a rotated one is the unchanged v1 root.
	info, ok := suite2.cert_verify(key_a.cert);
	check(ok && same(info.root, key_a.root) && same(info.signing_pub, key_a.signing_pub) && !info.rotated, "a native certificate gives its root");
	info, ok = suite2.cert_verify(key_c.cert);
	check(ok && same(info.root, v1_c.root) && same(info.signing_pub, key_c.signing_pub) && info.rotated, "a rotated certificate keeps the v1 root");
	check(key_c.cert.count == suite2.CERT_ROTATED_BYTES && key_a.cert.count == suite2.CERT_NATIVE_BYTES, "certificate sizes");
	check(!same(key_a.root, key_c.root) && !same(key_c.root, key_e.root), "identities differ");

	// A rotated certificate is signed throughout: any flipped byte is refused. A native one is only a commitment,
	// so a flipped byte speaks for a different root, which no one expects.
	for cert: (*[]u8).[*key_a.cert, *key_c.cert] {
		step := max(1, cert.count / 97);
		for at: 0..cert.count - 1 {
			if at % step != 0 && at > 10 continue;
			bad := array_copy(cert.*);
			bad[at] ^= 1;
			binfo, bok := suite2.cert_verify(bad);
			if bok && (cert == *key_c.cert || same(binfo.root, key_a.root)) check(false, tprint("a certificate changed at byte % of % is refused or changes the root", at, cert.count));
			array_free(bad);
		}
	}
	_, short := suite2.cert_verify(array_view(key_c.cert, 0, key_c.cert.count - 1));
	check(!short, "a short certificate is refused");

	// A rotation needs the SLH-DSA recovery key and the v1 policy.
	no_recovery := v1_v;
	no_recovery.has_recovery = false;
	_, why := suite2.identity_rotate(no_recovery);
	check(why != "", "no rotation without the recovery key");
	tightened := v1_v;
	tightened.policy[0] = 1;
	_, why = suite2.identity_rotate(tightened);
	check(why != "", "no rotation of a changed policy");

	// Keys survive a save and a load, and a damaged file is refused, never replaced.
	kdir := tprint("%/keys", dir);
	check(suite2.identity_save(kdir, key_c), "the suite v2 keys save");
	loaded, found, problem := suite2.identity_load(kdir, key_c.root);
	check(found && problem == "" && same(loaded.root, key_c.root) && same(loaded.signing_pub, key_c.signing_pub) && same(loaded.cert, key_c.cert) && loaded.rotated, "the keys load again");
	check(same(loaded.signing, key_c.signing) && same(loaded.recovery, key_c.recovery) && loaded.has_recovery, "with their private halves");
	t0 := current_time_monotonic();
	check(suite2.identity_open(*loaded), "opening re-derives the signing key and its tree");
	print("open: % ms\n", ms_since(t0));
	sig, sok := crypto.blincs_sign(loaded.signing, loaded.signing_pub, cast([]u8) "msg", loaded.cache);
	check(sok && crypto.blincs_verify(key_c.signing_pub, cast([]u8) "msg", sig), "a reloaded key signs for the old public key");
	suite2.free_keys2(*loaded);
	_, found, problem = suite2.identity_load(kdir, key_a.root);
	check(!found && problem == "", "no file is not a problem");
	// Both copies damaged: the load refuses.
	for p: string.[tprint("%/%.key2", kdir, keys.root_hex(key_c.root)), tprint("%/copy/%.key2", kdir, keys.root_hex(key_c.root))] {
		d, rok := read_entire_file(p);
		check(rok, "read the key file back");
		d[d.count / 2] ^= 1;
		write_entire_file(p, d);
	}
	_, found, problem = suite2.identity_load(kdir, key_c.root);
	check(found && problem != "", "a damaged key file is a problem, not a missing one");
	_, dok := suite2.identity_decode(.[]);
	check(!dok, "an empty file isn't keys");
}

handshake :: () {
	now := e2e.unix_seconds();
	for who: 0..1 {
		me := ifx who == 0 then e2e.identity_v2_of(*key_a) else e2e.identity_of(v1_c, *key_c);
		p: e2e.Packet;
		priv, ok := e2e.make_hello2(me, *p, now + 3600);
		check(ok && p.count == e2e.HELLO2_HEAD + me.v2.cert.count + suite2.SIGNED_PREKEY_SET_BYTES, "a Hello is its head, certificate and set");
		check(p.count > 2 && same(array_view(e2e.bytes(*p), 2, 32), me.root), "the root comes first, where a server checks a bundle's owner");
		hello, hok := e2e.parse_hello2(e2e.bytes(*p), now);
		check(hok && same(hello.root, me.root), "a Hello parses and verifies");
		// Every region of the packet, changed anywhere, is refused.
		step := max(1, p.count / 211);
		refused := 0;
		tried := 0;
		for at: 0..p.count - 1 {
			if at % step != 0 && at > 40 continue;
			bad := copy_string(cast(string) e2e.bytes(*p),, temp);
			bad[at] ^= 1;
			_, bok := e2e.parse_hello2(xx bad, now);
			tried += 1;
			if !bok refused += 1;
		}
		check(refused == tried, tprint("a changed Hello is refused (% of %)", refused, tried));
		_, shorter := e2e.parse_hello2(array_view(e2e.bytes(*p), 0, p.count - 1), now);
		check(!shorter, "a short Hello is refused");

		// A set past its expiry is refused when answering, and still parses for display (now 0).
		q: e2e.Packet;
		old_priv, ok2 := e2e.make_hello2(me, *q, now - 10);
		_, expired := e2e.parse_hello2(e2e.bytes(*q), now);
		_, shown := e2e.parse_hello2(e2e.bytes(*q), 0);
		check(ok2 && !expired && shown, "an expired set is refused to answer, but shown");
		crypto.zero(*old_priv);

		// The same set under another identity's certificate is refused: the root must match.
		other := ifx who == 0 then e2e.identity_of(v1_c, *key_c) else e2e.identity_v2_of(*key_a);
		spliced := NewArray(e2e.HELLO2_HEAD + other.v2.cert.count + suite2.SIGNED_PREKEY_SET_BYTES, u8,, temp);
		memcpy(spliced.data, p.data.data, e2e.HELLO2_HEAD);
		memcpy(spliced.data + e2e.HELLO2_HEAD, other.v2.cert.data, other.v2.cert.count);
		memcpy(spliced.data + e2e.HELLO2_HEAD + other.v2.cert.count, p.data.data + e2e.HELLO2_HEAD + me.v2.cert.count, suite2.SIGNED_PREKEY_SET_BYTES);
		spliced[34] = xx (other.v2.cert.count & 0xFF);
		spliced[35] = xx ((other.v2.cert.count >> 8) & 0xFF);
		_, sok := e2e.parse_hello2(spliced, now);
		check(!sok, "a set under another identity's certificate is refused");

		// Alice answers (the other identity); Bob opens, and every forgery of the Init fails.
		bob := me;
		alice := other;
		bind: [32]u8;
		crypto.random_bytes(bind);
		first := cast([]u8) "first\x80";
		init: e2e.Packet;
		s_alice, aok := e2e.accept2(alice, *hello, bind, first, *init);
		check(aok && init.count > 0, "accept2 makes an Init");
		check(init.count < e2e.MAX_HANDSHAKE, "an Init fits the handshake packet limit");
		i, iok := e2e.parse_init2(e2e.bytes(*init));
		check(iok && same(i.root, alice.root) && same(i.hello_id, hello.id) && same(i.session, s_alice.id), "an Init parses");
		s_bob, rok := e2e.receive_init2(bob, *priv, *hello, *i, bind);
		check(rok && same(s_bob.id, s_alice.id) && same(s_bob.ad, s_alice.ad), "Bob derives Alice's session");
		pt := NewArray(i.message.count - e2e.HEADER_BYTES - e2e.TAG_BYTES, u8,, temp);
		skipped: [..]e2e.Skipped;
		skipped.allocator = temp;
		check(e2e.decrypt(*s_bob, i.message, pt, *skipped) && same(array_view(pt, 0, first.count), first), "and opens the first message");

		other_bind := bind;
		other_bind[0] ^= 1;
		_, wrong := e2e.receive_init2(bob, *priv, *hello, *i, other_bind);
		check(!wrong, "an Init moved to another conversation is refused");
		// Changes sampled through the whole Init: parse or receive must refuse, or the first message must not open.
		step = max(1, init.count / 173);
		opened := 0;
		for at: 0..init.count - 1 {
			if at % step != 0 continue;
			bad := copy_string(cast(string) e2e.bytes(*init),, temp);
			bad[at] ^= 1;
			bi2, pok := e2e.parse_init2(xx bad);
			if !pok continue;
			bs, bok3 := e2e.receive_init2(bob, *priv, *hello, *bi2, bind);
			if !bok3 continue;
			bpt := NewArray(bi2.message.count - e2e.HEADER_BYTES - e2e.TAG_BYTES, u8,, temp);
			bsk: [..]e2e.Skipped;
			bsk.allocator = temp;
			if e2e.decrypt(*bs, bi2.message, bpt, *bsk) opened += 1;
		}
		check(opened == 0, tprint("no changed Init opens (% did)", opened));
		crypto.zero(*priv);
		reset_temporary_storage();
	}
}

// ---- The mock carrier, as in e2e.jai ----

Client :: struct {
	d: *e2e.Db;
	me: e2e.Identity;
	party: string;
}

CARRIER :: "mock";
CONV :: "conv\x00one";
limit := e2e.MAX_PACKET;
next_delivery := 5000;

delivery :: () -> string {
	next_delivery += 1;
	return tprint("\x00d%", next_delivery);
}

ask :: (c: *Client, op: e2e.Op, packet := "", from: *Client = null, peer: *Client = null, id := CONV, text := "", at := "") -> *e2e.Request {
	conv := e2e.Conversation.{CARRIER, id, c.party, ifx peer then peer.party else "", limit};
	r := e2e.request(op, conv, text, packet);
	r.me = c.me;
	r.from = copy_string(ifx from then from.party else "");
	r.delivery = copy_string(ifx at then at else delivery());
	e2e.submit(c.d, r);
	wait(r);
	return r;
}

receive :: (c: *Client, packet: string, from: *Client, id := CONV) -> *e2e.Request {
	return ask(c, .Receive, packet, from = from, peer = from, id = id);
}
send :: (c: *Client, peer: *Client, text: string, id := CONV) -> *e2e.Request { return ask(c, .Send, peer = peer, text = text, id = id); }

load :: (c: *Client, peer: *Client, id := CONV) -> *e2e.Request { return ask(c, .Load, peer = peer, id = id); }

// connect: `host` posts a Hello and `guest` answers it, and the Init opens on the host. Returns the Init's request
// and the Hello's, so a test can replay either.
connect :: (host: *Client, guest: *Client, id := CONV) -> init: *e2e.Request, hello: *e2e.Request, ok: bool {
	hello := ask(host, .Hello, peer = guest, id = id);
	shown := receive(guest, hello.packet, host, id);
	init := ask(guest, .Accept, hello.packet, peer = host, id = id);
	if hello.result != .Ok || shown.result != .Hello || init.result != .Ok return init, hello, false;
	opened := receive(host, init.packet, guest, id);
	return init, hello, opened.result == .Ok && opened.content == .Accept;
}

// talk: a message each way, which must open.
talk :: (a: *Client, b: *Client, id := CONV, what := "") -> bool {
	m := send(a, b, tprint("hello from % %", a.party, what), id);
	got := receive(b, m.packet, a, id);
	n := send(b, a, tprint("and back from % %", b.party, what), id);
	back := receive(a, n.packet, b, id);
	return m.result == .Ok && got.result == .Ok && got.out_text == tprint("hello from % %", a.party, what) && n.result == .Ok && back.result == .Ok
		&& back.out_text == tprint("and back from % %", b.party, what);
}

make_client :: (dir: string, name: string, me: e2e.Identity, party: string) -> Client {
	return .{d = e2e.start(tprint("%/%.db", dir, name)), me = me, party = party};
}

sessions :: (dir: string) {
	tag := tprint("%/sessions", dir);
	make_directory_if_it_does_not_exist(tag);
	a := make_client(tag, "a", e2e.identity_v2_of(*key_a), "alice\x00");
	c := make_client(tag, "c", e2e.identity_of(v1_c, *key_c), "carol");
	e := make_client(tag, "e", e2e.identity_of(v1_e, *key_e), "erin");
	v := make_client(tag, "v", e2e.identity_of(v1_v), "vic");

	// Native to rotated, both ways round, with every message type of a session.
	t0 := current_time_monotonic();
	init, hello, ok := connect(*a, *c);
	print("suite 2 setup: % ms\n", ms_since(t0));
	check(ok, "a native identity and a rotated one set up a session");
	check(hello.packet[0] == e2e.VERSION2 && init.packet[0] == e2e.VERSION2, "with version 5 handshake packets");
	check(init.packet.count > limit, "the Init is an attachment, larger than the carrier's packet limit");
	l := load(*c, *a);
	check(l.has_session && l.suite == 2 && l.has_peer && same(l.peer_root, key_a.root), "the session is suite 2, with the peer's root");
	check(talk(*a, *c, what = "one"), "messages open both ways");
	check(talk(*c, *a, what = "two"), "and again");

	// Replays and forgeries on the mock carrier.
	r := receive(*a, init.packet, *c);
	check(r.result == .Repeated, "the Init replayed as another delivery");
	rep := ask(*a, .Receive, hello.packet, from = *a, peer = *c);
	check(rep.result == .Hello, "our own Hello is shown");
	// A different guest answering the same single-use set after it was used is refused (the privates are gone).
	late := ask(*e, .Accept, hello.packet, peer = *a);
	check(late.result == .Ok, "a second device can still make an Init from the Hello");
	r = receive(*a, late.packet, *e);
	check(r.result == .Undecryptable, "but a used single-use set opens no second Init");
	// The Init forged in transit: changes across the packet.
	forged_ok := 0;
	forgeries := 0;
	hello2 := ask(*a, .Hello, peer = *c, id = "conv\x00two");
	init2 := ask(*c, .Accept, hello2.packet, peer = *a, id = "conv\x00two");
	step := init2.packet.count / 37;
	for at: 0..init2.packet.count - 1 {
		if at % step != 0 continue;
		bad := copy_string(init2.packet);
		bad[at] ^= 1;
		got := receive(*a, bad, *c, "conv\x00two");
		forgeries += 1;
		if got.result == .Ok forged_ok += 1;
	}
	check(forged_ok == 0, tprint("no forged Init opens (% tried)", forgeries));
	good := receive(*a, init2.packet, *c, "conv\x00two");
	check(good.result == .Ok, "and the real one still does after the forgeries");
	// The same Init in another conversation (an unknown key-share) is refused.
	moved := receive(*a, init2.packet, *c, "conv\x00three");
	check(moved.result == .Undecryptable || moved.result == .Repeated, tprint("an Init moved to another conversation (%)", moved.result));

	// A message forged or replayed inside the session.
	m := send(*a, *c, "genuine");
	bad := copy_string(m.packet);
	bad[bad.count - 5] ^= 1;
	check(receive(*c, bad, *a).result == .Undecryptable, "a forged message");
	check(receive(*c, m.packet, *a).out_text == "genuine", "the genuine one opens");
	check(receive(*c, m.packet, *a).result == .Repeated, "and a replay does not");

	// A bundle holds the last-resort set: asked twice it gives the same one, and it answers many peers.
	b1 := ask(*a, .Bundle, id = "");
	b2 := ask(*a, .Bundle, id = "");
	check(b1.result == .Ok && b1.packet == b2.packet && b1.packet.count > 0 && b1.packet[0] == e2e.VERSION2, "a bundle is a suite 2 Hello, reused until it is a week old");
	i1 := ask(*c, .Accept, b1.packet, peer = *a, id = "conv\x00bundle1");
	i2 := ask(*e, .Accept, b1.packet, peer = *a, id = "conv\x00bundle2");
	o1 := receive(*a, i1.packet, *c, "conv\x00bundle1");
	o2 := receive(*a, i2.packet, *e, "conv\x00bundle2");
	check(o1.result == .Ok && o2.result == .Ok, "a last-resort set answers more than one peer");
	check(talk(*a, *c, "conv\x00bundle1") && talk(*a, *e, "conv\x00bundle2"), "and both sessions work");
	// A single-use Hello of ours differs each time.
	h1 := ask(*a, .Hello, peer = *c, id = "conv\x00x1");
	h2 := ask(*a, .Hello, peer = *c, id = "conv\x00x2");
	check(h1.packet != h2.packet, "every Hello holds a fresh set");

	// Suite 1 peers. A native identity has no suite 1 keys: it can't answer a suite 1 Hello, and says so.
	vh := ask(*v, .Hello, peer = *a, id = "conv\x00v");
	check(vh.result == .Ok && vh.packet[0] == e2e.VERSION, "a suite 1 identity posts a suite 1 Hello");
	vs := receive(*a, vh.packet, *v, "conv\x00v");
	check(vs.result == .Hello && vs.suite == 1, "shown as suite 1");
	ua := ask(*a, .Accept, vh.packet, peer = *v, id = "conv\x00v");
	check(ua.result == .Unsupported, tprint("a native identity can't answer a suite 1 Hello (%)", ua.result));
	// A suite 1 identity can't answer a suite 2 Hello.
	ah := ask(*a, .Hello, peer = *v, id = "conv\x00v2");
	as := receive(*v, ah.packet, *a, "conv\x00v2");
	check(as.result == .Hello && as.suite == 2, "a suite 2 Hello is shown as suite 2");
	va := ask(*v, .Accept, ah.packet, peer = *a, id = "conv\x00v2");
	check(va.result == .Unsupported, "a suite 1 identity can't answer a suite 2 Hello");
	// A rotated identity still answers a suite 1 Hello with a suite 1 session (the peer hasn't updated).
	_, _, vok := connect(*v, *c, "conv\x00cv");
	check(vok, "a rotated identity answers a suite 1 peer's Hello");
	cl := load(*c, *v, "conv\x00cv");
	check(cl.suite == 1, "with a suite 1 session");
	check(talk(*v, *c, "conv\x00cv", "mixed"), "which works both ways");

	// Once a suite 2 session exists with a peer, a suite 1 Hello from them is refused (never a new suite 1 session).
	vh2 := ask(*v, .Hello, peer = *c, id = "conv\x00cv2");
	check(vh2.packet[0] == e2e.VERSION, "(the suite 1 peer's Hello)");
	oc := ask(*c, .Accept, vh2.packet, peer = *a, id = "conv\x00old");
	check(oc.result == .Unsupported, "a suite 1 Hello where we have a suite 2 session with the peer is refused");

	stop(a.d); stop(c.d); stop(e.d); stop(v.d);
}

// An identity whose signing and exchange keys were rotated in Settings > Keys can't send a suite 1 Hello (its Merkle
// proofs hold only for the root's own keys): it says so, then moves to suite 2 through its authority log, and its DMs
// work both ways with a suite 2 peer. A suite 1 peer is told to update (Unsupported on answering).
settings_rotation :: (dir: string) {
	tag := tprint("%/settings", dir);
	make_directory_if_it_does_not_exist(tag);
	exp := e2e.unix_seconds() * 1000 + 30 * 24 * 3600 * 1000;
	k := keys.generate("S");
	log, ok := auth.create(k, exp);
	ok = ok && auth.rotate(*k, *log, .Signing, exp) && auth.rotate(*k, *log, .Exchange, exp);
	check(ok && k.rotated, "an identity rotated in Settings");
	s := make_client(tag, "s", e2e.identity_of(k), "sam");
	c := make_client(tag, "c", e2e.identity_of(v1_c, *key_c), "carol");
	v := make_client(tag, "v", e2e.identity_of(v1_v), "vic");
	check(!s.me.has_v1 && !s.me.v2.present, "it has neither a usable suite 1 half nor a suite 2 one");
	h := ask(*s, .Hello, peer = *c);
	check(h.result == .Unsupported, tprint("so it posts no Hello (%)", h.result));
	b := ask(*s, .Bundle, id = "");
	check(b.result == .Unsupported, "nor a bundle");
	leaves, lok := auth.genesis_leaves(*log);
	check(lok, "its log keeps its genesis keys");
	_, why := suite2.identity_rotate(k);
	check(why != "", "moving needs them");
	k2, err := suite2.identity_rotate(k, *leaves);
	check(err == "", tprint("it moves to suite 2 (%)", err));
	check(auth.move_to_suite2(*log, k, k2, exp), "and the log records the move");
	f := auth.follow(k.root);
	check(auth.accept(*f, auth.update(*log, 0), exp - 1000) == .Ok && f.current.state.has2, "a follower of the log sees it");
	s.me = e2e.identity_of(k, *k2);
	check(s.me.v2.present && !s.me.has_v1, "it now has suite 2 keys alone");
	_, _, ok2 := connect(*s, *c, "conv\x00s1");
	check(ok2, "it posts a Hello and a suite 2 peer answers");
	check(talk(*s, *c, "conv\x00s1", "settings"), "and their DMs work both ways");
	_, _, ok3 := connect(*c, *s, "conv\x00s2");
	check(ok3 && talk(*c, *s, "conv\x00s2", "reverse"), "also when the peer posts the Hello");
	l := load(*c, *s, "conv\x00s1");
	check(l.has_session && l.suite == 2 && same(l.peer_root, k.root) && !l.key_changed, "the peer sees the unchanged root");
	// A suite 1 peer's Hello can't be answered: it has to update.
	vh := ask(*v, .Hello, peer = *s, id = "conv\x00s3");
	sa := ask(*s, .Accept, vh.packet, peer = *v, id = "conv\x00s3");
	check(sa.result == .Unsupported, tprint("a suite 1 peer's Hello is refused as Unsupported (%)", sa.result));
	// And the suite 1 peer can't answer ours.
	sh := ask(*s, .Hello, peer = *v, id = "conv\x00s4");
	va := ask(*v, .Accept, sh.packet, peer = *s, id = "conv\x00s4");
	check(sh.result == .Ok && va.result == .Unsupported, "and a suite 1 identity can't answer ours");
	stop(s.d); stop(c.d); stop(v.d);
	auth.free_log(*log);
	suite2.free_keys2(*k2);
}

Folder_Files :: struct { data: [..]string; }

// Every file under dir, trash included, as bytes.
folder_files :: (dir: string) -> Folder_Files {
	f: Folder_Files;
	visit_files(dir, true, *f, (info: *File_Visit_Info, f: *Folder_Files) {
		if info.is_directory return;
		data, ok := read_entire_file(info.full_name);
		if ok array_add(*f.data, data);
	});
	return f;
}

// Rotation destroys nothing (16.2): what the user could read stays readable, the old keys stay on disk, and the next
// message waits for a new handshake that the peer answers.
rotation_keeps_history :: (dir: string) {
	tag := tprint("%/history", dir);
	make_directory_if_it_does_not_exist(tag);
	kdir := tprint("%/keys", tag);
	make_directory_if_it_does_not_exist(kdir);
	exp := e2e.unix_seconds() * 1000 + 30 * 24 * 3600 * 1000;
	k := keys.generate("H");
	check(keys.save(kdir, k), "the identity is saved");
	log, lerr := auth.open_log(kdir, k, e2e.unix_seconds() * 1000);
	check(lerr == "", "with its log");
	s := make_client(tag, "s", e2e.identity_of(k), "sam");
	c := make_client(tag, "c", e2e.identity_of(v1_c), "carol");
	_, _, ok := connect(*s, *c);
	check(ok && talk(*s, *c, what = "before"), "a suite 1 session works before the rotation");
	old := send(*c, *s, "carol before");
	r1 := ask(*s, .Receive, old.packet, from = *c, peer = *c, at = "\x00dkeep1");
	check(r1.result == .Ok && r1.out_text == "carol before", "a message is read before");
	in_flight := send(*c, *s, "carol in flight");
	mine := send(*s, *c, "sam before");
	check(mine.result == .Ok, "and one of ours is sent");

	before := folder_files(kdir);
	check(keys.archive(kdir, k.root) && auth.rotate(*k, *log, .Signing, exp) && auth.rotate(*k, *log, .Exchange, exp), "Settings rotates the keys");
	check(keys.save(kdir, k) && auth.save_log(kdir, k.root, *log), "and saves them");
	leaves, lok := auth.genesis_leaves(*log);
	k2, err := suite2.identity_rotate(k, *leaves);
	check(lok && err == "" && suite2.identity_save(kdir, k2), "it moves to suite 2 and saves those keys");
	check(auth.sync_log2(kdir, *log, k, *k2, e2e.unix_seconds() * 1000) == "", "and the log records the move");
	after := folder_files(kdir);
	lost := 0;
	for b: before.data {
		found := false;
		for a: after.data if a == b { found = true; break; }
		// The log is the one file that grows in place: its old bytes are the start of the new file.
		if !found for a: after.data if a.count > b.count && begins_with(a, b) { found = true; break; }
		if !found lost += 1;
	}
	check(lost == 0, tprint("every file of the keys folder is still there, as it was or as the start of its successor (% gone)", lost));

	s.me = e2e.identity_of(k, *k2);
	again := ask(*s, .Receive, old.packet, from = *c, peer = *c, at = "\x00dkeep1");
	check(again.result == .Ok && again.out_text == "carol before", "a stored message is read again from the same delivery");
	late := receive(*s, in_flight.packet, *c);
	check(late.result == .Ok && late.out_text == "carol in flight", "one in flight on the old session opens");
	check(receive(*c, mine.packet, *s).out_text == "sam before", "and the peer opens ours");
	check(load(*s, *c).suite == 1, "the conversation is still on its suite 1 session");
	check(send(*s, *c, "too soon").result == .No_Session, "the rotated identity sends nothing on it: a new handshake comes first");
	check(e2e.needs_handshake(s.me, 1) && !e2e.needs_handshake(s.me, 2), "which the app can ask about");

	h := ask(*s, .Hello, peer = *c);
	shown := receive(*c, h.packet, *s);
	init := ask(*c, .Accept, h.packet, peer = *s);
	check(h.result == .Ok && shown.result == .Hello && shown.suite == 2 && init.result == .Ok, "it starts a new handshake and the peer answers");
	check(receive(*s, init.packet, *c).result == .Ok && load(*s, *c).suite == 2, "the conversation moves to suite 2");
	check(talk(*s, *c, what = "after"), "new messages flow both ways");
	again = ask(*s, .Receive, old.packet, from = *c, peer = *c, at = "\x00dkeep1");
	check(again.result == .Ok && again.out_text == "carol before", "old messages still read after the new handshake");
	stop(s.d); stop(c.d);
	auth.free_log(*log);
	suite2.free_keys2(*k2);
}

// An existing suite 1 session upgrades at the next Hello (16.9): old messages still open, new ones are suite 2.
upgrade :: (dir: string) {
	tag := tprint("%/upgrade", dir);
	make_directory_if_it_does_not_exist(tag);
	c1 := make_client(tag, "c", e2e.identity_of(v1_c), "carol");
	e1 := make_client(tag, "e", e2e.identity_of(v1_e), "erin");
	_, _, ok := connect(*e1, *c1);
	check(ok, "a suite 1 session is set up before the update");
	check(talk(*c1, *e1, what = "old"), "and works");
	l := load(*c1, *e1);
	check(l.suite == 1, "it is suite 1");
	verify := e2e.request(.Set_Verified, .{CARRIER, CONV, c1.party, e1.party, limit});
	verify.peer_root, verify.verified = v1_e.root, true;
	e2e.submit(c1.d, verify);
	wait(verify);
	lv := load(*c1, *e1);
	check(lv.verified && !lv.key_rotated && !lv.key_changed, "the peer is verified before it rotates");
	in_flight := send(*e1, *c1, "sent on the old session, not yet delivered");
	old_hello := ask(*e1, .Hello, peer = *c1, id = "conv\x00other");

	// Both update: the same databases, with suite 2 keys now present.
	c2 := Client.{d = c1.d, me = e2e.identity_of(v1_c, *key_c), party = c1.party};
	e2 := Client.{d = e1.d, me = e2e.identity_of(v1_e, *key_e), party = e1.party};
	h := ask(*e2, .Hello, peer = *c2);
	seen := receive(*c2, h.packet, *e2);
	check(seen.result == .Hello && seen.suite == 2 && !seen.accepted, "the updated peer's Hello is suite 2 and unanswered");
	check(load(*c2, *e2).suite == 1, "the conversation is still suite 1, so the Hello offers an upgrade");
	init := ask(*c2, .Accept, h.packet, peer = *e2);
	check(init.result == .Ok, "answering it");
	check(receive(*e2, init.packet, *c2).result == .Ok, "the Init opens");
	check(load(*c2, *e2).suite == 2, "the conversation is now suite 2");
	// The peer rotated under its own root: "keys rotated", not the root-changed warning, and still verified.
	check(seen.key_rotated && !seen.key_changed, "its Hello says the peer's keys rotated, not that its root changed");
	lr := load(*c2, *e2);
	check(lr.key_rotated && !lr.key_changed && lr.verified && same(lr.peer_root, v1_e.root), "the conversation shows rotated keys, still verified");
	check(load(*e2, *c2).key_rotated, "and so does the other side, whose peer rotated too");
	dismiss := e2e.request(.Set_Verified, .{CARRIER, CONV, c2.party, e2.party, limit});
	dismiss.peer_root, dismiss.verified = lr.peer_root, lr.verified;
	e2e.submit(c2.d, dismiss);
	wait(dismiss);
	lr = load(*c2, *e2);
	check(!lr.key_rotated && lr.verified, "dismissing the notice keeps the verification");
	check(talk(*c2, *e2, what = "rotated"), "and the session works");
	check(talk(*c2, *e2, what = "new"), "new messages work");
	nm := send(*c2, *e2, "after");
	check(nm.packet[0] == e2e.VERSION, "a message keeps version 4 framing whichever suite made its session");
	// What was in flight on the old session still opens: every earlier session stays readable.
	late := receive(*c2, in_flight.packet, *e2);
	check(late.result == .Ok && late.out_text == "sent on the old session, not yet delivered", "a message sent on the old session still opens");
	check(receive(*e2, nm.packet, *c2).out_text == "after", "and the new one");
	// The old suite 1 Hello, replayed now, is refused: no new suite 1 session.
	oc := ask(*c2, .Accept, old_hello.packet, peer = *e2, id = "conv\x00other");
	check(oc.result == .Unsupported, "a suite 1 Hello replayed after the upgrade is refused");
	stop(c1.d); stop(e1.d);
}

// Group chains (16.5): signed once with BLINCS for suite 2 sessions, as before for suite 1 ones.
groups :: (dir: string) {
	tag := tprint("%/groups", dir);
	make_directory_if_it_does_not_exist(tag);
	GROUP :: "group\x00conv";
	a := make_client(tag, "a", e2e.identity_v2_of(*key_a), "ann");
	c := make_client(tag, "c", e2e.identity_of(v1_c, *key_c), "cy");
	v := make_client(tag, "v", e2e.identity_of(v1_v), "vi");
	_, _, ok1 := connect(*a, *c, GROUP);
	_, _, ok2 := connect(*v, *c, GROUP);
	check(ok1 && ok2, "cy has a suite 2 session with ann and a suite 1 one with vi");

	gsend :: (c: *Client, members: []string, text: string) -> *e2e.Request {
		r := e2e.request(.Send, .{CARRIER, GROUP, c.party, "", limit}, text);
		r.me = c.me;
		for members array_add(*r.members, copy_string(it));
		e2e.submit(c.d, r);
		wait(r);
		return r;
	}
	grecv :: (c: *Client, packet: string, from: *Client) -> *e2e.Request {
		r := e2e.request(.Receive, .{CARRIER, GROUP, c.party, from.party, limit}, packet = packet);
		r.me, r.from, r.delivery = c.me, copy_string(from.party), copy_string(delivery());
		e2e.submit(c.d, r);
		wait(r);
		return r;
	}
	t0 := current_time_monotonic();
	first := gsend(*c, string.[a.party, v.party], "hello group");
	print("group first send: % ms\n", ms_since(t0));
	check(first.result == .Ok && first.packets.count == 3, tprint("the first send gives each member the chain, then the message (%)", first.packets.count));
	if first.packets.count == 3 {
		check(first.packets[0].count > crypto.BLINCS_SIGNATURE_BYTES, "ann's gift carries the BLINCS signature of the chain");
		check(first.packets[1].count < 2000, "and vi's, over a suite 1 session, doesn't");
		ga := grecv(*a, first.packets[0], *c);
		check(ga.result == .Ok && ga.content == .Sender_Key, tprint("ann opens the signed chain (%)", ga.result));
		gv := grecv(*v, first.packets[1], *c);
		check(gv.result == .Ok && gv.content == .Sender_Key, "vi opens the plain chain");
		ma := grecv(*a, first.packet, *c);
		mv := grecv(*v, first.packet, *c);
		check(ma.result == .Ok && ma.out_text == "hello group" && mv.result == .Ok && mv.out_text == "hello group", "both read the group message");
		later := gsend(*c, string.[a.party, v.party], "second");
		check(later.packets.count == 1, "later sends reuse the chain with no new signature");
		check(grecv(*a, later.packet, *c).out_text == "second" && grecv(*v, later.packet, *c).out_text == "second", "and open");
		t0 = current_time_monotonic();
		for 0..9 gsend(*c, string.[a.party, v.party], "bulk");
		print("group message send: % ms each\n", ms_since(t0) / 10);
	}

	// A signed chain that doesn't verify, and an unsigned one over a suite 2 session, are refused.
	pair := "pair\x00conv";
	_, _, ok3 := connect(*a, *c, pair);
	check(ok3, "a pair conversation of ann and cy");
	forged := e2e.request(.Send, .{CARRIER, pair, c.party, a.party, limit}, "");
	forged.me = c.me;
	forged.content = .Sender_Key_Signed;
	free(forged.text);
	forged.text = copy_string(cast(string) NewArray(e2e.SENDER_KEY_SIGNED_BYTES, u8,, temp));
	e2e.submit(c.d, forged);
	wait(forged);
	check(forged.result == .Ok, "(a chain with a zero signature goes out)");
	check(receive(*a, forged.packet, *c, pair).result == .Undecryptable, "a chain whose signature doesn't verify is refused");
	plain := e2e.request(.Send, .{CARRIER, pair, c.party, a.party, limit}, "");
	plain.me = c.me;
	plain.content = .Sender_Key;
	free(plain.text);
	plain.text = copy_string(cast(string) NewArray(e2e.SENDER_KEY_BYTES, u8,, temp));
	e2e.submit(c.d, plain);
	wait(plain);
	check(receive(*a, plain.packet, *c, pair).result == .Undecryptable, "an unsigned chain over a suite 2 session is refused");
	stop(a.d); stop(c.d); stop(v.d);
}
