// Witness check (Federation 6): jai build.jai - run src/tests/witness.jai, then build/witness.exe. A server signs
// two checkpoints at one position and shows each to different witnesses; the witnesses find out by gossip and
// through a simulated DHT, block the identity, and unblock it only for a continuation the recovery key signed.
#import "Basic";
#import "Random";
dht :: #import "dht";
authority :: #import "authority";
witness :: #import "witness";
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

now_ms :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970); }

// branch continues the history in update, adds an address entry and signs it with the signing or recovery key.
branch :: (k: keys.Keypair, update: []u8, host: string, recovery: bool) -> []u8 {
	log, ok := authority.load(k.root, update);
	check(ok, "a branch loads");
	authority.add(*log, authority.address_entry(4, host));
	later := now_ms() + 30 * DAY;
	if recovery check(authority.sign(*log, k.recovery, .Recovery, later), "a recovery-signed checkpoint");
	else check(authority.sign(*log, k.signing, .Signing, later), "a signing-signed checkpoint");
	out := array_copy(authority.update(*log, 0));
	authority.free_log(*log);
	return out;
}

main :: () {
	crypto.random_bytes(.{8, cast(*u8) *seed});
	random_seed(seed);
	t0 := current_time_monotonic();
	k := keys.generate("Forking server");
	log, ok := authority.create(k, now_ms() + 30 * DAY);
	check(ok, "genesis");
	u0 := array_copy(authority.update(*log, 0));
	u1 := branch(k, u0, "203.0.113.1:4433", false);
	uA := branch(k, u1, "203.0.113.2:4433", false);
	uB := branch(k, u1, "203.0.113.3:4433", false);
	check(uA.count != uB.count || memcmp(uA.data, uB.data, uA.count) != 0, "the two histories differ");

	w1, w2, w3, w4: witness.Witness;
	root := k.root;
	check(witness.observe(*w1, root, u1) == .New && witness.observe(*w1, root, uA) == .Advanced, "W1 sees the common history, then history A");
	check(witness.observe(*w2, root, u1) == .New && witness.observe(*w2, root, uB) == .Advanced, "W2 sees the common history, then history B");
	check(witness.observe(*w3, root, uA) == .New, "W3 sees only history A");
	check(witness.observe(*w1, root, uA) == .Same, "the same update again changes nothing");
	check(witness.observe(*w1, root, u1) == .Older, "a prefix of what is held is just old");
	check(witness.observe(*w1, root, u0) == .Older, "so is the genesis");
	tampered := array_copy(uA,, temp);
	tampered[tampered.count - 40] ^= 1;
	check(witness.observe(*w4, root, tampered) == .Invalid, "a tampered update is invalid");
	check(witness.observe(*w4, k.root, array_view(uA, 0, 100)) == .Invalid, "a truncated update is invalid");
	check(!witness.forked(*w1, root) && !witness.forked(*w2, root), "nobody has two histories yet");

	// Gossip: W1 shows W2 what it holds.
	for witness.gossip_items(*w1) check(witness.gossip_apply(*w2, it) == .Fork, "W2 finds the fork from W1's gossip");
	check(witness.forked(*w2, root) && !witness.forked(*w1, root), "W2 holds two histories; W1 doesn't know yet");
	ev, have := witness.evidence_of(*w2, root);
	check(have && witness.verify_evidence(ev), "the evidence verifies on its own");

	// A higher sequence number settles nothing.
	uA2 := branch(k, uA, "203.0.113.4:4433", false);
	check(witness.observe(*w2, root, uA2) == .Blocked, "history A grown by one more checkpoint doesn't unblock the identity");
	check(witness.observe(*w2, root, uA) == .Blocked && witness.observe(*w2, root, uB) == .Blocked, "nor does either history again");
	uAr := branch(k, uA, "203.0.113.5:4433", true);
	check(witness.forked(*w2, root), "still blocked");

	// Evidence travels: W2 passes it on, and W1 learns it.
	for witness.gossip_items(*w2) check(witness.gossip_apply(*w1, it) == .Fork, "W1 takes the evidence");
	check(witness.forked(*w1, root), "W1 now holds two histories");

	// Evidence that doesn't show a fork is refused.
	check(!witness.verify_evidence(.{root, u1, uA}), "a history and its own prefix aren't a fork");
	check(!witness.verify_evidence(.{root, uA, uA}), "a history and itself aren't a fork");
	check(!witness.verify_evidence(.{root, uA, tampered}), "a forged side isn't evidence");
	other := keys.generate("Other");
	check(!witness.verify_evidence(.{other.root, uA, uB}), "evidence under the wrong root isn't evidence");
	enc := witness.encode_evidence(ev);
	back, dok := witness.decode_evidence(enc);
	check(dok && witness.verify_evidence(back), "evidence round trips");
	for cut: 0..enc.count - 1 {
		_, ok2 := witness.decode_evidence(array_view(enc, 0, cut));
		if ok2 { check(false, "a truncated evidence blob parsed"); break; }
	}
	for 0..199 {
		junk := array_copy(enc,, temp);
		for 0..2 junk[random_get() % cast(u64) junk.count] ^= xx (random_get() % 255 + 1);
		jev, jok := witness.decode_evidence(junk);
		if jok && witness.verify_evidence(jev) && !(jev.a.count == ev.a.count && jev.b.count == ev.b.count) check(false, "mutated evidence verified");
	}

	// The DHT carries it to a witness that saw neither history.
	witness.register_fork_tag();
	s: Sim;
	make_net(*s, 12);
	acks := witness.publish_evidence(s.nodes[5], ev, now_ms() + 3 * DAY);
	check(acks >= 4, tprint("the evidence is stored (%)", acks));
	bogus := witness.Evidence.{root, u1, uA};
	check(witness.publish_evidence(s.nodes[6], bogus, now_ms() + 3 * DAY) == 0, "evidence that isn't one is refused by the nodes");
	check(witness.check_root(*w4, s.nodes[10], root, now_ms() + 3 * DAY), "a witness that saw nothing learns of the fork from the DHT");
	check(witness.forked(*w4, root), "and holds it");
	check(witness.check_root(*w3, s.nodes[11], root, now_ms() + 3 * DAY), "so does W3, which had only seen history A");
	lone := keys.generate("Lone");
	check(!witness.check_root(*w4, s.nodes[3], lone.root, now_ms() + 3 * DAY), "an identity with no evidence stays clear");

	// Only the recovery key can end it: a history it signs from the anchor replaces both branches.
	uC := branch(k, u0, "203.0.113.6:4433", true);
	check(witness.observe(*w2, root, uC) == .Resolved, "the recovery key's continuation resolves it");
	check(!witness.forked(*w2, root), "W2 is clear");
	check(witness.observe(*w2, root, uA) == .Older && witness.observe(*w2, root, uB) == .Older, "both old branches are now superseded, not forks");
	check(witness.observe(*w4, root, uC) == .Resolved, "the same for W4");
	check(witness.observe(*w3, root, uAr) == .Resolved, "a recovery-signed checkpoint on top of branch A also settles it: the recovery key vouches for that history");

	print("witness: % s\n", to_float64_seconds(current_time_monotonic() - t0));
	if failed { print("witness: % failed\n", failed); exit(1); }
	print("witness: ok\n");
}

seed: u64;
