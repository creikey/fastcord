// Names check (Federation 2): jai build.jai - run src/tests/names.jai, then build/names.exe. Normalization and
// confusables, delegations resolved down a chain, scope narrowing, expiry, repointing against a pinned child,
// cycles and caps, the relay's resolution cache, and grants carried by a simulated DHT.
#import "Basic";
#import "Random";
names :: #import "names";
dht :: #import "dht";
relay :: #import "relay";
authority :: #import "authority";
crypto :: #import "crypto";
keys :: #import "keys";
suite2 :: #import "suite2";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32";
}

failed := 0;
check :: (ok: bool, what: string) {
	if !ok { print("FAIL: %\n", what); failed += 1; }
}

DAY :: 24 * 3600 * 1000;
wall :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970); }

// ---- Where grants live, and what the resolver may fetch. ----

Entry :: struct { issuer: [32]u8; label: string; blob: []u8; }
Store :: struct { entries: [..]Entry; fetches: int; off: bool; }
store: Store;

store_fetch :: (user: *void, issuer: [32]u8, label: string) -> []u8 {
	store.fetches += 1;
	if store.off return .[];
	for store.entries if memcmp(it.issuer.data, issuer.data, 32) == 0 && it.label == label return it.blob;
	return .[];
}

source :: () -> names.Source { return .{null, store_fetch}; }

put :: (issuer: [32]u8, label: string, blob: []u8) {
	for *store.entries if memcmp(it.issuer.data, issuer.data, 32) == 0 && it.label == label { it.blob = blob; return; }
	array_add(*store.entries, .{issuer, copy_string(label), blob});
}

Id :: struct { k: keys.Keypair; log: authority.Log; }

make_id :: (name: string) -> *Id {
	id := New(Id);
	id.k = keys.generate(name);
	ok: bool;
	id.log, ok = authority.create(id.k, wall() + 300 * DAY);
	check(ok, "genesis");
	return id;
}

// grant has parent sign "label -> child" and files it with the parent's log, as a publisher would.
grant :: (parent: *Id, label: string, child: *Id, types: u32, delegable: bool, depth: u8, expiry: s64, seq: u64 = 1) -> []u8 {
	spec := names.Spec.{label = label, child = child.k.root, delegable = delegable, depth = depth, types = types, seq = seq, issued = wall() - 600000, expiry = expiry};
	blob := names.issue(parent.k, spec);
	check(blob.count > 0, tprint("a grant for % is signed", label));
	packed := array_copy(names.pack_proof(blob, authority.update(*parent.log, 0)));
	put(parent.k.root, label, packed);
	return blob;
}

resolve :: (ctx: *names.Context, anchor: *Id, path: string, want: u32 = names.REC_SERVER) -> names.Resolved, names.Result {
	r, res := names.resolve(ctx, anchor.k.root, path, want, wall());
	return r, res;
}

has :: (f: names.Label_Flags, g: names.Label_Flags) -> bool { return (f & g) != 0; }

same :: (a: [32]u8, b: [32]u8) -> bool { return memcmp(a.data, b.data, 32) == 0; }

// ---- The simulated DHT, as src/tests/witness.jai builds it. ----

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

fake_ms: s64;
fake_clock :: () -> s64 { fake_ms += 1000; return fake_ms; }

