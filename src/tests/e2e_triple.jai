// The Triple Ratchet (FEDERATED.md 16.4, src/e2e/triple.jai): jai build.jai - run src/tests/e2e_triple.jai, then build/e2e_triple.exe.
// Writes only under build/e2e_triple_test. Two identities are made once (BLINCS key generation takes seconds): a native suite v2
// one (A) and a suite v1 one that moved to suite v2 under its old root (C). Part 1 drives the protocol directly (known answers,
// epochs, healing after a leaked state, forgeries); part 2 runs it over the mock carrier (loss, reordering, duplicates,
// forgeries, old and new sessions together, the 7-day and 1,000-message re-handshake).
#import "Basic";
#import "File";
#import "File_Utilities";
#import "Random";
#import "String";
crypto :: #import "crypto";
e2e :: #import "e2e";
keys :: #import "keys";
suite2 :: #import "suite2";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32"; // BoringSSL's socket BIOs come in with the AEADs.
}

failed := 0;
check :: (ok: bool, what: string, loc := #caller_location) {
	if !ok { print("FAIL: % (line %)\n", what, loc.line_number); failed += 1; }
}
repeat :: (s: string, n: int) -> string {
	out := NewArray(s.count * n, u8,, temp);
	for 0..n - 1 memcpy(out.data + it * s.count, s.data, s.count);
	return xx out;
}
wait :: (j: *e2e.Job) { while !e2e.is_done(j) sleep_milliseconds(1); }
stop :: (d: *e2e.Db) {
	e2e.stop(d);
	while !e2e.stopped(d) sleep_milliseconds(1);
	e2e.destroy(d);
}
same :: (a: []u8, b: []u8) -> bool { return crypto.constant_time_equal(a, b); }
ms_since :: (t: Apollo_Time) -> float64 { return to_float64_seconds(current_time_monotonic() - t) * 1000; }

key_a, key_c: suite2.Keys2;
v1_c: keys.Keypair;

main :: () {
	dir := "build/e2e_triple_test";
	delete_directory(dir);
	make_directory_if_it_does_not_exist(dir, recursive = true);
	t0 := current_time_monotonic();
	key_a = suite2.identity_generate();
	v1_c = keys.generate("C");
	err: string;
	key_c, err = suite2.identity_rotate(v1_c);
	check(err == "", tprint("rotate C: %", err));
	print("identities: % ms\n", ms_since(t0));
	if failed { print("e2e_triple: setup failed\n"); exit(1); }

	known_answers();
	protocol();
	healing();
	carrier(dir);
	if failed { print("e2e_triple: % failed\n", failed); exit(1); }
	print("e2e_triple: ok\n");
}

hex :: (b: []u8) -> string {
	out := NewArray(b.count * 2, u8,, temp);
	for b { out[2 * it_index] = "0123456789abcdef"[it >> 4]; out[2 * it_index + 1] = "0123456789abcdef"[it & 15]; }
	return xx out;
}

// RFC 4231 test cases 1 and 2 for HMAC-SHA-512 (the chains' PRF), and a key longer than the block.
known_answers :: () {
	k1: [20]u8;
	for * k1 it.* = 0x0b;
	check(hex(e2e.hmac_sha512(k1, xx "Hi There")) == "87aa7cdea5ef619d4ff0b4241a1d6cb02379f4e2ce4ec2787ad0b30545e17cdedaa833b7d6b8a702038b274eaea3f4e4be9d914eeb61f1702e696c203a126854", "HMAC-SHA-512, RFC 4231 case 1");
	check(hex(e2e.hmac_sha512(xx "Jefe", xx "what do ya want for nothing?")) == "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea2505549758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737", "HMAC-SHA-512, RFC 4231 case 2");
	k6: [131]u8;
	for * k6 it.* = 0xaa;
	check(hex(e2e.hmac_sha512(k6, xx "Test Using Larger Than Block-Size Key - Hash Key First")) == "80b24263c7c1a3ebb71493c1dd7be8b49b46d1f41b4aeec1121b013783f8f3526b56d037e05f2598bd0fd2215d6a1e5295e64f73f63f0aec8b915a985d786598", "HMAC-SHA-512, RFC 4231 case 6 (long key)");
}

