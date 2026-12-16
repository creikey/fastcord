// Signed messages on a hosted server (Hosting 5, FEDERATED.md 16.2 and 16.5): each member signs what they post with an
// LMS key of a chain they made for that server, so the host, which holds every message, can't make one up in their
// name. This is the scheme group chats use (16.5), per server instead of per conversation: a per-message BLINCS-128
// signature is 6,656 bytes and about 5 ms of signing on the UI's path, where an LMS one is 1,452 bytes and about 5 ms
// without a 6.6 KB cost per message; the chain record, signed once by the identity's BLINCS key, carries the cost.
//
// A chain record is: version (1), chain ID (16), the LMS public key (56), the expiry (u64 LE Unix seconds), the
// author's root (32), the server's root (32); then the author's BLINCS-128 signature over CHAIN_CONTEXT and those
// bytes (6,656); then the author's authority log (u32 LE length, authority.update(log, 0)), which names the BLINCS
// key under the root. A receiver checks the log against the root, the signature against the log, and keeps the chain
// by ID: that check runs once per chain, then each message costs one LMS verification (about half a millisecond).
// Only an identity with suite 2 keys can make a chain: a suite 1 member's messages show as unverified.
//
// What a message signs is the server's root, the channel, the reply target, the nonce and the content, so the host
// can't move it to another channel, server or reply. It can still repeat a signed message in the same place:
// receivers keep the highest leaf and a hash per leaf, so a different message under a used leaf marks the chain reused
// (which drops it), and an identical repeat is shown once per message ID it arrives under, which the host can add.
// Attachments, embeds and stickers aren't signed yet.

CHAIN_CONTEXT :: "fastcord 2026-12-16 hosted chain v1";
MSG_CONTEXT :: "fastcord 2026-12-16 hosted message v1";
EDIT_CONTEXT :: "fastcord 2026-12-16 hosted edit v1";
CHAINS_PATH :: "/api/v9/fc/chains";
CHAIN_SECONDS :: 24 * 60 * 60;
CHAIN_ROTATE_MARGIN :: 5 * 60;
CHAIN_RENEW_LEAD :: 4 * 60 * 60;
CHAIN_SLACK :: 60 * 60; // A receiver takes a message stamped this long after the chain's expiry.
CHAIN_HEAD :: 1 + 16 + crypto.LMS_PUBLIC_BYTES + 8 + 32 + 32;
MAX_CHAIN_RECORD :: 64 * 1024;
MAX_CHAINS_PER_USER :: 8;

Chain :: struct {
	id: [16]u8;
	pub: [crypto.LMS_PUBLIC_BYTES]u8;
	expiry: s64;      // Unix seconds.
	author: [32]u8;
	server: [32]u8;
}

Verdict :: enum u8 {
	Unchecked;
	No_Chain;   // The message carries no signature.
	Pending;    // Its chain isn't known yet: fetch it.
	Verified;
	Bad;        // The signature, the chain or the binding doesn't hold.
	Reused;     // A different message already used this leaf: the chain is dropped.
}

chain_head :: (c: Chain) -> []u8 {
	b := NewArray(CHAIN_HEAD, u8,, temp);
	b[0] = 1;
	memcpy(b.data + 1, c.id.data, 16);
	memcpy(b.data + 17, c.pub.data, crypto.LMS_PUBLIC_BYTES);
	for 0..7 b[17 + crypto.LMS_PUBLIC_BYTES + it] = xx ((c.expiry >> (8 * it)) & 0xFF);
	memcpy(b.data + 25 + crypto.LMS_PUBLIC_BYTES, c.author.data, 32);
	memcpy(b.data + 57 + crypto.LMS_PUBLIC_BYTES, c.server.data, 32);
	return b;
}

chain_signed :: (head: []u8) -> []u8 {
	m := NewArray(CHAIN_CONTEXT.count + head.count, u8,, temp);
	memcpy(m.data, CHAIN_CONTEXT.data, CHAIN_CONTEXT.count);
	memcpy(m.data + CHAIN_CONTEXT.count, head.data, head.count);
	return m;
}

