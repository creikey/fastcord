// Relay check (Federation 5): jai build.jai - run src/tests/relay.jai, then build/relay.exe. Relays that drop
// notices, crash, replay, forge and fork against a resolver that caches resolutions.
#import "Basic";
#import "Random";
relay :: #import "relay";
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

MIN :: 60 * 1000;
DAY :: 24 * 3600 * 1000;

// Net is what the relay's deliver reaches the resolver through, and where a test breaks it.
Net :: struct {
	rs: *relay.Resolver;
	r: *relay.Relay;
	drop: bool;
	sent: int;
	now: s64;
	last: []u8;
}

deliver :: (user: *void, sub: u64, notice: []u8) {
	n := cast(*Net) user;
	n.sent += 1;
	if n.drop return;
	relay.resolver_deliver(n.rs, n.r, notice, n.now);
}

new_relay :: (n: *Net) -> *relay.Relay {
	r := New(relay.Relay);
	r.user = n;
	r.deliver = deliver;
	return r;
}

wall :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970); }

// advance adds an address entry to the log and signs the next checkpoint.
advance :: (k: keys.Keypair, log: *authority.Log, host: string) -> []u8 {
	authority.add(log, authority.address_entry(4, host));
	check(authority.sign(log, k.signing, .Signing, wall() + 30 * DAY), "a checkpoint is signed");
	return array_copy(authority.update(log, 0),, temp);
}