// ---- Part 1: the protocol on values ----

Pair :: struct { alice, bob: e2e.Session3; }

// make_pair runs the handshake: Bob (identity of v1_c) posts a Hello, Alice (key_a) answers, Bob opens the Init.
make_pair :: (prev := e2e.Prev.{}) -> Pair {
	alice_id := e2e.identity_v2_of(*key_a);
	bob_id := e2e.identity_of(v1_c, *key_c);
	p: e2e.Packet;
	priv, ok := e2e.make_hello2(bob_id, *p, e2e.unix_seconds() + 3600);
	check(ok, "a Hello");
	hello, hok := e2e.parse_hello2(e2e.bytes(*p), e2e.unix_seconds());
	check(hok, "the Hello parses");
	bind: [32]u8;
	crypto.random_bytes(bind);
	init: e2e.Packet;
	pair: Pair;
	first := e2e.pad(e2e.encode_body(.{content = .Accept}), e2e.MAX_HANDSHAKE);
	pair.alice, ok = e2e.accept3(alice_id, *hello, bind, first, prev, *init);
	check(ok && init.data[0] == e2e.VERSION3 && init.data[1] == xx e2e.Kind.Init, "accept3 makes a version 6 Init");
	i, iok := e2e.parse_init2(e2e.bytes(*init));
	check(iok && i.triple && same(i.session, pair.alice.id), "it parses as a Triple Ratchet Init");
	pair.bob, ok = e2e.receive_init3(bob_id, *priv, *hello, *i, bind, prev);
	check(ok && same(pair.bob.id, pair.alice.id) && same(pair.bob.ad, pair.alice.ad), "Bob derives the session");
	pt := NewArray(i.message.count - e2e.HEADER_BYTES - e2e.PQ_HEAD - e2e.TAG_BYTES, u8,, temp);
	_, _, hlen, pok := e2e.parse_msg3(i.message);
	pt.count = i.message.count - hlen - e2e.TAG_BYTES;
	skipped: [..]e2e.Skipped;
	skipped.allocator = temp;
	check(pok && e2e.decrypt3(*pair.bob, i.message, pt, *skipped, null, null), "and opens the first message");
	crypto.zero(*priv);
	return pair;
}

wire :: (s: *e2e.Session3, text: string) -> string {
	body := e2e.encode_body(.{content = .Text, text = text});
	pt := e2e.pad(body, e2e.msg_room(s, e2e.MAX_PACKET));
	p: e2e.Packet;
	e2e.begin_msg(s, *p);
	ok := e2e.encrypt_msg(s, pt, *p);
	check(ok, "a message seals");
	return copy_string(cast(string) e2e.bytes(*p),, temp);
}

// unwire opens a packet on a copy and keeps it only if it opened, as a database does.
unwire :: (s: *e2e.Session3, packet: string) -> string, bool {
	m := array_view(cast([]u8) packet, e2e.MSG_PREFIX_BYTES, packet.count - e2e.MSG_PREFIX_BYTES);
	_, _, hlen, ok := e2e.parse_msg3(m);
	if !ok || m.count - hlen - e2e.TAG_BYTES < 1 return "", false;
	pt := NewArray(m.count - hlen - e2e.TAG_BYTES, u8,, temp);
	next := s.*;
	skipped: [..]e2e.Skipped;
	skipped.allocator = temp;
	if !e2e.decrypt3(*next, m, pt, *skipped, null, null) return "", false;
	s.* = next;
	body, uok := e2e.unpad(pt);
	b, pok := e2e.parse_body(body);
	return ifx uok && pok then copy_string(b.text,, temp) else "", uok && pok;
}

chain_epoch :: (packet: string) -> u32 {
	m := array_view(cast([]u8) packet, e2e.MSG_PREFIX_BYTES, packet.count - e2e.MSG_PREFIX_BYTES);
	_, q, _, ok := e2e.parse_msg3(m);
	return ifx ok then q.chain_epoch else 0xFFFF_FFFF;
}