main :: () {
	crypto.random_bytes(.{8, cast(*u8) *seed});
	random_seed(seed);
	t0 := current_time_monotonic();
	test_labels();

	now := wall();
	A, B, C, D, E := make_id("A"), make_id("B"), make_id("C"), make_id("D"), make_id("E");
	SERVER :: names.REC_SERVER;
	COMM :: names.REC_COMMUNITY;
	ctx: names.Context;
	ctx.source = source();

	// B names C "chat", and A adopts B afterwards as "community": neither B nor C changes.
	grant(B, "chat", C, SERVER, false, 0, now + 100 * DAY);
	r, res := resolve(*ctx, B, "chat");
	check(res == .Ok && same(r.root, C.k.root), tprint("B resolves chat to C (%)", res));
	b_before := array_copy(authority.update(*B.log, 0));
	grant(A, "community", B, SERVER | COMM, true, 1, now + 200 * DAY);
	r, res = resolve(*ctx, A, "community/chat");
	check(res == .Ok && same(r.root, C.k.root) && r.chain_count == 3, tprint("A resolves community/chat to C through B (%, %)", res, r.chain_count));
	check(same(r.chain[0], A.k.root) && same(r.chain[1], B.k.root) && same(r.chain[2], C.k.root), "the chain names A, B and C");
	check(r.scope.expiry == now + 100 * DAY, "the answer's expiry is the earliest in the chain");
	r, res = resolve(*ctx, A, "COMMUNITY/Chat");
	check(res == .Ok && same(r.root, C.k.root), "labels are case-folded");
	after := authority.update(*B.log, 0);
	check(after.count == b_before.count && memcmp(after.data, b_before.data, after.count) == 0, "B's history is untouched by adoption");
	r, res = resolve(*ctx, A, "");
	check(res == .Ok && same(r.root, A.k.root), "the empty path is the anchor itself");

	// Trust flows down only: trusting C or B says nothing about B or A.
	r, res = resolve(*ctx, C, "chat");
	check(res == .Not_Found, "trusting C reaches nothing");
	r, res = resolve(*ctx, A, "chat");
	check(res == .Not_Found, "A has no direct chat");
	r, res = resolve(*ctx, B, "community");
	check(res == .Not_Found, "trusting B doesn't find A's name for it");
	r, res = resolve(*ctx, C, "..");
	check(res == .Bad_Name || res == .Not_Found, "no way up");

	// A second parent reaches the same principal under another name.
	grant(E, "forum", C, SERVER, false, 0, now + 50 * DAY);
	r, res = resolve(*ctx, E, "forum");
	check(res == .Ok && same(r.root, C.k.root), tprint("E reaches C as forum (%)", res));

	// Record types: the chain must allow what is asked for.
	r, res = resolve(*ctx, A, "community/chat", names.REC_USER);
	check(res == .Wrong_Type, "a server link isn't a user");
	r, res = resolve(*ctx, A, "community", COMM);
	check(res == .Ok, "A's community is a community");

	// Scope: a grant may not exceed the one above it, and the whole chain is checked.
	grant(B, "wide", D, names.REC_ALL, false, 0, now + 100 * DAY);
	r, res = resolve(*ctx, A, "community/wide");
	check(res == .Exceeds_Scope, "B can't hand out record types A didn't give B");
	grant(B, "late", D, SERVER, false, 0, now + 250 * DAY);
	r, res = resolve(*ctx, A, "community/late");
	check(res == .Exceeds_Scope, "nor a later expiry");
	grant(B, "deep", D, SERVER, true, 1, now + 100 * DAY);
	r, res = resolve(*ctx, A, "community/deep");
	check(res == .Exceeds_Scope, "nor more depth: A allowed one level under B, none under that");
	grant(C, "x", D, SERVER, false, 0, now + 10 * DAY);
	r, res = resolve(*ctx, A, "community/chat/x");
	check(res == .Exceeds_Scope, "C wasn't allowed to delegate at all");
	r, res = resolve(*ctx, B, "chat/x");
	check(res == .Exceeds_Scope, "and is no different for B, since B's grant of chat said so");
	r, res = resolve(*ctx, C, "x");
	check(res == .Ok, "though C's own grant is good for someone who trusts C");
	grant(B, "ok", D, SERVER, false, 0, now + 90 * DAY);
	r, res = resolve(*ctx, A, "community/ok");
	check(res == .Ok && same(r.root, D.k.root) && r.scope.expiry == now + 90 * DAY, "a grant inside the scope resolves");
	grant(A, "closed", B, SERVER, false, 0, now + 100 * DAY);
	r, res = resolve(*ctx, A, "closed/chat");
	check(res == .Exceeds_Scope, "a grant that may not delegate stops the chain");

	// Expiry.
	grant(A, "soon", D, SERVER, false, 0, now + 600000);
	r, res = names.resolve(*ctx, A.k.root, "soon", SERVER, wall());
	check(res == .Ok, "valid before its expiry");
	r, res = names.resolve(*ctx, A.k.root, "soon", SERVER, now + 700000);
	check(res == .Expired, "refused after it");
	grant(A, "future", D, SERVER, false, 0, now + 100 * DAY);
	spec := names.Spec.{label = "later", child = D.k.root, issued = now + DAY, expiry = now + 2 * DAY};
	put(A.k.root, "later", array_copy(names.pack_proof(names.issue(A.k, spec), authority.update(*A.log, 0))));
	r, res = resolve(*ctx, A, "later");
	check(res == .Not_Yet, "a grant from the future is refused");

	// Forgery and domain separation.
	blob, update, ok := names.unpack_proof(store_fetch(null, A.k.root, "future"));
	check(ok, "a packed grant unpacks");
	bad := array_copy(blob,, temp);
	bad[bad.count - 100] ^= 1;
	put(A.k.root, "forged", array_copy(names.pack_proof(bad, update)));
	r, res = resolve(*ctx, A, "forged");
	check(res == .Wrong_Label || res == .Bad_Signature || res == .Malformed, "a tampered grant is refused");
	put(A.k.root, "swap", array_copy(names.pack_proof(blob, update)));
	r, res = resolve(*ctx, A, "swap");
	check(res == .Wrong_Label, "a grant for another label isn't taken for this one");
	put(E.k.root, "future", array_copy(names.pack_proof(blob, update)));
	r, res = resolve(*ctx, E, "future");
	check(res == .Bad_Log || res == .Wrong_Issuer, "A's grant filed under E is refused");
	other_log := authority.update(*E.log, 0);
	put(A.k.root, "other", array_copy(names.pack_proof(blob, other_log)));
	r, res = resolve(*ctx, A, "other");
	check(res == .Bad_Log, "a log that isn't the issuer's is refused");
	app := names.issue_in(A.k, .{label = "app", child = D.k.root, issued = now - 1000, expiry = now + DAY}, xx names.Grant_Kind.App_Permission, .App_Permission);
	ad, ab, asg, pr := names.parse_delegation(app);
	check(pr == .Wrong_Kind, "an app permission isn't a name");
	mixed := names.issue_in(A.k, .{label = "mixed", child = D.k.root, issued = now - 1000, expiry = now + DAY}, 1, .App_Permission);
	put(A.k.root, "mixed", array_copy(names.pack_proof(mixed, update)));
	r, res = resolve(*ctx, A, "mixed");
	check(res == .Bad_Signature, "a grant signed in another context doesn't verify as a name");
	dev := authority.issue_device_cert(A.k, .ED25519, cast([]u8) "0123456789abcdef0123456789abcdef", authority.CAP_LOGIN, now);
	ad, ab, asg, pr = names.parse_delegation(dev);
	check(pr != .Ok, "a device certificate isn't a delegation");

	// Repointing: a parent can move its own label, but not a child pinned directly.
	check(names.pin(*ctx, A.k.root, "community", B.k.root), "pin A/community to B");
	grant(A, "community", D, SERVER | COMM, true, 1, now + 200 * DAY, 2);
	r, res = resolve(*ctx, A, "community");
	check(res == .Repointed && same(r.root, D.k.root), "the pinned name now leads elsewhere: reported, not followed");
	r, res = resolve(*ctx, B, "chat");
	check(res == .Ok && same(r.root, C.k.root), "B itself, trusted directly, is unchanged");
	unpinned: names.Context;
	unpinned.source = source();
	r, res = resolve(*unpinned, A, "community");
	check(res == .Ok && same(r.root, D.k.root), "without a pin the parent's repoint is followed");
	grant(A, "community", B, SERVER | COMM, true, 1, now + 200 * DAY, 3);
	r, res = resolve(*ctx, A, "community/chat");
	check(res == .Ok, "repointed back, the pin is satisfied again");

	// Cycles terminate: the scope narrows each time round, and caps bound the rest.
	grant(B, "up", A, SERVER | COMM, true, 6, now + 100 * DAY);
	grant(A, "down", B, SERVER | COMM, true, 7, now + 100 * DAY);
	r, res = resolve(*ctx, A, "down/up/down/up/down/up/down/up");
	check(res == .Exceeds_Scope, "walking a cycle runs out of scope");
	r, res = resolve(*ctx, A, "down/up/down/up/down/up/down/up/down");
	check(res == .Too_Deep, "a path past MAX_DEPTH is refused before any fetch");
	fetches := store.fetches;
	found, res2 := names.explore(*ctx, A.k.root, .["down", "up", "community", "chat"], now);
	check(res2 == .Ok && found.count > 0 && store.fetches - fetches <= 32, "exploring a cyclic graph ends");
	seen_a, seen_c := false, false;
	for found { if same(it.root, A.k.root) seen_a = true; if same(it.root, C.k.root) seen_c = true; }
	check(seen_a && seen_c, "it finds the way back to A and on to C");
	check(names.name_for(*ctx, A.k.root, C.k.root, .["community", "chat"], now) == "community/chat", "C's readable name under A");
	small: names.Context;
	small.source = source();
	small.limits.max_nodes = 1;
	r, res = resolve(*small, A, "community/chat");
	check(res == .Over_Budget, "the node cap stops a resolution");
	small.limits = .{max_proof_bytes = 100};
	r, res = resolve(*small, A, "community/chat");
	check(res == .Over_Budget, "the proof-size cap stops it");
	small.limits = .{budget_ms = 1500};
	small.clock = fake_clock;
	fake_ms = 0;
	r, res = resolve(*small, A, "community/chat");
	check(res == .Over_Budget, "the time cap stops it");
	r, res = resolve(*ctx, A, "community//chat");
	check(res == .Bad_Name, "an empty label is refused");

	// The relay's resolver caches a resolution and drops it when a link advances or a grant ends.
	rs: relay.Resolver;
	cached: names.Context;
	cached.source = source();
	cached.cache = *rs;
	grant(A, "cc", C, SERVER, false, 0, now + 1 * DAY);
	r, res = resolve(*cached, A, "cc");
	check(res == .Ok && rs.cache.count == 1, "a resolution is cached");
	store.off = true;
	r, res = resolve(*cached, A, "cc");
	check(res == .Ok && same(r.root, C.k.root), "and answers with the source gone");
	r, res = names.resolve(*cached, A.k.root, "cc", SERVER, now + 2 * DAY);
	check(res == .Not_Found, "but not past the grant's expiry");
	store.off = false;
	authority.add(*A.log, authority.address_entry(4, "203.0.113.1:4433"));
	check(authority.sign(*A.log, A.k.signing, .Signing, now + 300 * DAY), "A advances");
	nr := relay.resolver_notice(*rs, relay.make_notice(A.k.root, authority.update(*A.log, 0)), now);
	check(nr == .Advanced, "the resolver follows A's advance");
	store.off = true;
	r, res = resolve(*cached, A, "cc");
	check(res == .Not_Found, "the cached resolution died with it");
	store.off = false;
	r, res = resolve(*cached, A, "cc");
	check(res == .Behind, "A grant packed with A's older log is refused once A's newer one is known");
	grant(A, "cc", C, SERVER, false, 0, now + 1 * DAY, 2);
	r, res = resolve(*cached, A, "cc");
	check(res == .Ok, "with A's current log it resolves again");

	test_suite2(now);
	test_dht(now, A, B, C);

	print("names: % s\n", to_float64_seconds(current_time_monotonic() - t0));
	if failed { print("names: % failed\n", failed); exit(1); }
	print("names: ok\n");
}

