// A DHT node (FEDERATED.md 8-11): routing table, store, request handler and iterative lookups. It never sends a
// datagram: every query goes through a Transport the caller supplies, so the same code runs over QUIC and over
// the in-process network the tests use. Nothing a peer returns is believed until it verifies.

ID_CONTEXT :: "fastcord 2026-12-16 dht node id v1";
POW_CONTEXT :: "fastcord 2026-12-16 dht node proof of work v1";
KEY_CONTEXT :: "fastcord 2026-12-16 dht record key v1";
CHECKPOINT_TAG :: "checkpoint/v1";

DEFAULT_DIFFICULTY :: 12;             // Leading zero bits of the proof of work: about 4096 hashes to mint an identity.
MAX_TTL_MS :: 7 * 24 * 3600 * 1000;   // A record is kept for at most this long, whatever it claims.
MAX_ITEMS :: 4096;                    // Per-node storage caps; Limits holds the per-sender quotas inside them.
MAX_STORE_BYTES :: 64 * 1024 * 1024;
MAX_SENDERS :: 4096;                  // Publishers whose rate and quota the node tracks at once.
MAX_RPCS :: 64;                       // Per lookup path.
MAX_SHORTLIST :: 64;

Key32 :: struct { b: [32]u8; }
hash_key :: (k: Key32) -> u32 { h: u32; memcpy(*h, k.b.data, 4); return h; }
key_equal :: (a: Key32, b: Key32) -> bool { return memcmp(a.b.data, b.b.data, 32) == 0; }

// Transport.call sends request to a peer and returns its response in temp. It fails when the peer is
// unreachable, doesn't answer or doesn't authenticate as to.root. It may run on any thread.
Transport :: struct {
	user: *void;
	call: (user: *void, to: Contact, request: []u8) -> []u8, bool;
}

Peer :: struct {
	c: Contact;
	id: [32]u8;
	seen: s64;       // Unix ms of its last answer.
}

Bucket :: struct {
	peers: [K]Peer;  // Least recently seen first.
	count: int;
	cache: Peer;     // A newcomer waiting for a full bucket's oldest peer to fail a ping (test before evict).
	has_cache: bool;
	refreshed: s64;  // When a lookup last landed in this bucket's range; 0 until the first check.
}

// Limits are the knobs of Federation 4's hardening; start sets the defaults and a test may change them. A zero
// cap means unlimited. None of them stops a Sybil on its own: a quota per sender or per key is dodged by an
// attacker with many roots, each of which only costs a proof of work, so the caps per network group, the proof
// itself and the disjoint lookup paths are what raise the price, and none removes it (FEDERATED.md 10).
Limits :: struct {
	bucket_group: int;        // Peers of one network group (addrman.jai) in one routing bucket.
	table_group: int;         // Peers of one network group in the whole routing table.
	sender_items: int;        // Items one sender may have stored here.
	sender_bytes: int;
	sender_burst: int;        // Stores a sender may send at once; then one per sender_refill_ms.
	sender_refill_ms: s64;
	stale_ms: s64;            // A full bucket's oldest peer is pinged once it hasn't answered for this long.
	refresh_ms: s64;          // A bucket no lookup landed in for this long gets a lookup of its own.
}

default_limits :: () -> Limits {
	return .{bucket_group = 2, table_group = 8, sender_items = 64, sender_bytes = 4 * 1024 * 1024, sender_burst = 32, sender_refill_ms = 2000, stale_ms = 15 * 60 * 1000, refresh_ms = 3600 * 1000};
}

Sender :: struct {
	tokens: float64;
	last: s64;
}

Item :: struct {
	kind: Kind;
	owner: [32]u8;   // The sender that stored it, for its quota; zero for a local publish.
	root: [32]u8;
	tag: string;     // Owned.
	seq: u64;
	expiry: s64;
	value: []u8;     // Owned: the record's value or the chunk.
}

Node :: struct {
	mu: locks.Mutex;
	self: Contact;
	id: [32]u8;
	difficulty: int;
	buckets: [256]Bucket;
	items: Table(Key32, Item, hash_key, key_equal);
	item_bytes: int;
	transport: Transport;
	clock: () -> s64; // Unix ms; nil is the system clock. The tests drive a virtual one.
	identity: []u8;   // The node's own authority update(log, 0), which the QUIC transport serves to prove the certificate is its root's. The owner keeps it alive.
	candidates: [16]Contact;
	candidate_count: int;
	limits: Limits;
	addrman: Addrman;
	blocked: Table(Key32, bool, hash_key, key_equal);   // Keys the node refuses to store or serve (block_key).
	senders: Table(Key32, Sender, hash_key, key_equal);
	last_purge, last_reseed: s64;
}

node_id :: (root: [32]u8, nonce: u64) -> [32]u8 {
	buf: [40]u8;
	memcpy(buf.data, root.data, 32);
	memcpy(buf.data + 32, *nonce, 8);
	return crypto.blake3_derive(ID_CONTEXT, buf);
}

// pow_ok checks the admission proof. It is a separate hash from the node ID, so zero bits in the proof don't
// skew where nodes sit, and an attacker wanting an ID near a target pays the proof's difficulty again for every
// candidate nonce (FEDERATED.md 10.3). Reusing the proof for another root needs another proof.
pow_ok :: (root: [32]u8, nonce: u64, difficulty: int) -> bool {
	buf: [40]u8;
	memcpy(buf.data, root.data, 32);
	memcpy(buf.data + 32, *nonce, 8);
	h := crypto.blake3_derive(POW_CONTEXT, buf);
	return leading_zeros(h) >= difficulty;
}