protocol :: () {
	t0 := current_time_monotonic();
	pair := make_pair();
	print("triple handshake: % ms\n", ms_since(t0));
	check(pair.alice.v3 && pair.bob.v3 && pair.alice.pq.initiator && !pair.bob.pq.initiator, "both sides are Triple Ratchet sessions, Alice the initiator");
	check(pair.alice.pq.epoch == 1 && pair.alice.pq.send_epoch == 0, "a session starts at epoch 0 with epoch 1 under negotiation");

	// Messages both ways, in order: the epochs advance, their numbers agree, and the root key of the chain keeps changing.
	roots: [..][32]u8;
	roots.allocator = temp;
	array_add(*roots, pair.alice.pq.root);
	seen_epochs: [..]u32;
	seen_epochs.allocator = temp;
	opened := 0;
	for 0..299 {
		from, to := *pair.alice, *pair.bob;
		if it % 2 == 1 { from, to = to, from; }
		text := tprint("message %", it);
		packet := wire(from, text);
		got, ok := unwire(to, packet);
		if ok && got == text opened += 1;
		else check(false, tprint("message % opens (%)", it, ok));
		if !same(pair.alice.pq.root, roots[roots.count - 1]) array_add(*roots, pair.alice.pq.root);
		c := chain_epoch(packet);
		if !seen_epochs.count || seen_epochs[seen_epochs.count - 1] != c array_add(*seen_epochs, c);
	}
	check(opened == 300, "300 messages open");
	print("in order: alice epoch %, bob epoch %, % roots, chain epochs used %\n", pair.alice.pq.send_epoch, pair.bob.pq.send_epoch, roots.count, seen_epochs.count);
	check(pair.alice.pq.send_epoch >= 3 && pair.bob.pq.send_epoch >= 3, tprint("epochs advance (alice %, bob %)", pair.alice.pq.send_epoch, pair.bob.pq.send_epoch));
	check(roots.count >= 4 && seen_epochs.count >= 4, "the root changes and sends move to each new epoch");
	check(!same(pair.alice.pq.root, roots[0]), "the SPQR root is not the handshake's");

	// A chunk of epoch keys costs the cycle: an epoch needs PQ_CHUNKS messages of its sampler and as many of its encapsulator.
	check(e2e.PQ_CHUNKS * e2e.PQ_CHUNK >= crypto.MLKEM1024_PUBLIC_BYTES, "chunks cover the key");

	// Every changed byte of a message is refused, and refusing it leaves the state as it was.
	packet := wire(*pair.alice, "tamper me");
	good := pair.bob;
	refused, tried := 0, 0;
	for at: e2e.MSG_PREFIX_BYTES..packet.count - 1 {
		if at > 60 && at % 5 != 0 && at < packet.count - 20 continue;
		bad := copy_string(packet,, temp);
		bad[at] ^= cast(u8) (1 << (at % 8));
		copy := pair.bob;
		_, ok := unwire(*copy, bad);
		tried += 1;
		if !ok && memcmp(*copy, *pair.bob, size_of(e2e.Session3)) == 0 refused += 1;
	}
	check(refused == tried, tprint("a changed message is refused and changes nothing (% of %)", refused, tried));
	got, gok := unwire(*pair.bob, packet);
	check(gok && got == "tamper me", "the real one still opens");
	_, again := unwire(*pair.bob, packet);
	check(!again, "and a second copy of it does not (the key is spent)");

	// A message whose SPQR chain number is far ahead is refused: no more than MAX_SKIP keys are made for it.
	far := wire(*pair.alice, "far");
	for 0..e2e.MAX_SKIP + 5 wire(*pair.alice, "x");
	got, gok = unwire(*pair.bob, wire(*pair.alice, "after a gap"));
	check(!gok, "a gap past MAX_SKIP is refused");
	got, gok = unwire(*pair.bob, far);
	check(gok && got == "far", "the message before the gap still opens");
}

// ---- Healing: a leaked state, then the next epochs ----

