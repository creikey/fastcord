// A serve instance's DHT node (Federation 3): its own identity, a QUIC listener, its latest checkpoint published.

dht :: #import "dht";
keydir :: #import "keydir";
names :: #import "names";

Dht_Host :: struct {
	busy: s64; // Atomic: key directory and names lookups in flight for clients (dht_route).
	node: *dht.Node;
	quic: dht.Quic;
	listener: *dht.Quic_Server;
	log: auth.Log;
	thread: *Thread;
	stop: bool; // Atomic.
	seeds: string;
	list_tags: []string; // The topics this server lists itself under (list_set), none when it isn't listed.
	list_about: string;
	next_list: s64;      // Unix seconds when the listing is announced again.
	list_thread: *Thread; // Signs and mines the next announcement (list_tick); the DHT thread only files it.
	list_busy: bool;      // Atomic: list_thread is working.
	list_mu: locks.Mutex;
	list_ready: listing.Prepared; // Under list_mu: made by list_thread, not yet filed.
}

dht_tags_registered: bool; // The verifier table is the process's: tests start several servers.
DHT_DIFFICULTY :: 12;
DHT_REPUBLISH_S :: 3600;

// start_dht gives the server a DHT identity of its own (keys in the file's meta, its log in a folder beside the
// file, naming the TLS certificate), listens for DHT traffic on UDP port, joins through the cached peers and the
// seeds (lines of "root_hex nonce ip:port"), and keeps its checkpoint published. address is the IPv4 address
// other nodes reach it at. "" or why not.
start_dht :: (s: *Server, port: int, address: string, seeds: string) -> string {
	if s.dht return "The DHT is already running.";
	if !dht_tags_registered {
		dht_tags_registered = true;
		keydir.register_tag();
		names.register_tag();
		listing.register_tags();
	}
	// The server's maintenance and connection threads already run on the database connection, so every access takes db_mu.
	dht_keys, nonce_bytes, tls_key, tls_cert: []u8;
	{
		locks.guard(*s.db_mu);
		dht_keys = meta_get(s, "dht_keys");
		nonce_bytes = meta_get(s, "dht_nonce");
		tls_key = meta_get(s, "tls_key");
		tls_cert = meta_get(s, "tls_cert");
	}
	k, ok := keys.decode(dht_keys);
	if !ok {
		k = keys.generate("DHT");
		locks.guard(*s.db_mu);
		if !meta_put(s, "dht_keys", keys.encode(k)) return "Couldn't save the DHT keys.";
	}
	here: dht.Addr;
	here.family = 4;
	here.port = xx port;
	parts := split(address, ".");
	if parts.count != 4 return "The DHT address must be an IPv4 address.";
	for parts here.ip[it_index] = xx string_to_int(it, T = u8);
	nonce: u64;
	if nonce_bytes.count == 8 memcpy(*nonce, nonce_bytes.data, 8);
	else {
		nonce = dht.mine(k.root, DHT_DIFFICULTY);
		locks.guard(*s.db_mu);
		if !meta_put(s, "dht_nonce", ([]u8).{8, cast(*u8) *nonce}) return "Couldn't save the DHT nonce.";
	}

	h := New(Dht_Host);
	dir := tprint("%.dht", s.host.path);
	make_directory_if_it_does_not_exist(dir);
	msg: string;
	unix_ms := to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970);
	h.log, msg = auth.open_log(dir, k, unix_ms);
	if msg { free(h); return msg; }
	pin := s.pin;
	if memcmp(h.log.view.state.certificate.data, pin.data, 32) != 0 {
		auth.add(*h.log, auth.certificate_entry(pin));
		if !auth.sign(*h.log, k.signing, .Signing, unix_ms + auth.LOG_LIFETIME) || !auth.save_log(dir, k.root, *h.log) { free(h); return "Couldn't sign the DHT identity's log."; }
	}
	h.node = New(dht.Node);
	h.quic.node = h.node;
	if !dht.start(h.node, k.root, nonce, here, dht.quic_transport(*h.quic), DHT_DIFFICULTY) { free(h); return "The DHT node couldn't start."; }
	h.node.identity = array_copy(auth.update(*h.log, 0));
	if tls_key.count != 32 { free(h); return "The server has no TLS key."; }
	k32: [32]u8;
	memcpy(k32.data, tls_key.data, 32);
	h.listener = dht.serve_quic(h.node, k32, tls_cert, port);
	crypto.zero(k32);
	if !h.listener { free(h); return "Couldn't listen for the DHT on that UDP port."; }
	host_log(s, "DHT node on UDP %; to join through it: -dht-seed:\"% 0 %:%\"", port, keys.root_hex(k.root,, temp), address, port);
	h.seeds = copy_string(seeds);
	s.dht = h;
	h.thread = spawn(s, dht_loop);
	return "";
}