// mine finds a nonce at or after start whose proof meets difficulty.
mine :: (root: [32]u8, difficulty: int, start: u64 = 0) -> u64 {
	n := start;
	while !pow_ok(root, n, difficulty) n += 1;
	return n;
}

leading_zeros :: (h: [32]u8) -> int {
	n := 0;
	for 0..31 {
		if h[it] == 0 { n += 8; continue; }
		b := h[it];
		while (b & 0x80) == 0 { n += 1; b <<= 1; }
		return n;
	}
	return n;
}

xor32 :: (a: [32]u8, b: [32]u8) -> [32]u8 { out: [32]u8; for 0..31 out[it] = a[it] ^ b[it]; return out; }

// closer says whether a is nearer target than b in XOR distance.
closer :: (a: [32]u8, b: [32]u8, target: [32]u8) -> bool {
	for 0..31 {
		x := a[it] ^ target[it];
		y := b[it] ^ target[it];
		if x != y return x < y;
	}
	return false;
}

same32 :: (a: [32]u8, b: [32]u8) -> bool { return memcmp(a.data, b.data, 32) == 0; }

record_key :: (root: [32]u8, tag: string) -> [32]u8 {
	buf: [..]u8;
	buf.allocator = temp;
	put_bytes(*buf, root);
	put_u8(*buf, xx tag.count);
	put_bytes(*buf, .{tag.count, tag.data});
	return crypto.blake3_derive(KEY_CONTEXT, buf);
}

chunk_key :: (data: []u8) -> [32]u8 { return crypto.blake3(data); }

// A Verifier decides whether a record's value is genuinely its root's, and until when it is good (Unix ms, at
// most; 0 means it isn't valid). Register one per tag with register_verifier before the node serves; a tag with
// none is refused everywhere. The built-in CHECKPOINT_TAG's value is src/authority's update(log, 0): the
// follower must accept it from nothing, land on sequence seq, and the checkpoint must not have expired. A
// log whose update outgrows MAX_VALUE can't be published yet (TODO.md Federation 3).
Tag_Verifier :: struct { tag: string; verify: (r: *Record, now_ms: s64) -> s64; max_value: int; }
verifiers: [..]Tag_Verifier;

register_verifier :: (tag: string, verify: (r: *Record, now_ms: s64) -> s64, max_value := 0) {
	array_add(*verifiers, .{copy_string(tag), verify, max_value});
}

// value_cap is the largest value a tag's records may carry: its verifier's own cap, at most MAX_VALUE.
value_cap :: (tag: string) -> int {
	st := set_of(tag);
	if st return st.entry_size * st.max_entries;
	for verifiers if tag_matches(it.tag, tag) && it.max_value > 0 return min(it.max_value, MAX_VALUE);
	return MAX_VALUE;
}

// A set tag's records are many entries under one key, for what no single owner can publish: a listing's index (src/listing)
// is filed under a key everyone who lists under a topic shares. One record holds up to max_entries entries of entry_size
// bytes: the entry's first 32 bytes name it (a root) and the next 8 are a u64 seq, little-endian, of which a node keeps
// the highest per name. The tag's check judges one entry alone, with no signature to rely on, so what it can cost an
// attacker is the entry's proof of work: it returns when the entry ends (0: it is not valid, a time already past: it is
// over) and its weight, which decides who stays when a set is full. A node merges what it is handed into what it holds
// (set_merge) and never takes a set from anyone as a whole, so a store can only add entries or refresh them; a lookup
// merges what each node returned, since no node holds all of them. Entries are never signed by whoever stores them: what
// a reader trusts must be checked from the entry's own name (the listing's signed record).
// A Set_Check answers (expiry, weight): when the entry ends, in unix ms (0 when it is not valid), and how much it counts.
Set_Check :: #type (entry: []u8, bucket: [32]u8, now_ms: s64) -> s64, int;

Set_Tag :: struct {
	tag: string;
	entry_size: int;
	max_entries: int;
	check: Set_Check;
}
set_tags: [..]Set_Tag;

register_set :: (tag: string, entry_size: int, max_entries: int, check: Set_Check) {
	assert(entry_size >= 40 && entry_size * max_entries <= MAX_VALUE, "dht: a set tag's size");
	array_add(*set_tags, .{copy_string(tag), entry_size, max_entries, check});
}

set_of :: (tag: string) -> *Set_Tag {
	for *set_tags if it.tag == tag return it;
	return null;
}

entry_seq :: (e: []u8) -> u64 {
	s: u64;
	memcpy(*s, e.data + 32, 8);
	return s;
}

// set_expiry is the latest end of any entry in value, 0 when one isn't valid.
set_expiry :: (st: *Set_Tag, bucket: [32]u8, value: []u8, now_ms: s64) -> s64 {
	if value.count < st.entry_size || value.count % st.entry_size != 0 || value.count > st.entry_size * st.max_entries return 0;
	latest: s64;
	for 0..value.count / st.entry_size - 1 {
		expiry, _ := st.check(array_view(value, it * st.entry_size, st.entry_size), bucket, now_ms);
		if !expiry return 0;
		latest = max(latest, expiry);
	}
	return latest;
}