test_labels :: () {
	n, e := names.normalize_label("Community");
	check(e == .None && n == "community", "case folds");
	n, e = names.normalize_label("caf\xC3\xA9");
	n2, e2 := names.normalize_label("cafe\xCC\x81");
	check(e == .None && e2 == .None && n == n2, "NFC and NFD spellings agree");
	n, e = names.normalize_label("\xEF\xBC\xA3\xEF\xBC\xAF\xEF\xBC\xAD");
	check(e == .None && n == "com", "fullwidth letters fold to ASCII");
	n, e = names.normalize_label("a\xE2\x80\x8Db");
	check(e == .None && n == "ab", "invisible joiners are dropped");
	_, e = names.normalize_label("a/b");
	check(e == .Bad_Character, "'/' can't be in a label");
	_, e = names.normalize_label("\xEF\xBC\x8F");
	check(e == .Bad_Character, "nor can a fullwidth one, which folds to it");
	_, e = names.normalize_label("a b");
	check(e == .Bad_Character, "no spaces");
	_, e = names.normalize_label("a\x01");
	check(e == .Bad_Character, "no controls");
	_, e = names.normalize_label("");
	check(e == .Empty, "no empty label");
	_, e = names.normalize_label("\xFF\xFE");
	check(e == .Bad_Utf8, "invalid UTF-8");
	_, e = names.normalize_label("\xCC\x81a");
	check(e == .Leading_Mark, "no leading combining mark");
	long: [64]u8;
	for 0..63 long[it] = #char "a";
	_, e = names.normalize_label(string.{64, long.data});
	check(e == .Too_Long, "63 bytes at most");
	for 0..99 {
		raw: [12]u8;
		crypto.random_bytes(raw);
		a, ea := names.normalize_label(string.{raw.count, raw.data});
		if ea != .None continue;
		b, eb := names.normalize_label(a);
		check(eb == .None && a == b, "normalizing twice changes nothing");
	}

	// Confusables: Cyrillic letters standing in for Latin ones.
	check(names.confusable("paypal", "p\xD0\xB0yp\xD0\xB0l"), "a Cyrillic a in paypal");
	check(names.confusable("scope", "\xD1\x95\xD1\x81\xD0\xBE\xD1\x80\xD0\xB5"), "a whole-Cyrillic scope");
	check(!names.confusable("paypal", "paypal"), "a label isn't confusable with itself");
	check(!names.confusable("paypal", "paypay"), "different words differ");
	check(names.confusable("cafe", "caf\xC3\xA9"), "an accent is confusable");
	f := names.label_flags("p\xD0\xB0ypal");
	check(has(f, .Mixed_Script), "Latin and Cyrillic in one label is flagged");
	f = names.label_flags("\xD1\x95\xD1\x81\xD0\xBE\xD1\x80\xD0\xB5");
	check(has(f, .Looks_Ascii) && !has(f, .Mixed_Script), "a whole-script look-alike is flagged");
	f = names.label_flags("paypal");
	check(f == 0, "an ASCII label is clean");
	f = names.label_flags("\xD0\xBC\xD0\xB8\xD1\x80");
	check(!has(f, .Mixed_Script), "an honest Cyrillic word is not mixed");
}