// A Msg_Signer is our open chain for one server: its LMS state file is open, and record is what receivers fetch.
Msg_Signer :: struct {
	mu: locks.Mutex;
	chain: Chain;
	l: crypto.Lms;
	record: []u8;
	server: [32]u8;
}

// make_chain starts a chain for server under the identity k2 (its tree filled), whose authority log is log_update.
// Takes seconds (the LMS tree): never on the UI thread. The signer is heap allocated; free it with free_signer.
make_chain :: (home: e2e.Lms_Home, k2: *suite2.Keys2, log_update: []u8, server: [32]u8) -> *Msg_Signer {
	if !home.ok || k2.cache.count != crypto.BLINCS_CACHE_BYTES || !log_update.count return null;
	c: Chain;
	crypto.random_bytes(c.id);
	c.server, c.author = server, k2.root;
	c.expiry = unix_ms() / 1000 + CHAIN_SECONDS;
	l, pub, ok := crypto.lms_generate(e2e.lms_path(home, c.id), home.install, c.id);
	if !ok return null;
	c.pub = pub;
	head := chain_head(c);
	sig, sok := crypto.blincs_sign(k2.signing, k2.signing_pub, chain_signed(head), k2.cache);
	if !sok { crypto.lms_close(*l); return null; }
	rec: [..]u8;
	rec.allocator = temp;
	array_add(*rec, ..head);
	array_add(*rec, ..array_view(sig, 0, crypto.BLINCS_SIGNATURE_BYTES));
	for 0..3 array_add(*rec, xx ((log_update.count >> (8 * it)) & 0xFF));
	array_add(*rec, ..log_update);
	sg := New(Msg_Signer);
	sg.chain, sg.l, sg.server = c, l, server;
	sg.record = array_copy(rec);
	return sg;
}

free_signer :: (sg: *Msg_Signer) {
	if !sg return;
	crypto.lms_close(*sg.l);
	array_free(sg.record);
	free(sg);
}

// signer_usable says the chain still has leaves and isn't about to expire; false means make a new one.
signer_usable :: (sg: *Msg_Signer) -> bool {
	return sg && crypto.lms_next(sg.l) < crypto.LMS_LEAVES && sg.chain.expiry > unix_ms() / 1000 + CHAIN_ROTATE_MARGIN;
}

// signer_renew_due says to build the next chain now (FEDERATED.md 16.5): a tree takes seconds, so it starts at 75% of the
// leaves or 4 hours before the expiry, before sign_json starts refusing.
signer_renew_due :: (sg: *Msg_Signer) -> bool {
	return !sg || crypto.lms_next(sg.l) >= crypto.LMS_LEAVES / 4 * 3 || sg.chain.expiry < unix_ms() / 1000 + CHAIN_RENEW_LEAD;
}

put_u64 :: (b: *[..]u8, v: u64) { for 0..7 array_add(b, xx ((v >> (8 * it)) & 0xFF)); }

message_bytes :: (server: [32]u8, channel: u64, reply: u64, nonce: u64, content: string) -> []u8 {
	b: [..]u8;
	b.allocator = temp;
	array_add(*b, ..cast([]u8) MSG_CONTEXT);
	array_add(*b, ..server);
	put_u64(*b, channel);
	put_u64(*b, reply);
	put_u64(*b, nonce);
	array_add(*b, ..cast([]u8) content);
	return b;
}

edit_bytes :: (server: [32]u8, message: u64, content: string) -> []u8 {
	b: [..]u8;
	b.allocator = temp;
	array_add(*b, ..cast([]u8) EDIT_CONTEXT);
	array_add(*b, ..server);
	put_u64(*b, message);
	array_add(*b, ..cast([]u8) content);
	return b;
}