// set_merge returns, in temp, the entries of a and b that are valid and not over, one per name (the highest seq), the
// heaviest max_entries of them, in order of name.
set_merge :: (st: *Set_Tag, bucket: [32]u8, a: []u8, b: []u8, now_ms: s64) -> []u8 {
	Cand :: struct { e: []u8; weight: int; }
	list: [..]Cand;
	list.allocator = temp;
	both: [2][]u8;
	both[0], both[1] = a, b;
	for v: both {
		if v.count % st.entry_size != 0 continue;
		for 0..v.count / st.entry_size - 1 {
			e := array_view(v, it * st.entry_size, st.entry_size);
			expiry, weight := st.check(e, bucket, now_ms);
			if expiry <= now_ms continue;
			at := -1;
			for list if memcmp(it.e.data, e.data, 32) == 0 { at = it_index; break; }
			if at < 0 array_add(*list, .{e, weight});
			else if entry_seq(e) > entry_seq(list[at].e) list[at] = .{e, weight};
		}
	}
	// Heaviest first, then the newest, until the set is full.
	for i: 1..list.count - 1 {
		x := list[i];
		j := i;
		while j > 0 && (list[j - 1].weight < x.weight || (list[j - 1].weight == x.weight && entry_seq(list[j - 1].e) < entry_seq(x.e))) { list[j] = list[j - 1]; j -= 1; }
		list[j] = x;
	}
	if list.count > st.max_entries list.count = st.max_entries;
	for i: 1..list.count - 1 {
		x := list[i];
		j := i;
		while j > 0 && memcmp(list[j - 1].e.data, x.e.data, 32) > 0 { list[j] = list[j - 1]; j -= 1; }
		list[j] = x;
	}
	out: [..]u8;
	out.allocator = temp;
	for list array_add(*out, ..it.e);
	return out;
}

// find_set is find_record for a set tag, with what this node itself holds merged in.
find_set :: (n: *Node, root: [32]u8, tag: string, paths := 3) -> Record_Result {
	res := find_record(n, root, tag, paths);
	st := set_of(tag);
	local, have := local_record(n, root, tag);
	if st && have {
		merged := set_merge(st, root, ifx res.found then res.record.value else .[], local.value, now_ms(n));
		if !res.found res.record = local;
		res.record.value = merged;
		res.found = merged.count > 0;
	}
	return res;
}

// A verifier's tag ending in '*' covers every tag that starts with the rest (src/names puts a label's hash in the tag).
tag_matches :: (pattern: string, tag: string) -> bool {
	if pattern.count && pattern[pattern.count - 1] == #char "*" return begins_with(tag, .{pattern.count - 1, pattern.data});
	return pattern == tag;
}

verify_record :: (r: *Record, now_ms: s64) -> s64 {
	if r.expiry <= now_ms || r.value.count > value_cap(r.tag) return 0;
	valid: s64;
	st := set_of(r.tag);
	if st valid = set_expiry(st, r.root, r.value, now_ms);
	else if r.tag == CHECKPOINT_TAG valid = verify_checkpoint(r, now_ms);
	else for verifiers if tag_matches(it.tag, r.tag) { valid = it.verify(r, now_ms); break; }
	return min(min(valid, r.expiry), now_ms + MAX_TTL_MS);
}

verify_checkpoint :: (r: *Record, now_ms: s64) -> s64 {
	f := authority.follow(r.root);
	if authority.accept(*f, r.value, now_ms) != .Ok return 0;
	if f.current.checkpoint.sequence != r.seq || !same32(f.current.checkpoint.root, r.root) return 0;
	return f.current.checkpoint.expiry;
}

now_ms :: (n: *Node) -> s64 {
	if n.clock return n.clock();
	return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970);
}

// start sets the node up with its identity: root is this server's authority root, nonce a mined proof.
start :: (n: *Node, root: [32]u8, nonce: u64, addr: Addr, transport: Transport, difficulty := DEFAULT_DIFFICULTY) -> bool {
	if !pow_ok(root, nonce, difficulty) return false;
	n.self = .{root, nonce, addr};
	n.id = node_id(root, nonce);
	n.difficulty = difficulty;
	n.transport = transport;
	n.limits = default_limits();
	crypto.random_bytes(n.addrman.salt);
	return true;
}

// ---- Routing table. ----

bucket_of :: (n: *Node, id: [32]u8) -> int {
	return min(leading_zeros(xor32(n.id, id)), 255);
}

// valid_contact is the only door into the routing table: a peer whose proof of work fails never gets in.
valid_contact :: (n: *Node, c: Contact) -> bool {
	return pow_ok(c.root, c.nonce, n.difficulty) && !same32(c.root, n.self.root);
}

// see notes a peer that just answered. A known one moves to the tail (most recent). A new one joins a bucket
// with room, unless that bucket or the whole table already holds the cap of peers from its network group
// (limits.bucket_group, table_group). A full bucket keeps its old peers, which are likelier to stay up, and
// parks the newcomer in the bucket's cache: maintain pings the oldest peer once it has been quiet for
// limits.stale_ms and, if it fails, failed hands its slot to the cache (test before evict).
see :: (n: *Node, c: Contact) {
	if !valid_contact(n, c) return;
	id := node_id(c.root, c.nonce);
	now := now_ms(n);
	locks.guard(*n.mu);
	addr_good(n, c, now);
	b := *n.buckets[bucket_of(n, id)];
	for 0..b.count - 1 if same32(b.peers[it].id, id) {
		p := b.peers[it];
		p.c = c;
		p.seen = now;
		for j: it..b.count - 2 b.peers[j] = b.peers[j + 1];
		b.peers[b.count - 1] = p;
		return;
	}
	g := group_of(c.addr);
	in_bucket, in_table := 0, 0;
	for 0..b.count - 1 if group_of(b.peers[it].c.addr) == g in_bucket += 1;
	for *bk: n.buckets for 0..bk.count - 1 if group_of(bk.peers[it].c.addr) == g in_table += 1;
	if n.limits.bucket_group && in_bucket >= n.limits.bucket_group return;
	if n.limits.table_group && in_table >= n.limits.table_group return;
	if b.count < K { b.peers[b.count] = .{c, id, now}; b.count += 1; }
	else { b.cache = .{c, id, now}; b.has_cache = true; }
}