test_suite2 :: (now: s64) {
	k2 := suite2.identity_generate();
	log, ok := authority.create2(*k2, now + 300 * DAY);
	check(ok, "a suite 2 genesis");
	child := make_id("Child");
	spec := names.Spec.{label = "node", child = child.k.root, delegable = false, types = names.REC_SERVER, issued = now - 1000, expiry = now + 100 * DAY};
	blob := names.issue2(*k2, spec);
	check(blob.count > 0, "a BLINCS-signed grant");
	d, _, _, pr := names.parse_delegation(blob);
	check(pr == .Ok && d.sig_alg == .BLINCS_128, "it parses as BLINCS");
	put(k2.root, "node", array_copy(names.pack_proof(blob, authority.update(*log, 0))));
	ctx: names.Context;
	ctx.source = source();
	r, res := names.resolve(*ctx, k2.root, "node", names.REC_SERVER, now);
	check(res == .Ok && same(r.root, child.k.root), "a suite 2 identity delegates");
	bad := array_copy(blob,, temp);
	bad[bad.count - 50] ^= 1;
	put(k2.root, "node", array_copy(names.pack_proof(bad, authority.update(*log, 0))));
	r, res = names.resolve(*ctx, k2.root, "node", names.REC_SERVER, now);
	check(res == .Bad_Signature, "a tampered BLINCS grant is refused");
}