healing :: () {
	pair := make_pair();
	// Run until the first epochs completed, then leak Bob's whole state (the Double Ratchet's and the SPQR's).
	n := 0;
	while pair.alice.pq.send_epoch < 2 && n < 200 {
		a2b := wire(*pair.alice, "a");
		unwire(*pair.bob, a2b);
		b2a := wire(*pair.bob, "b");
		unwire(*pair.alice, b2a);
		n += 1;
	}
	leaked := pair.bob;
	leak_epoch := leaked.pq.send_epoch;
	attacker := leaked;
	check(leak_epoch >= 1, tprint("epochs completed before the leak (%)", leak_epoch));

	// The attacker reads every packet to Bob and is given the Double Ratchet's state for free before each one, so only
	// the SPQR part can keep him out. He starts with the leaked SPQR state and follows what he reads.
	first_ok := false;
	late_total, late_ok, early_ok := 0, 0, 0;
	for i: 0..299 {
		a2b := wire(*pair.alice, "from alice");
		c := chain_epoch(a2b);
		probe := attacker;
		probe.ratchet = pair.bob.ratchet;
		_, got := unwire(*probe, a2b);
		if got attacker = probe;
		if i == 0 first_ok = got;
		if c >= leak_epoch + 2 { late_total += 1; if got late_ok += 1; } else if got early_ok += 1;
		_, real := unwire(*pair.bob, a2b);
		check(real, "the real Bob opens it");
		b2a := wire(*pair.bob, "from bob");
		unwire(*pair.alice, b2a);
	}
	print("leak at epoch %: attacker opened % early messages, % of % after epoch %; alice now at %\n", leak_epoch, early_ok, late_ok, late_total, leak_epoch + 2, pair.alice.pq.send_epoch);
	check(first_ok, "the leaked state reads the first message after the leak (the oracle works)");
	check(late_total > 20, tprint("the conversation went on for epochs (% messages)", late_total));
	check(late_ok == 0, tprint("no message of epoch % or later opens for the attacker (% did)", leak_epoch + 2, late_ok));
}

// ---- Part 2: over the mock carrier ----

Client :: struct {
	d: *e2e.Db;
	me: e2e.Identity;
	party: string;
}

CARRIER :: "mock";
CONV1 :: "conv\x00old";
CONV2 :: "conv\x00new";
CONV3 :: "conv\x00count";
CONV4 :: "conv\x00mixed1";
CONV5 :: "conv\x00mixed2";
limit := e2e.MAX_PACKET;
next_delivery := 9000;

delivery :: () -> string {
	next_delivery += 1;
	return tprint("\x00d%", next_delivery);
}

ask :: (c: *Client, op: e2e.Op, packet := "", from: *Client = null, peer: *Client = null, id := CONV2, text := "", at := "") -> *e2e.Request {
	conv := e2e.Conversation.{CARRIER, id, c.party, ifx peer then peer.party else "", limit};
	r := e2e.request(op, conv, text, packet);
	r.me = c.me;
	r.from = copy_string(ifx from then from.party else "");
	r.delivery = copy_string(ifx at then at else delivery());
	e2e.submit(c.d, r);
	wait(r);
	return r;
}

receive :: (c: *Client, packet: string, from: *Client, id := CONV2) -> *e2e.Request { return ask(c, .Receive, packet, from = from, peer = from, id = id); }
send :: (c: *Client, peer: *Client, text: string, id := CONV2) -> *e2e.Request { return ask(c, .Send, peer = peer, text = text, id = id); }
load :: (c: *Client, peer: *Client, id := CONV2) -> *e2e.Request { return ask(c, .Load, peer = peer, id = id); }

connect :: (host: *Client, guest: *Client, id := CONV2) -> init: *e2e.Request, hello: *e2e.Request, ok: bool {
	hello := ask(host, .Hello, peer = guest, id = id);
	shown := receive(guest, hello.packet, host, id);
	init := ask(guest, .Accept, hello.packet, peer = host, id = id);
	if hello.result != .Ok || shown.result != .Hello || init.result != .Ok return init, hello, false;
	opened := receive(host, init.packet, guest, id);
	return init, hello, opened.result == .Ok && opened.content == .Accept;
}

talk :: (a: *Client, b: *Client, id := CONV2, what := "") -> bool {
	m := send(a, b, tprint("hello from % %", a.party, what), id);
	got := receive(b, m.packet, a, id);
	n := send(b, a, tprint("and back from % %", b.party, what), id);
	back := receive(a, n.packet, b, id);
	return m.result == .Ok && got.result == .Ok && got.out_text == tprint("hello from % %", a.party, what) && n.result == .Ok && back.result == .Ok
		&& back.out_text == tprint("and back from % %", b.party, what);
}