// sign_json signs bytes under the next leaf and returns the JSON object a message carries ("fc_sig"), "" when the
// chain is spent or its state can't be written (the caller makes a new chain, as in 16.5: a failed write gives no
// signature). extra goes in the object as it is, for the fields the verifier needs to rebuild the bytes.
sign_json :: (sg: *Msg_Signer, bytes: []u8, extra: string) -> string {
	if !sg return "";
	locks.guard(*sg.mu);
	if !signer_usable(sg) return "";
	sig, ok := crypto.lms_sign(sg.l, bytes);
	if !ok return "";
	return tprint("{\"chain\": \"%\", \"q\": %, \"sig\": \"%\"%}", hex(sg.chain.id,, temp), crypto.lms_leaf(sig), base64_encode(cast(string) array_view(sig, 0, crypto.LMS_SIGNATURE_BYTES),, temp), extra);
}

sign_message :: (sg: *Msg_Signer, channel: u64, reply: u64, nonce: u64, content: string) -> string {
	return sign_json(sg, message_bytes(sg.server, channel, reply, nonce, content), tprint(", \"n\": \"%\"", nonce));
}

sign_edit :: (sg: *Msg_Signer, message: u64, content: string) -> string {
	return sign_json(sg, edit_bytes(sg.server, message, content), ", \"e\": true");
}

// parse_chain_record checks a record's shape and returns its parts, pointing into rec.
parse_chain_record :: (rec: []u8) -> Chain, sig: []u8, log: []u8, ok: bool {
	c: Chain;
	if rec.count < CHAIN_HEAD + crypto.BLINCS_SIGNATURE_BYTES + 4 || rec.count > MAX_CHAIN_RECORD || rec[0] != 1 return c, .[], .[], false;
	memcpy(c.id.data, rec.data + 1, 16);
	memcpy(c.pub.data, rec.data + 17, crypto.LMS_PUBLIC_BYTES);
	for 0..7 c.expiry |= (cast(s64) rec[17 + crypto.LMS_PUBLIC_BYTES + it]) << (8 * it);
	memcpy(c.author.data, rec.data + 25 + crypto.LMS_PUBLIC_BYTES, 32);
	memcpy(c.server.data, rec.data + 57 + crypto.LMS_PUBLIC_BYTES, 32);
	at := CHAIN_HEAD + crypto.BLINCS_SIGNATURE_BYTES;
	n := 0;
	for 0..3 n |= (cast(int) rec[at + it]) << (8 * it);
	if n < 0 || at + 4 + n != rec.count return c, .[], .[], false;
	return c, array_view(rec, CHAIN_HEAD, crypto.BLINCS_SIGNATURE_BYTES), array_view(rec, at + 4, n), true;
}

// verify_chain_record checks a record made for server: its author's log under the author's root names a BLINCS key
// that signed it, and it isn't expired at now_s (Unix seconds) beyond the slack. The several signature checks of the
// log cost milliseconds each: off the UI thread.
verify_chain_record :: (rec: []u8, server: [32]u8, now_s: s64) -> Chain, bool {
	c, sig, log, ok := parse_chain_record(rec);
	if !ok || memcmp(c.server.data, server.data, 32) != 0 || c.expiry + CHAIN_SLACK < now_s return c, false;
	f := auth.follow(c.author);
	if auth.accept(*f, log, 0) > .Overridden return c, false; // Expired counts: a chain outlives its author's checkpoint renewal by days, not months.
	st := f.current.state;
	if !st.has2 return c, false;
	return c, crypto.blincs_verify(st.key2[0], chain_signed(array_view(rec, 0, CHAIN_HEAD)), sig);
}

// A Chain_Cache holds the chains a client has verified for one server, by ID, and what each leaf signed.
Chain_Cache :: struct {
	mu: locks.Mutex;
	server: [32]u8;
	chains: [..]Cached_Chain;
}

Cached_Chain :: struct {
	chain: Chain;
	dropped: bool;
	seen: [..]Seen_Leaf;
}

Seen_Leaf :: struct { q: int; hash: [32]u8; }

cache_find :: (cc: *Chain_Cache, id: [16]u8) -> *Cached_Chain {
	for *cc.chains if memcmp(it.chain.id.data, id.data, 16) == 0 return it;
	return null;
}

// cache_add keeps a chain verify_chain_record accepted.
cache_add :: (cc: *Chain_Cache, c: Chain) {
	locks.guard(*cc.mu);
	if cache_find(cc, c.id) return;
	if cc.chains.count >= 4096 { for * cc.chains array_free(it.seen); array_reset(*cc.chains); }
	array_add(*cc.chains, .{chain = c});
}

