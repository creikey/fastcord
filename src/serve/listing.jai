// The public server listing, for a server that opts in and for clients that browse it (Federation 7, src/listing).
//
// A server started with -list:<topics> signs a listing with its root's key and announces it on the DHT through its own node
// (dht_loop does it every REANNOUNCE_S). A client that isn't a DHT node asks a server it is in: GET LISTING_PATH/<topic> makes that
// server look the topic up and hand back each listing it found, with the signed value, which the client checks again
// (listing.check_value): the server it asks is untrusted, and the worst it can do is show fewer.

listing :: #import "listing";

LISTING_PATH :: "/api/v9/fc/listing";

// list_set turns the listing on for this server: topics (comma separated, lower case words) and a line about the server; no topics
// turns it off (what was announced expires on the DHT by itself). "" or why not.
list_set :: (s: *Server, topics: string, about: string) -> string {
	h := s.dht;
	if !h return "A listing needs the server's DHT node (-dht).";
	tags: [..]string;
	for t: split(topics, ",") {
		tag := trim(t);
		if !tag continue;
		if !listing.tag_text_ok(tag) return tprint("A topic is a short lower-case word: %", tag);
		array_add(*tags, copy_string(tag));
	}
	if tags.count > listing.MAX_TAGS return "Name one to four topics.";
	if !listing.text_ok(about, listing.MAX_DESCRIPTION) return "The line about the server is too long or has control characters.";
	{
		locks.guard(*s.db_mu);
		h.list_tags = tags;
		h.list_about = copy_string(about);
	}
	h.next_list = 0;
	return "";
}

// list_persist keeps the topics and the line in the server's file, where the owner's Network page and the next start read them.
list_persist :: (s: *Server) {
	h := s.dht;
	if !h return;
	locks.guard(*s.db_mu);
	meta_put(s, "host_list_topics", join(..h.list_tags, separator = ",",, temp));
	meta_put(s, "host_list_about", h.list_about);
}

// list_restore starts the listing the owner set from the app, when no -list: flag says otherwise.
list_restore :: (s: *Server) {
	if !s.dht return;
	topics, about: string;
	{
		locks.guard(*s.db_mu);
		topics = cast(string) meta_get(s, "host_list_topics");
		about = cast(string) meta_get(s, "host_list_about");
	}
	if !topics return;
	why := list_set(s, topics, about);
	if why host_log(s, "The stored listing was not restored: %", why);
}

// list_announce signs this server's listing and files it, with a pointer per topic, on its own node and the nearest ones.
// False when it can't be made. Signing and mining take a few seconds, so the DHT thread doesn't call this: it starts
// list_work on a thread of its own (list_tick) and files what that made. This is both steps in a row, for a caller that
// can wait.
list_announce :: (s: *Server) -> bool {
	p, ok := list_prepare(s);
	if !ok return false;
	list_file(s, p);
	listing.free_prepared(*p);
	return true;
}

// list_tick is the DHT thread's part of the listing, once a second: it files an announcement the listing thread finished, and
// when the next one is due (every REANNOUNCE_S, or at once after list_set) starts that thread. The thread signs and mines;
// the DHT thread, which must keep answering its peers, only files the finished records.
list_tick :: (s: *Server) {
	h := s.dht;
	locks.lock(*h.list_mu);
	p := h.list_ready;
	h.list_ready = .{};
	locks.unlock(*h.list_mu);
	if p.records.count {
		list_file(s, p);
		listing.free_prepared(*p);
	}
	if !h.list_tags.count || !s.root || unix_ms() / 1000 < h.next_list || atomic_load(*h.list_busy) return;
	if h.list_thread locks.join(h.list_thread);
	atomic_store(*h.list_busy, true);
	h.next_list = unix_ms() / 1000 + listing.REANNOUNCE_S;
	h.list_thread = spawn(s, list_work);
}

list_work :: (s: *Server) {
	h := s.dht;
	p, ok := list_prepare(s);
	if ok {
		locks.lock(*h.list_mu);
		listing.free_prepared(*h.list_ready);
		h.list_ready = p;
		locks.unlock(*h.list_mu);
	}
	reset_temporary_storage();
	atomic_store(*h.list_busy, false);
}

list_file :: (s: *Server, p: listing.Prepared) {
	h := s.dht;
	acks := listing.file_prepared(h.node, p);
	tags: []string;
	{
		locks.guard(*s.db_mu);
		tags = h.list_tags;
	}
	host_log(s, "Listed under %: % stores on other nodes", join(..tags, separator = ", "), acks);
}

