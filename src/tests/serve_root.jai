// A server's root (Hosting 5): jai build.jai - run src/tests/serve_root.jai, then build/serve_root. A server gets a root
// whose authority log names its certificate and address; invites carry the root; a certificate change leaves the
// invite working; a rollback changes nothing; two histories block the server until its recovery key continues
// them; a rotation of the root's keys needs the owner and the recovery key; and an old invite still joins.
// Writes only under build/serve_root_test.
#import "Basic";
#import "File";
#import "File_Utilities";
#import "String";
#import "Base64";
crypto :: #import "crypto";
etf :: #import "etf";
http :: #import "http";
keys :: #import "keys";
auth :: #import "authority";
suite2 :: #import "suite2";
netio :: #import "netio";
serve :: #import "serve";
tls :: #import "tls";
witness :: #import "witness";
#if OS == .WINDOWS msvcprt :: #library,system,no_dll,link_always "msvcprt";

DIR :: "build/serve_root_test";

same :: (a: []u8, b: []u8) -> bool { return a.count == b.count && memcmp(a.data, b.data, a.count) == 0; }
same32 :: (a: [32]u8, b: [32]u8) -> bool { return memcmp(a.data, b.data, 32) == 0; }

nibble :: (c: u8) -> int {
	if c >= #char "0" && c <= #char "9" return c - #char "0";
	if c >= #char "a" && c <= #char "f" return c - #char "a" + 10;
	return -1;
}

unhex :: (s: string, out: []u8) -> bool {
	if s.count != 2 * out.count return false;
	for i: 0..out.count - 1 {
		hi, lo := nibble(s[2 * i]), nibble(s[2 * i + 1]);
		if hi < 0 || lo < 0 return false;
		out[i] = xx (hi << 4 | lo);
	}
	return true;
}

node :: (a: [32]u8, b: [32]u8) -> [32]u8 {
	ab: [64]u8;
	memcpy(ab.data, a.data, 32);
	memcpy(ab.data + 32, b.data, 32);
	return crypto.blake3_derive(auth.NODE_CONTEXT, ab);
}

// forge_rotate2 is what a server that accepted a plain rotation would publish: record plus a checkpoint the recovery key
// signs, adding a Rotate2 entry the way auth.sign2 would if it didn't refuse. Its roots are worked out here as a follower would.
forge_rotate2 :: (record: []u8, root: [32]u8, recovery: [crypto.BLINCS_PRIVATE_BYTES]u8, recovery_pub: []u8, new_pub: []u8) -> []u8 {
	l, ok := auth.load(root, record);
	if !ok return .[];
	entry := auth.rotate2_entry(false, new_pub);
	v := l.view;
	c := auth.Checkpoint.{root = root, sequence = v.checkpoint.sequence + 1, previous = v.hash, expiry = v.checkpoint.expiry, signer = .Recovery2};
	state := v.state;
	memcpy(state.key2[0].data, new_pub.data, auth.BLINCS_KEY);
	peaks := v.peaks;
	size := v.checkpoint.size;
	cur := crypto.blake3_derive(auth.LEAF_CONTEXT, entry);
	n := 0;
	for 0..63 if size & (cast(u64) 1 << it) n += 1;
	sz := size;
	while sz & 1 { n -= 1; cur = node(peaks[n], cur); sz >>= 1; }
	peaks[n] = cur;
	c.size = size + 1;
	c.history, c.state = auth.history_root(peaks, c.size), auth.state_root(*state);
	sig, sok := crypto.blincs_sign(recovery, recovery_pub, auth.checkpoint_message(c), .[]);
	if !sok return .[];
	b := auth.encode_checkpoint(c);
	bytes := NewArray(auth.CHECKPOINT_BYTES + auth.BLINCS_SIG, u8);
	memcpy(bytes.data, b.data, auth.CHECKPOINT_BYTES);
	memcpy(bytes.data + auth.CHECKPOINT_BYTES, sig.data, auth.BLINCS_SIG);
	auth.add(*l, entry);
	array_add(*l.signed, bytes);
	out := array_copy(auth.update(*l, 0));
	auth.free_log(*l);
	return out;
}

