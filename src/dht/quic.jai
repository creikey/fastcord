// The DHT over QUIC (FEDERATED.md 9, 16.6): ngtcp2 through vendor/ngtcp2/fc_dht_quic.c, TLS 1.3 under ALPN
// fc-dht/1, one connection per request for now (TODO.md Federation 3 keeps a pool as a follow-up). IPv4 only.
//
// A node's TLS certificate is its own self-signed one, and nothing about it is checked by a CA. What
// authenticates a peer is its authority log: the first time this node talks to a peer at root R presenting a
// certificate with hash H, it asks for the peer's Identity (its authority update) and accepts only if the log
// verifies under R from nothing and its current state names H (src/authority certificate_entry). Pairs it has
// verified are remembered until the log's checkpoint expires, at most an hour. So a peer can't answer as a root
// whose log doesn't name its certificate, and a root's log is only signed by its own keys.

Fc_Dq :: struct {}
Fc_Dqs :: struct {}

fc_dq_client_ctx :: () -> *tls.SSL_CTX #foreign lib;
fc_dq_client :: (ctx: *tls.SSL_CTX, ip: *u8, port: s32, now: u64) -> *Fc_Dq #foreign lib;
fc_dq_del :: (q: *Fc_Dq) #foreign lib;
fc_dq_read :: (q: *Fc_Dq, pkt: *u8, n: u64, now: u64) -> s32 #foreign lib;
fc_dq_send :: (q: *Fc_Dq, p: *u8, n: u64) -> s32 #foreign lib;
fc_dq_write :: (q: *Fc_Dq, buf: *u8, cap: u64, now: u64) -> s64 #foreign lib;
fc_dq_expiry :: (q: *Fc_Dq) -> u64 #foreign lib;
fc_dq_expire :: (q: *Fc_Dq, now: u64) -> s32 #foreign lib;
fc_dq_close_packet :: (q: *Fc_Dq, buf: *u8, cap: u64, now: u64) -> s64 #foreign lib;
fc_dq_received :: (q: *Fc_Dq, n: *u64) -> *u8 #foreign lib;
fc_dq_replied :: (q: *Fc_Dq) -> s32 #foreign lib;
fc_dq_dead :: (q: *Fc_Dq) -> s32 #foreign lib;
fc_dq_peer_pin :: (q: *Fc_Dq, out: *u8) -> s32 #foreign lib;
fc_dq_peer :: (q: *Fc_Dq, ip: *u8) -> s32 #foreign lib;
fc_dqs_new :: (ctx: *tls.SSL_CTX) -> *Fc_Dqs #foreign lib;
fc_dqs_del :: (s: *Fc_Dqs) #foreign lib;
fc_dqs_read :: (s: *Fc_Dqs, ip: *u8, port: s32, pkt: *u8, n: u64, now: u64) -> *Fc_Dq #foreign lib;
fc_dqs_at :: (s: *Fc_Dqs, i: s32) -> *Fc_Dq #foreign lib;
fc_dqs_reap :: (s: *Fc_Dqs) #foreign lib;

ALPN :: "fc-dht/1";
CALL_TIMEOUT_MS :: 5000;
AUTH_TTL_MS :: 3600 * 1000;

now_ns :: () -> u64 { return xx to_nanoseconds(current_time_monotonic()); }

// Quic is the client side's state, and what the server needs to answer. node is the node it works for.
Quic :: struct {
	mu: locks.Mutex;
	node: *Node;
	verified: Table(Key32, s64, hash_key, key_equal); // blake3(root, certificate hash) to the Unix ms it holds until.
	client_ctx: *tls.SSL_CTX;
}

// quic_transport is the Transport that sends a node's requests over QUIC; q must outlive the node.
quic_transport :: (q: *Quic) -> Transport {
	return .{q, quic_call};
}

quic_call :: (user: *void, to: Contact, request: []u8) -> []u8, bool {
	q := cast(*Quic) user;
	resp, pin, ok := exchange(q, to.addr, request);
	if !ok || !authenticated(q, to, pin) return .[], false;
	return resp, true;
}