failed :: (n: *Node, c: Contact) {
	id := node_id(c.root, c.nonce);
	locks.guard(*n.mu);
	addr_bad(n, c);
	b := *n.buckets[bucket_of(n, id)];
	if b.has_cache && same32(b.cache.id, id) b.has_cache = false;
	for 0..b.count - 1 if same32(b.peers[it].id, id) {
		for j: it..b.count - 2 b.peers[j] = b.peers[j + 1];
		b.count -= 1;
		if b.has_cache { b.peers[b.count] = b.cache; b.count += 1; b.has_cache = false; }
		return;
	}
}

peer_count :: (n: *Node) -> int {
	locks.guard(*n.mu);
	total := 0;
	for n.buckets total += it.count;
	return total;
}

// closest returns up to count known peers nearest target, nearest first, in temp.
closest :: (n: *Node, target: [32]u8, count: int, skip: *[32]u8 = null) -> []Contact {
	out: [..]Contact;
	out.allocator = temp;
	ids: [..][32]u8;
	ids.allocator = temp;
	locks.guard(*n.mu);
	for *b: n.buckets for 0..b.count - 1 {
		p := b.peers[it];
		if skip && same32(p.id, skip.*) continue;
		at := out.count;
		while at > 0 && closer(p.id, ids[at - 1], target) at -= 1;
		array_insert_at(*out, p.c, at);
		array_insert_at(*ids, p.id, at);
		if out.count > count { out.count = count; ids.count = count; }
	}
	return out;
}

// ---- Storage. ----

item_free :: (it: *Item) {
	free(it.tag.data);
	array_free(it.value);
}

purge :: (n: *Node) {
	now := now_ms(n);
	gone: [..]Key32;
	gone.allocator = temp;
	locks.guard(*n.mu);
	for v, k: n.items if v.expiry <= now array_add(*gone, k);
	for gone {
		v := table_find_pointer(*n.items, it);
		n.item_bytes -= v.value.count;
		item_free(v);
		table_remove(*n.items, it);
	}
	idle: [..]Key32;
	idle.allocator = temp;
	for v, k: n.senders if now - v.last > 600 * 1000 array_add(*idle, k);
	for idle table_remove(*n.senders, it);
}

// block_key makes the node refuse and forget the item under key (a record's key or a chunk's hash): the
// operator's answer to abuse reports. The list lives in memory; the owner reapplies it at start.
block_key :: (n: *Node, key: [32]u8) {
	locks.guard(*n.mu);
	k := Key32.{key};
	table_set(*n.blocked, k, true);
	v := table_find_pointer(*n.items, k);
	if !v return;
	n.item_bytes -= v.value.count;
	item_free(v);
	table_remove(*n.items, k);
}

unblock_key :: (n: *Node, key: [32]u8) {
	locks.guard(*n.mu);
	table_remove(*n.blocked, Key32.{key});
}

// rate_allow charges one store to a sender's token bucket: sender_burst at once, then one per sender_refill_ms.
// Called with the mutex held. At MAX_SENDERS the stalest sender's state is forgotten to make room.
rate_allow :: (n: *Node, sender: [32]u8, now: s64) -> bool {
	if n.limits.sender_burst <= 0 return true;
	k := Key32.{sender};
	p := table_find_pointer(*n.senders, k);
	if !p {
		if n.senders.count >= MAX_SENDERS {
			stale: Key32;
			oldest := S64_MAX;
			for v, key: n.senders if v.last < oldest { oldest = v.last; stale = key; }
			table_remove(*n.senders, stale);
		}
		table_set(*n.senders, k, Sender.{cast(float64) n.limits.sender_burst, now});
		p = table_find_pointer(*n.senders, k);
	}
	if n.limits.sender_refill_ms > 0 p.tokens = min(cast(float64) n.limits.sender_burst, p.tokens + cast(float64) (now - p.last) / cast(float64) n.limits.sender_refill_ms);
	p.last = now;
	if p.tokens < 1 return false;
	p.tokens -= 1;
	return true;
}

// quota_ok says whether sender may add bytes more under key's slot (old, when it holds an item), counting what
// it already stores. Called with the mutex held.
quota_ok :: (n: *Node, sender: [32]u8, old: *Item, bytes: int) -> bool {
	items, used := 0, 0;
	for *v: n.items if same32(v.owner, sender) { items += 1; used += v.value.count; }
	if old && same32(old.owner, sender) { items -= 1; used -= old.value.count; }
	if n.limits.sender_items && items + 1 > n.limits.sender_items return false;
	if n.limits.sender_bytes && used + bytes > n.limits.sender_bytes return false;
	return true;
}