main :: () {
	failed := 0;
	check :: (ok: bool, what: string) #expand {
		if !ok { print("FAIL: %\n", what); `failed += 1; }
	}
	delete_directory(DIR);
	make_directory_if_it_does_not_exist(DIR, recursive = true);
	path := tprint("%/server.db", DIR);
	preset := suite2.identity_generate();
	now := serve.unix_ms();

	s, ok := serve.open(path);
	check(ok && serve.listen(s, 0), "open and listen");
	if failed exit(1);
	port := s.listener.port;
	why := serve.ensure_root(s, "127.0.0.1", port, *preset);
	check(why == "", tprint("ensure_root: %", why));
	if failed exit(1);
	root := serve.root_of(s);
	check(same32(root, preset.root), "the server's root is the identity's");
	check(same32(s.root.log.view.state.certificate, s.pin), "the log names the certificate");
	check(auth.address(*s.root.log.view.state, 4) == tprint("127.0.0.1:%", port), "the log names the address");

	// A root invite carries the root and a hint, and nothing about the certificate.
	owner_url := serve.invite_url(s, "127.0.0.1", port, serve.owner_invite(s));
	check(begins_with(owner_url, tprint("fc://%/", serve.root_hex(s))) && contains(owner_url, "?hint=127.0.0.1:"), tprint("the invite names the root: %", owner_url));
	check(!contains(owner_url, "@") && owner_url.count < 200, "the invite is short and has no certificate hash");
	inv, iok := serve.parse_invite(owner_url);
	check(iok && inv.has_root && same32(inv.root, root) && inv.host == "127.0.0.1" && inv.port == port, "it parses");
	for bad: string.["fc://", tprint("fc://%/abc", serve.root_hex(s)), tprint("fc://%/abc?hint=host", serve.root_hex(s)), tprint("fc://%/a$b?hint=h:1", serve.root_hex(s)),
			tprint("fc://%/abc?hint=h:0", serve.root_hex(s)), tprint("fc://%/abc?x=h:1", serve.root_hex(s)), tprint("fc://%/channels/1/2?hint=h:1", serve.root_hex(s))] {
		_, bok := serve.parse_invite(bad);
		check(!bok, tprint("refused: %", bad));
	}

	recs: serve.Records;
	alice := keys.generate("Alice");
	token, status, message, info := serve.member_login(inv, alice, "Alice", recs = *recs);
	check(token != "" && status == 200, tprint("joins by root: % %", status, message));
	check(same32(info.pin, s.pin), "pinned to the certificate its record names");
	check(witness.find(*recs.w, root) != null && !serve.records_forked(*recs, root), "the record is held");

	// An invite from before roots still joins, pinned to the certificate hash.
	old_url := serve.invite_url(s.pin, "127.0.0.1", port, serve.id_hex(s), serve.first_invite(s));
	old_inv, old_ok := serve.parse_invite(old_url);
	check(old_ok && !old_inv.has_root, "an old invite parses");
	token, status, message = serve.member_login(old_inv, keys.generate("Bob"), "Bob");
	check(token != "" && status == 200, tprint("an old invite joins: % %", status, message));

	// An invite for another root doesn't take this server's record.
	wrong := inv;
	wrong.root = keys.generate("Other").root;
	wrong.id_hex = keys.root_hex(wrong.root);
	token, status, message, info = serve.member_login(wrong, alice, "Alice", recs = *recs);
	check(token == "" && status == 0 && message != "",tprint("another root is refused: % %", status, message));

	// A root invite with no record store can't be followed.
	token, status, message = serve.member_login(inv, alice, "Alice");
	check(token == "" && status == 0, "a root invite needs a record store");

	first_record := array_copy(s.root.record);

	// A certificate change: the old pin breaks, the root invite doesn't.
	old_pin := s.pin;
	serve.stop(s);
	why = serve.renew_certificate(path);
	check(why == "", tprint("renew: %", why));
	s, ok = serve.open(path);
	check(ok && serve.listen(s, port), "reopen");
	if failed exit(1);
	why = serve.ensure_root(s, "127.0.0.1", s.listener.port);
	check(why == "", tprint("ensure_root again: %", why));
	check(!same32(s.pin, old_pin) && same32(s.root.keys.root, root), "a new certificate, the same root");
	check(same32(s.root.log.view.state.certificate, s.pin) && s.root.log.view.checkpoint.sequence >= 2, "the log names it");
	check(same32(s.root.log.view.state.owner, alice.root) && s.root.log.view.checkpoint.signer == .Recovery2, "the log names the owner, in a recovery-signed checkpoint");
	_, status, message = serve.member_login(old_inv, keys.generate("Bob"), "Bob");
	check(status == 0, "the old pin breaks");
	token, status, message, info = serve.member_login(inv, alice, "Alice", recs = *recs);
	check(token != "" && status == 200 && same32(info.pin, s.pin), tprint("the root invite still joins: % %", status, message));

	// Rollback: a server (or a man in the middle) shows the older record. The held history stands.
	good := s.root.record;
	s.root.record = first_record;
	r := serve.resolve_record(inv, *recs);
	check(r.ok && r.observation == .Older && same32(r.pin, s.pin), "an older record changes nothing");
	s.root.record = good;

	// What the client held survives a restart: put into a new store, an old record still changes nothing.
	{
		held := serve.records_export(*recs);
		check(held.count == 1 && same32(held[0].root, root), "one record held");
		fresh: serve.Records;
		check(serve.records_import(*fresh, held[0]), "imported");
		check(witness.observe(*fresh.w, root, first_record) == .Older, "after a restart an older record is still refused");
	}

	// Two histories: two checkpoints signed by the server's key at the same position.
	branch :: (s: *serve.Server, from: []u8, host: string) -> []u8 {
		l, lok := auth.load(s.root.keys.root, from);
		auth.add(*l, auth.address_entry(4, host));
		sok := auth.sign2(*l, s.root.keys.signing, s.root.keys.signing_pub, s.root.keys.cache, .Signing2, serve.unix_ms() + auth.LOG_LIFETIME);
		u := ifx lok && sok then array_copy(auth.update(*l, 0)) else .[];
		auth.free_log(*l);
		return u;
	}
	one := branch(s, good, "192.0.2.1:7000");
	two := branch(s, good, "192.0.2.2:7000");
	check(one.count && two.count && !same(one, two), "two branches");
	s.root.record = one;
	r = serve.resolve_record(inv, *recs);
	check(r.ok && r.observation == .Advanced, "the first branch advances the record");
	s.root.record = two;
	r = serve.resolve_record(inv, *recs);
	check(!r.ok && r.forked && contains(r.message, "two histories"), tprint("two histories block the server: %", r.message));
	check(serve.records_forked(*recs, root), "the witness holds the evidence");
	token, status, message, info = serve.member_login(inv, alice, "Alice", recs = *recs);
	check(token == "" && status == 0 && info.forked, "no login while forked");
	{
		held := serve.records_export(*recs);
		fresh: serve.Records;
		check(serve.records_import(*fresh, held[0]) && serve.records_forked(*fresh, root), "the block is kept across a restart");
	}
	longer := branch(s, one, "192.0.2.1:7001");
	s.root.record = longer;
	r = serve.resolve_record(inv, *recs);
	check(!r.ok && r.forked, "a longer branch doesn't settle it");

	// The recovery key signs a continuation of both.
	// From the genesis alone: only a history the recovery key signs from the anchor replaces a branch it didn't see.
	full, fok := auth.load(root, good);
	check(fok, "load the record");
	// The anchor is the last recovery-signed checkpoint the client saw: the one that named the owner.
	cont, cok := auth.load(root, auth.update_to(*full, 0, cast(int) full.view.checkpoint.sequence));
	auth.free_log(*full);
	check(cok, "load the anchor");
	auth.add(*cont, auth.certificate_entry(s.pin));
	auth.add(*cont, auth.address_entry(4, tprint("127.0.0.1:%", port)));
	check(auth.sign2(*cont, s.root.keys.recovery, s.root.keys.recovery_pub, .[], .Recovery2, now + auth.LOG_LIFETIME), "the recovery key signs");
	s.root.record = array_copy(auth.update(*cont, 0));
	auth.free_log(*cont);
	r = serve.resolve_record(inv, *recs);
	check(r.ok && r.observation == .Resolved && !serve.records_forked(*recs, root), tprint("the recovery key settles it: %", r.message));
	s.root.record = good;

	// Rotating the root's keys takes the recovery key and the owner (Alice, who joined first), who signs with her
	// identity's key and hands over her own log, which names that key. Followers take the new key from the
	// recovery-signed checkpoint, and check the owner's approval themselves.
	old_keys := s.root.keys;
	old_keys.cache = array_copy(s.root.keys.cache);
	alog, alok := auth.create(alice, now + auth.LOG_LIFETIME);
	check(alok, "the owner's own log");
	aproof := array_copy(auth.update(*alog, 0));
	msg, rwhy := serve.root_rotate_begin(s, false);
	check(rwhy == "" && msg.count > 0, "a rotation begins");
	rwhy = serve.root_rotate_finish(s, .[], .[]);
	check(rwhy != "", "no owner signature: refused");
	msg, rwhy = serve.root_rotate_begin(s, false);
	bob := keys.generate("Bob");
	blog, _ := auth.create(bob, now + auth.LOG_LIFETIME);
	rwhy = serve.root_rotate_finish(s, crypto.slhdsa_sign(bob.signing, serve.ROTATE_CONTEXT, msg), array_copy(auth.update(*blog, 0)));
	check(rwhy != "", "a signature by another member, with his own log: refused");
	msg, rwhy = serve.root_rotate_begin(s, false);
	rwhy = serve.root_rotate_finish(s, crypto.slhdsa_sign(bob.signing, serve.ROTATE_CONTEXT, msg), aproof);
	check(rwhy != "", "a signature by another member, with the owner's log: refused");
	check(same(s.root.record, good), "a refused rotation changes nothing");
	msg, rwhy = serve.root_rotate_begin(s, false);
	rwhy = serve.root_rotate_finish(s, crypto.slhdsa_sign(alice.signing, serve.ROTATE_CONTEXT, msg), aproof);
	check(rwhy == "", tprint("the owner approves: %", rwhy));
	check(!same(s.root.keys.signing_pub, old_keys.signing_pub) && same32(s.root.keys.root, root), "new signing key, same root");
	recs2: serve.Records;
	witness.observe(*recs2.w, root, good);
	token, status, message, info = serve.member_login(inv, alice, "Alice", recs = *recs2);
	check(token != "" && status == 200, tprint("a client holding the old record follows the rotation: % %", status, message));
	held_log, hok := auth.load(root, s.root.record);
	check(hok && held_log.view.checkpoint.signer == .Recovery2 && same32(held_log.view.state.owner, alice.root), "the recovery key signed it, and the log still names the owner");
	auth.free_log(*held_log);
	// A thief with the server file holds the recovery key but not the owner's: the server software would refuse, but
	// a rotation signed without the owner's approval, put in the record by hand, is refused by the client too.
	{
		_, thief_pub := crypto.blincs_generate();
		forged := forge_rotate2(s.root.record, root, s.root.keys.recovery, s.root.keys.recovery_pub, thief_pub);
		check(forged.count > 0, "a forged rotation");
		kept := s.root.record;
		s.root.record = forged;
		r = serve.resolve_record(inv, *recs2);
		check(!r.ok && r.observation == .Invalid && !r.forked, tprint("a client refuses a rotation without the owner's signature: %", r.message));
		fresh: serve.Records;
		check(witness.observe(*fresh.w, root, kept) == .New && witness.observe(*fresh.w, root, forged) == .Invalid, "so does a client that held only the honest record");
		f := auth.follow(root);
		check(auth.accept(*f, kept, now) == .Ok && auth.accept(*f, forged, now) == .Malformed, "and so does a follower");
		s.root.record = kept;
	}
	// The new key signs on; the old one doesn't.
	next := branch(s, s.root.record, "192.0.2.3:7000");
	check(next.count > 0, "the new signing key signs");
	l, lok := auth.load(root, s.root.record);
	auth.add(*l, auth.address_entry(4, "192.0.2.4:7000"));
	check(auth.sign2(*l, old_keys.signing, old_keys.signing_pub, old_keys.cache, .Signing2, now + auth.LOG_LIFETIME) == false, "the old signing key can no longer sign");
	auth.free_log(*l);
	// The owner's route: begin, sign, finish, over TLS.
	{
		tcp, derr := netio.dial_tcp("127.0.0.1", s.listener.port);
		session, _, terr := tls.connect(netio.tcp_stream(tcp), .{alpn = .[serve.ALPN], server_name = serve.root_hex(s,, temp), pin = s.pin});
		check(session != null, "connect for the owner's route");
		if session {
			h: http.H1_Conn;
			http.h1_init(*h, tls.stream(session));
			post :: (body: string, who: string) -> int, string #expand {
				headers: [..]http.Header;
				headers.allocator = temp;
				if who array_add(*headers, .{"authorization", who});
				array_add(*headers, .{"Content-Type", "application/json"}, .{"Content-Length", tprint("%", body.count)});
				resp := http.h1_round_trip(*`h, .{method = "POST", path = serve.ROTATE_PATH, authority = serve.root_hex(`s,, temp), body = cast([]u8) body, headers = headers});
				return resp.status, copy_string(cast(string) resp.body,, temp);
			}
			st, body := post("{}", "");
			check(st == 401, tprint("the route needs a session: %", st));
			st, body = post("{}", token);
			check(st == 200 && contains(body, "message"), tprint("the owner begins: % %", st, body));
			v := etf.from_json(body,, temp);
			m: [..]u8;
			m.allocator = temp;
			hexs := etf.map_get(v.map, "message").s;
			for 0..hexs.count / 2 - 1 { b: [1]u8; unhex(slice(hexs, 2 * it, 2), b); array_add(*m, b[0]); }
			sig := crypto.slhdsa_sign(alice.signing, serve.ROTATE_CONTEXT, m);
			st, body = post(tprint("{\"sig\": \"%\", \"proof\": \"%\"}", base64_encode(cast(string) sig,, temp), base64_encode(cast(string) aproof,, temp)), token);
			check(st == 200, tprint("the owner finishes: % %", st, body));
			tls.close(session);
		}
	}

	// The server's owner changes hands inside the server (Carol is made the owner on the file, as -owner:<key> does).
	// The record still names Alice, so only Alice's approval rotates the root, and ratifying the transfer takes it too.
	carol := keys.generate("Carol");
	carol_inv, _ := serve.parse_invite(serve.invite_url(s, "127.0.0.1", s.listener.port, serve.first_invite(s)));
	token, status, message = serve.member_login(carol_inv, carol, "Carol", recs = *recs2);
	check(token != "" && status == 200, tprint("Carol joins: % %", status, message));
	okc, cmsg := serve.set_owner_key(s, keys.root_hex(carol.root));
	check(okc, tprint("Carol owns the server on the file: %", cmsg));
	clog, _ := auth.create(carol, now + auth.LOG_LIFETIME);
	cproof := array_copy(auth.update(*clog, 0));
	msg, rwhy = serve.root_rotate_begin(s, false);
	rwhy = serve.root_rotate_finish(s, crypto.slhdsa_sign(carol.signing, serve.ROTATE_CONTEXT, msg), cproof);
	check(rwhy != "", "the new owner can't rotate while the record names the old one");
	msg, rwhy = serve.root_owner_begin(s);
	check(rwhy == "" && msg.count > 0, tprint("an owner change begins: %", rwhy));
	rwhy = serve.root_rotate_finish(s, crypto.slhdsa_sign(carol.signing, serve.ROTATE_CONTEXT, msg), cproof);
	check(rwhy != "" && same32(s.root.log.view.state.owner, alice.root), "the new owner can't ratify her own transfer");
	msg, rwhy = serve.root_owner_begin(s);
	rwhy = serve.root_rotate_finish(s, crypto.slhdsa_sign(alice.signing, serve.ROTATE_CONTEXT, msg), aproof);
	check(rwhy == "" && same32(s.root.log.view.state.owner, carol.root), tprint("the old owner ratifies the transfer: %", rwhy));
	_, rwhy = serve.root_owner_begin(s);
	check(rwhy != "", "nothing more to ratify");
	{
		f := auth.follow(root);
		check(auth.accept(*f, s.root.record, now) == .Ok && same32(f.current.state.owner, carol.root), "a follower takes the transfer");
	}
	msg, rwhy = serve.root_rotate_begin(s, true);
	rwhy = serve.root_rotate_finish(s, crypto.slhdsa_sign(alice.signing, serve.ROTATE_CONTEXT, msg), aproof);
	check(rwhy != "", "the old owner no longer approves a rotation");
	msg, rwhy = serve.root_rotate_begin(s, true);
	rwhy = serve.root_rotate_finish(s, crypto.slhdsa_sign(carol.signing, serve.ROTATE_CONTEXT, msg), cproof);
	check(rwhy == "", tprint("the new owner does: %", rwhy));

	// A server with no owner rotates on the file holder's word alone: the way back when the owner lost their keys.
	path2 := tprint("%/server2.db", DIR);
	s2, ok2 := serve.open(path2);
	check(ok2 && serve.ensure_root(s2, "", 0, *preset) == "", "a second server");
	msg, rwhy = serve.root_rotate_begin(s2, true);
	rwhy = serve.root_rotate_finish(s2, .[], .[]);
	check(rwhy == "", tprint("no owner: the recovery key alone rotates: %", rwhy));
	serve.stop(s2);

	serve.stop(s);
	if failed { print("serve_root: % failed\n", failed); exit(1); }
	print("serve_root: ok\n");
}