main :: () {
	crypto.random_bytes(.{8, cast(*u8) *seed});
	random_seed(seed);
	t0 := current_time_monotonic();
	k := keys.generate("Server");
	log, ok := authority.create(k, wall() + 30 * DAY);
	check(ok, "genesis");
	root := k.root;
	rs: relay.Resolver;
	net := Net.{rs = *rs, now = wall()};
	r1 := new_relay(*net);
	net.r = r1;
	check(relay.relay_publish(r1, root, array_copy(authority.update(*log, 0),, temp), net.now) == .New, "the relay takes the genesis");

	// A resolver finds out where an identity stands by catching up, then caches a resolution through it.
	relay.watch(*rs, root);
	check(relay.resolver_reconnect(*rs, r1, 1, net.now) == 1 && relay.sequence_of(relay.watch_of(*rs, root)) == 1, "a first catch-up fetches the genesis");
	relay.resolver_put(*rs, "svc", "addr1", .[root], net.now);
	_, hit := relay.resolver_get(*rs, "svc", net.now);
	check(hit, "the resolution is cached");

	// A notice that arrives invalidates it at once.
	u2 := advance(k, *log, "203.0.113.1:4433");
	check(relay.relay_publish(r1, root, u2, net.now) == .Advanced, "the relay sees the identity advance");
	check(net.sent == 1 && relay.sequence_of(relay.watch_of(*rs, root)) == 2, "the notice reaches the resolver, which follows it");
	_, hit = relay.resolver_get(*rs, "svc", net.now);
	check(!hit, "the cached resolution is dropped when a link advances");
	relay.resolver_put(*rs, "svc", "addr2", .[root], net.now);
	v, hit2 := relay.resolver_get(*rs, "svc", net.now);
	check(hit2 && v == "addr2", "resolved again");

	// Dropped notices: the cache serves stale until its TTL, and no longer.
	net.drop = true;
	u3 := advance(k, *log, "203.0.113.2:4433");
	relay.relay_publish(r1, root, u3, net.now);
	check(net.sent == 2 && relay.sequence_of(relay.watch_of(*rs, root)) == 2, "a dropped notice never reaches the resolver");
	_, hit = relay.resolver_get(*rs, "svc", net.now + MIN);
	check(hit, "within its TTL the cache still serves the old resolution");
	_, hit = relay.resolver_get(*rs, "svc", net.now + relay.DEFAULT_TTL_MS + 1);
	check(!hit, "the TTL bounds how stale it gets when notices are lost");
	net.drop = false;
	check(relay.resolver_reconnect(*rs, r1, 1, net.now) == 1 && relay.sequence_of(relay.watch_of(*rs, root)) == 3, "on reconnect the resolver sends its sequence and fetches what it missed");
	_, hit = relay.resolver_get(*rs, "svc", net.now);
	check(!hit, "and the resolution through it is stale");
	relay.resolver_put(*rs, "svc", "addr3", .[root], net.now);

	// A relay that crashes loses everything; another one that kept up serves the resolver.
	r1 = new_relay(*net);
	net.r = r1;
	check(relay.resolver_reconnect(*rs, r1, 1, net.now) == 0, "a crashed relay has nothing to catch up from");
	r2 := new_relay(*net);
	relay.relay_publish(r2, root, array_copy(authority.update(*log, 0),, temp), net.now);
	u4 := advance(k, *log, "203.0.113.3:4433");
	net.r = r2;
	relay.relay_subscribe(r2, root, 1, MIN, net.now);
	check(relay.relay_publish(r2, root, u4, net.now) == .Advanced && relay.sequence_of(relay.watch_of(*rs, root)) == 4, "a second relay delivers the next checkpoint");
	relay.resolver_put(*rs, "svc", "addr4", .[root], net.now);

	// Leases end: after one runs out, the relay stops sending.
	sent := net.sent;
	u5 := advance(k, *log, "203.0.113.4:4433");
	relay.relay_publish(r2, root, u5, net.now + 2 * MIN);
	check(net.sent == sent && relay.sequence_of(relay.watch_of(*rs, root)) == 4, "an expired lease gets no notices");
	check(relay.relay_subscribe(r2, root, 1, 10 * relay.MAX_LEASE_MS, net.now + 2 * MIN) == net.now + 2 * MIN + relay.MAX_LEASE_MS, "a lease is capped");
	check(relay.resolver_reconnect(*rs, r2, 1, net.now + 2 * MIN) == 1 && relay.sequence_of(relay.watch_of(*rs, root)) == 5, "the resolver renews and catches up");
	relay.resolver_put(*rs, "svc", "addr5", .[root], net.now);

	// An untrusted relay can't make the resolver believe something false.
	good := relay.relay_catch_up(r2, root, 4);
	notice := relay.make_notice(root, good);
	forged := array_copy(notice,, temp);
	forged[forged.count - 50] ^= 1;
	check(relay.resolver_notice(*rs, forged, net.now) != .Advanced, "a tampered notice isn't believed");
	check(relay.resolver_notice(*rs, notice, net.now) == .Stale, "a replay of a notice already applied doesn't move anything");
	other := keys.generate("Other");
	check(relay.resolver_notice(*rs, relay.make_notice(other.root, good), net.now) == .Invalid, "a notice for an identity not watched is ignored");
	check(relay.sequence_of(relay.watch_of(*rs, root)) == 5, "nothing moved");
	_, hit = relay.resolver_get(*rs, "svc", net.now);
	check(hit, "so the resolution stands");

	// A relay that shows a fork (a valid history that conflicts) moves nobody: only the real history advances.
	fork_log, fok := authority.load(root, array_copy(authority.update(*log, 0),, temp));
	check(fok, "the fork starts from the real log");
	authority.add(*fork_log, authority.address_entry(4, "198.51.100.1:4433"));
	check(authority.sign(*fork_log, k.signing, .Signing, wall() + 30 * DAY), "the server signs a second history");
	fork_notice := relay.make_notice(root, authority.update(*fork_log, fork_log.view.checkpoint.sequence - 1));
	true_log, tok := authority.load(root, array_copy(authority.update(*log, 0),, temp));
	authority.add(*true_log, authority.address_entry(4, "203.0.113.5:4433"));
	check(authority.sign(*true_log, k.signing, .Signing, wall() + 30 * DAY), "and the real next checkpoint");
	check(relay.resolver_deliver(*rs, r2, relay.make_notice(root, authority.update(*true_log, true_log.view.checkpoint.sequence - 1)), net.now) == .Advanced, "the real next checkpoint advances the resolver");
	check(relay.resolver_notice(*rs, fork_notice, net.now) == .Gap && relay.sequence_of(relay.watch_of(*rs, root)) == 6, "a conflicting history doesn't replace it");

	// Two links: a resolution through two identities dies when either advances.
	kb := keys.generate("Second");
	logb, bok := authority.create(kb, wall() + 30 * DAY);
	check(bok, "second identity");
	rb := kb.root;
	relay.relay_publish(r2, rb, array_copy(authority.update(*logb, 0),, temp), net.now);
	relay.watch(*rs, rb);
	relay.resolver_reconnect(*rs, r2, 1, net.now);
	path: [2][32]u8;
	path[0], path[1] = root, rb;
	relay.resolver_put(*rs, "two", "x", path, net.now);
	_, hit = relay.resolver_get(*rs, "two", net.now);
	check(hit, "a two-link resolution is cached");
	relay.relay_publish(r2, rb, advance(kb, *logb, "203.0.113.9:4433"), net.now);
	_, hit = relay.resolver_get(*rs, "two", net.now);
	check(!hit, "it is dropped when the second link advances");

	print("relay: % s\n", to_float64_seconds(current_time_monotonic() - t0));
	if failed { print("relay: % failed\n", failed); exit(1); }
	print("relay: ok\n");
}

seed: u64;