Held :: struct { packet: string; author: *Client; at: string; text: string; forged: bool; }

carrier :: (dir: string) {
	tag := tprint("%/carrier", dir);
	make_directory_if_it_does_not_exist(tag);
	a := Client.{e2e.start(tprint("%/a.db", tag)), e2e.identity_v2_of(*key_a), "alice\x00"};
	c := Client.{e2e.start(tprint("%/c.db", tag)), e2e.identity_of(v1_c, *key_c), "carol"};

	// An old suite 2 session (no Triple Ratchet, as every one was before) and a new one side by side.
	e2e.legacy_v2_sessions = true;
	old_init, old_hello, ok := connect(*a, *c, CONV1);
	e2e.legacy_v2_sessions = false;
	check(ok && old_init.packet[0] == e2e.VERSION2, "two old clients make a version 5 Init");
	ph, phok := e2e.parse_hello2(cast([]u8) old_hello.packet, 0);
	check(phok && !ph.triple, "an old client's Hello doesn't advertise the Triple Ratchet");
	// A new client answering an old client's Hello makes a version 5 Init, and an old client answering a new Hello does too.
	e2e.legacy_v2_sessions = true;
	oh := ask(*a, .Hello, peer = *c, id = CONV4);
	e2e.legacy_v2_sessions = false;
	receive(*c, oh.packet, *a, CONV4);
	ni := ask(*c, .Accept, oh.packet, peer = *a, id = CONV4);
	check(ni.result == .Ok && ni.packet[0] == e2e.VERSION2 && receive(*a, ni.packet, *c, CONV4).content == .Accept, "a new client answers an old Hello with a version 5 Init, which opens");
	check(talk(*a, *c, CONV4, "mixed 1") && load(*a, *c, CONV4).spqr_epoch == -1, "and that session works without SPQR");
	nh := ask(*a, .Hello, peer = *c, id = CONV5);
	receive(*c, nh.packet, *a, CONV5);
	e2e.legacy_v2_sessions = true;
	oi := ask(*c, .Accept, nh.packet, peer = *a, id = CONV5);
	e2e.legacy_v2_sessions = false;
	check(oi.result == .Ok && oi.packet[0] == e2e.VERSION2 && receive(*a, oi.packet, *c, CONV5).content == .Accept, "an old client answering a new Hello makes a version 5 Init, which opens");
	check(talk(*a, *c, CONV5, "mixed 2") && load(*a, *c, CONV5).spqr_epoch == -1, "and that one works without SPQR");
	check(talk(*a, *c, CONV1, "old"), "and still talks");
	m_old := send(*a, *c, "an old one still in flight", CONV1);
	check(m_old.packet[0] == e2e.VERSION, "its messages are version 4");
	l := load(*a, *c, CONV1);
	check(l.has_session && l.suite == 2 && l.spqr_epoch == -1 && !l.rehandshake, "Load: suite 2, no SPQR, nothing due");

	t0 := current_time_monotonic();
	new_init, new_hello, ok2 := connect(*a, *c, CONV2);
	print("triple handshake over the carrier: % ms\n", ms_since(t0));
	check(ok2 && new_init.packet[0] == e2e.VERSION3 && new_hello.packet[0] == e2e.VERSION2, "a new suite 2 session is a version 6 Init, answering a version 5 Hello");
	check(new_init.packet.count > limit, "the Init is an attachment");
	check(talk(*a, *c, CONV2, "new"), "and talks");
	m_new := send(*a, *c, "a new one", CONV2);
	check(m_new.packet[0] == e2e.VERSION3 && m_new.packet[1] == xx e2e.Kind.Msg, "its messages are version 6");
	check(receive(*c, m_new.packet, *a, CONV2).out_text == "a new one", "which open");
	l = load(*a, *c, CONV2);
	check(l.has_session && l.suite == 2 && l.spqr_epoch == 0 && !l.rehandshake, "Load: suite 2 with SPQR at epoch 0, nothing due");
	check(talk(*a, *c, CONV1, "old again"), "the old conversation is unaffected");
	check(receive(*c, m_old.packet, *a, CONV1).out_text == "an old one still in flight", "a message of the old session sent before still opens");

	// A long conversation over a lossy, reordering, duplicating, forging carrier.
	t0 = current_time_monotonic();
	epochs: [..]int;
	epochs.allocator = temp;
	opened, dropped, replays, forgeries, delivered := 0, 0, 0, 0, 0;
	pending: [..]Held;
	seen: [..]string;
	deliver :: (h: Held, a: *Client, c: *Client, seen: *[..]string, opened: *int, replays: *int, forgeries: *int, delivered: *int) {
		target := ifx h.author == a then c else a;
		got := receive(target, h.packet, h.author, CONV2);
		delivered.* += 1;
		if h.forged {
			check(got.result == .Undecryptable || got.result == .No_Session, tprint("a forgery is refused (%)", got.result));
			forgeries.* += 1;
		} else if array_find(seen.*, h.packet) {
			check(got.result == .Repeated, tprint("a replay is detected (%)", got.result));
			replays.* += 1;
		} else {
			check(got.result == .Ok && got.out_text == h.text, tprint("a delivery opens (%: %)", got.result, h.text));
			array_add(seen, h.packet);
			opened.* += 1;
		}
	}
	for i: 0..449 {
		from, to := *a, *c;
		if random_get() % 2 == 0 from, to = to, from;
		text := tprint("chat % from %", i, from.party);
		s := send(from, to, text, CONV2);
		if s.result != .Ok { check(false, tprint("send (%)", s.result)); continue; }
		held := Held.{copy_string(s.packet), from, copy_string(delivery()), copy_string(text), false};
		array_add(*pending, held);
		roll := random_get() % 100;
		if roll < 12 { dropped += 1; pop(*pending); }
		else if roll < 22 array_add(*pending, .{held.packet, held.author, copy_string(delivery()), held.text, false});
		if roll >= 85 {
			forged := copy_string(held.packet);
			at := cast(int) (random_get() % cast(u64) forged.count);
			forged[at] ^= xx (1 + random_get() % 255);
			array_add(*pending, .{forged, held.author, copy_string(delivery()), "", true});
		}
		while pending.count > 4 || (pending.count && random_get() % 3 == 0) {
			k := cast(int) (random_get() % cast(u64) pending.count);
			h := pending[k];
			array_unordered_remove_by_index(*pending, k);
			deliver(h, *a, *c, *seen, *opened, *replays, *forgeries, *delivered);
		}
		if i % 150 == 149 { array_add(*epochs, load(*a, *c, CONV2).spqr_epoch); array_add(*epochs, load(*c, *a, CONV2).spqr_epoch); }
	}
	while pending.count {
		h := pending[0];
		array_ordered_remove_by_index(*pending, 0);
		deliver(h, *a, *c, *seen, *opened, *replays, *forgeries, *delivered);
	}
	print("carrier: % delivered, % opened, % dropped, % replays, % forgeries, epochs at 150, 300, 450: %, % ms\n", delivered, opened, dropped, replays, forgeries, epochs, ms_since(t0));
	check(opened > 300 && replays > 20 && forgeries > 20, "the carrier exercised every case");
	check(epochs.count == 6 && epochs[4] >= 2 && epochs[5] >= 2, tprint("the SPQR epochs advance through loss and reordering (%)", epochs));
	check(epochs[4] > epochs[0] && epochs[5] > epochs[1], "and keep advancing");
	check(talk(*a, *c, CONV2, "after the chaos"), "the conversation still works");
	most := e2e.max_text(limit);
	check(send(*a, *c, repeat("x", most + 1), CONV2).result == .Too_Long, "a Triple Ratchet message over max_text is refused");
	full := send(*a, *c, repeat("x", most), CONV2);
	check(full.result == .Ok && full.packet.count <= limit && receive(*c, full.packet, *a, CONV2).out_text.count == most, "and one of max_text fits and opens");

	rehandshake(*a, *c);
	counted(*a, *c);
	stop(a.d); stop(c.d);
}

