// DHT check (Federation 3): jai build.jai - run src/tests/dht.jai, then build/dht.exe. A simulated network of
// nodes in one process: each call goes through Sim to the target's handle(), so the wire format, routing,
// lookups and verification all run, with no sockets.
#import "Basic";
#import "Random";
dht :: #import "dht";
authority :: #import "authority";
crypto :: #import "crypto";
keys :: #import "keys";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32";
}

failed := 0;
check :: (ok: bool, what: string) {
	if !ok { print("FAIL: %\n", what); failed += 1; }
}

DAY :: 24 * 3600 * 1000;
S1 :: 2; // The genesis is checkpoint 1, so the first batch signed is 2.
S2 :: 3;
BITS :: 4;

Sim :: struct {
	nodes: [..]*dht.Node;
	down: [..]bool;
	evil: [..](s: *Sim, i: int, request: []u8) -> []u8;
	stale: dht.Record; // What a rolling-back node returns.
	calls: int;
}

sim_call :: (user: *void, to: dht.Contact, request: []u8) -> []u8, bool {
	s := cast(*Sim) user;
	s.calls += 1;
	i := cast(int) to.addr.ip[2] * 256 + to.addr.ip[3];
	if i >= s.nodes.count || s.down[i] || memcmp(s.nodes[i].self.root.data, to.root.data, 32) != 0 return .[], false;
	if s.evil[i] return s.evil[i](s, i, request), true;
	return dht.handle(s.nodes[i], request), true;
}

addr_of :: (i: int) -> dht.Addr {
	a: dht.Addr;
	a.family = 4;
	a.ip[0], a.ip[1], a.ip[2], a.ip[3] = 10, 0, xx (i / 256), xx (i % 256);
	a.port = 4000;
	return a;
}

random_root :: () -> [32]u8 { r: [32]u8; crypto.random_bytes(r); return r; }

make_net :: (s: *Sim, n: int) {
	for i: 0..n - 1 {
		node := New(dht.Node);
		root := random_root();
		ok := dht.start(node, root, dht.mine(root, BITS), addr_of(i), .{s, sim_call}, BITS);
		check(ok, "a node starts with its mined proof");
		array_add(*s.nodes, node);
		array_add(*s.down, false);
		array_add(*s.evil, null);
		if i == 0 continue;
		seeds: [..]dht.Contact;
		seeds.allocator = temp;
		array_add(*seeds, .{s.nodes[0].self.root, 0, addr_of(0)});
		j := cast(int) (random_get() % cast(u64) i);
		array_add(*seeds, .{s.nodes[j].self.root, 0, addr_of(j)});
		dht.bootstrap(node, seeds);
		for s.nodes dht.maintain(it);
		reset_temporary_storage();
	}
}

evil_stale :: (s: *Sim, i: int, request: []u8) -> []u8 {
	m, ok := dht.parse(request);
	if !ok || m.type != .Find_Value || m.kind != .Record return dht.handle(s.nodes[i], request);
	r := dht.reply(s.nodes[i], .Value);
	r.kind = .Record;
	dht.fill_closest(s.nodes[i], *r, m.target, m.from.root);
	r.has_value = true;
	r.record = s.stale;
	return dht.encode(*r);
}

evil_chunk :: (s: *Sim, i: int, request: []u8) -> []u8 {
	m, ok := dht.parse(request);
	if !ok || m.type != .Find_Value || m.kind != .Chunk return dht.handle(s.nodes[i], request);
	r := dht.reply(s.nodes[i], .Value);
	r.kind = .Chunk;
	dht.fill_closest(s.nodes[i], *r, m.target, m.from.root);
	r.has_value = true;
	r.chunk = cast([]u8) "not what you asked for";
	return dht.encode(*r);
}