// dht_holds: this server's DHT node itself stores a record for (root, tag). The app's script tests use it.
dht_holds :: (s: *Server, root: [32]u8, tag: string) -> bool {
	if !s.dht return false;
	_, have := dht.local_record(s.dht.node, root, tag);
	return have;
}

dht_stop :: (s: *Server) {
	h := s.dht;
	if !h return;
	atomic_store(*h.stop, true);
	locks.join(h.thread);
	if h.list_thread locks.join(h.list_thread);
	listing.free_prepared(*h.list_ready);
	dht.stop_quic(h.listener);
	free(h.node);
	free(h);
	s.dht = null;
}

// dht_loop joins through the cached peers and the seeds, then republishes the checkpoint hourly and keeps the
// peer list in the file's meta.
dht_loop :: (s: *Server) {
	h := s.dht;
	first := true;
	while !atomic_load(*h.stop) {
		reset_temporary_storage();
		if first {
			first = false;
			peers: string;
			{
				locks.guard(*s.db_mu); // The database connection is shared: every other thread holds db_mu around its statements.
				peers = cast(string) meta_get(s, "dht_peers");
			}
			dht.bootstrap(h.node, dht.import_state(h.node, tprint("%\n%", peers, h.seeds)));
		}
		update := auth.update(*h.log, 0);
		if update.count && update.count <= dht.MAX_VALUE {
			r := dht.Record.{root = h.node.self.root, tag = dht.CHECKPOINT_TAG, seq = h.log.view.checkpoint.sequence, expiry = h.log.view.checkpoint.expiry, value = update};
			dht.publish_record(h.node, *r);
		} else host_log(s, "The DHT identity's log is too long to publish as one record.");
		state := dht.export_state(h.node);
		{
			locks.guard(*s.db_mu);
			meta_put(s, "dht_peers", state);
		}
		for 1..DHT_REPUBLISH_S {
			list_tick(s);
			if atomic_load(*h.stop) return;
			sleep_milliseconds(1000);
			reset_temporary_storage();
		}
	}
}

// ---- The key directory and names, for clients that aren't DHT nodes (Federation 8 and 2). ----
//
// A member publishes through the server's node and reads through it. The server is untrusted: what it hands back is only
// bytes the client checks again (keydir.check, names.check_proof), and a refusal to answer costs nothing but the lookup.
// Every call needs a session, spends a Dht token and counts against DHT_BUSY_MAX lookups in flight.

KEYDIR_PATH :: "/api/v9/fc/keydir";
NAMES_PATH :: "/api/v9/fc/names";
DHT_BUSY_MAX :: 8;
NAME_LABEL_MAX :: 255;

