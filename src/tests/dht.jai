// DHT check (Federation 3): jai build.jai - run src/tests/dht.jai, then build/dht.exe. A simulated network of
// nodes in one process: each call goes through Sim to the target's handle(), so the wire format, routing,
// lookups and verification all run, with no sockets.
#import "Basic";
#import "Random";
#import "String";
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
	attackers: [..]int;
}

// A node is found by its address, so a test can put nodes in any network group.
sim_call :: (user: *void, to: dht.Contact, request: []u8) -> []u8, bool {
	s := cast(*Sim) user;
	s.calls += 1;
	for s.nodes if memcmp(it.self.addr.ip.data, to.addr.ip.data, 4) == 0 && it.self.addr.port == to.addr.port {
		i := it_index;
		if s.down[i] || memcmp(it.self.root.data, to.root.data, 32) != 0 return .[], false;
		if s.evil[i] return s.evil[i](s, i, request), true;
		return dht.handle(it, request), true;
	}
	return .[], false;
}

// Honest node i sits alone in the network group 10.(i % 200).
addr_of :: (i: int) -> dht.Addr {
	a: dht.Addr;
	a.family = 4;
	a.ip[0], a.ip[1], a.ip[2], a.ip[3] = 10, xx (i % 200), xx (i / 200), 1;
	a.port = 4000;
	return a;
}

random_root :: () -> [32]u8 { r: [32]u8; crypto.random_bytes(r); return r; }

new_node :: (s: *Sim, addr: dht.Addr) -> *dht.Node {
	node := New(dht.Node);
	root := random_root();
	ok := dht.start(node, root, dht.mine(root, BITS), addr, .{s, sim_call}, BITS);
	check(ok, "a node starts with its mined proof");
	array_add(*s.nodes, node);
	array_add(*s.down, false);
	array_add(*s.evil, null);
	return node;
}

