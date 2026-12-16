// Public server listing check (Federation 7): jai build.jai - run src/tests/listing.jai, then build/listing.exe. Servers announce
// signed listings and proof-of-work pointers on a simulated DHT, and another node finds them by topic, ranked by the servers
// it is in. Also forged and misfiled pointers, a pointer with too little work, a tampered or foreign listing, expiry, and the
// set tag's merge rules (dedupe by seq, the heaviest stay when full, the over are dropped).
#import "Basic";
#import "Random";
authority :: #import "authority";
crypto :: #import "crypto";
dht :: #import "dht";
listing :: #import "listing";
suite2 :: #import "suite2";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32";
}

failed := 0;
check :: (ok: bool, what: string, loc := #caller_location) {
	if !ok { print("FAIL: % (line %)\n", what, loc.line_number); failed += 1; }
}
wall :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970); }
DAY :: 24 * 3600 * 1000;

BITS :: 4;
Sim :: struct { nodes: [..]*dht.Node; }

sim_call :: (user: *void, to: dht.Contact, request: []u8) -> []u8, bool {
	s := cast(*Sim) user;
	for s.nodes if memcmp(it.self.addr.ip.data, to.addr.ip.data, 4) == 0 && memcmp(it.self.root.data, to.root.data, 32) == 0 return dht.handle(it, request), true;
	return .[], false;
}

make_net :: (s: *Sim, n: int) {
	for i: 0..n - 1 {
		node := New(dht.Node);
		root: [32]u8;
		crypto.random_bytes(root);
		a: dht.Addr;
		a.family = 4;
		a.ip[0], a.ip[1], a.ip[2], a.ip[3] = 10, xx (i + 1), 0, 1;
		a.port = 4000;
		dht.start(node, root, dht.mine(root, BITS), a, .{s, sim_call}, BITS);
		array_add(*s.nodes, node);
		if i == 0 continue;
		dht.bootstrap(node, .[s.nodes[0].self]);
		for s.nodes dht.maintain(it);
		reset_temporary_storage();
	}
}

Server :: struct { k: suite2.Keys2; log: authority.Log; update: []u8; }

make_server :: () -> *Server {
	s := New(Server);
	s.k = suite2.identity_generate();
	ok: bool;
	s.log, ok = authority.create2(*s.k, wall() + 300 * DAY);
	check(ok, "a server's log");
	s.update = array_copy(authority.update(*s.log, 0));
	return s;
}

spec_of :: (name: string, tags: []string, members: u32, seq: u64) -> listing.Spec {
	return .{name = name, description = "A place to talk.", invite = "fc://example/code", tags = tags, members = members, seq = seq};
}

has :: (found: []listing.Found, root: [32]u8) -> bool {
	for found if memcmp(it.listing.root.data, root.data, 32) == 0 return true;
	return false;
}

// The test set tag: an entry is its name (byte 0, the rest of the 32 zero), seq (32 to 39), weight (40; 0xFF is invalid)
// and seconds to live (41; 0 is already over).
test_check :: (entry: []u8, bucket: [32]u8, now_ms: s64) -> expiry: s64, weight: int {
	if entry.count != 48 || entry[40] == 0xFF return 0, 0;
	return ifx entry[41] then now_ms + cast(s64) entry[41] * 1000 else now_ms - 1000, cast(int) entry[40];
}

has_id :: (set: []u8, id: u8) -> bool {
	for 0..set.count / 48 - 1 if set[it * 48] == id return true;
	return false;
}

entry_of :: (id: u8, seq: u64, weight: u8, expiry_s: u8) -> [48]u8 {
	e: [48]u8;
	e[0] = id;
	memcpy(e.data + 32, *seq, 8);
	e[40], e[41] = weight, expiry_s;
	return e;
}

