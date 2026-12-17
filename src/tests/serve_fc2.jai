// The fc/2 handshake (FEDERATED.md 16.6): jai build.jai - test serve_fc2. A member with suite 2 keys logs in to a server that
// has a root through an exchange inside TLS; the session token is bound to it, so a copy opens nothing; a server that can't
// sign with its root's key is refused; old and new builds still talk. Writes only under build/serve_fc2_test.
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
#if OS == .WINDOWS msvcprt :: #library,system,no_dll,link_always "msvcprt";

DIR :: "build/serve_fc2_test";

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
	kp: keys.Keypair;
	kp.root = k2.root;

	s, ok := serve.open(tprint("%/server.db", DIR));
	check(ok && serve.listen(s, 0), "open");
	if failed exit(1);
	check(serve.ensure_root(s, "127.0.0.1", s.listener.port) == "", "a root");
	port := s.listener.port;
	inv, _ := serve.parse_invite(serve.invite_url(s, "127.0.0.1", port, serve.owner_invite(s)));
	check(inv.has_root, "the invite names the root");
	recs: serve.Records;

	status_of :: (port: int, session: *tls.Session, sni: string, token: string, path := "") -> int, string #expand {
		h: http.H1_Conn;
		http.h1_init(*h, tls.stream(session),, temp);
		defer http.h1_destroy(*h, false);
		headers: [..]http.Header;
		headers.allocator = temp;
		if token array_add(*headers, .{"authorization", token});
		resp, err := http.h1_round_trip(*h, .{method = "GET", path = ifx path then path else tprint("/api/v9/guilds/%/webhooks", `s.guild), authority = sni, headers = headers},, temp);
		if err != .None return 0, "";
		return resp.status, copy_string(cast(string) resp.body,, temp);
	}

	// The handshake: a token, a key to bind it, and the server's version.
	token, status, message, info := serve.member_login(inv, kp, "Alice", alice_log, *k2, recs = *recs);
	check(token.count == 64 && status == 200, tprint("alice logs in over fc/2: % %", status, message));
	check(info.has_bind && info.v2_server && begins_with(info.server, "fastcord/"), tprint("the login is bound and names the server: %", info.server));
	if failed exit(1);

	// The same token, three ways: on a connection that proves the session's key, which works; on fc/2 with no proof; on fc/1.
	good := serve.dial_member("127.0.0.1", port, s.pin, inv.id_hex, token);
	check(good != null, "a connection proves alice's session key");
	if failed exit(1);
	st, _ := status_of(port, good, inv.id_hex, token);
	check(st == 200, tprint("a bound connection uses the token: %", st));
	st, _ = status_of(port, good, inv.id_hex, "");
	check(st == 401, tprint("and no token still gets nothing: %", st));
	tls.close(good);

	fresh := tls.connect(netio.tcp_stream(netio.dial_tcp("127.0.0.1", port)), .{alpn = .[serve.ALPN2], server_name = inv.id_hex, pin = s.pin});
	check(fresh != null, "a plain fc/2 connection");
	st, _ = status_of(port, fresh, inv.id_hex, token);
	check(st == 401, tprint("a copied token on another fc/2 connection opens nothing: %", st));
	// A wrong proof is refused, and a few of them end the connection.
	{
		h: http.H1_Conn;
		http.h1_init(*h, tls.stream(fresh),, temp);
		wrong := tprint("{\"mac\": \"%\"}", "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff");
		resp, err := http.h1_round_trip(*h, .{method = "POST", path = "/api/v9/fc/bind", authority = inv.id_hex, body = cast([]u8) wrong,
			headers = .[.{"authorization", token}, .{"content-type", "application/json"}, .{"content-length", tprint("%", wrong.count)}]},, temp);
		check(err == .None && resp.status == 401, tprint("a wrong proof is refused: %", resp.status));
		http.h1_destroy(*h, false);
	}
	st, _ = status_of(port, fresh, inv.id_hex, token);
	check(st == 401, tprint("and the connection still gets nothing: %", st));
	tls.close(fresh);
	old := tls.connect(netio.tcp_stream(netio.dial_tcp("127.0.0.1", port)), .{alpn = .[serve.ALPN], server_name = inv.id_hex, pin = s.pin});
	st, _ = status_of(port, old, inv.id_hex, token);
	check(st == 401, tprint("a copied token on fc/1 opens nothing: %", st));
	tls.close(old);

	// A key from another login is no good for this token: each handshake derives its own.
	token2, status2, _, info2 := serve.member_login(inv, kp, "Alice", alice_log, *k2, recs = *recs);
	check(status2 == 200 && token2 != token && memcmp(info.bind.data, info2.bind.data, 32) != 0, "a second login makes a second session and key");

	// A server that can't sign with its root's key is refused before anything is sent. Mallory's server has its own root; the
	// member has alice's server's record, and dials Mallory's address under it.
	mallory, mok := serve.open(tprint("%/mallory.db", DIR));
	check(mok && serve.listen(mallory, 0), "mallory's server");
	check(serve.ensure_root(mallory, "127.0.0.1", mallory.listener.port) == "", "mallory's root");
	minv, _ := serve.parse_invite(serve.invite_url(mallory, "127.0.0.1", mallory.listener.port, serve.owner_invite(mallory)));
	if failed exit(1);
	{
		session := tls.connect(netio.tcp_stream(netio.dial_tcp("127.0.0.1", mallory.listener.port)), .{alpn = .[serve.ALPN2], server_name = minv.id_hex, pin = mallory.pin});
		h: http.H1_Conn;
		http.h1_init(*h, tls.stream(session),, temp);
		wrong_root := minv;
		wrong_root.root = inv.root; // The member expects alice's server's root.
		t, _, ts, tm := serve.login_fc2(session, *h, wrong_root, minv.id_hex, "Alice", *k2, alice_log, *recs);
		check(!t && ts == 0 && contains(tm, "doesn't hold the key"), tprint("a server with another root is refused: % %", ts, tm));
		http.h1_destroy(*h, false);
		tls.close(session);
	}

	// An old client (no suite 2 keys, so fc/1 and the v1 login) joins the same server, and its token works as it always did.
	inv2, _ := serve.parse_invite(serve.invite_url(s, "127.0.0.1", port, serve.first_invite(s)));
	bob := keys.generate("Bob");
	b_token, bst, bmsg, binfo := serve.member_login(inv2, bob, "Bob", recs = *recs);
	check(b_token.count == 64 && bst == 200 && !binfo.has_bind, tprint("an old client logs in on fc/1: % %", bst, bmsg));
	old = tls.connect(netio.tcp_stream(netio.dial_tcp("127.0.0.1", port)), .{alpn = .[serve.ALPN], server_name = inv2.id_hex, pin = s.pin});
	st, _ = status_of(port, old, inv2.id_hex, b_token);
	check(st != 401 && st != 404 && st != 0, tprint("and its unbound token is known on fc/1: %", st));
	tls.close(old);

	// A new client against a server from before fc/2: it offers fc/2 and fc/1, the old server picks fc/1, and the login is the v1 one.
	// Wes moved to suite 2 but still holds his v1 keys, which an old server needs.
	exp := serve.unix_ms() + 30 * 24 * 3600 * 1000;
	wk := keys.generate("Wes");
	wlog, wok := auth.create(wk, exp);
	wk2, werr := suite2.identity_rotate(wk);
	check(wok && werr == "" && auth.move_to_suite2(*wlog, wk, wk2, exp), "wes moves to suite 2");
	full := auth.update(*wlog, 0);
	v1 := auth.update_v1(*wlog);
	// An old server's record says nothing of fc/2: this one was made before its build wrote the floor (legacy_login is set first).
	old_s, old_ok := serve.open(tprint("%/old.db", DIR));
	if old_ok old_s.legacy_login = true;
	check(old_ok && serve.listen(old_s, 0) && serve.ensure_root(old_s, "127.0.0.1", old_s.listener.port) == "", "an old server's root");
	if failed exit(1);
	check(old_s.root.log.view.state.floor == 0 && s.root.log.view.state.floor == 2, "a current server's record states fc/2, an old one's doesn't");
	old_inv, _ := serve.parse_invite(serve.invite_url(old_s, "127.0.0.1", old_s.listener.port, serve.first_invite(old_s)));
	_, ost, omsg, oinfo := serve.member_login(old_inv, wk, "Wes", full, *wk2, v1, false, recs = *recs);
	check(ost == 200 && !oinfo.has_bind && !oinfo.v2_server, tprint("a new client on an old server falls back to v1: % %", ost, omsg));
	old_s.legacy_login = false;
	_, ost, omsg, oinfo = serve.member_login(old_inv, wk, "Wes", full, *wk2, v1, false, recs = *recs);
	check(ost == 200 && oinfo.has_bind && oinfo.v2_server && oinfo.fc2, tprint("and over fc/2 once the server takes it: % %", ost, omsg));
	serve.close(old_s);

	// First contact: a server whose record says fc/2 is never logged in to below it by a client with suite 2 keys, even one that
	// never logged in to it before (no fc2_seen), as a forged certificate that offers only fc/1 would make it do. A client with
	// no suite 2 keys yet has nothing better and still logs in over v1.
	s.legacy_login = true;
	_, ost, omsg, oinfo = serve.member_login(inv2, wk, "Wes", full, *wk2, v1, false, recs = *recs);
	check(ost == 0 && contains(omsg, "record says") && contains(omsg, "downgrade") && !oinfo.sent2, tprint("a record that says fc/2, answered with fc/1 only, is refused on first contact: % %", ost, omsg));
	_, ost, omsg, _ = serve.member_login(inv2, bob, "Bob", recs = *recs);
	check(ost == 200, tprint("while a client with no suite 2 keys yet still joins: % %", ost, omsg));
	s.legacy_login = false;

	// A server that did fc/2 is never logged in to without it, as a forged certificate that offers only fc/1 would make the client do.
	s.legacy_login = true;
	_, ost, omsg, oinfo = serve.member_login(inv2, wk, "Wes", full, *wk2, v1, true, recs = *recs, fc2_seen = true);
	check(ost == 0 && contains(omsg, "downgrade") && !oinfo.sent2, tprint("a server that did fc/2 offering only fc/1 is refused: % %", ost, omsg));
	s.legacy_login = false;
	_, ost, omsg, oinfo = serve.member_login(inv2, wk, "Wes", full, *wk2, v1, true, recs = *recs, fc2_seen = true);
	check(ost == 200 && oinfo.fc2, tprint("and logs in when it offers fc/2: % %", ost, omsg));

	// A server that no longer serves old clients says so in words, and a client that needs a newer server says so too.
	s.min_proto = serve.PROTO;
	_, ost, omsg, _ = serve.member_login(inv2, bob, "Bob2", recs = *recs);
	check(ost == 426 && contains(omsg, "Update fastcord"), tprint("a server that needs a newer client tells an old one to update: % %", ost, omsg));
	_, ost, omsg, _ = serve.member_login(inv, kp, "Alice", alice_log, *k2, recs = *recs);
	check(ost == 200, tprint("while a current client still logs in: % %", ost, omsg));
	s.min_proto = serve.PROTO + 1;
	_, ost, omsg, _ = serve.member_login(inv, kp, "Alice", alice_log, *k2, recs = *recs);
	check(ost == 426 && contains(omsg, "Update fastcord"), tprint("a client older than the server's floor is told to update: % %", ost, omsg));
	s.min_proto = 0;

	serve.close(mallory);
	serve.close(s);
	if failed { print("serve_fc2: % failed\n", failed); exit(1); }
	print("serve_fc2: ok\n");
}