test_wire :: () {
	c := dht.Contact.{random_root(), 77, addr_of(3)};
	c6 := c;
	c6.addr.family = 6;
	for 0..15 c6.addr.ip[it] = xx (it + 1);
	value := cast([]u8) "a value";
	for t: u8.[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12] {
		m: dht.Message;
		m.from = ifx t % 2 then c else c6;
		m.target = random_root();
		m.kind = ifx t % 3 == 0 then .Chunk else .Record;
		m.contact_count = t % 5;
		for 0..m.contact_count - 1 m.contacts[it] = c;
		m.status = xx (t % 3);
		m.has_value = t % 2 == 1;
		m.record = .{random_root(), "tag/v1", 9, 12345, value};
		m.chunk = value;
		if t == 0 || t == 9 m.type = .Ping;
		else if t == 1 || t == 10 m.type = .Pong;
		else if t == 2 || t == 11 m.type = .Find_Node;
		else if t == 3 m.type = .Nodes;
		else if t == 4 || t == 12 m.type = .Find_Value;
		else if t == 5 || t == 7 m.type = .Value;
		else if t == 6 m.type = .Store;
		else m.type = .Stored;
		if m.type == .Store m.has_value = false;
		bytes := dht.encode(*m);
		p, ok := dht.parse(bytes);
		check(ok, tprint("type % round trips", m.type));
		if !ok continue;
		again := dht.encode(*p);
		check(again.count == bytes.count && memcmp(again.data, bytes.data, bytes.count) == 0, tprint("type % encodes back to the same bytes", m.type));
		for cut: 0..bytes.count - 1 {
			_, ok2 := dht.parse(array_view(bytes, 0, cut));
			if ok2 { check(false, tprint("a truncated % message was accepted", m.type)); break; }
		}
		longer: [..]u8;
		longer.allocator = temp;
		array_add(*longer, ..bytes);
		array_add(*longer, 0);
		_, ok3 := dht.parse(longer);
		check(!ok3, "trailing bytes are refused");
	}
	// A claimed port of zero, an unknown family and an oversize value never parse.
	m := dht.Message.{type = .Ping, from = c};
	bytes := dht.encode(*m);
	bad := array_copy(bytes,, temp);
	bad[bad.count - 1] = 0; bad[bad.count - 2] = 0;
	_, ok := dht.parse(bad);
	check(!ok, "port 0 is refused");
	bad = array_copy(bytes,, temp);
	bad[2 + 32 + 8] = 5;
	_, ok = dht.parse(bad);
	check(!ok, "address family 5 is refused");
	big: [dht.MAX_VALUE + 1]u8;
	st := dht.Message.{type = .Store, from = c, kind = .Chunk};
	st.chunk = array_view(big, 0, dht.MAX_VALUE);
	enc := dht.encode(*st);
	_, ok = dht.parse(enc);
	check(ok, "a chunk of exactly the cap parses");
	grown: [..]u8;
	grown.allocator = temp;
	array_add(*grown, ..enc);
	grown[grown.count - dht.MAX_VALUE - 4] = 0x01; // The length's low byte: now MAX_VALUE + 1.
	array_add(*grown, 0);
	_, ok = dht.parse(grown);
	check(!ok, "a chunk over the cap is refused");
}

test_pow :: () {
	root := random_root();
	nonce := dht.mine(root, 8);
	check(dht.pow_ok(root, nonce, 8), "a mined nonce passes");
	other := random_root();
	check(!dht.pow_ok(other, nonce, 24), "the same nonce doesn't carry to another root at high difficulty");
	s: Sim;
	make_net(*s, 2);
	before := dht.peer_count(s.nodes[0]);
	fake := dht.Contact.{random_root(), 0, addr_of(1)};
	while dht.pow_ok(fake.root, fake.nonce, BITS) fake.root = random_root();
	req := dht.Message.{type = .Ping, from = fake};
	dht.handle(s.nodes[0], dht.encode(*req));
	check(dht.peer_count(s.nodes[0]) == before, "a contact without proof of work isn't added");
}

publisher: keys.Keypair;
id_log: authority.Log;
u1, u2: []u8;

make_identity :: () {
	now := to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970);
	later := now + 30 * DAY;
	publisher = keys.generate("DHT");
	ok: bool;
	id_log, ok = authority.create(publisher, later);
	check(ok, "genesis");
	authority.add(*id_log, authority.address_entry(4, "203.0.113.7:4433"));
	check(authority.sign(*id_log, publisher.signing, .Signing, later), "checkpoint 1");
	u1 = array_copy(authority.update(*id_log, 0));
	authority.add(*id_log, authority.address_entry(4, "203.0.113.8:4433"));
	check(authority.sign(*id_log, publisher.signing, .Signing, later), "checkpoint 2");
	u2 = array_copy(authority.update(*id_log, 0));
}

checkpoint_record :: (value: []u8, seq: u64) -> dht.Record {
	now := to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970);
	return .{publisher.root, dht.CHECKPOINT_TAG, seq, now + 3 * DAY, value};
}