// PUT KEYDIR_PATH {"bundle": base64}: files the member's own bundle (its root must be the member's). 200 {"stored": n}
// with the number of peers besides this node that took it.
// GET KEYDIR_PATH/<root hex> answers {"bundle": base64}, or 404.
// PUT NAMES_PATH {"delegation": base64, "update": base64}: files a grant the member issued.
// GET NAMES_PATH/<issuer hex>/<label hex> answers {"value": base64} (names.pack_proof), or 404.
dht_route :: (c: *Conn, req: http.Request) -> bool {
	s := c.server;
	token, _ := http.header_get(req.headers, "authorization");
	user := session_user(c, token);
	if !user return json_error(c, 401, 0, "401: Unauthorized");
	h := s.dht;
	if !h return json_error(c, 501, 0, "501: Not Implemented");
	if limited(c, .Dht) return rate_limited(c);
	if atomic_add(*h.busy, cast(s64) 1) >= DHT_BUSY_MAX {
		atomic_add(*h.busy, cast(s64) -1);
		return respond(c, 503, "{\"message\": \"Too many lookups.\", \"code\": 0}");
	}
	defer atomic_add(*h.busy, cast(s64) -1);
	if begins_with(req.path, NAMES_PATH) return names_route(c, req, user);
	if begins_with(req.path, LISTING_PATH) return listing_route(c, req);
	now := unix_ms();
	if req.method == "PUT" {
		bundle := body_base64(req, "bundle");
		mine := user_root(s, user);
		b, ok := e2e.parse_bundle2(bundle, now);
		if !ok || memcmp(b.root.data, mine.data, 32) != 0 return json_error(c, 400, 50035, "Invalid Form Body");
		return respond(c, 200, tprint("{\"stored\": %}", keydir.publish(h.node, bundle)));
	}
	root: [32]u8;
	if req.method != "GET" || !begins_with(req.path, KEYDIR_PATH) || !unhex(advance(req.path, KEYDIR_PATH.count + 1), root) return json_error(c, 404, 0, "404: Not Found");
	value := dht_value(h, root, keydir.TAG);
	if !value.count return json_error(c, 404, 0, "404: Not Found");
	return respond(c, 200, tprint("{\"bundle\": \"%\"}", base64_encode(cast(string) value,, temp)));
}

names_route :: (c: *Conn, req: http.Request, user: s64) -> bool {
	s := c.server;
	h := s.dht;
	if req.method == "PUT" {
		delegation := body_base64(req, "delegation");
		update := body_base64(req, "update");
		d, _, _, r := names.parse_delegation(delegation);
		mine := user_root(s, user);
		if r != .Ok || memcmp(d.issuer.data, mine.data, 32) != 0 return json_error(c, 400, 50035, "Invalid Form Body");
		return respond(c, 200, tprint("{\"stored\": %}", names.publish(h.node, delegation, update)));
	}
	rest := ifx begins_with(req.path, tprint("%/", NAMES_PATH)) then advance(req.path, NAMES_PATH.count + 1) else "";
	issuer: [32]u8;
	if req.method != "GET" || rest.count < 66 || rest[64] != #char "/" || !unhex(slice(rest, 0, 64), issuer) return json_error(c, 404, 0, "404: Not Found");
	hex_label := advance(rest, 65);
	if hex_label.count < 2 || hex_label.count > 2 * NAME_LABEL_MAX || hex_label.count % 2 != 0 return json_error(c, 404, 0, "404: Not Found");
	label := alloc_string(hex_label.count / 2,, temp);
	if !unhex(hex_label, .{label.count, label.data}) return json_error(c, 404, 0, "404: Not Found");
	value := dht_value(h, issuer, names.tag_of(label));
	if !value.count return json_error(c, 404, 0, "404: Not Found");
	return respond(c, 200, tprint("{\"value\": \"%\"}", base64_encode(cast(string) value,, temp)));
}

// dht_value is the record's value as this node holds it or the DHT finds it (three disjoint paths, the highest seq), in
// temp; nothing when there is none.
dht_value :: (h: *Dht_Host, root: [32]u8, tag: string) -> []u8 {
	local, have := dht.local_record(h.node, root, tag);
	res := dht.find_record(h.node, root, tag, 3);
	if res.found && (!have || res.record.seq > local.seq) return res.record.value;
	return ifx have then local.value else .[];
}

body_base64 :: (req: http.Request, field: string) -> []u8 {
	v, err := etf.from_json(cast(string) req.body,, temp);
	f: etf.Value;
	if err == .None && v.kind == .Map f = etf.map_get(v.map, field);
	b, ok := base64_decode(ifx f.kind == .String then f.s else "",, temp);
	return ifx ok then cast([]u8) b else .[];
}