// check_message says whether a message's signature holds: its chain is cached (else Pending, and the caller fetches it),
// the chain's author is who the server says wrote it (author), the leaf's signature verifies over bytes, and no other
// message used that leaf. now_s is the message's own time, for the chain's expiry.
check_message :: (cc: *Chain_Cache, id: [16]u8, q: int, sig: []u8, bytes: []u8, author: [32]u8, now_s: s64) -> Verdict {
	locks.guard(*cc.mu);
	c := cache_find(cc, id);
	if !c return .Pending;
	if c.dropped return .Reused;
	if memcmp(c.chain.author.data, author.data, 32) != 0 || c.chain.expiry + CHAIN_SLACK < now_s return .Bad;
	if q < 0 || q >= crypto.LMS_LEAVES || crypto.lms_leaf(sig) != q || !crypto.lms_verify(c.chain.pub, bytes, sig) return .Bad;
	h := crypto.blake3(bytes);
	for c.seen if it.q == q {
		if memcmp(it.hash.data, h.data, 32) == 0 return .Verified;
		c.dropped = true;
		return .Reused;
	}
	array_add(*c.seen, .{q, h});
	return .Verified;
}

// ---- The host's half: keeping chain records and signatures for members to fetch ----

// message_sig_value is the "fc_sig" object a message is sent with, or nothing for an unsigned one. The caller holds db_mu.
message_sig_value :: (s: *Server, id: s64) -> etf.Value {
	st := sqlite.prepare(s.db, "SELECT f.chain, f.q, f.sig, f.nonce, f.edit, u.root FROM fc_sigs f JOIN messages m ON m.id = f.message JOIN users u ON u.id = m.author WHERE f.message = ?;");
	defer sqlite.finalize(st);
	sqlite.bind(st, 1, id);
	if sqlite.step(st) != .Row return .{};
	m := etf.map_builder(6,, temp);
	etf.map_put(*m, "root", etf.vstring(hex(array_copy(sqlite.col_blob(st, 5),, temp),, temp)));
	etf.map_put(*m, "chain", etf.vstring(hex(array_copy(sqlite.col_blob(st, 0),, temp),, temp)));
	etf.map_put(*m, "q", etf.vint(sqlite.col_int(st, 1)));
	etf.map_put(*m, "sig", etf.vstring(base64_encode(cast(string) sqlite.col_blob(st, 2),, temp)));
	etf.map_put(*m, "n", etf.vstring(tprint("%", sqlite.col_int(st, 3))));
	etf.map_put(*m, "e", etf.vbool(sqlite.col_int(st, 4) != 0));
	return etf.vmap(etf.map_done(*m));
}

// save_message_sig files the "fc_sig" a request carries under the message, as the member sent it: the host can't check
// it (clients do), but it never files one that isn't the right shape. An edit drops the old signature, which no longer
// matches the text. A request without one, or with a malformed one, leaves the message unsigned. The caller holds db_mu.
save_message_sig :: (s: *Server, message: s64, req: etf.Map, edit: bool) -> bool {
	if edit && !sqlite.run(s.db, "DELETE FROM fc_sigs WHERE message = ?;", message) return false;
	f, _ := etf.map_get(req, "fc_sig");
	if f.kind != .Map return true;
	chain, q, sig, n, e := etf.map_get(f.map, "chain"), etf.map_get(f.map, "q"), etf.map_get(f.map, "sig"), etf.map_get(f.map, "n"), etf.map_get(f.map, "e");
	id: [16]u8;
	b, bok := base64_decode(ifx sig.kind == .String && sig.s.count <= 2400 then sig.s else "",, temp);
	if chain.kind != .String || !unhex(chain.s, id) || q.kind != .Int || q.i < 0 || q.i >= crypto.LMS_LEAVES || !bok || b.count != crypto.LMS_SIGNATURE_BYTES return true;
	nonce := ifx n.kind == .String then string_to_int(n.s, T = s64) else 0;
	// An edit's signature names no nonce; a post's must (it is part of what was signed).
	if (e.kind == .Bool && e.b) != edit return true;
	return sqlite.run(s.db, "INSERT OR REPLACE INTO fc_sigs(message, chain, q, sig, nonce, edit) VALUES(?, ?, ?, ?, ?, ?);", message, cast([]u8) id, q.i, cast([]u8) b, nonce, cast(int) edit);
}

