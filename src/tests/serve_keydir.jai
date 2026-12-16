// Key directory and names through a host's DHT node (Federation 8 and 2): jai build.jai - run src/tests/serve_keydir.jai,
// then build/serve_keydir. Two servers, each with a DHT node on loopback UDP (B joins through A). A member publishes
// her bundle through A and a member of B fetches it; a lying host's bundle, a rollback, a floor, caps and a forged
// publish are refused. Writes only under build/serve_keydir_test.
#import "Basic";
#import "File";
#import "File_Utilities";
#import "Random";
#import "String";
#import "Base64";
crypto :: #import "crypto";
dht :: #import "dht";
e2e :: #import "e2e";
keydir :: #import "keydir";
keys :: #import "keys";
auth :: #import "authority";
names :: #import "names";
suite2 :: #import "suite2";
serve :: #import "serve";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32";
}

DIR :: "build/serve_keydir_test";
failed := 0;
check :: (ok: bool, what: string, loc := #caller_location) {
	if !ok { print("FAIL: % (line %)\n", what, loc.line_number); failed += 1; }
}
wait :: (j: *e2e.Job) { while !e2e.is_done(j) sleep_milliseconds(1); }
wall :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970); }

directory :: (d: *e2e.Db, me: e2e.Identity) -> string {
	conv := e2e.Conversation.{"", "", "", "", 0};
	r := e2e.request(.Directory, conv);
	r.me = me;
	e2e.submit(d, r);
	wait(r);
	if r.result != .Ok { print("directory failed: %\n", r.result); return ""; }
	return copy_string(r.packet);
}

Host :: struct { s: *serve.Server; inv: serve.Invite; port: int; token: string; }

start :: (name: string, dht_port: int, seeds: string, first: bool) -> *serve.Server {
	s, ok := serve.open(tprint("%/%.db", DIR, name));
	check(ok && serve.listen(s, 0), tprint("% opens", name));
	why := serve.start_dht(s, dht_port, "127.0.0.1", seeds);
	check(why == "", tprint("% DHT: %", name, why));
	check(serve.ensure_root(s, "127.0.0.1", s.listener.port) == "", tprint("% root", name));
	return s;
}

