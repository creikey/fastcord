// DHT over QUIC check (Federation 3): jai build.jai - run src/tests/dht_quic.jai, then build/dht_quic.exe. Four
// real nodes on loopback UDP, each with its own TLS certificate, the certificate's hash in its authority log. The
// fourth presents a certificate its log doesn't name and must be refused.
#import "Basic";
#import "Random";
#import "String";
dht :: #import "dht";
authority :: #import "authority";
crypto :: #import "crypto";
keys :: #import "keys";
tls :: #import "tls";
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

Peer :: struct {
	k: keys.Keypair;
	node: dht.Node;
	quic: dht.Quic;
	server: *dht.Quic_Server;
	update: []u8;
	contact: dht.Contact;
}

peers: [4]Peer; // Global: a Node's routing table is 200 KB, too much for the stack.

make_peer :: (p: *Peer, names_cert: bool) {
	now := to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970);
	later := now + 30 * DAY;
	p.k = keys.generate("Peer");
	priv, _, made := crypto.p256_generate();
	check(made, "a TLS key");
	cert := array_copy(tls.selfsigned_cert(priv));
	log, ok := authority.create(p.k, later);
	check(ok, "genesis");
	pin := crypto.blake3(cert);
	if !names_cert pin[0] ^= 1;
	authority.add(*log, authority.certificate_entry(pin));
	check(authority.sign(*log, p.k.signing, .Signing, later), "a checkpoint naming the certificate");
	p.update = array_copy(authority.update(*log, 0));
	here := dht.Addr.{family = 4, port = 1};
	here.ip[0], here.ip[3] = 127, 1;
	p.quic.node = *p.node;
	check(dht.start(*p.node, p.k.root, dht.mine(p.k.root, BITS), here, dht.quic_transport(*p.quic), BITS), "a node starts");
	p.node.identity = p.update;
	p.server = dht.serve_quic(*p.node, priv, cert, 0);
	check(p.server != null, "the QUIC server starts");
	if !p.server return;
	p.node.self.addr.port = xx p.server.port;
	p.contact = p.node.self;
	p.contact.nonce = 0;
}

main :: () {
	seed: u64;
	crypto.random_bytes(.{8, cast(*u8) *seed});
	random_seed(seed);
	start := current_time_monotonic();
	for *peers make_peer(it, it_index != 3);
	for peers if !it.server { print("dht_quic: setup failed\n"); exit(1); }

	// A node never lists a peer whose certificate its log doesn't name.
	_, ok := dht.ping(*peers[0].node, peers[3].contact);
	check(!ok, "a peer whose log doesn't name its certificate is refused");
	_, ok = dht.ping(*peers[0].node, peers[1].contact);
	check(ok, "a peer whose log names its certificate answers");
	bad_root := peers[1].contact;
	bad_root.root = peers[2].contact.root;
	_, ok = dht.ping(*peers[0].node, bad_root);
	check(!ok, "a peer answering as another root is refused");
	check(dht.peer_count(*peers[0].node) == 1, "only the good peer is in the table");

	// A small network over real sockets: 1 and 2 join through 0.
	seeds := dht.Contact.[peers[0].contact];
	check(dht.bootstrap(*peers[1].node, seeds) == 1, "node 1 bootstraps");
	check(dht.bootstrap(*peers[2].node, seeds) == 1, "node 2 bootstraps");
	for peers if it_index < 3 dht.maintain(*it.node);
	check(dht.peer_count(*peers[0].node) >= 2, tprint("node 0 learned of the others (%)", dht.peer_count(*peers[0].node)));

	chunk := cast([]u8) "a history fragment over QUIC";
	acks := dht.publish_chunk(*peers[1].node, chunk);
	check(acks >= 1, tprint("a chunk is stored by peers over QUIC (%)", acks));
	data, found := dht.find_chunk(*peers[2].node, dht.chunk_key(chunk));
	check(found && data.count == chunk.count && memcmp(data.data, chunk.data, chunk.count) == 0, "another node finds the chunk over QUIC");

	for *peers {
		dht.stop_quic(it.server);
	}
	print("dht_quic: % s\n", to_float64_seconds(current_time_monotonic() - start));
	if failed { print("dht_quic: % failed\n", failed); exit(1); }
	print("dht_quic: ok\n");
}
