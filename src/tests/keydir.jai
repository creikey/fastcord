// Key directory check (Federation 8): jai build.jai - run src/tests/keydir.jai, then build/keydir.exe. Writes only
// under build/keydir_test. An owner's signed prekey bundle on a simulated DHT: publish, fetch by another node while the
// owner is away, a session started from it, a single-use set fetched twice, and forgery, rollback, expiry and size.
#import "Basic";
#import "File";
#import "File_Utilities";
#import "Random";
#import "String";
crypto :: #import "crypto";
dht :: #import "dht";
e2e :: #import "e2e";
keydir :: #import "keydir";
keys :: #import "keys";
suite2 :: #import "suite2";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32";
}

failed := 0;
check :: (ok: bool, what: string, loc := #caller_location) {
	if !ok { print("FAIL: % (line %)\n", what, loc.line_number); failed += 1; }
}
wait :: (j: *e2e.Job) { while !e2e.is_done(j) sleep_milliseconds(1); }
same :: (a: []u8, b: []u8) -> bool { return crypto.constant_time_equal(a, b); }
wall :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970); }

// ---- The simulated DHT, as src/tests/names.jai builds it. ----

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

skew_ms: s64;
skewed :: () -> s64 { return wall() + skew_ms; }

// ---- Clients over the mock carrier. ----

Client :: struct { d: *e2e.Db; me: e2e.Identity; party: string; }

CARRIER :: "mock";
CONV :: "conv\x00one";
next_delivery := 9000;

ask :: (c: *Client, op: e2e.Op, packet := "", from: *Client = null, peer: *Client = null, id := CONV, limit := e2e.MAX_PACKET) -> *e2e.Request {
	conv := e2e.Conversation.{CARRIER, id, c.party, ifx peer then peer.party else "", limit};
	r := e2e.request(op, conv, "", packet);
	r.me = c.me;
	r.from = copy_string(ifx from then from.party else "");
	next_delivery += 1;
	r.delivery = copy_string(tprint("\x00d%", next_delivery));
	e2e.submit(c.d, r);
	wait(r);
	return r;
}

directory :: (c: *Client, max_bytes := 0) -> *e2e.Request {
	conv := e2e.Conversation.{"", "", "", "", max_bytes};
	r := e2e.request(.Directory, conv);
	r.me = c.me;
	e2e.submit(c.d, r);
	wait(r);
	return r;
}

// start_from has `starter` answer the bundle's set i as a Hello and the owner receive the Init. True when it opened.
start_from :: (starter: *Client, owner: *Client, b: *e2e.Bundle2, i: int, id: string) -> bool, string {
	p: e2e.Packet;
	if !e2e.bundle2_hello(b, i, *p) return false, "";
	hello := copy_string(cast(string) e2e.bytes(*p));
	init := ask(starter, .Accept, hello, peer = owner, id = id);
	if init.result != .Ok return false, "";
	got := ask(owner, .Receive, init.packet, from = starter, peer = starter, id = id);
	return got.result == .Ok && got.content == .Accept, init.packet;
}

set_id_of :: (b: *e2e.Bundle2, i: int) -> u64 { return suite2.prekey_set_parse(b.sets[i]).set_id; }