// keep stores a verified item: status 0 stored (also an identical re-store), 1 refused, 2 stale, full or over
// the sender's rate or quota. A record replaces the one under its key only with a higher seq: a replay of an
// older value changes nothing. sender is whoever asked for the store (null for the node's own publish, which
// is unmetered); on the wire it is the request's claimed contact, which costs a proof of work per identity
// and is only as good as the transport's authentication of it.
keep :: (n: *Node, key: [32]u8, kind: Kind, root: [32]u8, tag: string, seq: u64, expiry: s64, value: []u8, sender: *[32]u8 = null) -> u8 {
	now := now_ms(n);
	if expiry <= now return 1;
	locks.guard(*n.mu);
	k := Key32.{key};
	if table_find_pointer(*n.blocked, k) return 1;
	if sender && !rate_allow(n, sender.*, now) return 2;
	old := table_find_pointer(*n.items, k);
	if old {
		if kind != old.kind return 1;
		if kind == .Record && seq < old.seq return 2;
		if kind == .Record && seq == old.seq { old.expiry = max(old.expiry, expiry); return 0; }
		if kind == .Chunk { old.expiry = max(old.expiry, expiry); return 0; }
	} else if n.items.count >= MAX_ITEMS || n.item_bytes + value.count > MAX_STORE_BYTES return 2;
	if sender && !quota_ok(n, sender.*, old, value.count) return 2;
	item := Item.{kind = kind, root = root, tag = copy_string(tag), seq = seq, expiry = expiry, value = array_copy(value)};
	if sender item.owner = sender.*;
	if old {
		n.item_bytes -= old.value.count;
		item_free(old);
		old.* = item;
	} else table_set(*n.items, k, item);
	n.item_bytes += value.count;
	return 0;
}

// store_record is keep behind verify_record and the key check; chunk bytes must hash to their key.
store_record :: (n: *Node, r: *Record, sender: *[32]u8 = null) -> u8 {
	valid := verify_record(r, now_ms(n));
	if !valid return 1;
	key := record_key(r.root, r.tag);
	st := set_of(r.tag);
	if st {
		// The record a set tag keeps is the merge of what it held and what came, under a seq the node counts itself.
		now := now_ms(n);
		old: []u8;
		old_seq: u64;
		{
			locks.guard(*n.mu);
			it := table_find_pointer(*n.items, Key32.{key});
			if it && it.kind == .Record && it.expiry > now { old = array_copy(it.value,, temp); old_seq = it.seq; }
		}
		merged := set_merge(st, r.root, old, r.value, now);
		if !merged.count return 1;
		if merged.count == old.count && memcmp(merged.data, old.data, merged.count) == 0 return 0;
		return keep(n, key, .Record, r.root, r.tag, old_seq + 1, min(set_expiry(st, r.root, merged, now), now + MAX_TTL_MS), merged, sender);
	}
	return keep(n, key, .Record, r.root, r.tag, r.seq, valid, r.value, sender);
}

store_chunk :: (n: *Node, data: []u8, sender: *[32]u8 = null) -> u8 {
	no_root: [32]u8;
	return keep(n, chunk_key(data), .Chunk, no_root, "", 0, now_ms(n) + MAX_TTL_MS, data, sender);
}

// ---- The request handler. ----

reply :: (n: *Node, type: Type) -> Message {
	m: Message;
	m.type = type;
	m.from = n.self;
	return m;
}

fill_closest :: (n: *Node, m: *Message, target: [32]u8, requester: [32]u8) {
	for closest(n, target, MAX_CONTACTS + 1) {
		if same32(it.root, requester) continue;
		if m.contact_count >= K break;
		m.contacts[m.contact_count] = it;
		m.contact_count += 1;
	}
}

// note remembers a requester as a candidate for the routing table. The contact in a request is only a claim (a
// peer could name someone else's root and nonce with its own address), so it goes in the table only after
// maintain has reached it through the transport and it answered as that root.
note :: (n: *Node, c: Contact) {
	if !valid_contact(n, c) return;
	id := node_id(c.root, c.nonce);
	locks.guard(*n.mu);
	b := *n.buckets[bucket_of(n, id)];
	for 0..b.count - 1 if same32(b.peers[it].id, id) return;
	for 0..n.candidate_count - 1 if same32(n.candidates[it].root, c.root) return;
	if n.candidate_count < n.candidates.count { n.candidates[n.candidate_count] = c; n.candidate_count += 1; }
}

// maintain reaches the candidates handle noted. The owner calls it now and then (the QUIC server every second).
maintain :: (n: *Node) {
	list: [..]Contact;
	list.allocator = temp;
	{
		locks.guard(*n.mu);
		for 0..n.candidate_count - 1 array_add(*list, n.candidates[it]);
		n.candidate_count = 0;
	}
	for list ping(n, it);
	now := now_ms(n);
	if now - n.last_purge >= 60 * 1000 { n.last_purge = now; purge(n); }
	test_pending(n);
	test_stale(n, now);
	refresh_buckets(n, now);
	if peer_count(n) < K && now - n.last_reseed >= 10 * 1000 {
		n.last_reseed = now;
		seeds: [..]Contact;
		seeds.allocator = temp;
		for 1..3 { c, ok := addr_select(n); if ok array_add(*seeds, c); }
		bootstrap(n, seeds);
	}
}

// test_stale pings the oldest peer of each full bucket that has a newcomer waiting, once it has been quiet for
// limits.stale_ms. An answer moves it to the bucket's tail; a failure lets failed promote the newcomer.
test_stale :: (n: *Node, now: s64) {
	list: [..]Contact;
	list.allocator = temp;
	{
		locks.guard(*n.mu);
		for *b: n.buckets if b.has_cache && b.count == K && now - b.peers[0].seen >= n.limits.stale_ms array_add(*list, b.peers[0].c);
	}
	for list ping(n, it);
}