test_net :: (n: int) {
	s: Sim;
	make_net(*s, n);
	avg := 0;
	for s.nodes avg += dht.peer_count(it);
	print("dht: % nodes, % peers each on average, % calls to build\n", n, avg / n, s.calls);
	check(avg / n >= 8, "every node learned a useful number of peers");

	// Chunks: stored by one node, found by another; a lie about the bytes is refused.
	chunk := cast([]u8) "some history fragment, content addressed";
	acks := dht.publish_chunk(s.nodes[5], chunk);
	check(acks >= 4, tprint("a chunk reaches the nearest peers (%)", acks));
	data, found := dht.find_chunk(s.nodes[n - 1], dht.chunk_key(chunk));
	check(found && data.count == chunk.count && memcmp(data.data, chunk.data, chunk.count) == 0, "another node finds the chunk");
	_, found = dht.find_chunk(s.nodes[n - 1], crypto.blake3(cast([]u8) "never stored"));
	check(!found, "a chunk nobody stored isn't found");
	for i: 1..n - 2 if i % 3 == 0 s.evil[i] = evil_chunk;
	data, found = dht.find_chunk(s.nodes[n - 1], dht.chunk_key(chunk));
	check(found && data.count == chunk.count && memcmp(data.data, chunk.data, chunk.count) == 0, "a third of the nodes lying about a chunk change nothing");
	for i: 0..n - 1 s.evil[i] = null;
	reset_temporary_storage();

	// Records.
	rec1 := checkpoint_record(u1, S1);
	acks = dht.publish_record(s.nodes[7], *rec1);
	check(acks >= 4, tprint("checkpoint 1 is stored (%)", acks));
	res := dht.find_record(s.nodes[n - 2], publisher.root, dht.CHECKPOINT_TAG);
	check(res.found && res.record.seq == S1, "a node finds checkpoint 1");
	res = dht.find_record(s.nodes[n - 2], publisher.root, dht.CHECKPOINT_TAG, 3);
	check(res.found && res.record.seq == S1 && res.paths >= 2 && res.agree == res.paths, tprint("three disjoint paths agree (% of %)", res.agree, res.paths));

	// Forgeries are refused by the node that would store them.
	other := keys.generate("Other");
	forged := rec1;
	forged.root = other.root;
	check(dht.store_record(s.nodes[0], *forged) == 1, "a checkpoint under another root is refused");
	tampered := array_copy(u1,, temp);
	tampered[tampered.count - 100] ^= 1;
	forged = checkpoint_record(tampered, S1);
	check(dht.store_record(s.nodes[0], *forged) == 1, "a tampered checkpoint is refused");
	forged = checkpoint_record(u1, S2);
	check(dht.store_record(s.nodes[0], *forged) == 1, "a checkpoint claiming the wrong sequence is refused");
	forged = rec1;
	forged.tag = "unregistered";
	check(dht.store_record(s.nodes[0], *forged) == 1, "a tag with no verifier is refused");
	check(dht.publish_record(s.nodes[3], *forged) == 0, "publishing a refused record reaches nobody");

	// A newer checkpoint replaces the old; the old one can't come back.
	rec2 := checkpoint_record(u2, S2);
	acks = dht.publish_record(s.nodes[9], *rec2);
	check(acks >= 4, "checkpoint 2 is stored");
	req := dht.Message.{type = .Store, kind = .Record, record = rec1, from = s.nodes[1].self};
	resp, _ := sim_call(*s, s.nodes[7].self, dht.encode(*req));
	pm, pok := dht.parse(resp);
	check(pok && pm.type == .Stored && (pm.status == 2 || pm.status == 0), "an old checkpoint is stale or already superseded");
	res = dht.find_record(s.nodes[n - 3], publisher.root, dht.CHECKPOINT_TAG, 3);
	check(res.found && res.record.seq == S2, "lookups return the newest checkpoint");

	// Rollback: the nodes that return a valid but old checkpoint can't hide the new one from disjoint paths.
	s.stale = rec1;
	key := dht.record_key(publisher.root, dht.CHECKPOINT_TAG);
	near := dht.closest(s.nodes[n - 3], key, 3);
	for near for j: 0..n - 1 if memcmp(s.nodes[j].self.root.data, it.root.data, 32) == 0 && j != n - 3 s.evil[j] = evil_stale;
	res = dht.find_record(s.nodes[n - 3], publisher.root, dht.CHECKPOINT_TAG, 3);
	check(res.found && res.record.seq == S2, tprint("the three nearest nodes returning checkpoint 1 can't hide checkpoint 2 (got %)", res.record.seq));
	for i: 0..n - 1 s.evil[i] = null;

	// Churn: a third of the nodes vanish.
	for i: 1..n - 1 if i != 7 && i != 9 && i != n - 1 && random_get() % 3 == 0 s.down[i] = true;
	res = dht.find_record(s.nodes[n - 1], publisher.root, dht.CHECKPOINT_TAG, 3);
	check(res.found && res.record.seq == S2, "the checkpoint survives a third of the nodes going down");
	data, found = dht.find_chunk(s.nodes[n - 1], dht.chunk_key(chunk));
	check(found, "the chunk survives a third of the nodes going down");

	// Peers persist.
	text := dht.export_peers(s.nodes[n - 1]);
	seeds := dht.import_peers(text);
	check(seeds.count == dht.peer_count(s.nodes[n - 1]) && seeds.count > 0, tprint("%'s peers come back from text (%)", n, seeds.count));
	_, pok2 := dht.parse_seed("zz");
	check(!pok2, "a bad seed line is refused");
	_, pok2 = dht.parse_seed(tprint("% 1.2.3.999:80", "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"));
	check(!pok2, "an address with an octet over 255 is refused");
	c, pok3 := dht.parse_seed(tprint("% 1.2.3.4:80", "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"));
	check(pok3 && c.addr.port == 80 && c.addr.ip[3] == 4 && c.root[1] == 0x11, "a manual address parses");
}

main :: () {
	crypto.random_bytes(.{8, cast(*u8) *seed});
	random_seed(seed);
	start := current_time_monotonic();
	test_wire();
	test_pow();
	make_identity();
	test_net(100);
	print("dht: % s\n", to_float64_seconds(current_time_monotonic() - start));
	if failed { print("dht: % failed\n", failed); exit(1); }
	print("dht: ok\n");
}

seed: u64;