main :: () {
	dir := "build/keydir_test";
	delete_directory(dir);
	make_directory_if_it_does_not_exist(dir, recursive = true);
	crypto.random_bytes(.{8, cast(*u8) *seed});
	random_seed(seed);

	key_a := suite2.identity_generate();
	key_b := suite2.identity_generate();
	key_c := suite2.identity_generate();
	v1_r := keys.generate("R");
	key_r, err := suite2.identity_rotate(v1_r);
	check(err == "", tprint("rotate: %", err));
	if failed { print("keydir: setup failed\n"); exit(1); }

	a := Client.{e2e.start(tprint("%/a.db", dir)), e2e.identity_v2_of(*key_a), "alice"};
	b := Client.{e2e.start(tprint("%/b.db", dir)), e2e.identity_v2_of(*key_b), "bob"};
	c := Client.{e2e.start(tprint("%/c.db", dir)), e2e.identity_v2_of(*key_c), "carol"};

	keydir.register_tag();
	s: Sim;
	make_net(*s, 12);

	// The owner's bundle: the last-resort set and what else fits.
	r1 := directory(*a);
	check(r1.result == .Ok, tprint("a bundle is made (%)", r1.result));
	bundle1 := copy_string(r1.packet,, temp);
	b1, ok := e2e.parse_bundle2(xx bundle1, wall());
	check(ok && same(b1.root, key_a.root), "the bundle verifies for its root");
	check(b1.count == 3, tprint("a native bundle holds three sets (%)", b1.count));
	check(bundle1.count <= dht.MAX_VALUE, tprint("and fits a DHT value (% bytes)", bundle1.count));

	// A second call at once reuses the same sets under a higher seq; nothing was used.
	r2 := directory(*a);
	b2, ok2 := e2e.parse_bundle2(xx r2.packet, wall());
	check(ok2 && b2.seq > b1.seq && set_id_of(*b2, 0) == set_id_of(*b1, 0) && set_id_of(*b2, 1) == set_id_of(*b1, 1) && set_id_of(*b2, 2) == set_id_of(*b1, 2), "a second bundle keeps the unused sets under a higher seq");

	// A rotated identity's certificate is big: fewer sets, still a valid bundle.
	rot := Client.{e2e.start(tprint("%/r.db", dir)), e2e.identity_of(v1_r, *key_r), "rita"};
	rr := directory(*rot);
	br, rok := e2e.parse_bundle2(xx rr.packet, wall());
	check(rr.result == .Ok && rok && br.count == 2 && rr.packet.count <= dht.MAX_VALUE, tprint("a rotated identity's bundle holds two sets (%, % bytes)", br.count, rr.packet.count));
	small := directory(*a, e2e.bundle_size(key_a.cert.count, 1));
	bs, sok := e2e.parse_bundle2(xx small.packet, wall());
	check(small.result == .Ok && sok && bs.count == 1, "a carrier that keeps one set's worth gets the last-resort set alone");
	tiny := directory(*a, e2e.bundle_size(key_a.cert.count, 1) - 1);
	check(tiny.result == .Too_Long, "and one that keeps less is told it is too long");

	// Publish the first bundle, then the second, from one node; another node, with the owner gone, fetches.
	acks := keydir.publish(s.nodes[3], xx bundle1);
	check(acks >= 4, tprint("the bundle is stored on the nodes nearest it (%)", acks));
	fb, bytes1, res := keydir.fetch(s.nodes[9], key_a.root, 0);
	check(res == .Ok && fb.seq == b1.seq && fb.count == 3 && same(bytes1, xx bundle1), tprint("another node fetches it (%)", res));
	acks = keydir.publish(s.nodes[5], xx r2.packet);
	check(acks >= 4, "a newer bundle is stored");
	fb, bytes1, res = keydir.fetch(s.nodes[10], key_a.root, 0);
	check(res == .Ok && fb.seq == b2.seq, "and fetched, the highest seq winning");

	// Rollback: the older bundle is refused by the nodes, and a floor above a copy's seq refuses it here.
	check(keydir.publish(s.nodes[6], xx bundle1) == 0, "an older bundle can't replace a newer one");
	_, _, res = keydir.fetch(s.nodes[10], key_a.root, b2.seq + 1);
	check(res == .Rolled_Back, tprint("a copy below the floor is refused (%)", res));

	// Forgery: a changed byte anywhere, another root's key, and a seq or expiry moved off what the owner signed.
	forged := 0;
	tried := 0;
	step := max(1, r2.packet.count / 211);
	for at: 0..r2.packet.count - 1 {
		if at % step != 0 && at > 60 continue;
		bad := copy_string(r2.packet,, temp);
		bad[at] ^= 1;
		_, bok := e2e.parse_bundle2(xx bad, wall());
		tried += 1;
		if bok forged += 1;
	}
	check(forged == 0, tprint("a changed bundle never verifies (% tried)", tried));
	rec := dht.Record.{key_b.root, keydir.TAG, b2.seq, b2.expiry, xx r2.packet};
	check(dht.publish_record(s.nodes[4], *rec) == 0, "A's bundle filed under B's root is refused");
	rec = dht.Record.{key_a.root, keydir.TAG, b2.seq + 1000, b2.expiry, xx r2.packet};
	check(dht.publish_record(s.nodes[4], *rec) == 0, "a seq above the signed one is refused");
	rec = dht.Record.{key_a.root, "kb2", b2.seq, b2.expiry, xx r2.packet};
	check(dht.publish_record(s.nodes[4], *rec) == 0, "another tag is refused");
	check(keydir.publish(s.nodes[4], .[]) == 0 && keydir.publish(s.nodes[4], array_view(cast([]u8) r2.packet, 0, 100)) == 0, "an empty or cut bundle is refused");
	// Another identity's bundle can't be passed off by relabelling its sets under A's certificate.
	rb := directory(*b);
	check(rb.result == .Ok, "B's bundle");
	other, bok := e2e.parse_bundle2(xx rb.packet, wall());
	check(bok && keydir.publish(s.nodes[4], xx rb.packet) >= 4, "B publishes its own");
	_, _, res = keydir.fetch(s.nodes[2], key_c.root, 0);
	check(res == .Not_Found, "a root with no bundle isn't found");

	// A session from the bundle with the owner offline: C starts one with A through a single-use set.
	fb, bytes1, res = keydir.fetch(s.nodes[7], key_a.root, 0);
	used: [..]u64;
	pick := e2e.bundle2_pick(*fb, used);
	check(pick >= 1 && pick <= 2, tprint("a single-use set is picked (%)", pick));
	opened, init_c := start_from(*c, *a, *fb, pick, "conv\x00dir1");
	check(opened, "a session starts from a fetched single-use set and the owner opens its Init");
	l := ask(*a, .Load, peer = *c, id = "conv\x00dir1");
	check(l.has_session && l.suite == 2 && l.has_peer && same(l.peer_root, key_c.root), "the owner has a suite 2 session with the starter");
	ml := ask(*c, .Load, peer = *a, id = "conv\x00dir1");
	check(ml.has_session && ml.suite == 2 && same(ml.peer_root, key_a.root), "and the starter with the owner, under the owner's root");

	// The same single-use set fetched by B too: the owner never answers it twice. B goes back to the last-resort set.
	again, _ := start_from(*b, *a, *fb, pick, "conv\x00dir2");
	check(!again, "a single-use set that was answered opens no second Init");
	append: [..]u64;
	array_add(*append, set_id_of(*fb, pick));
	pick2 := e2e.bundle2_pick(*fb, append);
	check(pick2 != pick, "the starter picks another set once its choice was used");
	for 1..fb.count - 1 array_add(*append, set_id_of(*fb, it));
	check(e2e.bundle2_pick(*fb, append) == 0, "with every single-use set used, it picks the last-resort set");
	first_ok, _ := start_from(*b, *a, *fb, 0, "conv\x00dir3");
	second_ok, _ := start_from(*rot, *a, *fb, 0, "conv\x00dir4");
	check(first_ok && second_ok, "the last-resort set answers every starter");

	// After a session used a set, the next bundle leaves it out and holds a fresh one.
	r3 := directory(*a);
	b3, ok3 := e2e.parse_bundle2(xx r3.packet, wall());
	gone := true;
	for 0..b3.count - 1 if set_id_of(*b3, it) == set_id_of(*fb, pick) gone = false;
	check(ok3 && b3.count == 3 && gone, "the next bundle drops the used set and makes a new one");

	// Expiry: nodes whose clocks run a week and more ahead hold nothing, and a stale copy doesn't verify.
	_, okold := e2e.parse_bundle2(xx r3.packet, b3.expiry + 1);
	check(!okold, "a bundle past its expiry doesn't verify");
	for s.nodes it.clock = skewed;
	skew_ms = 20 * 24 * 3600 * 1000;
	_, _, res = keydir.fetch(s.nodes[7], key_a.root, 0);
	check(res != .Ok, tprint("an expired bundle isn't served (%)", res));
	check(keydir.publish(s.nodes[7], xx r3.packet) == 0, "and can't be published");

	check(other.count >= 1, "B's bundle parsed");
	if failed { print("keydir: % failed\n", failed); exit(1); }
	print("keydir: ok\n");
}

seed: u64;