// random_in_bucket returns an ID that falls in bucket `bit` of a node with ID id: the first `bit` bits equal,
// the next one different, the rest random.
random_in_bucket :: (id: [32]u8, bit: int) -> [32]u8 {
	r: [32]u8;
	crypto.random_bytes(r);
	out := id;
	for byte: 0..31 for b: 0..7 {
		pos := byte * 8 + b;
		mask := cast(u8) (0x80 >> b);
		if pos == bit out[byte] ^= mask;
		else if pos > bit && (r[byte] & mask) out[byte] ^= mask;
	}
	return out;
}

// refresh_buckets looks up a random ID in each bucket up to the deepest populated one that no lookup has
// landed in for limits.refresh_ms, so the table keeps learning about the far side of the key space and about
// peers that replaced the ones it lost. The first pass only starts each bucket's clock.
refresh_buckets :: (n: *Node, now: s64) {
	targets: [..][32]u8;
	targets.allocator = temp;
	{
		locks.guard(*n.mu);
		top := 0;
		for i: 0..255 if n.buckets[i].count top = i;
		for i: 0..min(top + 1, 255) {
			b := *n.buckets[i];
			if !b.refreshed { b.refreshed = now; continue; }
			if now - b.refreshed >= n.limits.refresh_ms { b.refreshed = now; array_add(*targets, random_in_bucket(n.id, i)); }
		}
	}
	for targets lookup_nodes(n, it);
}

// handle answers one request: the response bytes in temp, or empty when the request is malformed (the transport
// then closes the stream).
handle :: (n: *Node, request: []u8) -> []u8 {
	m, ok := parse(request);
	if !ok return .[];
	if m.type != .Ping && m.type != .Find_Node && m.type != .Find_Value && m.type != .Store && m.type != .Identity return .[];
	note(n, m.from);
	if m.type == {
		case .Ping;
			r := reply(n, .Pong);
			return encode(*r);
		case .Identity;
			if !n.identity.count || n.identity.count > MAX_VALUE return .[];
			r := reply(n, .Identity_Reply);
			r.chunk = n.identity;
			return encode(*r);
		case .Find_Node;
			r := reply(n, .Nodes);
			fill_closest(n, *r, m.target, m.from.root);
			return encode(*r);
		case .Find_Value;
			r := reply(n, .Value);
			r.kind = m.kind;
			fill_closest(n, *r, m.target, m.from.root);
			purge_if_due(n);
			{
				locks.guard(*n.mu);
				it := table_find_pointer(*n.items, Key32.{m.target});
				if it && it.kind == m.kind && it.expiry > now_ms(n) {
					r.has_value = true;
					if it.kind == .Record r.record = .{it.root, it.tag, it.seq, it.expiry, it.value};
					else r.chunk = it.value;
					return encode(*r); // Encoded under the lock: the item's memory is its own.
				}
			}
			return encode(*r);
		case .Store;
			r := reply(n, .Stored);
			if !valid_contact(n, m.from) r.status = 1;
			else if m.kind == .Record r.status = store_record(n, *m.record, *m.from.root);
			else r.status = store_chunk(n, m.chunk, *m.from.root);
			return encode(*r);
	}
	return .[];
}

purge_if_due :: (n: *Node) {
	if n.items.count >= MAX_ITEMS purge(n);
}

// ---- Queries. ----

// rpc asks one peer. A reply that is malformed, of the wrong type or from another root counts as a failure and drops
// the peer from the table; an answer refreshes it.
rpc :: (n: *Node, to: Contact, req: *Message) -> Message, bool {
	req.from = n.self;
	resp, ok := n.transport.call(n.transport.user, to, encode(req));
	if ok {
		m: Message;
		m, ok = parse(resp);
		if ok && m.type == cast(Type) (cast(u8) req.type | 0x80) && same32(m.from.root, to.root) && valid_contact(n, m.from) {
			if m.type == .Value && m.kind != req.kind ok = false;
			if ok { see(n, m.from); return m, true; }
		}
	}
	failed(n, to);
	return .{}, false;
}

ping :: (n: *Node, to: Contact) -> Contact, bool {
	req := Message.{type = .Ping};
	m, ok := rpc(n, to, *req);
	return m.from, ok;
}

Cand :: struct {
	c: Contact;
	id: [32]u8;
	queried: bool;
	failed: bool;
}

Found :: struct {
	have: bool;
	record: Record;   // Copies in temp.
	chunk: []u8;
}

accepts_value :: (n: *Node, m: *Message, kind: Kind, key: [32]u8) -> bool {
	if !m.has_value || m.kind != kind return false;
	if kind == .Chunk return same32(chunk_key(m.chunk), key);
	return same32(record_key(m.record.root, m.record.tag), key) && verify_record(*m.record, now_ms(n)) != 0;
}

