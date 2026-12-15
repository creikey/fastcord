// The DHT's wire format (FEDERATED.md 9). One message per QUIC stream direction: a request, then its response.
// Every integer is little-endian. A message is
//     version (1) | type | from: Contact | body
// where a Contact is root (32) | nonce (u64) | family (4 or 6) | ip (4 or 16 bytes) | port (u16, not 0), and the body is
//     Ping, Pong:   nothing
//     Find_Node:    target (32)
//     Nodes:        count (u8, at most MAX_CONTACTS), that many Contacts
//     Find_Value:   kind (u8), key (32)
//     Value:        kind (u8), count and Contacts as in Nodes, has_value (0 or 1), then if 1 a blob
//     Store:        kind (u8), a blob
//     Stored:       status (0 stored, 1 refused, 2 stale or full)
//     Identity:     nothing
//     Identity_Reply: a chunk blob holding the node's authority update (src/authority update(log, 0)), which the
//                   QUIC transport checks against the TLS certificate (quic.jai)
// A blob is a Record (kind 0): root (32) | tag length (u8, 1 to MAX_TAG) | tag (printable ASCII) | seq (u64) |
// expiry (s64, Unix ms) | value length (u32, 1 to MAX_VALUE) | value; or a chunk (kind 1): length (u32, 1 to
// MAX_VALUE) | bytes. The parser accepts exactly what encode writes, so parse then encode returns the input.

WIRE_VERSION :: 1;
K :: 8;                // Bucket size and replication.
ALPHA :: 3;            // Queries in flight per round.
MAX_CONTACTS :: 16;
MAX_TAG :: 32;
MAX_VALUE :: 64 * 1024;

Kind :: enum u8 { Record :: 0; Chunk :: 1; }
Type :: enum u8 { Ping :: 1; Find_Node :: 2; Find_Value :: 3; Store :: 4; Identity :: 5; Pong :: 0x81; Nodes :: 0x82; Value :: 0x83; Stored :: 0x84; Identity_Reply :: 0x85; }

Addr :: struct {
	family: u8; // 4 or 6; 0 is no address.
	ip: [16]u8;
	port: u16;
}

// A Contact is what a peer claims about itself. Its node ID is node_id(root, nonce), and it only counts once
// pow_ok. The transport must have authenticated that the peer at addr holds root (the TLS certificate the
// root's authority checkpoint names, FEDERATED.md 16.6): nothing in a message proves it.
Contact :: struct {
	root: [32]u8;
	nonce: u64;
	addr: Addr;
}

// A Record is a value some root published under a domain-separated tag. What makes it valid is the verifier
// registered for its tag (verify_record), never the node that returned it.
Record :: struct {
	root: [32]u8;
	tag: string;
	seq: u64;
	expiry: s64;
	value: []u8;
}

Message :: struct {
	type: Type;
	from: Contact;
	target: [32]u8; // Find_Node's target, Find_Value's key.
	kind: Kind;
	contacts: [MAX_CONTACTS]Contact;
	contact_count: int;
	has_value: bool;
	record: Record;
	chunk: []u8;
	status: u8;
}

Reader :: struct {
	data: []u8;
	pos: int;
	bad: bool;
}

take :: (r: *Reader, n: int) -> []u8 {
	if r.bad || n < 0 || n > r.data.count - r.pos { r.bad = true; return .[]; }
	s := array_view(r.data, r.pos, n);
	r.pos += n;
	return s;
}
get_u8 :: (r: *Reader) -> u8 { s := take(r, 1); return ifx s.count then s[0] else 0; }
get_u16 :: (r: *Reader) -> u16 { s := take(r, 2); return ifx s.count then cast(u16) s[0] | ((cast(u16) s[1]) << 8) else 0; }
get_u32 :: (r: *Reader) -> u32 { s := take(r, 4); v: u32; for i: 0..s.count - 1 v |= (cast(u32) s[i]) << cast(u32) (8 * i); return v; }
get_u64 :: (r: *Reader) -> u64 { s := take(r, 8); v: u64; for i: 0..s.count - 1 v |= (cast(u64) s[i]) << cast(u64) (8 * i); return v; }
get_32 :: (r: *Reader) -> [32]u8 { out: [32]u8; s := take(r, 32); if s.count memcpy(out.data, s.data, 32); return out; }

put_u8 :: (out: *[..]u8, v: u8) { array_add(out, v); }
put_u16 :: (out: *[..]u8, v: u16) { array_add(out, xx (v & 0xFF)); array_add(out, xx (v >> 8)); }
put_u32 :: (out: *[..]u8, v: u32) { for i: 0..3 array_add(out, xx ((v >> cast(u32) (8 * i)) & 0xFF)); }
put_u64 :: (out: *[..]u8, v: u64) { for i: 0..7 array_add(out, xx ((v >> cast(u64) (8 * i)) & 0xFF)); }
put_bytes :: (out: *[..]u8, b: []u8) { array_add(out, ..b); }

get_contact :: (r: *Reader) -> Contact {
	c: Contact;
	c.root = get_32(r);
	c.nonce = get_u64(r);
	c.addr.family = get_u8(r);
	if c.addr.family != 4 && c.addr.family != 6 { r.bad = true; return .{}; }
	ip := take(r, ifx c.addr.family == 4 then 4 else 16);
	if ip.count memcpy(c.addr.ip.data, ip.data, ip.count);
	c.addr.port = get_u16(r);
	if c.addr.port == 0 r.bad = true;
	if r.bad return .{};
	return c;
}