authenticated :: (q: *Quic, to: Contact, pin: [32]u8) -> bool {
	buf: [64]u8;
	memcpy(buf.data, to.root.data, 32);
	memcpy(buf.data + 32, pin.data, 32);
	key := Key32.{crypto.blake3(buf)};
	now := now_ms(q.node);
	{
		locks.guard(*q.mu);
		until := table_find_pointer(*q.verified, key);
		if until && until.* > now return true;
	}
	req := Message.{type = .Identity, from = q.node.self};
	resp, pin2, ok := exchange(q, to.addr, encode(*req));
	if !ok || !same32(pin, pin2) return false;
	m, pok := parse(resp);
	if !pok || m.type != .Identity_Reply || !same32(m.from.root, to.root) return false;
	f := authority.follow(to.root);
	if authority.accept(*f, m.chunk, now) != .Ok return false;
	if !same32(f.current.state.certificate, pin) return false;
	locks.guard(*q.mu);
	table_set(*q.verified, key, min(f.current.checkpoint.expiry, now + AUTH_TTL_MS));
	return true;
}

// exchange runs one request and its response on a fresh connection to addr, returning the response in temp and
// the hash of the certificate the peer presented.
exchange :: (q: *Quic, addr: Addr, request: []u8) -> []u8, [32]u8, bool {
	pin: [32]u8;
	if addr.family != 4 || request.count > MAX_VALUE + 1024 return .[], pin, false;
	{
		locks.guard(*q.mu);
		if !q.client_ctx q.client_ctx = fc_dq_client_ctx();
	}
	if !q.client_ctx return .[], pin, false;
	sock, ok := udp_open();
	if !ok return .[], pin, false;
	defer udp_close(sock);
	peer := udp_addr(addr.ip.data, addr.port);
	conn := fc_dq_client(q.client_ctx, addr.ip.data, addr.port, now_ns());
	if !conn return .[], pin, false;
	defer fc_dq_del(conn);
	if fc_dq_send(conn, request.data, xx request.count) != 0 return .[], pin, false;
	buf: [2048]u8;
	deadline := now_ns() + CALL_TIMEOUT_MS * 1_000_000;
	response: []u8;
	while now_ns() < deadline {
		now := now_ns();
		if fc_dq_expiry(conn) <= now fc_dq_expire(conn, now);
		while true {
			n := fc_dq_write(conn, buf.data, buf.count, now);
			if n <= 0 break;
			udp_send(sock, array_view(buf, 0, n), peer);
		}
		len: u64;
		data := fc_dq_received(conn, *len);
		if data {
			response = array_copy(([]u8).{xx len, data},, temp);
			break;
		}
		if fc_dq_dead(conn) break;
		now = now_ns();
		expiry := fc_dq_expiry(conn);
		wait_us := ifx expiry > now then cast(s64) (min(expiry - now, 50_000_000) / 1000) else 1000;
		n, from := udp_recv(sock, buf, max(wait_us, 1000));
		if n > 0 && udp_same(from, peer) fc_dq_read(conn, buf.data, xx n, now_ns());
	}
	if response.count {
		if !fc_dq_peer_pin(conn, pin.data) response = .[];
		n := fc_dq_close_packet(conn, buf.data, buf.count, now_ns());
		if n > 0 udp_send(sock, array_view(buf, 0, n), peer);
	}
	return response, pin, response.count > 0;
}

// ---- The server. ----

Quic_Server :: struct {
	node: *Node;
	dqs: *Fc_Dqs;
	sock: Udp_Socket;
	port: int;
	thread: Thread;
	stop: s32;
}

// serve_quic starts answering the node's requests on UDP port (0 picks one), with the node's TLS key and its
// self-signed certificate (src/tls selfsigned_cert; the authority log must name its hash). Returns null on
// failure. The node's own queries need a Quic transport, made separately.
serve_quic :: (node: *Node, key: [32]u8, cert: []u8, port: int) -> *Quic_Server {
	ctx := tls.server_ctx(key, cert, ALPN);
	if !ctx return null;
	dqs := fc_dqs_new(ctx);
	if !dqs return null;
	sock, bound, ok := udp_bind(port);
	if !ok { fc_dqs_del(dqs); return null; }
	s := New(Quic_Server);
	s.node, s.dqs, s.sock, s.port = node, dqs, sock, bound;
	thread_init(*s.thread, server_loop);
	s.thread.data = s;
	thread_start(*s.thread);
	return s;
}

stop_quic :: (s: *Quic_Server) {
	atomic_swap(*s.stop, 1);
	while !thread_is_done(*s.thread) sleep_milliseconds(5);
	thread_deinit(*s.thread);
	fc_dqs_del(s.dqs);
	udp_close(s.sock);
	free(s);
}