test_dht :: (now: s64, A: *Id, B: *Id, C: *Id) {
	names.register_tag();
	s: Sim;
	make_net(*s, 12);
	blob, update, _ := names.unpack_proof(store_fetch(null, B.k.root, "chat"));
	acks := names.publish(s.nodes[3], blob, update);
	check(acks >= 4, tprint("the grant is stored on the nodes nearest it (%)", acks));
	ctx: names.Context;
	ctx.source = names.dht_source(s.nodes[9]);
	r, res := names.resolve(*ctx, B.k.root, "chat", names.REC_SERVER, now);
	check(res == .Ok && same(r.root, C.k.root), "another node resolves B's chat from the DHT");
	r, res = names.resolve(*ctx, B.k.root, "missing", names.REC_SERVER, now);
	check(res == .Not_Found, "an unpublished label isn't found");
	bad := array_copy(blob,, temp);
	bad[bad.count - 10] ^= 1;
	check(names.publish(s.nodes[4], bad, update) == 0, "a tampered grant is refused by the nodes");
	check(names.publish(s.nodes[4], blob, authority.update(*A.log, 0)) == 0, "a grant with another identity's log is refused");
	// A grant published under another tag can't hide behind it.
	rec := dht.Record.{B.k.root, names.tag_of("other"), 1, now + DAY, names.pack_proof(blob, update)};
	check(dht.publish_record(s.nodes[5], *rec) == 0, "a grant under the tag of another label is refused");
	// The grant, then a newer one: the highest seq wins.
	grant(B, "chat", C, names.REC_SERVER, false, 0, now + 100 * DAY, 2);
	nb, nu, _ := names.unpack_proof(store_fetch(null, B.k.root, "chat"));
	check(names.publish(s.nodes[6], nb, nu) >= 4, "a newer grant is stored");
	r, res = names.resolve(*ctx, B.k.root, "chat", names.REC_SERVER, now);
	if res != .Ok {
		fr := dht.find_record(s.nodes[9], B.k.root, names.tag_of("chat"), 3);
		print("diagnosis: resolve gave %; a 3-path lookup found %, % paths, % agree, seq %\n", res, fr.found, fr.paths, fr.agree, fr.record.seq);
	}
	check(res == .Ok, tprint("and still resolves (%)", res));
}

seed: u64;