main :: () {
	seed: u64;
	crypto.random_bytes(.{8, cast(*u8) *seed});
	random_seed(seed);
	listing.register_tags();
	dht.register_set("tst", 48, 4, test_check);
	s: Sim;
	make_net(*s, 12);
	now := wall();

	// Servers: A and B talk chess, C talks go and also is misfiled in chess by hand, D lists chess but is never announced.
	a, b, c := make_server(), make_server(), make_server();
	seq := cast(u64) (now / 1000);
	va := listing.make(*a.k, a.update, spec_of("Alpha", .["chess", "tabletop"], 120, seq));
	vb := listing.make(*b.k, b.update, spec_of("Beta", .["chess"], 40, seq));
	vc := listing.make(*c.k, c.update, spec_of("Gamma", .["go"], 900, seq));
	check(va.count > 0 && vb.count > 0 && vc.count > 0, "listings are made");
	check(va.count <= dht.MAX_VALUE, tprint("a listing fits a DHT value (% bytes)", va.count));
	bad := listing.make(*a.k, a.update, spec_of("", .["chess"], 1, seq));
	check(!bad.count, "a listing with no name isn't made");
	bad = listing.make(*a.k, a.update, spec_of("Alpha", .["Chess"], 1, seq));
	check(!bad.count, "a topic must be lower case");
	l, r := listing.check_value(va, a.k.root, now);
	check(r == .Ok && l.name == "Alpha" && l.tags.count == 2 && l.members == 120, tprint("a listing verifies for its root (%)", r));
	_, r = listing.check_value(va, b.k.root, now);
	check(r == .Malformed, tprint("another root's listing is refused (%)", r));
	tampered := array_copy(va,, temp);
	tampered[58] ^= 1; // Inside the signed body: the first byte of the name.
	_, r = listing.check_value(tampered, a.k.root, now);
	check(r != .Ok, tprint("a changed listing doesn't verify (%)", r));
	_, r = listing.check_value(va, a.k.root, now + 5 * DAY);
	check(r == .Expired || r == .Log_Expired, tprint("an old listing is over (%)", r));
	_, r = listing.check_value(va, a.k.root, now - 3 * DAY);
	check(r != .Ok, tprint("a listing from the future is refused (%)", r));

	acks := listing.announce(s.nodes[1], a.k.root, va, spec_of("Alpha", .["chess", "tabletop"], 120, seq));
	check(acks >= 2, tprint("Alpha announces (% stores)", acks));
	acks = listing.announce(s.nodes[2], b.k.root, vb, spec_of("Beta", .["chess"], 40, seq));
	check(acks >= 1, tprint("Beta announces (% stores)", acks));
	acks = listing.announce(s.nodes[3], c.k.root, vc, spec_of("Gamma", .["go"], 900, seq));
	check(acks >= 1, tprint("Gamma announces (% stores)", acks));
	reset_temporary_storage();

	// Another node, which holds none of it itself, finds them by topic.
	reader := s.nodes[9];
	found := listing.fetch(reader, "chess", .[]);
	check(found.count == 2 && has(found, a.k.root) && has(found, b.k.root) && !has(found, c.k.root), tprint("chess finds Alpha and Beta only (%)", found.count));
	found = listing.fetch(reader, "go", .[]);
	check(found.count == 1 && has(found, c.k.root) && found[0].listing.name == "Gamma", tprint("go finds Gamma (%)", found.count));
	found = listing.fetch(reader, "tabletop", .[]);
	check(found.count == 1 && has(found, a.k.root), "a server's second topic finds it");
	found = listing.fetch(reader, "nothing", .[]);
	check(!found.count, "an unknown topic finds nothing");
	for listing.fetch(reader, "chess", .[]) {
		_, again := listing.check_value(it.value, it.listing.root, now);
		check(again == .Ok && it.weight >= listing.DIFFICULTY, "what a client gets verifies again, and carries its work");
	}

	// Ranking: the servers you are in come first, whatever their size.
	found = listing.fetch(reader, "chess", .[b.k.root]);
	check(found.count == 2 && memcmp(found[0].listing.root.data, b.k.root.data, 32) == 0, "a server you are in ranks first");
	found = listing.fetch(reader, "chess", .[a.k.root]);
	check(found.count == 2 && memcmp(found[0].listing.root.data, a.k.root.data, 32) == 0, "and so does the other when you are in that one");

	// A pointer by hand: Gamma (a go server) put into chess's bucket is dropped, since its listing doesn't name chess.
	bucket := listing.bucket_root("chess", listing.bucket_of(c.k.root, "chess"));
	e := listing.make_pointer(bucket, c.k.root, seq);
	expiry, _ := listing.pointer_check(e, bucket, now);
	rec := dht.Record.{bucket, listing.INDEX_TAG, seq, expiry, e};
	check(dht.publish_record(s.nodes[4], *rec) > 0, "a pointer with enough work is stored");
	found = listing.fetch(reader, "chess", .[]);
	check(found.count == 2 && !has(found, c.k.root), "a server that doesn't name the topic isn't shown under it");

	// A pointer to a root with no listing, and one with too little work.
	ghost: [32]u8;
	crypto.random_bytes(ghost);
	ge := listing.make_pointer(bucket, ghost, seq);
	gexp, _ := listing.pointer_check(ge, bucket, now);
	grec := dht.Record.{bucket, listing.INDEX_TAG, seq, gexp, ge};
	dht.publish_record(s.nodes[5], *grec);
	found = listing.fetch(reader, "chess", .[]);
	check(found.count == 2 && !has(found, ghost), "a pointer to nothing shows nothing");
	lazy: [48]u8;
	memcpy(lazy.data, ghost.data, 32);
	lrec := dht.Record.{bucket, listing.INDEX_TAG, seq, (cast(s64) seq + 1000) * 1000, lazy};
	check(dht.publish_record(s.nodes[6], *lrec) == 0, "a pointer with no work is refused");
	other := listing.bucket_root("chess", (listing.bucket_of(c.k.root, "chess") + 1) % listing.BUCKETS);
	orec := dht.Record.{other, listing.INDEX_TAG, seq, expiry, e};
	check(dht.publish_record(s.nodes[6], *orec) == 0, "and a pointer's work is for one bucket only");

	// The set tag's rules, on the small test tag (4 entries: weight is byte 40, seconds to live byte 41).
	st := dht.set_of("tst");
	zero: [32]u8;
	big: [..]u8;
	big.allocator = temp;
	for i: 1..6 { e := entry_of(xx i, 5, xx (i * 10), 250); array_add(*big, ..e); }
	merged := dht.set_merge(st, zero, .[], big, now);
	check(merged.count == 4 * 48, tprint("a full set keeps max_entries (%)", merged.count / 48));
	kept: [8]bool;
	for 0..merged.count / 48 - 1 kept[merged[it * 48]] = true;
	check(kept[3] && kept[4] && kept[5] && kept[6] && !kept[1] && !kept[2], "the heaviest stay");
	e1 := entry_of(3, 9, 30, 250);
	merged = dht.set_merge(st, zero, merged, e1, now);
	check(merged.count == 4 * 48, "a refreshed entry doesn't grow the set");
	found_seq: [2]u64;
	for 0..3 if merged[it * 48] == 3 found_seq[0] = dht.entry_seq(array_view(merged, it * 48, 48));
	check(found_seq[0] == 9, "the highest seq of a name wins");
	older := entry_of(3, 2, 30, 250);
	merged = dht.set_merge(st, zero, merged, older, now);
	for 0..3 if merged[it * 48] == 3 found_seq[1] = dht.entry_seq(array_view(merged, it * 48, 48));
	check(found_seq[1] == 9, "an older seq doesn't replace it");
	over := entry_of(7, 1, 99, 0);
	merged = dht.set_merge(st, zero, merged, over, now);
	check(merged.count == 4 * 48 && !has_id(merged, 7), "an entry already over is dropped");
	invalid := entry_of(8, 1, 99, 250);
	invalid[40] = 0xFF;
	check(dht.set_expiry(st, zero, invalid, now) == 0, "an invalid entry makes a value invalid");

	if failed { print("listing: % failed\n", failed); exit(1); }
	print("listing: ok\n");
}