// PUT CHAINS_PATH {"record": base64}: a member publishes a chain. The server checks it as a client would (it holds
// nothing secret: the record is public), and that its author is the member, so a chain can't be filed under someone else.
// GET CHAINS_PATH/<hex id> returns {"record": base64}.
chains_route :: (c: *Conn, req: http.Request) -> bool {
	s := c.server;
	token, _ := http.header_get(req.headers, "authorization");
	user := session_user(c, token);
	if !user || !s.root return json_error(c, 401, 0, "401: Unauthorized");
	if req.method == "GET" {
		id: [16]u8;
		if !begins_with(req.path, CHAINS_PATH) || !unhex(advance(req.path, CHAINS_PATH.count + 1), id) return json_error(c, 404, 0, "404: Not Found");
		rec: []u8;
		{
			locks.guard(*s.db_mu);
			st := sqlite.prepare(s.db, "SELECT record FROM fc_chains WHERE id = ?;");
			defer sqlite.finalize(st);
			sqlite.bind(st, 1, cast([]u8) id);
			if sqlite.step(st) == .Row rec = array_copy(sqlite.col_blob(st, 0),, temp);
		}
		if !rec.count return json_error(c, 404, 0, "404: Not Found");
		return respond(c, 200, tprint("{\"record\": \"%\"}", base64_encode(cast(string) rec,, temp)));
	}
	v, err := etf.from_json(cast(string) req.body,, temp);
	f: etf.Value;
	if err == .None && v.kind == .Map f = etf.map_get(v.map, "record");
	b, ok := base64_decode(ifx f.kind == .String then f.s else "",, temp);
	rec := cast([]u8) b;
	if !ok || !rec.count || limited(c, .Login) return json_error(c, 400, 50035, "Invalid Form Body");
	ch, good := verify_chain_record(rec, s.root.keys.root, unix_ms() / 1000);
	root: [32]u8;
	{
		locks.guard(*s.db_mu);
		st := sqlite.prepare(s.db, "SELECT root FROM users WHERE id = ?;");
		defer sqlite.finalize(st);
		sqlite.bind(st, 1, user);
		if sqlite.step(st) == .Row memcpy(root.data, sqlite.col_blob(st, 0).data, min(32, sqlite.col_blob(st, 0).count));
	}
	if !good || memcmp(root.data, ch.author.data, 32) != 0 return json_error(c, 400, 50035, "Invalid Form Body");
	locks.guard(*s.db_mu);
	ok = sqlite.run(s.db, "INSERT OR REPLACE INTO fc_chains(id, user, record, made) VALUES(?, ?, ?, unixepoch());", cast([]u8) ch.id, user, rec)
		&& sqlite.run(s.db, tprint("DELETE FROM fc_chains WHERE user = ?1 AND id NOT IN (SELECT id FROM fc_chains WHERE user = ?1 ORDER BY made DESC, rowid DESC LIMIT %);", MAX_CHAINS_PER_USER), user);
	if !ok return json_error(c, 500, 0, "500: Internal Server Error");
	return respond(c, 200, "{}");
}

// chain_request makes one pinned request to a server, from the client's side, and returns its status and body (both
// in temp). It blocks on the network: keep it off the UI thread.
// The keys of the fc/2 sessions this process holds, by token, so the requests made for a member outside the client's own
// connections (chains, the key directory, names) can prove them too. A few at a time: a login replaces its predecessor.
Token_Bind :: struct { token: string; key: [32]u8; }
token_binds: [..]Token_Bind;
token_binds_mu: locks.Mutex;
MAX_TOKEN_BINDS :: 16;

bind_remember :: (token: string, key: [32]u8) {
	locks.guard(*token_binds_mu);
	if token_binds.count >= MAX_TOKEN_BINDS {
		free(token_binds[0].token);
		array_ordered_remove_by_index(*token_binds, 0);
	}
	array_add(*token_binds, .{copy_string(token,, context.default_allocator), key});
}