// rehandshake: a week passes, the session is due, a new handshake (a signed exchange mixed into the root) starts a new session,
// and everything from before still opens.
rehandshake :: (a: *Client, c: *Client) {
	pre := send(a, c, "sent before the new handshake, read after it", CONV2);
	before := send(c, a, "from carol, before the handshake", CONV2);
	check(receive(a, before.packet, c, CONV2).out_text == "from carol, before the handshake", "a message before");
	check(!load(a, c, CONV2).rehandshake, "not due yet");
	e2e.clock_offset_ms += 8 * 24 * 3600 * 1000;
	check(load(a, c, CONV2).rehandshake && load(c, a, CONV2).rehandshake, "after 8 days both sides see it is due");
	old_id := array_view(cast([]u8) pre.packet, 2, 16);

	// Carol posts the Hello; Alice answers; the Init names the session it follows, and that name can't be changed.
	hello := ask(c, .Hello, peer = a, id = CONV2);
	shown := receive(a, hello.packet, c, CONV2);
	init := ask(a, .Accept, hello.packet, peer = c, id = CONV2);
	check(hello.result == .Ok && shown.result == .Hello && init.result == .Ok && init.packet[0] == e2e.VERSION3, "a new Init");
	parsed, pok := e2e.parse_init2(cast([]u8) init.packet);
	check(pok && parsed.triple && !same(parsed.prev_id, old_id) == false && !same(parsed.session, old_id), "it names the old session and has a session of its own");
	prev_at := init.packet.count - parsed.message.count - e2e.INIT3_EXTRA;
	for at: prev_at..prev_at + e2e.INIT3_EXTRA - 1 {
		bad := copy_string(init.packet,, temp);
		bad[at] ^= 1;
		got := receive(c, bad, a, CONV2);
		if got.result == .Ok { check(false, "an Init with a changed prev field opens"); break; }
	}
	opened := receive(c, init.packet, a, CONV2);
	check(opened.result == .Ok && opened.content == .Accept, tprint("Carol opens the real Init (%)", opened.result));

	l := load(a, c, CONV2);
	check(!l.rehandshake && l.spqr_epoch == 0, "the new session is not due and starts at epoch 0");
	check(talk(a, c, CONV2, "renewed"), "the new session talks both ways");
	fresh := send(a, c, "which session?", CONV2);
	check(!same(array_view(cast([]u8) fresh.packet, 2, 16), old_id) && fresh.packet[0] == e2e.VERSION3, "sends use the new session, though the old one received after it was made");

	// Nothing before is lost: the old session still opens its messages in flight, and the stored plaintexts are still there.
	got := receive(c, pre.packet, a, CONV2);
	check(got.result == .Ok && got.out_text == "sent before the new handshake, read after it", tprint("a message of the old session sent before still opens (%)", got.result));
	check(receive(c, fresh.packet, a, CONV2).out_text == "which session?", "and the new one opens");
	hits := ask(a, .Search, peer = c, text = "before handshake", id = CONV2);
	found := false;
	for hits.hits if it.text == "from carol, before the handshake" found = true;
	check(found, "a stored message from before the handshake is still found");
	e2e.clock_offset_ms = 0;
	check(talk(a, c, CONV2, "clock back"), "and the clock moving back changes nothing");
}

// counted: 1,000 messages make a session due, without any time passing.
counted :: (a: *Client, c: *Client) {
	ok := false;
	init, _, ok2 := connect(a, c, CONV3);
	check(ok2, "a session for counting");
	check(!load(a, c, CONV3).rehandshake, "a new session is not due");
	t0 := current_time_monotonic();
	delivered := 0;
	for i: 0..497 {
		m := send(a, c, "x", CONV3);
		n := send(c, a, "y", CONV3);
		if receive(c, m.packet, a, CONV3).result == .Ok delivered += 1;
		if receive(a, n.packet, c, CONV3).result == .Ok delivered += 1;
	}
	check(delivered == 996, tprint("996 messages open (%)", delivered));
	check(!load(a, c, CONV3).rehandshake, "996 messages: not yet");
	for 0..1 { m := send(a, c, "x", CONV3); receive(c, m.packet, a, CONV3); }
	for 0..1 { n := send(c, a, "y", CONV3); receive(a, n.packet, c, CONV3); }
	check(load(a, c, CONV3).rehandshake && load(c, a, CONV3).rehandshake, "1,000 messages make it due on both sides");
	print("counting: % ms\n", ms_since(t0));
}
