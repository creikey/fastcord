// A serve instance's DHT node (Federation 3): its own identity, a QUIC listener, its latest checkpoint published.

dht :: #import "dht";

Dht_Host :: struct {
	node: *dht.Node;
	quic: dht.Quic;
	listener: *dht.Quic_Server;
	log: auth.Log;
	thread: *Thread;
	stop: bool; // Atomic.
	seeds: string;
}

DHT_DIFFICULTY :: 12;
DHT_REPUBLISH_S :: 3600;

// start_dht gives the server a DHT identity of its own (keys in the file's meta, its log in a folder beside the
// file, naming the TLS certificate), listens for DHT traffic on UDP port, joins through the cached peers and the
// seeds (lines of "root_hex nonce ip:port"), and keeps its checkpoint published. address is the IPv4 address
// other nodes reach it at. "" or why not.
start_dht :: (s: *Server, port: int, address: string, seeds: string) -> string {
	if s.dht return "The DHT is already running.";
	k, ok := keys.decode(meta_get(s, "dht_keys"));
	if !ok {
		k = keys.generate("DHT");
		if !meta_put(s, "dht_keys", keys.encode(k)) return "Couldn't save the DHT keys.";
	}
	here: dht.Addr;
	here.family = 4;
	here.port = xx port;
	parts := split(address, ".");
	if parts.count != 4 return "The DHT address must be an IPv4 address.";
	for parts here.ip[it_index] = xx string_to_int(it, T = u8);
	nonce_bytes := meta_get(s, "dht_nonce");
	nonce: u64;
	if nonce_bytes.count == 8 memcpy(*nonce, nonce_bytes.data, 8);
	else {
		nonce = dht.mine(k.root, DHT_DIFFICULTY);
		if !meta_put(s, "dht_nonce", ([]u8).{8, cast(*u8) *nonce}) return "Couldn't save the DHT nonce.";
	}

	h := New(Dht_Host);
	dir := tprint("%.dht", s.host.path);
	make_directory_if_it_does_not_exist(dir);
	msg: string;
	unix_ms := to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970);
	h.log, msg = auth.open_log(dir, k, unix_ms);
	if msg { free(h); return msg; }
	pin := s.pin;
	if memcmp(h.log.view.state.certificate.data, pin.data, 32) != 0 {
		auth.add(*h.log, auth.certificate_entry(pin));
		if !auth.sign(*h.log, k.signing, .Signing, unix_ms + auth.LOG_LIFETIME) || !auth.save_log(dir, k.root, *h.log) { free(h); return "Couldn't sign the DHT identity's log."; }
	}
	h.node = New(dht.Node);
	h.quic.node = h.node;
	if !dht.start(h.node, k.root, nonce, here, dht.quic_transport(*h.quic), DHT_DIFFICULTY) { free(h); return "The DHT node couldn't start."; }
	h.node.identity = array_copy(auth.update(*h.log, 0));
	key := meta_get(s, "tls_key");
	if key.count != 32 { free(h); return "The server has no TLS key."; }
	k32: [32]u8;
	memcpy(k32.data, key.data, 32);
	h.listener = dht.serve_quic(h.node, k32, meta_get(s, "tls_cert"), port);
	crypto.zero(k32);
	if !h.listener { free(h); return "Couldn't listen for the DHT on that UDP port."; }
	host_log(s, "DHT node on UDP %; to join through it: -dht-seed:\"% 0 %:%\"", port, keys.root_hex(k.root,, temp), address, port);
	h.seeds = copy_string(seeds);
	s.dht = h;
	h.thread = spawn(s, dht_loop);
	return "";
}

dht_stop :: (s: *Server) {
	h := s.dht;
	if !h return;
	atomic_store(*h.stop, true);
	locks.join(h.thread);
	dht.stop_quic(h.listener);
	free(h.node);
	free(h);
	s.dht = null;
}

// dht_loop joins through the cached peers and the seeds, then republishes the checkpoint hourly and keeps the
// peer list in the file's meta.
dht_loop :: (s: *Server) {
	h := s.dht;
	first := true;
	while !atomic_load(*h.stop) {
		reset_temporary_storage();
		if first {
			first = false;
			dht.bootstrap(h.node, dht.import_state(h.node, tprint("%\n%", cast(string) meta_get(s, "dht_peers"), h.seeds)));
		}
		update := auth.update(*h.log, 0);
		if update.count && update.count <= dht.MAX_VALUE {
			r := dht.Record.{root = h.node.self.root, tag = dht.CHECKPOINT_TAG, seq = h.log.view.checkpoint.sequence, expiry = h.log.view.checkpoint.expiry, value = update};
			dht.publish_record(h.node, *r);
		} else host_log(s, "The DHT identity's log is too long to publish as one record.");
		meta_put(s, "dht_peers", dht.export_state(h.node));
		for 1..DHT_REPUBLISH_S {
			if atomic_load(*h.stop) return;
			sleep_milliseconds(1000);
		}
	}
}