main :: () {
	delete_directory(DIR);
	make_directory_if_it_does_not_exist(DIR, recursive = true);
	seed: u64;
	crypto.random_bytes(.{8, cast(*u8) *seed});
	random_seed(seed);
	base := 40000 + cast(int) (random_get() % 20000);

	sa := start("a", base, "", true);
	if failed exit(1);
	seed_line := tprint("% 0 127.0.0.1:%", keys.root_hex(sa.dht.node.self.root), base);
	sb := start("b", base + 1, seed_line, false);
	if failed exit(1);

	k_alice := suite2.identity_generate();
	log, lok := auth.create2(*k_alice, serve.unix_ms() + auth.LOG_LIFETIME);
	check(lok, "alice's log");
	alice_log := array_copy(auth.update(*log, 0));
	recs: serve.Records;
	kp: keys.Keypair;
	kp.root = k_alice.root;
	inv_a, _ := serve.parse_invite(serve.invite_url(sa, "127.0.0.1", sa.listener.port, serve.owner_invite(sa)));
	a_token, status, message := serve.member_login(inv_a, kp, "Alice", alice_log, *k_alice, recs = *recs);
	check(a_token != "" && status == 200, tprint("alice joins A: % %", status, message));
	inv_b, _ := serve.parse_invite(serve.invite_url(sb, "127.0.0.1", sb.listener.port, serve.first_invite(sb)));
	bob := keys.generate("Bob");
	b_token, bstatus, bmessage := serve.member_login(inv_b, bob, "Bob", recs = *recs);
	check(b_token != "" && bstatus == 200, tprint("bob joins B: % %", bstatus, bmessage));
	if failed exit(1);

	pa, pb := sa.pin, sb.pin;
	ap, bp := sa.listener.port, sb.listener.port;

	// Alice's bundle, made as the app does (a Directory request on the e2e thread).
	d := e2e.start(tprint("%/alice.db", DIR));
	me := e2e.identity_v2_of(*k_alice);
	bundle1 := directory(d, me);
	check(bundle1 != "", "a bundle");
	b1, ok1 := e2e.parse_bundle2(xx bundle1, wall());
	check(ok1, "the bundle verifies");
	bundle2 := directory(d, me);
	b2, ok2 := e2e.parse_bundle2(xx bundle2, wall());
	check(ok2 && b2.seq > b1.seq, "a second bundle has a higher seq");

	// No token, a junk token and a bundle that isn't the member's own are refused.
	st, _ := serve.chain_request("127.0.0.1", ap, pa, inv_a.id_hex, "GET", tprint("%/%", serve.KEYDIR_PATH, keys.root_hex(k_alice.root)), "", "");
	check(st == 401, tprint("no token: %", st));
	check(!serve.keydir_put("127.0.0.1", bp, pb, inv_b.id_hex, b_token, xx bundle1), "bob can't file alice's bundle");
	check(!serve.keydir_put("127.0.0.1", ap, pa, inv_a.id_hex, a_token, xx "junk"), "junk isn't filed");
	big := NewArray(dht.MAX_VALUE + 1, u8);
	check(!serve.keydir_put("127.0.0.1", ap, pa, inv_a.id_hex, a_token, big), "a bundle over the cap isn't filed");
	forged := array_copy(cast([]u8) bundle2);
	forged[forged.count / 2] ^= 1;
	check(!serve.keydir_put("127.0.0.1", ap, pa, inv_a.id_hex, a_token, forged), "a flipped byte isn't filed");

	// Alice files the bundle through A; Bob, on B, reads it and checks it again.
	check(serve.keydir_put("127.0.0.1", ap, pa, inv_a.id_hex, a_token, xx bundle1), "alice files her bundle through A");
	got, bytes, res, st2 := serve.keydir_get("127.0.0.1", bp, pb, inv_b.id_hex, b_token, k_alice.root, 0);
	check(res == .Ok && st2 == 200 && got.seq == b1.seq, tprint("bob reads it through B: % %", res, st2));

	// A newer bundle replaces it; an older one can't take its place.
	check(serve.keydir_put("127.0.0.1", ap, pa, inv_a.id_hex, a_token, xx bundle2), "the newer bundle is filed");
	got, bytes, res, st2 = serve.keydir_get("127.0.0.1", ap, pa, inv_a.id_hex, a_token, k_alice.root, 0);
	check(res == .Ok && got.seq == b2.seq, "the newer one is served");
	stored := serve.keydir_put("127.0.0.1", ap, pa, inv_a.id_hex, a_token, xx bundle1);
	got, bytes, res, st2 = serve.keydir_get("127.0.0.1", ap, pa, inv_a.id_hex, a_token, k_alice.root, 0);
	check(res == .Ok && got.seq == b2.seq, tprint("the older bundle didn't replace it (put %)", stored));

	// What a lying host can hand back: the client's checks.
	got, bytes, res, st2 = serve.keydir_get("127.0.0.1", ap, pa, inv_a.id_hex, a_token, k_alice.root, b2.seq + 1);
	check(res == .Rolled_Back, tprint("a copy below the floor is refused: %", res));
	other := suite2.identity_generate();
	got, bytes, res, st2 = serve.keydir_get("127.0.0.1", ap, pa, inv_a.id_hex, a_token, other.root, 0);
	check(res == .Not_Found, tprint("an unknown root has none: %", res));
	_, r1 := keydir.check(xx bundle2, other.root, 0, wall());
	check(r1 == .Invalid, "a bundle served for another root is refused");
	_, r2 := keydir.check(forged, k_alice.root, 0, wall());
	check(r2 == .Invalid, "a forged bundle is refused");
	_, r3 := keydir.check(xx bundle1, k_alice.root, b2.seq, wall());
	check(r3 == .Rolled_Back, "a replayed older bundle is refused");
	_, r4 := keydir.check(xx bundle2, k_alice.root, b2.seq, wall() + 60 * 24 * 3600 * 1000);
	check(r4 == .Invalid, "an expired bundle is refused");
	_, r5 := keydir.check(.[], k_alice.root, 0, wall());
	check(r5 == .Invalid, "nothing is refused");

	// A session starts from what Bob read.
	p: e2e.Packet;
	got, bytes, res, st2 = serve.keydir_get("127.0.0.1", bp, pb, inv_b.id_hex, b_token, k_alice.root, 0);
	check(res == .Ok && e2e.bundle2_hello(*got, 0, *p), "a Hello comes out of the fetched bundle");

	// Names: Alice issues a grant to Bob's root; Bob fetches it through B and checks it with her log.
	spec := names.Spec.{label = "friend", child = bob.root, issued = wall() - 600000, expiry = wall() + 30 * 24 * 3600 * 1000};
	grant := names.issue2(*k_alice, spec);
	check(serve.names_put("127.0.0.1", ap, pa, inv_a.id_hex, a_token, grant, alice_log), "alice files a grant");
	check(!serve.names_put("127.0.0.1", bp, pb, inv_b.id_hex, b_token, grant, alice_log), "bob can't file alice's grant");
	value := serve.names_fetch("127.0.0.1", bp, pb, inv_b.id_hex, b_token, k_alice.root, "friend");
	c, nres := names.check_proof(value, k_alice.root, 0, wall());
	check(nres == .Ok && c.d.label == "friend", tprint("bob reads the grant through B: %", nres));
	check(serve.names_fetch("127.0.0.1", bp, pb, inv_b.id_hex, b_token, k_alice.root, "nobody").count == 0, "an unknown label has none");
	long := alloc_string(300);
	for 0..299 long[it] = #char "a";
	check(serve.names_fetch("127.0.0.1", bp, pb, inv_b.id_hex, b_token, k_alice.root, long).count == 0, "a label over the cap is refused");

	// Resolving through hosts, as the app does (serve.names_source): the host's answer is checked again, a host that
	// errs is skipped, and one that lies is refused.
	bad_host := serve.Names_Host.{"127.0.0.1", bp, pb, inv_b.id_hex, "not-a-token"};
	good_host := serve.Names_Host.{"127.0.0.1", bp, pb, inv_b.id_hex, b_token};
	both: []serve.Names_Host = .[bad_host, good_host];
	only_bad: []serve.Names_Host = .[bad_host];
	ctx: names.Context;
	ctx.source = serve.names_source(*both);
	got_name, nr := names.resolve(*ctx, k_alice.root, "Friend", names.REC_SERVER, wall());
	check(nr == .Ok && memcmp(got_name.root.data, bob.root.data, 32) == 0, tprint("alice/friend resolves to bob's root through B: %", nr));
	ctx.source = serve.names_source(*only_bad);
	_, nr = names.resolve(*ctx, k_alice.root, "friend", names.REC_SERVER, wall());
	check(nr == .Not_Found, tprint("a host that refuses gives nothing: %", nr));
	ctx.source = serve.names_source(*both);
	_, nr = names.resolve(*ctx, k_alice.root, "nobody", names.REC_SERVER, wall());
	check(nr == .Not_Found, tprint("an unknown name isn't found: %", nr));

	Liar :: struct { real: names.Source; mode: int; swap: []u8; }
	lying :: (user: *void, issuer: [32]u8, label: string) -> []u8 {
		l := cast(*Liar) user;
		if l.mode == 3 || l.mode == 4 return l.swap;
		blob := l.real.fetch(l.real.user, issuer, label);
		if !blob.count return blob;
		out := array_copy(blob);
		if l.mode == 1 out[20] ^= 1;                 // A byte of the grant itself.
		if l.mode == 2 out[out.count - 7] ^= 1;      // A byte of the issuer's log.
		return out;
	}
	liar := Liar.{real = serve.names_source(*both)};
	ctx.source = .{*liar, lying};
	for mode: 0..4 {
		liar.mode = mode;
		if mode == 3 {
			other_grant := names.issue2(*k_alice, .{label = "other", child = bob.root, issued = wall() - 600000, expiry = wall() + 30 * 24 * 3600 * 1000});
			liar.swap = array_copy(names.pack_proof(other_grant, alice_log));
		}
		if mode == 4 {
			k_mallory := suite2.identity_generate();
			mlog, mok := auth.create2(*k_mallory, serve.unix_ms() + auth.LOG_LIFETIME);
			check(mok, "mallory's log");
			mgrant := names.issue2(*k_mallory, .{label = "friend", child = k_mallory.root, issued = wall() - 600000, expiry = wall() + 30 * 24 * 3600 * 1000});
			liar.swap = array_copy(names.pack_proof(mgrant, auth.update(*mlog, 0)));
		}
		_, nr = names.resolve(*ctx, k_alice.root, "friend", names.REC_SERVER, wall());
		if mode == 0 check(nr == .Ok, tprint("an honest relay still resolves: %", nr));
		else check(nr != .Ok, tprint("lie %: %", mode, nr));
	}
	check(nr == .Bad_Log || nr == .Malformed, tprint("another identity's grant under alice's name is refused: %", nr));

	// A name pinned to bob's root is reported as repointed when alice's newer grant leads elsewhere.
	carol_root := suite2.identity_generate().root;
	ctx.source = serve.names_source(*both);
	check(names.pin(*ctx, k_alice.root, "friend", bob.root), "a name is pinned");
	newer := names.issue2(*k_alice, .{label = "friend", child = carol_root, seq = 2, issued = wall() - 600000, expiry = wall() + 30 * 24 * 3600 * 1000});
	check(serve.names_put("127.0.0.1", ap, pa, inv_a.id_hex, a_token, newer, alice_log), "alice files a newer grant");
	got_name, nr = names.resolve(*ctx, k_alice.root, "friend", names.REC_SERVER, wall());
	check(nr == .Repointed, tprint("a pinned name that now leads elsewhere is reported: %", nr));
	ctx.pins.count = 0;
	got_name, nr = names.resolve(*ctx, k_alice.root, "friend", names.REC_SERVER, wall());
	check(nr == .Ok && memcmp(got_name.root.data, carol_root.data, 32) == 0, tprint("unpinned, the newer grant is followed: %", nr));

	// Invites carry anchor and name; the hint stays first and a name that is cut short is refused.
	base_url := serve.invite_url_root(bob.root, "127.0.0.1", 7000, "abc123");
	named := serve.invite_url_named(base_url, k_alice.root, "my-server/café &x");
	pinv, pok := serve.parse_invite(named);
	check(pok && pinv.port == 7000 && pinv.host == "127.0.0.1" && pinv.code == "abc123", "a named invite still parses");
	an, apath, nok := serve.invite_name(named);
	check(nok && apath == "my-server/café &x" && memcmp(an.data, k_alice.root.data, 32) == 0, tprint("the name comes back: %", apath));
	_, _, nok = serve.invite_name(base_url);
	check(!nok, "an invite with no name has none");
	serve.invite_name(slice(named, 0, named.count - 1));
	_, _, nok = serve.invite_name(tprint("%1%2", base_url, "&name=a%2"));
	check(!nok, "a damaged escape is refused");

	// The About Me line that ties a Discord account to a root.
	line := keydir.fingerprint_line(k_alice.root);
	check(line.count == keydir.FINGERPRINT_TAG.count + 43, "a line is the tag and 43 characters");
	fr, fok := keydir.fingerprint_root(tprint("hi there\n% \nbye", line));
	check(fok && memcmp(fr.data, k_alice.root.data, 32) == 0, "the line is read back from a bio");
	_, fok = keydir.fingerprint_root(slice(line, 0, line.count - 1));
	check(!fok, "a short line is refused");
	_, fok = keydir.fingerprint_root(tprint("fastcord:%", "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"));
	check(!fok, "a line with other characters is refused");
	loose := copy_string(line);
	loose[loose.count - 1] = ifx loose[loose.count - 1] == #char "A" then cast(u8) #char "B" else cast(u8) #char "A";
	lr, lrok := keydir.fingerprint_root(loose);
	check(!lrok || memcmp(lr.data, k_alice.root.data, 32) != 0, "a changed last character isn't read as her root");
	fr, fok = keydir.fingerprint_root(tprint("fastcord:short fastcord:x %", line));
	check(fok && memcmp(fr.data, k_alice.root.data, 32) == 0, "a later good line is found after a bad one");
	_, fok = keydir.fingerprint_root("");
	check(!fok, "no bio, no root");

	// A host with no DHT node says so.
	sc, okc := serve.open(tprint("%/c.db", DIR));
	check(okc && serve.listen(sc, 0), "C opens");
	inv_c, _ := serve.parse_invite(serve.invite_url(sc, "127.0.0.1", sc.listener.port, serve.first_invite(sc)));
	carol := keys.generate("Carol");
	c_token, cstatus, _ := serve.member_login(inv_c, carol, "Carol", recs = *recs);
	check(cstatus == 200, "carol joins C");
	_, bytes, res, st2 = serve.keydir_get("127.0.0.1", sc.listener.port, sc.pin, inv_c.id_hex, c_token, k_alice.root, 0);
	check(res == .Not_Found && st2 == 501, tprint("a host with no node answers 501: %", st2));

	if failed { print("serve_keydir: % failed\n", failed); exit(1); }
	print("serve_keydir: all passed\n");
}