// list_prepare is list_announce up to the network: the signed listing and the mined pointers. Any thread may run it.
list_prepare :: (s: *Server) -> listing.Prepared, bool {
	none: listing.Prepared;
	h := s.dht;
	r := s.root;
	if !h || !r || !h.list_tags.count return none, false;
	host, port := invite_address(s);
	code := first_invite(s);
	members := 0;
	tags: []string;
	about: string;
	{
		locks.guard(*s.db_mu);
		members = cast(int) query_int(s.db, "SELECT COUNT(*) FROM users WHERE left = 0 AND banned = 0;");
		tags = h.list_tags;
		about = h.list_about;
	}
	if !tags.count return none, false;
	// A rotation replaces the signing key and frees its cache while it holds pending_mu, so the record and the key are read under it.
	locks.lock(*r.pending_mu);
	locks.lock(*r.mu);
	update := array_copy(r.record,, temp);
	locks.unlock(*r.mu);
	spec := listing.Spec.{name = ifx s.name then s.name else "fastcord server", description = about, invite = ifx code then invite_url(s, host, port, code) else "",
		tags = tags, members = cast(u32) members, seq = cast(u64) (unix_ms() / 1000)};
	value := listing.make(*r.keys, update, spec);
	locks.unlock(*r.pending_mu);
	if !value.count { host_log(s, "The server's listing couldn't be made."); return none, false; }
	p := listing.prepare(h.node, r.keys.root, value, spec);
	if !p.records.count { host_log(s, "The server's listing couldn't be made."); return none, false; }
	return p, true;
}

// GET LISTING_PATH/<topic>: the servers listed under a topic, as {"listings": [{"root": hex, "weight": n, "value": base64}]}, the
// ones the asking member's server list holds not ranked here (the client does that).
listing_route :: (c: *Conn, req: http.Request) -> bool {
	s := c.server;
	h := s.dht;
	topic := advance(req.path, LISTING_PATH.count);
	if req.method != "GET" || !begins_with(topic, "/") return json_error(c, 404, 0, "404: Not Found");
	topic = advance(topic, 1);
	if !listing.tag_text_ok(topic) return json_error(c, 404, 0, "404: Not Found");
	found := listing.fetch(h.node, topic, .[]);
	sb: String_Builder;
	sb.allocator = temp;
	append(*sb, "{\"listings\": [");
	for found {
		if it_index append(*sb, ", ");
		print(*sb, "{\"root\": \"%\", \"weight\": %, \"value\": \"%\"}", hex(it.listing.root,, temp), it.weight, base64_encode(cast(string) it.value,, temp));
	}
	append(*sb, "]}");
	return respond(c, 200, builder_to_string(*sb,, temp));
}

Listed :: struct {
	info: listing.Listing;  // Its strings are in temp.
	weight: int;
}

// browse_listings asks the hosted server at host:port (a member's token) for a topic and returns what verifies, ranked: the roots
// in joined first. The strings of each Listed are in temp.
browse_listings :: (host: string, port: int, pin: [32]u8, sni: string, token: string, topic: string, joined: [][32]u8) -> []Listed {
	out: [..]Listed;
	out.allocator = temp;
	if !listing.tag_text_ok(topic) return out;
	status, body := chain_request(host, port, pin, sni, "GET", tprint("%/%", LISTING_PATH, topic), token, "");
	if status != 200 return out;
	v, err := etf.from_json(body,, temp);
	list: etf.Value;
	if err == .None && v.kind == .Map list = etf.map_get(v.map, "listings");
	if list.kind != .List return out;
	now := unix_ms();
	for list.list {
		if it_index >= listing.MAX_CANDIDATES break;
		if it.kind != .Map continue;
		root: [32]u8;
		rv, _ := etf.map_get(it.map, "root");
		vv, _ := etf.map_get(it.map, "value");
		wv, _ := etf.map_get(it.map, "weight");
		if rv.kind != .String || vv.kind != .String || !unhex(rv.s, root) continue;
		value, ok := base64_decode(vv.s,, temp);
		if !ok continue;
		l, r := listing.check_value(cast([]u8) value, root, now);
		if r != .Ok || !listing.has_tag(l, topic) continue;
		array_add(*out, .{l, ifx wv.kind == .Int then cast(int) wv.i else 0});
	}
	for i: 1..out.count - 1 {
		x := out[i];
		xj := listing.is_joined(x.info.root, joined);
		j := i;
		while j > 0 {
			p := out[j - 1];
			pj := listing.is_joined(p.info.root, joined);
			before := ifx xj != pj then xj else ifx x.weight != p.weight then x.weight > p.weight else x.info.members > p.info.members;
			if !before break;
			out[j] = p;
			j -= 1;
		}
		out[j] = x;
	}
	return out;
}