bind_find :: (token: string) -> [32]u8, bool {
	locks.guard(*token_binds_mu);
	for token_binds if it.token == token return it.key, true;
	z: [32]u8;
	return z, false;
}

// dial_member connects to a hosted server under its pin for requests made with token, which a session from the fc/2
// handshake opens nothing with until this connection shows the session's key (tls.bind_mac). sni is the server's root in
// hex for such a session. Null when it can't. Close it with tls.close.
dial_member :: (host: string, port: int, pin: [32]u8, sni: string, token: string) -> *tls.Session {
	tcp, derr := netio.dial_tcp(host, port);
	if derr != .None return null;
	under := netio.tcp_stream(tcp);
	key, bound := bind_find(token);
	session, _, terr := tls.connect(under, .{alpn = ifx bound then string.[ALPN2] else string.[ALPN], server_name = sni, pin = pin});
	if !session { netio.close(under); return null; }
	if bound {
		root: [32]u8;
		if !unhex(sni, root) { tls.close(session); return null; }
		mac, mok := tls.bind_mac(session, key, root);
		body := tprint("{\"mac\": \"%\"}", hex(mac,, temp));
		h: http.H1_Conn;
		http.h1_init(*h, tls.stream(session),, temp);
		resp, err := http.h1_round_trip(*h, .{method = "POST", path = BIND_PATH, authority = sni, body = cast([]u8) body,
			headers = .[.{"authorization", token}, .{"content-type", "application/json"}, .{"content-length", tprint("%", body.count)}]},, temp);
		http.h1_destroy(*h, false);
		if !mok || tls.negotiated_alpn(session) != ALPN2 || err != .None || resp.status != 204 {
			tls.close(session);
			return null;
		}
	}
	return session;
}

chain_request :: (host: string, port: int, pin: [32]u8, sni: string, method: string, path: string, token: string, body: string) -> int, string {
	session := dial_member(host, port, pin, sni, token);
	if !session return 0, "";
	defer tls.close(session);
	h: http.H1_Conn;
	http.h1_init(*h, tls.stream(session),, temp);
	defer http.h1_destroy(*h, false);
	headers: [..]http.Header;
	headers.allocator = temp;
	if token array_add(*headers, .{"authorization", token});
	if body array_add(*headers, .{"Content-Type", "application/json"}, .{"Content-Length", tprint("%", body.count)});
	resp, err := http.h1_round_trip(*h, .{method = method, path = path, authority = sni, body = cast([]u8) body, headers = headers},, temp);
	if err != .None return 0, "";
	return resp.status, copy_string(cast(string) resp.body,, temp);
}

// publish_chain files the signer's chain record on the server, so others can verify what it signs.
publish_chain :: (host: string, port: int, pin: [32]u8, sni: string, token: string, sg: *Msg_Signer) -> bool {
	status, _ := chain_request(host, port, pin, sni, "PUT", CHAINS_PATH, token, tprint("{\"record\": \"%\"}", base64_encode(cast(string) sg.record,, temp)));
	return status == 200;
}

// fetch_chain asks the server for a chain and keeps it in cc if it verifies for server.
fetch_chain :: (host: string, port: int, pin: [32]u8, sni: string, token: string, server: [32]u8, id: [16]u8, cc: *Chain_Cache) -> bool {
	status, body := chain_request(host, port, pin, sni, "GET", tprint("%/%", CHAINS_PATH, hex(id,, temp)), token, "");
	if status != 200 return false;
	v, err := etf.from_json(body,, temp);
	f: etf.Value;
	if err == .None && v.kind == .Map f = etf.map_get(v.map, "record");
	rec, ok := base64_decode(ifx f.kind == .String then f.s else "",, temp);
	if !ok return false;
	ch, good := verify_chain_record(cast([]u8) rec, server, unix_ms() / 1000);
	if !good || memcmp(ch.id.data, id.data, 16) != 0 return false;
	cache_add(cc, ch);
	return true;
}