// iterative is Kademlia's lookup from seeds: each round asks the ALPHA nearest unasked of the K nearest
// responsive candidates, and it ends when all K have answered. With want_value it also verifies every value
// returned (a bad one costs only that peer's reply) and keeps the highest seq; unless exhaustive it stops at
// the first good one. claimed, when set, makes this one of several disjoint paths: each contact is queried
// by one path only, the one that claims it first (the seeds are claimed up front by their path number).
iterative :: (n: *Node, target: [32]u8, want_value: bool, kind: Kind, seeds: []Contact, claimed: *Table(Key32, int, hash_key, key_equal), path: int, exhaustive: bool, found: *Found) -> []Contact {
	list: [..]Cand;
	list.allocator = temp;
	add :: (c: Contact) #expand {
		id := node_id(c.root, c.nonce);
		ok := valid_contact(`n, c);
		for `list if same32(it.id, id) { ok = false; break; }
		if ok {
			at := `list.count;
			while at > 0 && closer(id, `list[at - 1].id, `target) at -= 1;
			if at < MAX_SHORTLIST {
				array_insert_at(*`list, Cand.{c = c, id = id}, at);
				if `list.count > MAX_SHORTLIST `list.count = MAX_SHORTLIST;
			}
		}
	}
	for seeds add(it);
	rpcs := 0;
	while rpcs < MAX_RPCS {
		batch: [ALPHA]int;
		nb, seen := 0, 0;
		for *list {
			if it.failed continue;
			if claimed && !it.queried {
				owner := table_find_pointer(claimed, Key32.{it.id});
				if owner && owner.* != path { it.failed = true; continue; }
			}
			if seen >= K break;
			seen += 1;
			if !it.queried && nb < ALPHA {
				if claimed table_set(claimed, Key32.{it.id}, path);
				batch[nb] = it_index;
				nb += 1;
			}
		}
		if nb == 0 break;
		replies: [ALPHA]Message;
		got: [ALPHA]bool;
		for 0..nb - 1 {
			cand := *list[batch[it]];
			cand.queried = true;
			req: Message;
			if want_value { req.type = .Find_Value; req.kind = kind; } else req.type = .Find_Node;
			req.target = target;
			replies[it], got[it] = rpc(n, cand.c, *req);
			if !got[it] cand.failed = true;
			rpcs += 1;
		}
		for 0..nb - 1 {
			if !got[it] continue;
			m := *replies[it];
			{
				locks.guard(*n.mu);
				for 0..m.contact_count - 1 addr_learn(n, m.contacts[it], m.from.addr);
			}
			for 0..m.contact_count - 1 add(m.contacts[it]);
			if want_value && accepts_value(n, m, kind, target) {
				if kind == .Chunk {
					found.have = true;
					found.chunk = array_copy(m.chunk,, temp);
					if !exhaustive return .[];
				} else if set_of(m.record.tag) {
					// Every node holds only some of a set: what each returned is merged, and no reply ends the lookup.
					st := set_of(m.record.tag);
					merged := set_merge(st, m.record.root, ifx found.have then found.record.value else .[], m.record.value, now_ms(n));
					if merged.count {
						rec := m.record;
						rec.tag = copy_string(rec.tag,, temp);
						rec.value = merged;
						if found.have rec.seq = max(rec.seq, found.record.seq);
						found.have = true;
						found.record = rec;
					}
				} else if !found.have || m.record.seq > found.record.seq {
					found.have = true;
					found.record = m.record;
					found.record.tag = copy_string(m.record.tag,, temp);
					found.record.value = array_copy(m.record.value,, temp);
					if !exhaustive return .[];
				}
			}
		}
	}
	out: [..]Contact;
	out.allocator = temp;
	for list if !it.failed && out.count < K array_add(*out, it.c);
	return out;
}

// lookup_nodes finds the K peers nearest target.
lookup_nodes :: (n: *Node, target: [32]u8) -> []Contact {
	{
		locks.guard(*n.mu);
		n.buckets[bucket_of(n, target)].refreshed = now_ms(n);
	}
	found: Found;
	return iterative(n, target, false, .Record, closest(n, target, ALPHA), null, 0, false, *found);
}

// publish_record stores r on the K peers nearest its key (and here), returning how many peers accepted it.
publish_record :: (n: *Node, r: *Record) -> int {
	if store_record(n, r) == 1 return 0;
	key := record_key(r.root, r.tag);
	acks := 0;
	for lookup_nodes(n, key) {
		req := Message.{type = .Store, kind = .Record, record = r.*};
		m, ok := rpc(n, it, *req);
		if ok && m.status == 0 acks += 1;
	}
	return acks;
}

publish_chunk :: (n: *Node, data: []u8) -> int {
	if store_chunk(n, data) == 1 return 0;
	acks := 0;
	for lookup_nodes(n, chunk_key(data)) {
		req := Message.{type = .Store, kind = .Chunk, chunk = data};
		m, ok := rpc(n, it, *req);
		if ok && m.status == 0 acks += 1;
	}
	return acks;
}

find_chunk :: (n: *Node, hash: [32]u8) -> []u8, bool {
	f: Found;
	iterative(n, hash, true, .Chunk, closest(n, hash, ALPHA), null, 0, false, *f);
	return f.chunk, f.have;
}

Record_Result :: struct {
	found: bool;
	record: Record;    // The highest valid seq any path returned; copies in temp.
	paths: int;        // Paths that returned a valid record.
	agree: int;        // Paths whose best record has that seq.
}

