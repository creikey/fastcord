// Signed messages on a hosted server (Hosting 5): jai build.jai - run src/tests/serve_signed.jai, then
// build/serve_signed. A member publishes an LMS chain under their suite 2 identity; the posts they sign verify for
// others; the host can't forge, move or alter one, and a chain used twice is dropped.
// Writes only under build/serve_signed_test.
#import "Basic";
#import "File";
#import "File_Utilities";
#import "String";
#import "Base64";
crypto :: #import "crypto";
e2e :: #import "e2e";
etf :: #import "etf";
http :: #import "http";
keys :: #import "keys";
auth :: #import "authority";
suite2 :: #import "suite2";
netio :: #import "netio";
serve :: #import "serve";
tls :: #import "tls";
#if OS == .WINDOWS msvcprt :: #library,system,no_dll,link_always "msvcprt";

DIR :: "build/serve_signed_test";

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

main :: () {
	failed := 0;
	check :: (ok: bool, what: string) #expand {
		if !ok { print("FAIL: %\n", what); `failed += 1; }
	}
	delete_directory(DIR);
	make_directory_if_it_does_not_exist(DIR, recursive = true);
	k2 := suite2.identity_generate();
	log, lok := auth.create2(*k2, serve.unix_ms() + auth.LOG_LIFETIME);
	check(lok, "alice's log");
	alice_log := array_copy(auth.update(*log, 0));
	home := e2e.lms_home_open(tprint("%/keys", DIR));
	check(home.ok, "an LMS home");

	s, ok := serve.open(tprint("%/server.db", DIR));
	check(ok && serve.listen(s, 0), "open");
	if failed exit(1);
	check(serve.ensure_root(s, "127.0.0.1", s.listener.port) == "", "a root");
	root := serve.root_of(s);
	inv, _ := serve.parse_invite(serve.invite_url(s, "127.0.0.1", s.listener.port, serve.owner_invite(s)));
	recs: serve.Records;
	// Alice logs in with her suite 2 keys (a native identity: a Keypair holding only the root).
	kp: keys.Keypair;
	kp.root = k2.root;
	a_token, status, message := serve.member_login(inv, kp, "Alice", alice_log, *k2, recs = *recs);
	check(a_token != "" && status == 200, tprint("alice joins: % %", status, message));
	inv2, _ := serve.parse_invite(serve.invite_url(s, "127.0.0.1", s.listener.port, serve.first_invite(s)));
	bob := keys.generate("Bob");
	b_token, bstatus, bmessage := serve.member_login(inv2, bob, "Bob", recs = *recs);
	check(b_token != "" && bstatus == 200, tprint("bob joins: % %", bstatus, bmessage));
	if failed exit(1);

	// Alice's session came from the fc/2 handshake, so this connection first proves it holds her session's key.
	session := serve.dial_member("127.0.0.1", s.listener.port, s.pin, inv.id_hex, a_token);
	check(session != null, "a connection that shows alice's session key");
	if failed exit(1);
	h: http.H1_Conn;
	http.h1_init(*h, tls.stream(session));
	rest :: (method: string, path: string, body: string, token: string) -> int, string #expand {
		headers: [..]http.Header;
		headers.allocator = temp;
		if token array_add(*headers, .{"authorization", token});
		if body array_add(*headers, .{"Content-Type", "application/json"}, .{"Content-Length", tprint("%", body.count)});
		resp := http.h1_round_trip(*`h, .{method = method, path = path, authority = `inv.id_hex, body = cast([]u8) body, headers = headers});
		return resp.status, copy_string(cast(string) resp.body,, temp);
	}
	field :: (body: string, name: string) -> etf.Value {
		v := etf.from_json(body,, temp);
		if v.kind != .Map return .{};
		f, _ := etf.map_get(v.map, name);
		return f;
	}

	body: string;
	status, body = rest("POST", tprint("/api/v9/guilds/%/channels", s.guild), "{\"name\": \"signed\", \"type\": 0}", a_token);
	channel, _ := string_to_int(field(body, "id").s, T = u64);
	check(status == 201 && channel != 0, tprint("a channel: % %", status, body));

	// Alice makes a chain and files it; Bob can't file hers, and a chain for another server is refused.
	sg := serve.make_chain(home, *k2, alice_log, root);
	check(sg != null, "a chain");
	b64 := base64_encode(cast(string) sg.record,, temp);
	status, body = rest("PUT", serve.CHAINS_PATH, tprint("{\"record\": \"%\"}", b64), a_token);
	check(status == 200, tprint("alice files her chain: % %", status, body));
	status, body = rest("PUT", serve.CHAINS_PATH, tprint("{\"record\": \"%\"}", b64), b_token);
	check(status == 400, tprint("bob can't file it: %", status));
	_, good := serve.verify_chain_record(sg.record, keys.generate("X").root, serve.unix_ms() / 1000);
	check(!good, "a chain made for one server isn't good for another");
	status, body = rest("PUT", serve.CHAINS_PATH, "{\"record\": \"AAAA\"}", a_token);
	check(status == 400, "a junk record is refused");

	// A fresh chain isn't due for renewal; one within 4 hours of its expiry, or with no chain at all, is.
	check(!serve.signer_renew_due(sg), "a fresh chain isn't due for renewal");
	sg.chain.expiry = serve.unix_ms() / 1000 + 3 * 60 * 60;
	check(serve.signer_renew_due(sg) && serve.signer_usable(sg), "a chain 3 hours from expiry is due but still signs");
	sg.chain.expiry = serve.unix_ms() / 1000 + 24 * 60 * 60;
	check(serve.signer_renew_due(null), "no chain is due");

	// Alice posts signed; the host stores and returns the signature.
	messages := tprint("/api/v9/channels/%/messages", channel);
	nonce: u64 = 4242;
	content := "signed hello";
	sig := serve.sign_message(sg, channel, 0, nonce, content);
	check(sig != "", "a signature");
	status, body = rest("POST", messages, tprint("{\"content\": \"%\", \"nonce\": \"%\", \"fc_sig\": %}", content, nonce, sig), a_token);
	check(status == 200, tprint("a signed post: % %", status, body));
	fc := field(body, "fc_sig");
	check(fc.kind == .Map, "the message carries its signature");

	// Bob fetches the chain through the server and checks what he reads.
	cc: serve.Chain_Cache;
	cc.server = root;
	cid := etf.map_get(fc.map, "chain").s;
	idb: [16]u8;
	check(unhex(cid, idb), "the chain ID");
	q := etf.map_get(fc.map, "q").i;
	sigb, _ := base64_decode(etf.map_get(fc.map, "sig").s,, temp);
	bytes := serve.message_bytes(root, channel, 0, nonce, content);
	check(serve.check_message(*cc, idb, xx q, cast([]u8) sigb, bytes, k2.root, serve.unix_ms() / 1000) == .Pending, "an unknown chain is pending");
	status, body = rest("GET", tprint("%/%", serve.CHAINS_PATH, cid), "", b_token);
	check(status == 200, tprint("bob fetches the chain: %", status));
	rec, _ := base64_decode(field(body, "record").s,, temp);
	c, cok := serve.verify_chain_record(cast([]u8) rec, root, serve.unix_ms() / 1000);
	check(cok && same32(c.author, k2.root), "the chain verifies against its author's log");
	serve.cache_add(*cc, c);
	now_s := serve.unix_ms() / 1000;
	check(serve.check_message(*cc, idb, xx q, cast([]u8) sigb, bytes, k2.root, now_s) == .Verified, "the signed message verifies");

	// What a host could try.
	altered := serve.message_bytes(root, channel, 0, nonce, "signed hellO");
	check(serve.check_message(*cc, idb, xx q, cast([]u8) sigb, altered, k2.root, now_s) == .Bad, "an altered text fails");
	moved := serve.message_bytes(root, channel + 1, 0, nonce, content);
	check(serve.check_message(*cc, idb, xx q, cast([]u8) sigb, moved, k2.root, now_s) == .Bad, "a message moved to another channel fails");
	replied := serve.message_bytes(root, channel, 7, nonce, content);
	check(serve.check_message(*cc, idb, xx q, cast([]u8) sigb, replied, k2.root, now_s) == .Bad, "a message given another reply fails");
	elsewhere := serve.message_bytes(keys.generate("X").root, channel, 0, nonce, content);
	check(serve.check_message(*cc, idb, xx q, cast([]u8) sigb, elsewhere, k2.root, now_s) == .Bad, "a message moved to another server fails");
	check(serve.check_message(*cc, idb, xx q, cast([]u8) sigb, bytes, bob.root, now_s) == .Bad, "the same signature under another author fails");
	check(serve.check_message(*cc, idb, xx (q + 1), cast([]u8) sigb, bytes, k2.root, now_s) == .Bad, "another leaf number fails");
	// The host posts as Alice with her signature copied onto its own text: the signature covers other text.
	status, body = rest("POST", messages, tprint("{\"content\": \"I am Alice\", \"nonce\": \"7\", \"fc_sig\": %}", sig), b_token);
	fc2 := field(body, "fc_sig");
	check(status == 200 && fc2.kind == .Map, "bob's message with a copied signature is stored as sent");
	forged := serve.message_bytes(root, channel, 0, 7, "I am Alice");
	check(serve.check_message(*cc, idb, xx q, cast([]u8) sigb, forged, k2.root, now_s) == .Bad, "a copied signature doesn't make words Alice's");
	// A second message under the same leaf drops the chain.
	sg2 := serve.make_chain(home, *k2, alice_log, root);
	c2, c2ok := serve.verify_chain_record(sg2.record, root, now_s);
	check(c2ok, "the second chain verifies");
	serve.cache_add(*cc, c2);
	s1 := serve.sign_message(sg2, channel, 0, 1, "one");
	check(s1 != "", "signs one");
	v1, _ := etf.from_json(s1,, temp);
	sb1, _ := base64_decode(etf.map_get(v1.map, "sig").s,, temp);
	q1 := etf.map_get(v1.map, "q").i;
	check(serve.check_message(*cc, sg2.chain.id, xx q1, cast([]u8) sb1, serve.message_bytes(root, channel, 0, 1, "one"), k2.root, now_s) == .Verified, "one verifies");
	check(serve.check_message(*cc, sg2.chain.id, xx q1, cast([]u8) sb1, serve.message_bytes(root, channel, 0, 1, "one"), k2.root, now_s) == .Verified, "the same message again is the same message");
	// The signature is for "one"; another text under that leaf can only be a reuse or a forgery, both refused.
	check(serve.check_message(*cc, sg2.chain.id, xx q1, cast([]u8) sb1, serve.message_bytes(root, channel, 0, 1, "two"), k2.root, now_s) == .Bad, "another text under the leaf fails");
	// An edit drops the old signature and takes a new one.
	mid, _ := string_to_int(field(body, "id").s, T = u64);
	status, body = rest("PATCH", tprint("%/%", messages, mid), "{\"content\": \"edited\"}", b_token);
	check(status == 200 && field(body, "fc_sig").kind != .Map, "an edit with no signature leaves the message unsigned");

	// The chain's expiry: a message stamped well after it is refused.
	check(serve.check_message(*cc, idb, xx q, cast([]u8) sigb, bytes, k2.root, now_s + serve.CHAIN_SECONDS + 2 * serve.CHAIN_SLACK) == .Bad, "an expired chain fails");

	serve.free_signer(sg);
	serve.free_signer(sg2);
	serve.stop(s);
	if failed { print("serve_signed: % failed\n", failed); exit(1); }
	print("serve_signed: ok\n");
}