put_contact :: (out: *[..]u8, c: Contact) {
	put_bytes(out, c.root);
	put_u64(out, c.nonce);
	put_u8(out, c.addr.family);
	put_bytes(out, array_view(c.addr.ip, 0, ifx c.addr.family == 4 then 4 else 16));
	put_u16(out, c.addr.port);
}

tag_ok :: (tag: string) -> bool {
	if tag.count < 1 || tag.count > MAX_TAG return false;
	for 0..tag.count - 1 if tag[it] < 0x21 || tag[it] > 0x7E return false;
	return true;
}

get_contacts :: (r: *Reader, m: *Message) {
	n := cast(int) get_u8(r);
	if n > MAX_CONTACTS { r.bad = true; return; }
	for 0..n - 1 m.contacts[it] = get_contact(r);
	m.contact_count = n;
}

put_contacts :: (out: *[..]u8, m: *Message) {
	put_u8(out, xx m.contact_count);
	for 0..m.contact_count - 1 put_contact(out, m.contacts[it]);
}

// parse reads one message. Its slices and strings point into data.
parse :: (data: []u8) -> Message, bool {
	m: Message;
	r := Reader.{data = data};
	if get_u8(*r) != WIRE_VERSION return .{}, false;
	t := get_u8(*r);
	if t != xx Type.Ping && t != xx Type.Find_Node && t != xx Type.Find_Value && t != xx Type.Store && t != xx Type.Identity && t != xx Type.Pong && t != xx Type.Nodes && t != xx Type.Value && t != xx Type.Stored && t != xx Type.Identity_Reply return .{}, false;
	m.type = xx t;
	m.from = get_contact(*r);
	if r.bad return .{}, false;
	get_kind :: (r: *Reader) -> Kind #expand {
		k := get_u8(r);
		if k > 1 r.bad = true;
		return xx k;
	}
	get_blob :: (r: *Reader, m: *Message) #expand {
		if m.kind == .Record {
			m.record.root = get_32(r);
			n := cast(int) get_u8(r);
			tag := take(r, n);
			m.record.tag = .{tag.count, tag.data};
			if !tag_ok(m.record.tag) r.bad = true;
			m.record.seq = get_u64(r);
			m.record.expiry = cast(s64) get_u64(r);
			len := cast(int) get_u32(r);
			if len < 1 || len > MAX_VALUE r.bad = true;
			else m.record.value = take(r, len);
		} else {
			len := cast(int) get_u32(r);
			if len < 1 || len > MAX_VALUE r.bad = true;
			else m.chunk = take(r, len);
		}
	}
	if m.type == {
		case .Ping; #through;
		case .Identity; #through;
		case .Pong;
		case .Identity_Reply; m.kind = .Chunk; get_blob(*r, *m);
		case .Find_Node; m.target = get_32(*r);
		case .Nodes; get_contacts(*r, *m);
		case .Find_Value; m.kind = get_kind(*r); m.target = get_32(*r);
		case .Value;
			m.kind = get_kind(*r);
			get_contacts(*r, *m);
			h := get_u8(*r);
			if h > 1 r.bad = true;
			m.has_value = h == 1;
			if m.has_value && !r.bad get_blob(*r, *m);
		case .Store; m.kind = get_kind(*r); get_blob(*r, *m);
		case .Stored; m.status = get_u8(*r); if m.status > 2 r.bad = true;
	}
	if r.bad || r.pos != data.count return .{}, false;
	return m, true;
}

// encode writes m as parse reads it, in temp. A message that parse would refuse (a long tag, an oversize
// value) is the caller's bug: it asserts.
encode :: (m: *Message) -> []u8 {
	out: [..]u8;
	out.allocator = temp;
	put_u8(*out, WIRE_VERSION);
	put_u8(*out, xx m.type);
	put_contact(*out, m.from);
	put_blob :: (out: *[..]u8, m: *Message) #expand {
		if m.kind == .Record {
			assert(tag_ok(m.record.tag) && m.record.value.count >= 1 && m.record.value.count <= MAX_VALUE, "dht: an oversize or malformed record");
			put_bytes(out, m.record.root);
			put_u8(out, xx m.record.tag.count);
			put_bytes(out, .{m.record.tag.count, m.record.tag.data});
			put_u64(out, xx m.record.seq);
			put_u64(out, xx m.record.expiry);
			put_u32(out, xx m.record.value.count);
			put_bytes(out, m.record.value);
		} else {
			assert(m.chunk.count >= 1 && m.chunk.count <= MAX_VALUE, "dht: an oversize or empty chunk");
			put_u32(out, xx m.chunk.count);
			put_bytes(out, m.chunk);
		}
	}
	if m.type == {
		case .Ping; #through;
		case .Identity; #through;
		case .Pong;
		case .Identity_Reply; m.kind = .Chunk; put_blob(*out, m);
		case .Find_Node; put_bytes(*out, m.target);
		case .Nodes; put_contacts(*out, m);
		case .Find_Value; put_u8(*out, xx m.kind); put_bytes(*out, m.target);
		case .Value;
			put_u8(*out, xx m.kind);
			put_contacts(*out, m);
			put_u8(*out, ifx m.has_value then cast(u8) 1 else 0);
			if m.has_value put_blob(*out, m);
		case .Store; put_u8(*out, xx m.kind); put_blob(*out, m);
		case .Stored; put_u8(*out, m.status);
	}
	return out;
}