// find_record looks up (root, tag) along `paths` disjoint paths, each from its own share of the nearest known
// peers and never touching a contact another path claimed (FEDERATED.md 10.5). A malicious neighbourhood on one
// path can't hide a newer record the others found. With paths == 1 it stops at the first valid record, which
// is the cheap lookup for unimportant data.
find_record :: (n: *Node, root: [32]u8, tag: string, paths := 1) -> Record_Result {
	res: Record_Result;
	key := record_key(root, tag);
	if paths <= 1 {
		f: Found;
		iterative(n, key, true, .Record, closest(n, key, ALPHA), null, 0, false, *f);
		if f.have { res.found = true; res.record = f.record; res.paths = 1; res.agree = 1; }
		return res;
	}
	seeds := closest(n, key, paths * ALPHA);
	claimed: Table(Key32, int, hash_key, key_equal);
	defer deinit(*claimed);
	for seeds table_set(*claimed, Key32.{node_id(it.root, it.nonce)}, it_index % paths);
	best: [..]Found;
	best.allocator = temp;
	for p: 0..paths - 1 {
		share: [..]Contact;
		share.allocator = temp;
		for seeds if it_index % paths == p array_add(*share, it);
		if !share continue;
		f: Found;
		iterative(n, key, true, .Record, share, *claimed, p, true, *f);
		if f.have array_add(*best, f);
	}
	for best {
		res.paths += 1;
		if !res.found || it.record.seq > res.record.seq { res.found = true; res.record = it.record; }
	}
	for best if it.record.seq == res.record.seq res.agree += 1;
	st := set_of(tag);
	if st && res.found {
		merged: []u8;
		for best merged = set_merge(st, root, merged, it.record.value, now_ms(n));
		res.record.value = merged;
	}
	return res;
}

// local_record is the record this node itself holds for (root, tag), with copies in temp, or false. A lookup asks
// other nodes only, so an app that publishes through its host node reads back through this first.
local_record :: (n: *Node, root: [32]u8, tag: string) -> Record, bool {
	locks.guard(*n.mu);
	it := table_find_pointer(*n.items, Key32.{record_key(root, tag)});
	if !it || it.kind != .Record || it.expiry <= now_ms(n) return .{}, false;
	return .{it.root, copy_string(it.tag,, temp), it.seq, it.expiry, array_copy(it.value,, temp)}, true;
}

// bootstrap pings each seed (a root and an address; the nonce is learned from its answer), then looks up its own
// ID to fill the table. It needs no DHT lookup first (FEDERATED.md 9.1). Returns the seeds that answered.
bootstrap :: (n: *Node, seeds: []Contact) -> int {
	up := 0;
	for s: seeds {
		_, ok := ping(n, s);
		if !ok continue;
		up += 1;
		// Ask each seed directly for its neighbours of our ID and ping them all. A lookup alone asks only the
		// nearest peers, and if the first contacts we met were an attacker's, it would never reach an honest seed.
		req := Message.{type = .Find_Node, target = n.id};
		m, got := rpc(n, s, *req);
		if got for 0..m.contact_count - 1 ping(n, m.contacts[it]);
	}
	if up lookup_nodes(n, n.id);
	return up;
}

// ---- Persisting peers. ----

// export_peers lists the known peers, one per line as "root_hex nonce ip:port" (IPv4 only for now), for the
// caller to keep in its own state file. import_peers reads it back as seeds; every one is still pinged and its
// proof checked, so a tampered file only costs failed pings.
export_peers :: (n: *Node) -> string {
	b: String_Builder;
	locks.guard(*n.mu);
	for *bk: n.buckets for 0..bk.count - 1 {
		c := bk.peers[it].c;
		if c.addr.family != 4 continue;
		for 0..31 print_to_builder(*b, "%", formatInt(c.root[it], base = 16, minimum_digits = 2));
		print_to_builder(*b, " % %.%.%.%:%\n", c.nonce, c.addr.ip[0], c.addr.ip[1], c.addr.ip[2], c.addr.ip[3], c.addr.port);
	}
	return builder_to_string(*b,, temp);
}

hex_val :: (c: u8) -> int {
	if c >= #char "0" && c <= #char "9" return c - #char "0";
	if c >= #char "a" && c <= #char "f" return c - #char "a" + 10;
	if c >= #char "A" && c <= #char "F" return c - #char "A" + 10;
	return -1;
}

// parse_seed reads "root_hex[ nonce] ip:port" (a line of export_peers, or a manual or invite address).
parse_seed :: (line: string) -> Contact, bool {
	c: Contact;
	parts := split(trim(line), " ",, temp);
	if parts.count < 2 || parts.count > 3 || parts[0].count != 64 return .{}, false;
	for 0..31 {
		hi, lo := hex_val(parts[0][2 * it]), hex_val(parts[0][2 * it + 1]);
		if hi < 0 || lo < 0 return .{}, false;
		c.root[it] = xx (hi * 16 + lo);
	}
	if parts.count == 3 {
		v, ok := parse_int(*parts[1], u64);
		if !ok || parts[1].count return .{}, false;
		c.nonce = xx v;
	}
	hp := split(parts[parts.count - 1], ":",, temp);
	if hp.count != 2 return .{}, false;
	oct := split(hp[0], ".",, temp);
	if oct.count != 4 return .{}, false;
	for 0..3 {
		v, ok := parse_int(*oct[it]);
		if !ok || oct[it].count != 0 || v < 0 || v > 255 return .{}, false;
		c.addr.ip[it] = xx v;
	}
	port, pok := parse_int(*hp[1]);
	if !pok || hp[1].count != 0 || port < 1 || port > 65535 return .{}, false;
	c.addr.family = 4;
	c.addr.port = xx port;
	return c, true;
}

import_peers :: (text: string) -> []Contact {
	out: [..]Contact;
	out.allocator = temp;
	for split(text, "\n",, temp) {
		if out.count >= 256 break;
		c, ok := parse_seed(it);
		if ok array_add(*out, c);
	}
	return out;
}