user_root :: (s: *Server, user: s64) -> [32]u8 {
	root: [32]u8;
	locks.guard(*s.db_mu);
	st := sqlite.prepare(s.db, "SELECT root FROM users WHERE id = ?;");
	defer sqlite.finalize(st);
	sqlite.bind(st, 1, user);
	if sqlite.step(st) == .Row && sqlite.col_blob(st, 0).count == 32 memcpy(root.data, sqlite.col_blob(st, 0).data, 32);
	return root;
}

// The client's calls. They block on the network: keep them off the UI thread. Each checks what it gets back as a client
// must, since the host isn't trusted: a bundle against the root asked for and the floor seq.
keydir_put :: (host: string, port: int, pin: [32]u8, sni: string, token: string, bundle: []u8) -> bool {
	status, _ := chain_request(host, port, pin, sni, "PUT", KEYDIR_PATH, token, tprint("{\"bundle\": \"%\"}", base64_encode(cast(string) bundle,, temp)));
	return status == 200;
}

// keydir_get asks the host for root's bundle. The bytes are in temp. status is the host's, 0 when it couldn't be reached.
keydir_get :: (host: string, port: int, pin: [32]u8, sni: string, token: string, root: [32]u8, floor: u64) -> e2e.Bundle2, []u8, keydir.Result, status: int {
	status, body := chain_request(host, port, pin, sni, "GET", tprint("%/%", KEYDIR_PATH, hex(root,, temp)), token, "");
	if status != 200 return .{}, .[], .Not_Found, status;
	v, err := etf.from_json(body,, temp);
	f: etf.Value;
	if err == .None && v.kind == .Map f = etf.map_get(v.map, "bundle");
	bytes, ok := base64_decode(ifx f.kind == .String then f.s else "",, temp);
	if !ok || bytes.count > dht.MAX_VALUE return .{}, .[], .Invalid, status;
	b, r := keydir.check(cast([]u8) bytes, root, floor, unix_ms());
	return b, ifx r == .Ok then cast([]u8) bytes else .[], r, status;
}

names_put :: (host: string, port: int, pin: [32]u8, sni: string, token: string, delegation: []u8, update: []u8) -> bool {
	status, _ := chain_request(host, port, pin, sni, "PUT", NAMES_PATH, token, tprint("{\"delegation\": \"%\", \"update\": \"%\"}", base64_encode(cast(string) delegation,, temp), base64_encode(cast(string) update,, temp)));
	return status == 200;
}

// names_fetch asks the host for the grant issuer made for label, packed (names.pack_proof), in temp. The caller checks it
// with names.check_proof, which a names.Source does when it resolves.
names_fetch :: (host: string, port: int, pin: [32]u8, sni: string, token: string, issuer: [32]u8, label: string) -> []u8 {
	status, body := chain_request(host, port, pin, sni, "GET", tprint("%/%/%", NAMES_PATH, hex(issuer,, temp), hex(cast([]u8) label,, temp)), token, "");
	if status != 200 return .[];
	v, err := etf.from_json(body,, temp);
	f: etf.Value;
	if err == .None && v.kind == .Map f = etf.map_get(v.map, "value");
	bytes, ok := base64_decode(ifx f.kind == .String then f.s else "",, temp);
	return ifx ok && bytes.count <= dht.MAX_VALUE then cast([]u8) bytes else .[];
}

// A host a client may ask for grants (the hosted servers it is logged in to).
Names_Host :: struct { host: string; port: int; pin: [32]u8; sni: string; token: string; }

// names_source is a names.Source that asks each host in turn and takes the first answer that checks out: it is the
// grant the issuer made for that label, its log verifies and hasn't expired. A host that lies or errs costs only its
// turn. Blocks on the network: resolve on a thread. hosts must outlive the resolution.
names_source :: (hosts: *[]Names_Host) -> names.Source {
	return .{hosts, (user: *void, issuer: [32]u8, label: string) -> []u8 {
		hosts := cast(*[]Names_Host) user;
		for hosts.* {
			blob := names_fetch(it.host, it.port, it.pin, it.sni, it.token, issuer, label);
			if !blob.count continue;
			c, r := names.check_proof(blob, issuer, 0, unix_ms());
			if r == .Ok && c.d.label == label return blob;
		}
		return .[];
	}};
}