server_loop :: (t: *Thread) -> s64 {
	s := cast(*Quic_Server) t.data;
	push_allocator(Context_Base.default_allocator);
	buf: [2048]u8;
	last_maintain := now_ns();
	while !atomic_load(*s.stop) {
		n, from := udp_recv(s.sock, buf, 20_000);
		now := now_ns();
		if n > 0 && from.len == 16 {
			ip: [4]u8;
			memcpy(ip.data, from.bytes.data + 4, 4);
			fc_dqs_read(s.dqs, ip.data, xx udp_port(from), buf.data, xx n, now);
		}
		for i: 0..63 {
			c := fc_dqs_at(s.dqs, xx i);
			if !c continue;
			if fc_dq_expiry(c) <= now fc_dq_expire(c, now);
			len: u64;
			data := fc_dq_received(c, *len);
			if data && !fc_dq_replied(c) {
				resp := handle(s.node, .{xx len, data});
				if resp.count fc_dq_send(c, resp.data, xx resp.count);
				else {
					m := fc_dq_close_packet(c, buf.data, buf.count, now);
					ip: [4]u8;
					port := fc_dq_peer(c, ip.data);
					if m > 0 udp_send(s.sock, array_view(buf, 0, m), udp_addr(ip.data, port));
				}
			}
			ip: [4]u8;
			port := fc_dq_peer(c, ip.data);
			to := udp_addr(ip.data, port);
			while true {
				m := fc_dq_write(c, buf.data, buf.count, now);
				if m <= 0 break;
				udp_send(s.sock, array_view(buf, 0, m), to);
			}
		}
		fc_dqs_reap(s.dqs);
		if now - last_maintain > 1_000_000_000 {
			last_maintain = now;
			maintain(s.node);
		}
		reset_temporary_storage();
	}
	return 0;
}

// ---- UDP. ----

#scope_file

#import "Socket";
#if OS != .WINDOWS #import "POSIX";

Udp_Addr :: struct {
	bytes: [16]u8; // A sockaddr_in.
	len: Socklen;
}
Udp_Socket :: Socket;
#if OS == .WINDOWS Socklen :: s32; else Socklen :: u32;

udp_addr :: (ip: *u8, port: int) -> Udp_Addr {
	a: Udp_Addr;
	sa := cast(*sockaddr_in) a.bytes.data;
	sa.sin_family = xx AF_INET;
	memcpy(*sa.sin_addr, ip, 4);
	pp := cast(*u8) *sa.sin_port;
	pp[0], pp[1] = xx (port >> 8), xx port;
	a.len = 16;
	return a;
}

udp_port :: (a: Udp_Addr) -> int { return ((cast(int) a.bytes[2]) << 8) | a.bytes[3]; }

udp_same :: (a: Udp_Addr, b: Udp_Addr) -> bool { return a.len == b.len && memcmp(a.bytes.data + 2, b.bytes.data + 2, 6) == 0; }

udp_open :: () -> Udp_Socket, bool {
	s, _, ok := udp_bind(0);
	return s, ok;
}

// udp_bind opens a socket bound to every address at port (0: any), and returns the port it got.
udp_bind :: (port: int) -> Udp_Socket, int, bool {
	#if OS == .WINDOWS socket_init();
	s := socket(xx AF_INET, .DGRAM, .UDP);
	if s == INVALID_SOCKET return s, 0, false;
	zero: [4]u8;
	any := udp_addr(zero.data, port);
	bound: Udp_Addr;
	bound.len = 16;
	if bind(s, cast(*sockaddr) any.bytes.data, any.len) != 0 || getsockname(s, cast(*sockaddr) bound.bytes.data, *bound.len) != 0 {
		close_and_reset(*s);
		return s, 0, false;
	}
	return s, udp_port(bound), true;
}

udp_close :: (s: Udp_Socket) { t := s; close_and_reset(*t); }

udp_send :: (s: Udp_Socket, b: []u8, to: Udp_Addr) {
	sendto(s, b.data, xx b.count, 0, cast(*sockaddr) to.bytes.data, to.len);
}

// udp_recv waits up to timeout_us for one datagram; n <= 0 on timeout or error.
udp_recv :: (s: Udp_Socket, b: []u8, timeout_us: s64) -> int, Udp_Addr {
	#if OS == .WINDOWS {
		v: u32 = xx max(timeout_us / 1000, 1);
	} else {
		v: timeval;
		v.tv_sec = xx (timeout_us / 1_000_000);
		v.tv_usec = xx (timeout_us % 1_000_000);
	}
	setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, xx *v, size_of(type_of(v)));
	from: Udp_Addr;
	from.len = 16;
	n := recvfrom(s, b.data, xx b.count, 0, cast(*sockaddr) from.bytes.data, *from.len);
	return n, from;
}