make_net :: (s: *Sim, n: int) {
	for i: 0..n - 1 {
		node := new_node(s, addr_of(i));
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

vnow: s64;
vclock :: () -> s64 { return vnow; }

evil_attacker :: (s: *Sim, i: int, request: []u8) -> []u8 {
	m, ok := dht.parse(request);
	if !ok return .[];
	if m.type != .Find_Node && m.type != .Find_Value return dht.handle(s.nodes[i], request);
	r: dht.Message;
	if m.type == .Find_Node r = dht.reply(s.nodes[i], .Nodes);
	else { r = dht.reply(s.nodes[i], .Value); r.kind = m.kind; }
	while r.contact_count < dht.K {
		j := s.attackers[random_get() % cast(u64) s.attackers.count];
		if j == i continue;
		r.contacts[r.contact_count] = s.nodes[j].self;
		r.contact_count += 1;
	}
	return dht.encode(*r);
}

is_attacker :: (s: *Sim, c: dht.Contact) -> bool {
	for s.attackers if memcmp(s.nodes[it].self.root.data, c.root.data, 32) == 0 return true;
	return false;
}

// An attacker with 240 nodes in three network groups reaches the victim before any honest node does, then
// answers every lookup with attackers only. Without the group caps the victim's table would fill with them.
eclipse_run :: (capped: bool) -> int, int, bool {
	s: Sim;
	make_net(*s, 60);
	rec := checkpoint_record(u1, S1);
	check(dht.publish_record(s.nodes[7], *rec) >= 4, "eclipse: the honest record is published");
	victim := new_node(*s, addr_of(150));
	if !capped { victim.limits.bucket_group = 0; victim.limits.table_group = 0; }
	for i: 0..239 {
		a: dht.Addr;
		a.family = 4;
		a.ip[0], a.ip[1], a.ip[2], a.ip[3] = 66, xx (i % 3), xx (i / 3), 1;
		a.port = 4000;
		node := new_node(*s, a);
		array_add(*s.attackers, s.nodes.count - 1);
		s.evil[s.nodes.count - 1] = evil_attacker;
	}
	for s.attackers {
		req := dht.Message.{type = .Ping, from = s.nodes[it].self};
		dht.handle(victim, dht.encode(*req));
		if it_index % 16 == 15 dht.maintain(victim);
	}
	dht.maintain(victim);
	check(dht.peer_count(victim) > 0, "eclipse: the attackers reached the victim first");
	seeds: [..]dht.Contact;
	seeds.allocator = temp;
	array_add(*seeds, s.nodes[0].self);
	array_add(*seeds, s.nodes[1].self);
	dht.bootstrap(victim, seeds);
	for 0..2 { dht.maintain(victim); dht.lookup_nodes(victim, random_root()); }
	honest, evil := 0, 0;
	for *b: victim.buckets for k: 0..b.count - 1 {
		if is_attacker(*s, b.peers[k].c) evil += 1; else honest += 1;
	}
	res := dht.find_record(victim, publisher.root, dht.CHECKPOINT_TAG, 3);
	reset_temporary_storage();
	return honest, evil, res.found && res.record.seq == S1;
}

test_eclipse :: () {
	h0, e0, f0 := eclipse_run(false);
	h1, e1, f1 := eclipse_run(true);
	print("dht eclipse: uncapped % honest % attackers, record found %; capped % honest % attackers, record found %\n", h0, e0, f0, h1, e1, f1);
	check(e1 <= 3 * dht.default_limits().table_group, tprint("the caps hold the attackers to their share (%)", e1));
	check(h1 >= 6 && f1, "a victim that met the attackers first still reaches honest peers and finds the record");
	check(e0 > e1, "without the caps the attackers hold more of the table");
}

test_limits :: () {
	s: Sim;
	make_net(*s, 3);
	n := s.nodes[1];
	vnow = to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970);
	n.clock = vclock;
	chunk :: (i: int) -> []u8 { return cast([]u8) tprint("chunk number %", i); }

	// Quota: a sender's items, then its bytes.
	n.limits.sender_burst = 0;
	n.limits.sender_items = 5;
	a, b := random_root(), random_root();
	for i: 0..4 check(dht.store_chunk(n, chunk(i), *a) == 0, "a sender stores up to its item quota");
	check(dht.store_chunk(n, chunk(5), *a) == 2, "the next item is over its quota");
	check(dht.store_chunk(n, chunk(0), *a) == 0, "storing the same chunk again costs nothing");
	check(dht.store_chunk(n, chunk(6), *b) == 0, "another sender isn't affected");
	n.limits.sender_items = 0;
	n.limits.sender_bytes = 60;
	check(dht.store_chunk(n, cast([]u8) "0123456789012345678901234567890123456789", *b) == 0, "bytes up to the quota (14 + 40)");
	check(dht.store_chunk(n, cast([]u8) "0123456789012345678901234567890123456788", *b) == 2, "bytes over the quota are refused");
	n.limits.sender_bytes = 0;

	// Rate: a burst, then one store per refill period.
	n.limits.sender_burst = 3;
	n.limits.sender_refill_ms = 1000;
	c := random_root();
	for i: 10..12 check(dht.store_chunk(n, chunk(i), *c) == 0, "stores within the burst pass");
	check(dht.store_chunk(n, chunk(13), *c) == 2, "the store after the burst is refused");
	vnow += 1500;
	check(dht.store_chunk(n, chunk(13), *c) == 0, "a refill period later one store passes");
	check(dht.store_chunk(n, chunk(14), *c) == 2, "and only one");
	check(dht.store_chunk(n, chunk(15)) == 0, "the node's own publish is unmetered");

	// A request from a contact without proof of work isn't served a store.
	fake := dht.Contact.{random_root(), 0, addr_of(1)};
	while dht.pow_ok(fake.root, fake.nonce, BITS) fake.root = random_root();
	req := dht.Message.{type = .Store, kind = .Chunk, chunk = chunk(99), from = fake};
	resp := dht.handle(n, dht.encode(*req));
	rm, rok := dht.parse(resp);
	check(rok && rm.type == .Stored && rm.status == 1, "a store from a contact without proof of work is refused");

	// Blocklist.
	n.limits.sender_burst = 0;
	data := chunk(200);
	check(dht.store_chunk(n, data) == 0, "chunk stored before blocking");
	key := dht.chunk_key(data);
	dht.block_key(n, key);
	check(dht.store_chunk(n, data) == 1, "a blocked hash is refused");
	req = .{type = .Find_Value, kind = .Chunk, target = key, from = s.nodes[0].self};
	rm, rok = dht.parse(dht.handle(n, dht.encode(*req)));
	check(rok && !rm.has_value, "a blocked hash is forgotten and not served");
	dht.unblock_key(n, key);
	check(dht.store_chunk(n, data) == 0, "an unblocked hash is stored again");

	// Record size cap per tag.
	dht.register_verifier("capped/v1", capped_verify, 100);
	big: [101]u8;
	r := dht.Record.{publisher.root, "capped/v1", 1, vnow + DAY, .{101, big.data}};
	check(dht.store_record(n, *r) == 1, "a record over its tag's cap is refused");
	r.value = .{100, big.data};
	check(dht.store_record(n, *r) == 0, "a record at its tag's cap is stored");

	// Expiry: nothing outlives its time, and purge drops it.
	check(n.items.count > 0, "items are stored");
	vnow += dht.MAX_TTL_MS + 1000;
	dht.purge(n);
	check(n.items.count == 0 && n.item_bytes == 0, "expired items are purged");
}

capped_verify :: (r: *dht.Record, now: s64) -> s64 { return r.expiry; }

// A full bucket parks a newcomer; the oldest peer is pinged once stale, and a dead one gives its slot up.
test_evict :: () {
	for alive: 0..1 {
		s: Sim;
		make_net(*s, 1);
		v := s.nodes[0];
		v.limits.stale_ms = 0;
		first, extra: *dht.Node;
		count := 0;
		while count < dht.K + 1 {
			a: dht.Addr;
			a.family = 4;
			a.ip[0], a.ip[1], a.ip[2], a.ip[3] = 30, xx count, 0, 1;
			a.port = 4000;
			node := new_node(*s, a);
			if dht.bucket_of(v, node.id) != 0 { array_unordered_remove_by_index(*s.nodes, s.nodes.count - 1); array_unordered_remove_by_index(*s.down, s.down.count - 1); array_unordered_remove_by_index(*s.evil, s.evil.count - 1); continue; }
			if count == 0 first = node;
			if count == dht.K extra = node;
			dht.see(v, node.self);
			count += 1;
		}
		check(v.buckets[0].count == dht.K && v.buckets[0].has_cache, "a full bucket parks the ninth peer in its cache");
		check(dht.same32(v.buckets[0].peers[0].id, first.id), "the oldest peer is first");
		if !alive for s.nodes if it == first s.down[it_index] = true;
		dht.maintain(v);
		in_table := false;
		for k: 0..v.buckets[0].count - 1 if dht.same32(v.buckets[0].peers[k].id, extra.id) in_table = true;
		still := false;
		for k: 0..v.buckets[0].count - 1 if dht.same32(v.buckets[0].peers[k].id, first.id) still = true;
		if alive check(still && !in_table, "an oldest peer that answers keeps its slot");
		else check(!still && in_table, "an oldest peer that fails is replaced by the newcomer");
		reset_temporary_storage();
	}
}

// The address manager: an address flood from one group stays in few buckets; state persists with its anchors.
test_addrman :: () {
	s: Sim;
	make_net(*s, 12);
	n := s.nodes[11];
	flood: dht.Addr;
	flood.family = 4;
	flood.ip[0], flood.ip[1] = 77, 7;
	flood.port = 4000;
	for 0..999 {
		flood.ip[2], flood.ip[3] = xx (it / 250), xx (it % 250 + 1);
		c := dht.Contact.{random_root(), 0, flood};
		while !dht.pow_ok(c.root, c.nonce, BITS) c.root = random_root();
		dht.addr_learn(n, c, flood);
	}
	tried, fresh := dht.addr_count(n);
	check(fresh <= 8 * dht.ADDR_SLOTS + 12, tprint("one source group reaches at most 8 buckets (%)", fresh));
	check(tried > 0 && dht.peer_count(n) > 0, "the honest peers it bootstrapped with are in tried");
	picked := 0;
	for 0..199 { c, ok := dht.addr_select(n); if ok && c.addr.ip[0] == 10 picked += 1; }
	check(picked > 40, tprint("a random pick still finds honest peers among the flood (% of 200)", picked));

	text := dht.export_state(n);
	anchors := 0;
	for split(text, "\n",, temp) if begins_with(it, "A ") anchors += 1;
	check(anchors == dht.ANCHORS, tprint("two anchors are saved (%)", anchors));
	m := new_node(*s, addr_of(180));
	seeds := dht.import_state(m, text);
	check(seeds.count > dht.ANCHORS, "the saved state comes back as seeds");
	check(dht.bootstrap(m, array_view(seeds, 0, dht.ANCHORS)) == dht.ANCHORS, "a restarted node reaches its anchors first");
	old := dht.import_peers("00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff 5 1.2.3.4:80");
	check(old.count == 1, "the older peer list format still reads");
}

main :: () {
	crypto.random_bytes(.{8, cast(*u8) *seed});
	random_seed(seed);
	start := current_time_monotonic();
	test_wire();
	test_pow();
	make_identity();
	test_limits();
	test_evict();
	test_addrman();
	test_eclipse();
	test_net(100);
	print("dht: % s\n", to_float64_seconds(current_time_monotonic() - start));
	if failed { print("dht: % failed\n", failed); exit(1); }
	print("dht: ok\n");
}

seed: u64;
