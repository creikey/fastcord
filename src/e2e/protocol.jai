// The wire protocol: binary packets, PQXDH and the Double Ratchet, as pure procedures on values. Nothing
// here touches the database; module.jai stores what these return.
//
// A carrier moves packets like UDP with an attacker on the path: they can be lost, reordered,
// duplicated, replayed or forged. Every packet is authenticated, and a state is only replaced by the
// copy that successfully decrypted, so a bad packet never changes anything. How a packet travels (text
// in a message, bytes on a socket) is the carrier's business; the core sees only bytes.
//
// Byte 0 of a packet is VERSION, byte 1 the Kind:
//     Hello: root[32] ik[32] proof[64] spk[32] pqpk[1184] sk[32] sk_proof[64] signature[7856]
//     Init:  hello_id[32] root[32] ik[32] proof[64] ek[32] pqct[1088] header[40] ciphertext tag[16]
//     Msg:   session[16] header[40] ciphertext tag[16]
//     Group: key[16] n[u32 LE] ciphertext tag[16] signature[64]
//     Bottle: ciphertext tag[16]
// header = dh[32] pn[u32 LE] n[u32 LE]. ik is the identity's Exchange key, proven to its root by proof.
// hello_id is BLAKE3 of the whole Hello packet; a session's ID is BLAKE3 of the Init up to its header.
// sk is the identity's SLH-DSA Signing key, proven to the same root, and signature is SLH-DSA over the
// Hello before it under HELLO_CONTEXT (E2E 5): the prekeys are the identity's own, so the carrier can't
// swap them to read the first message.
// A Bottle is a message sealed under a key used once (seal_bottle), posted where anyone may see it. The key
// goes to each reader as a Bottle_Key message of their pairwise session, naming the Bottle by its digest,
// so only they open it, and only as from whoever gave them the key.

VERSION :: 4;
VERSION2 :: 5; // Suite v2's handshake packets (Hello and Init only; handshake2.jai). Msg, Group and Bottle stay version 4 under either suite.
VERSION3 :: 6; // The Triple Ratchet (triple.jai): a suite v2 Init and every Msg of the session it makes. Hello, Group and Bottle never use it.
MAX_PACKET :: 16384; // The most any carrier may set as its largest packet.
MAX_HANDSHAKE :: 65536; // The most a suite v2 Hello or Init may take: they always travel as attachments.

// Group is a message of a chain signed with Ed25519 (made before LMS, verified forever); Group_Lms is one signed with
// LMS (FEDERATED.md 16.5).
Kind :: enum u8 { Hello :: 1; Init :: 2; Msg :: 3; Group :: 4; Bottle :: 5; Group_Lms :: 6; }

// The first plaintext byte says what a ratchet message holds. Text is the text alone; every later kind
// has a Body (encode_body): a message with a reply or files is a Post, and Edit, Delete, React and Unreact
// name their target, the delivery they change.
Content :: enum u8 { Text :: 0; Accept :: 1; Post :: 2; Edit :: 3; Delete :: 4; React :: 5; Unreact :: 6; Sender_Key :: 7; Bottle_Key :: 8; Sender_Key_Signed :: 9; Sender_Key_Lms :: 10; Chain_Request :: 11; }
SILENT :: cast(u8) 0x80; // Set on the Content byte: sent with @silent, so no sound or notification on any carrier.
FORWARDED :: cast(u8) 0x40; // Set on a Post's Content byte: a forward, whose Body holds the original's author and time after its stickers.
FLAGS :: SILENT | FORWARDED;

HEADER_BYTES :: 40;
TAG_BYTES :: 16;
HELLO_SIGNED_BYTES :: 2 + 32 + 32 + 64 + 32 + crypto.MLKEM768_PUBLIC_BYTES + 32 + 64;
HELLO_BYTES :: HELLO_SIGNED_BYTES + crypto.SLHDSA_SIGNATURE_BYTES;
HELLO_CONTEXT :: "fastcord 2026-10-29 e2e signed prekeys v1";
INIT_PREFIX_BYTES :: 2 + 32 + 32 + 32 + 64 + 32 + crypto.MLKEM768_CIPHERTEXT_BYTES;
MSG_PREFIX_BYTES :: 2 + 16;
GROUP_PREFIX_BYTES :: 2 + 16 + 4;
GROUP_OVERHEAD :: GROUP_PREFIX_BYTES + TAG_BYTES + 64;
SENDER_KEY_BYTES :: 16 + 4 + 32 + 32; // A Sender_Key body: key ID, its next n, chain key, Ed25519 public key.
SENDER_KEY_SIGNED_BYTES :: SENDER_KEY_BYTES + crypto.BLINCS_SIGNATURE_BYTES; // A Sender_Key_Signed body: a Sender_Key's, then the sender's BLINCS signature of the chain (group_chain_message).
SENDER_CHAIN_CONTEXT :: "fastcord 2026-12-16 e2e sender chain v2";
// LMS chains (16.5). A Sender_Key_Lms body: the chain's ID, its next n, chain key, the scheme byte, the LMS public key, the
// chain's expiry (unix seconds, u64 LE) and the sender's BLINCS signature of the record (lms_chain_message).
SCHEME_ED25519 :: 1; // Chains of Sender_Key and Sender_Key_Signed; never made for a group whose members all have suite 2 sessions.
SCHEME_LMS :: 2;
SENDER_KEY_LMS_HEAD :: 16 + 4 + 32 + 1 + crypto.LMS_PUBLIC_BYTES + 8;
SENDER_KEY_LMS_BYTES :: SENDER_KEY_LMS_HEAD + crypto.BLINCS_SIGNATURE_BYTES;
GROUP_LMS_OVERHEAD :: GROUP_PREFIX_BYTES + TAG_BYTES + crypto.LMS_SIGNATURE_BYTES;
LMS_CHAIN_CONTEXT :: "fastcord 2026-12-16 e2e sender chain v3 lms";
LMS_MESSAGE_CONTEXT :: "fastcord 2026-12-16 e2e group message lms v1";
LMS_CHAIN_SECONDS :: 24 * 60 * 60; // A chain's life: the expiry its record signs.
LMS_ROTATE_MARGIN :: 5 * 60; // A sender starts a new chain this long before the expiry.
LMS_EXPIRY_SLACK :: 60 * 60; // A receiver takes a message stamped this long after the expiry, for clock skew and delay.
LMS_PREBUILD_AGE :: 20 * 60 * 60; // The next tree is built from this age of a chain, or from LMS_PREBUILD_USED signatures.
LMS_PREBUILD_USED :: 768;
LMS_REQUEST_MIN_AGE :: 60; // A Chain_Request ends only chains older than this many seconds.
BOTTLE_KEY_BYTES :: 32 + 32; // A Bottle_Key body: the Bottle's BLAKE3 digest, then its key.
BOTTLE_OVERHEAD :: 2 + TAG_BYTES;
BOTTLE_CONTEXT :: "fastcord 2026-10-30 e2e bottle v1";

// max_text is the longest text one Msg holds on a carrier whose largest packet is limit: the rest is the
// prefix, header and tag, the Content byte and the padding's 0x80.
// A Triple Ratchet message also carries an SPQR header and chunk (PQ_HEAD_CHUNK); max_text assumes one, as the app doesn't know
// the session's version, and max_text(limit, false) is the longest for a session without it.
max_text :: (limit: int, triple := true) -> int { return limit - MSG_PREFIX_BYTES - HEADER_BYTES - TAG_BYTES - 2 - (ifx triple then PQ_HEAD_CHUNK else 0); }
max_bottle_text :: (limit: int) -> int { return limit - BOTTLE_OVERHEAD - 2; }

// A Body, after the Content byte: target and reply (u8 length, then the carrier's delivery ID), a u8 count
// of files, each key[32] digest[32] size[u32 LE] width[u16 LE] height[u16 LE] flags[u8] name (u8 length)
// mime (u8 length) description (u16 LE length), a u8 count of stickers (u8 length each), on a FORWARDED Post
// the original's author and time (u8 length each), then the text to the end.
Body :: struct {
	content: Content;
	silent: bool;
	target: string; // Edit, Delete, React, Unreact: the delivery they change.
	reply: string;  // The delivery this one answers.
	files: []File;
	text: string;   // React and Unreact: the emoji.
	stickers: []string; // Opaque, as the carrier names them.
	forwarded: bool;    // Post only: a forward of forward_author's message sent at forward_at, both opaque.
	forward_author: string;
	forward_at: string;
}

// A File is sent as its own ciphertext (seal_file), uploaded wherever the carrier keeps files, in the order
// of the Body's files; only the message holds its key, its BLAKE3 digest and what it really is.
File :: struct {
	key: [32]u8;
	digest: [32]u8; // Of the ciphertext.
	size: s64;      // Of the plaintext.
	width, height: int;
	spoiler: bool;
	name, mime, description: string;
}

MAX_FILES :: 10;
MAX_FILE :: 500 << 20; // The most any carrier takes in one file today (Discord with Nitro).
MAX_TARGET :: 64;
MAX_REACTION :: 128;
MAX_STICKERS :: 3;
FILE_BLOCK :: 4096; // A file is padded with zeros to a multiple of this before sealing, as text is to PAD_BLOCK.
FILE_CONTEXT :: "fastcord 2026-10-29 e2e file v1";

encode_body :: (b: Body) -> []u8 {
	out: [..]u8;
	out.allocator = temp;
	forwarded := b.forwarded && b.content == .Post;
	array_add(*out, (cast(u8) b.content) | (ifx b.silent then SILENT else 0) | (ifx forwarded then FORWARDED else 0));
	if b.content == .Text || b.content == .Sender_Key || b.content == .Bottle_Key || b.content == .Sender_Key_Signed || b.content == .Sender_Key_Lms { array_add(*out, ..cast([]u8) b.text); return out; }
	if b.content == .Accept || b.content == .Chain_Request return out;
	add_str :: (out: *[..]u8, s: string, wide := false) {
		array_add(out, xx (s.count & 0xFF));
		if wide array_add(out, xx (s.count >> 8));
		array_add(out, ..cast([]u8) s);
	}
	add_str(*out, b.target);
	add_str(*out, b.reply);
	array_add(*out, xx b.files.count);
	for f: b.files {
		array_add(*out, ..f.key); array_add(*out, ..f.digest);
		for 0..3 array_add(*out, xx ((f.size >> (8 * it)) & 0xFF));
		for v: int.[f.width, f.height] { array_add(*out, xx (v & 0xFF)); array_add(*out, xx ((v >> 8) & 0xFF)); }
		array_add(*out, xx f.spoiler);
		add_str(*out, f.name); add_str(*out, f.mime); add_str(*out, f.description, wide = true);
	}
	array_add(*out, xx b.stickers.count);
	for b.stickers add_str(*out, it);
	if forwarded { add_str(*out, b.forward_author); add_str(*out, b.forward_at); }
	array_add(*out, ..cast([]u8) b.text);
	return out;
}

// parse_body reads a Content byte and its Body, checking every length and field before using it. The
// strings point into pt; files are in temp.
parse_body :: (pt: []u8) -> Body, bool {
	b: Body;
	if pt.count < 1 || (pt[0] & ~FLAGS) > xx Content.Chain_Request return b, false;
	b.content, b.silent, b.forwarded = xx (pt[0] & ~FLAGS), (pt[0] & SILENT) != 0, (pt[0] & FORWARDED) != 0;
	if b.forwarded && b.content != .Post return b, false;
	r := array_view(pt, 1, pt.count - 1);
	if b.content == .Text { b.text = xx r; return b, valid_utf8(b.text); }
	if b.content == .Sender_Key { b.text = xx r; return b, r.count == SENDER_KEY_BYTES; } // binary, never shown
	if b.content == .Bottle_Key { b.text = xx r; return b, r.count == BOTTLE_KEY_BYTES; }
	if b.content == .Sender_Key_Signed { b.text = xx r; return b, r.count == SENDER_KEY_SIGNED_BYTES; }
	if b.content == .Sender_Key_Lms { b.text = xx r; return b, r.count == SENDER_KEY_LMS_BYTES; }
	if b.content == .Accept || b.content == .Chain_Request return b, r.count == 0;
	ok := true;
	bytes :: (n: int) -> []u8 #expand {
		if n > `r.count { `ok = false; return .[]; }
		v := array_view(`r, 0, n);
		`r.data += n; `r.count -= n;
		return v;
	}
	num :: (n: int) -> int #expand { v := 0; for < bytes(n) v = (v << 8) | it; return v; }
	str :: (wide := false) -> string #expand { return xx bytes(num(ifx wide then 2 else 1)); }
	b.target = str();
	b.reply = str();
	n := num(1);
	if n > MAX_FILES return b, false;
	files := NewArray(n, File,, temp);
	for * files {
		memcpy(it.key.data, bytes(32).data, ifx ok then 32 else 0);
		memcpy(it.digest.data, bytes(32).data, ifx ok then 32 else 0);
		it.size = num(4);
		it.width = num(2);
		it.height = num(2);
		it.spoiler = num(1) == 1;
		it.name = str();
		it.mime = str();
		it.description = str(wide = true);
		ok &&= it.size <= MAX_FILE && it.name.count && valid_utf8(it.name) && valid_utf8(it.description) && printable(it.mime)
			&& find_index_of_any_from_left(it.name, "/\\\x00") < 0;
		if !ok break;
	}
	b.files = files;
	n = num(1);
	if n > MAX_STICKERS return b, false;
	stickers := NewArray(n, string,, temp);
	for * stickers { it.* = str(); ok &&= it.count && valid_utf8(it.*); }
	b.stickers = stickers;
	if b.forwarded {
		b.forward_author = str();
		b.forward_at = str();
		ok &&= b.forward_author.count && b.forward_author.count <= MAX_TARGET && printable(b.forward_author)
			&& b.forward_at.count <= MAX_TARGET && printable(b.forward_at);
	}
	b.text = xx r;
	if !ok || b.target.count > MAX_TARGET || b.reply.count > MAX_TARGET || !valid_utf8(b.text) return b, false;
	some := b.text.count || files.count || stickers.count;
	if b.content == {
		case .Post;    return b, !b.target.count && some;
		case .Edit;    return b, b.target.count && some;
		case .Delete;  return b, b.target.count && !b.reply.count && !files.count && !stickers.count && !b.text.count;
		case;          return b, b.target.count && !b.reply.count && !files.count && !stickers.count && b.text.count && b.text.count <= MAX_REACTION;
	}
}

// A ratchet plaintext is a Content byte and its body, then ISO/IEC 7816-4 padding (0x80, then zeros) up
// to a multiple of PAD_BLOCK, as Signal pads: the carrier sees a message's length to the block, not the
// byte. limit caps the plaintext, so a message near the carrier's largest packet pads only up to what fits.
PAD_BLOCK :: 160;

pad :: (body: []u8, limit: int) -> []u8 {
	n := min(limit, (body.count + 1 + PAD_BLOCK - 1) / PAD_BLOCK * PAD_BLOCK);
	assert(body.count + 1 <= n);
	pt := NewArray(n, u8,, temp);
	memcpy(pt.data, body.data, body.count);
	pt[body.count] = 0x80;
	return pt;
}

// unpad returns the Content byte and body, or false when the padding is malformed.
unpad :: (pt: []u8) -> []u8, bool {
	n := pt.count;
	while n > 0 && pt[n - 1] == 0 n -= 1;
	if n < 2 || pt[n - 1] != 0x80 return .[], false;
	return array_view(pt, 0, n - 1), true;
}

// sealed_size is a file's ciphertext size: padded to the block, then the tag.
sealed_size :: (size: s64) -> s64 { return (size + FILE_BLOCK - 1) / FILE_BLOCK * FILE_BLOCK + TAG_BYTES; }

// seal_file encrypts data under a new key with ChaCha20-Poly1305 (the key is used once, so the nonce is
// zero) and fills f's key, digest and size. The ciphertext is on the heap.
seal_file :: (data: []u8, f: *File) -> []u8 {
	n := sealed_size(data.count);
	out := NewArray(n, u8);
	memcpy(out.data, data.data, data.count);
	crypto.random_bytes(f.key);
	f.size = data.count;
	pt := array_view(out, 0, n - TAG_BYTES);
	ok := file_aead(true, f.key, pt, pt, array_view(out, n - TAG_BYTES, TAG_BYTES));
	assert(ok);
	f.digest = crypto.blake3(out);
	return out;
}

// open_file checks a downloaded ciphertext's size and digest, then decrypts it; the plaintext is on the
// heap, f.size bytes in a buffer of the padded size.
open_file :: (f: File, ct: []u8) -> []u8, bool {
	if f.size > MAX_FILE || ct.count != sealed_size(f.size) || !same(crypto.blake3(ct), f.digest) return .[], false;
	out := NewArray(ct.count - TAG_BYTES, u8, false);
	if !file_aead(false, f.key, array_view(ct, 0, out.count), out, array_view(ct, out.count, TAG_BYTES)) { array_free(out); return .[], false; }
	out.count = f.size;
	return out, true;
}

// seal_bottle encrypts a padded plaintext as a Bottle under a new key, used once (so the nonce is zero),
// and returns the key.
seal_bottle :: (pt: []u8, out: *Packet) -> [32]u8 {
	key: [32]u8;
	assert(BOTTLE_OVERHEAD + pt.count <= out.limit);
	crypto.random_bytes(key);
	out.count = 0;
	put(out, .[VERSION, xx Kind.Bottle]);
	ok := bottle_aead(true, key, pt, array_view(out.data, 2, pt.count), array_view(out.data, 2 + pt.count, TAG_BYTES));
	assert(ok);
	out.count += pt.count + TAG_BYTES;
	return key;
}

// open_bottle decrypts a Bottle with its key into pt, sized p.count - BOTTLE_OVERHEAD.
open_bottle :: (key: [32]u8, p: []u8, pt: []u8) -> bool {
	if p.count < BOTTLE_OVERHEAD + 1 || p[0] != VERSION || p[1] != xx Kind.Bottle || pt.count != p.count - BOTTLE_OVERHEAD return false;
	return bottle_aead(false, key, array_view(p, 2, pt.count), pt, array_view(p, p.count - TAG_BYTES, TAG_BYTES));
}

// Double Ratchet, Signal spec section 3.5: the most message keys one message may skip over.
MAX_SKIP :: 1000;

Identity :: struct {
	root: [32]u8;
	has_v1: bool; // The suite v1 keys below are ours: false for an identity made after suite v2, which has only v2.
	ik_priv: [32]u8;
	ik_pub: [32]u8;
	proof: [2][32]u8;
	sk_priv: [crypto.SLHDSA_PRIVATE_BYTES]u8; // Signs our Hellos' prekeys.
	sk_pub: [32]u8;
	sk_proof: [2][32]u8;
	v2: Identity2;
	lms: Lms_Home; // Where this installation keeps its group chains' LMS state (lms_home_open); without it a group chain can't be made.
}

// Identity2 is the suite v2 half (FEDERATED.md 16.2): the BLINCS signing key, its cached tree and its
// certificate. cache and cert belong to the caller (a suite2.Keys2) and outlive every request that holds them.
Identity2 :: struct {
	present: bool;
	sign_priv: [crypto.BLINCS_PRIVATE_BYTES]u8;
	sign_pub: [crypto.BLINCS_PUBLIC_BYTES]u8;
	cache: []u8;
	cert: []u8;
}

// identity_of is a suite v1 identity, with its suite v2 keys when k2 is given and ready (suite2.identity_open
// has filled its cache) for the same root. A Keypair rotated in Settings > Keys (k.rotated) no longer makes its
// root, so the Merkle proofs a suite 1 Hello carries can't hold: it has no usable suite 1 half (has_v1 false),
// and sends suite 2 Hellos once its k2 is ready.
// needs_handshake: a session of suite `suite` can't carry our next message, because we have lost our suite 1 half
// (a rotation in Settings moved us to suite 2) and the session was made with it. Reading it is unaffected.
needs_handshake :: (me: Identity, suite: s64) -> bool { return suite == 1 && me.v2.present && !me.has_v1; }

identity_of :: (k: keys.Keypair, k2: *suite2.Keys2 = null) -> Identity {
	id := Identity.{root = k.root, has_v1 = !k.rotated, ik_priv = k.exchange, ik_pub = k.exchange_pub, proof = keys.proof(k, .Exchange),
		sk_priv = k.signing, sk_pub = k.signing_pub, sk_proof = keys.proof(k, .Signing)};
	if k2 && same(k2.root, k.root) id.v2 = identity2_of(k2);
	return id;
}

// identity_v2_of is an identity with suite v2 keys alone.
identity_v2_of :: (k2: *suite2.Keys2) -> Identity {
	return .{root = k2.root, v2 = identity2_of(k2)};
}

identity2_of :: (k2: *suite2.Keys2) -> Identity2 {
	v2: Identity2;
	if k2.cache.count != crypto.BLINCS_CACHE_BYTES || !k2.cert.count return v2;
	return .{true, k2.signing, k2.signing_pub, k2.cache, k2.cert};
}

// A Conversation is where packets travel, as its carrier names it: the carrier (no NUL byte), the
// conversation's ID and both parties' IDs, all opaque bytes, and the carrier's largest packet.
Conversation :: struct {
	carrier: string;
	id: string;
	me, peer: string;
	limit: int;
}

// binding hashes a conversation and its two parties, Alice being the one who accepted and Bob the one
// who sent the Hello, into a session's AD and PQXDH info. Without it a carrier could move a Hello from
// one conversation into another, shown as from someone else, and then move the answer back (an unknown
// key-share). Each field is length-prefixed, so no two conversations hash alike.
BINDING_CONTEXT :: "fastcord 2026-10-29 e2e conversation binding v1";

binding :: (c: Conversation, alice: string, bob: string) -> [32]u8 {
	b: String_Builder;
	b.allocator = temp;
	for string.[c.carrier, c.id, alice, bob] {
		n := cast(u32) it.count;
		append(*b, cast(*u8) *n, 4);
		append(*b, it);
	}
	return crypto.blake3_derive(BINDING_CONTEXT, xx builder_to_string(*b,, temp));
}

AD_BYTES :: 128 + 32;

Prekeys :: struct {
	spk_priv: [32]u8;
	pq_seed: [64]u8;
}

Packet :: struct {
	data: [MAX_HANDSHAKE]u8;
	count: int;
	limit := MAX_PACKET; // The carrier's largest packet: building past it fails.
}

bytes :: (p: *Packet) -> []u8 { return .{p.count, p.data.data}; }

Hello :: struct {
	id: [32]u8;
	root: [32]u8;
	ik: [32]u8;
	spk: [32]u8;
	pqpk: []u8; // Points into the packet.
}

Init :: struct {
	hello_id: [32]u8;
	root: [32]u8;
	ik: [32]u8;
	ek: [32]u8;
	pqct: []u8;
	session: [16]u8;
	message: []u8; // header, ciphertext and tag
}

Ratchet :: struct {
	dhs_priv: [32]u8;
	dhs_pub: [32]u8;
	dhr: [32]u8;
	rk: [32]u8;
	cks: [32]u8;
	ckr: [32]u8;
	ns, nr, pn: u32;
	has_dhr, has_cks, has_ckr: bool;
}

// A Session is plain bytes: module.jai stores it as a blob and rejects one of another size.
Session :: struct {
	id: [16]u8;
	ad: [AD_BYTES]u8; // root_a ik_a root_b ik_b, then the binding (PQXDH section 3.3's AD, plus roots and the conversation).
	ratchet: Ratchet;
}

Skipped :: struct {
	dh: [32]u8;
	n: u32;
	mk: [32]u8;
}

Header :: struct {
	dh: [32]u8;
	pn, n: u32;
}

// ---- Hello ----

// make_hello fails when a Hello doesn't fit the carrier. Signing takes hundreds of milliseconds: it runs
// on the database thread.
make_hello :: (me: Identity, out: *Packet) -> Prekeys, bool {
	pre: Prekeys;
	if HELLO_BYTES > out.limit return pre, false;
	spk_pub: [32]u8;
	pq_pub: [crypto.MLKEM768_PUBLIC_BYTES]u8;
	pre.spk_priv, spk_pub = crypto.x25519_generate();
	pre.pq_seed, pq_pub = crypto.mlkem768_generate();
	out.count = 0;
	put(out, .[VERSION, xx Kind.Hello]);
	put(out, me.root); put(out, me.ik_pub); put(out, me.proof[0]); put(out, me.proof[1]);
	put(out, spk_pub); put(out, pq_pub);
	put(out, me.sk_pub); put(out, me.sk_proof[0]); put(out, me.sk_proof[1]);
	sig := crypto.slhdsa_sign(me.sk_priv, HELLO_CONTEXT, bytes(out),, temp);
	put(out, sig);
	assert(out.count == HELLO_BYTES);
	return pre, true;
}

parse_hello :: (p: []u8) -> Hello, bool {
	h: Hello;
	if p.count != HELLO_BYTES || p[0] != VERSION || p[1] != xx Kind.Hello return h, false;
	h.id = crypto.blake3(p);
	r := array_view(p, 2, p.count - 2);
	proof: [2][32]u8;
	take(*r, *h.root); take(*r, *h.ik); take(*r, *proof[0]); take(*r, *proof[1]); take(*r, *h.spk);
	h.pqpk = array_view(r, 0, crypto.MLKEM768_PUBLIC_BYTES);
	r = array_view(r, crypto.MLKEM768_PUBLIC_BYTES, r.count - crypto.MLKEM768_PUBLIC_BYTES);
	sk: [32]u8;
	sk_proof: [2][32]u8;
	take(*r, *sk); take(*r, *sk_proof[0]); take(*r, *sk_proof[1]);
	return h, keys.verify_proof(h.root, .Exchange, h.ik, proof) && keys.verify_proof(h.root, .Signing, sk, sk_proof)
		&& crypto.slhdsa_verify(sk, HELLO_CONTEXT, array_view(p, 0, HELLO_SIGNED_BYTES), r);
}

// A safety number is 60 digits, 30 per identity root, the lower root's first so both people see the same.
// Each half is six 5-byte big-endian chunks of a hash of the root, each mod 100000, as Signal's numeric
// fingerprint makes them. A forged root matching all 30 digits costs about 2^100 tries.
SAFETY_CONTEXT :: "fastcord 2026-10-29 safety number v1";

safety_number :: (a: [32]u8, b: [32]u8) -> [60]u8 {
	roots: [2][32]u8;
	roots[0], roots[1] = a, b;
	if memcmp(a.data, b.data, 32) > 0 roots[0], roots[1] = b, a;
	out: [60]u8;
	for root, half: roots {
		h := crypto.blake3_derive(SAFETY_CONTEXT, root);
		for c: 0..5 {
			v: u64;
			for 0..4 v = (v << 8) | h[c * 5 + it];
			v %= 100000;
			for < 0..4 { out[half * 30 + c * 5 + it] = #char "0" + cast(u8) (v % 10); v /= 10; }
		}
	}
	return out;
}

// ---- PQXDH (Signal's PQXDH spec, revision 3) ----

// accept runs PQXDH as Alice (section 3.3) against a peer's Hello and writes the Init packet carrying
// the first ratchet message.
accept :: (me: Identity, hello: Hello, bind: [32]u8, first: []u8, out: *Packet) -> Session, bool {
	s: Session;
	if same(hello.root, me.root) return s, false; // Our own Hello reflected back.
	if INIT_PREFIX_BYTES + HEADER_BYTES + first.count + TAG_BYTES > out.limit return s, false;
	ek_priv, ek_pub := crypto.x25519_generate();
	defer crypto.zero(*ek_priv);
	dh1, ok1 := crypto.x25519(me.ik_priv, hello.spk);
	dh2, ok2 := crypto.x25519(ek_priv, hello.ik);
	dh3, ok3 := crypto.x25519(ek_priv, hello.spk);
	ct, ss, ok4 := crypto.mlkem768_encap(hello.pqpk);
	if !(ok1 && ok2 && ok3 && ok4) return s, false;
	sk := pqxdh_kdf(dh1, dh2, dh3, ss, bind);
	defer crypto.zero(*sk);

	out.count = 0;
	put(out, .[VERSION, xx Kind.Init]);
	put(out, hello.id); put(out, me.root); put(out, me.ik_pub); put(out, me.proof[0]); put(out, me.proof[1]);
	put(out, ek_pub); put(out, ct);
	assert(out.count == INIT_PREFIX_BYTES);
	s.id = session_id(bytes(out));
	set_ad(*s, me.root, me.ik_pub, hello.root, hello.ik, bind);

	// Double Ratchet section 3.3, RatchetInitAlice: Bob's first ratchet key is his signed prekey.
	r := *s.ratchet;
	r.dhs_priv, r.dhs_pub = crypto.x25519_generate();
	r.dhr, r.has_dhr = hello.spk, true;
	dh, ok := crypto.x25519(r.dhs_priv, r.dhr);
	if !ok return s, false;
	r.rk, r.cks = kdf_rk(sk, dh);
	r.has_cks = true;
	if !encrypt(*s, first, out) return s, false;
	return s, true;
}

parse_init :: (p: []u8) -> Init, bool {
	i: Init;
	if p.count < INIT_PREFIX_BYTES + HEADER_BYTES + TAG_BYTES + 1 || p[0] != VERSION || p[1] != xx Kind.Init return i, false;
	i.session = session_id(array_view(p, 0, INIT_PREFIX_BYTES));
	r := array_view(p, 2, p.count - 2);
	proof: [2][32]u8;
	take(*r, *i.hello_id); take(*r, *i.root); take(*r, *i.ik); take(*r, *proof[0]); take(*r, *proof[1]); take(*r, *i.ek);
	i.pqct = array_view(r, 0, crypto.MLKEM768_CIPHERTEXT_BYTES);
	i.message = array_view(r, i.pqct.count, r.count - i.pqct.count);
	return i, keys.verify_proof(i.root, .Exchange, i.ik, proof);
}

// receive_init runs PQXDH as Bob (section 3.4) with the prekeys of the Hello the Init answers. The
// caller then decrypts i.message with the returned session.
receive_init :: (me: Identity, pre: Prekeys, i: Init, bind: [32]u8) -> Session, bool {
	s: Session;
	if same(i.root, me.root) return s, false;
	dh1, ok1 := crypto.x25519(pre.spk_priv, i.ik);
	dh2, ok2 := crypto.x25519(me.ik_priv, i.ek);
	dh3, ok3 := crypto.x25519(pre.spk_priv, i.ek);
	ss, ok4 := crypto.mlkem768_decap(pre.pq_seed, i.pqct);
	if !(ok1 && ok2 && ok3 && ok4) return s, false;
	sk := pqxdh_kdf(dh1, dh2, dh3, ss, bind);
	defer crypto.zero(*sk);
	s.id = i.session;
	set_ad(*s, i.root, i.ik, me.root, me.ik_pub, bind);
	// RatchetInitBob.
	r := *s.ratchet;
	r.dhs_priv = pre.spk_priv;
	r.dhs_pub = crypto.x25519_public(pre.spk_priv);
	r.rk = sk;
	return s, true;
}

// ---- Double Ratchet (Signal's Double Ratchet spec, revision 4) ----

// encrypt appends header, ciphertext and tag to out (section 3.4, RatchetEncrypt).
encrypt :: (s: *Session, pt: []u8, out: *Packet) -> bool {
	r := *s.ratchet;
	if !r.has_cks || out.count + HEADER_BYTES + pt.count + TAG_BYTES > out.limit return false;
	mk: [32]u8;
	r.cks, mk = kdf_ck(r.cks);
	defer crypto.zero(*mk);
	start := out.count;
	put(out, r.dhs_pub); put_u32(out, r.pn); put_u32(out, r.ns);
	r.ns += 1;
	header := array_view(bytes(out), start, HEADER_BYTES);
	ct := array_view(out.data, out.count, pt.count);
	tag := array_view(out.data, out.count + pt.count, TAG_BYTES);
	if !aead(true, mk, s.ad, header, pt, ct, tag) return false;
	out.count += pt.count + TAG_BYTES;
	return true;
}

parse_header :: (m: []u8) -> Header, bool {
	h: Header;
	if m.count < HEADER_BYTES + TAG_BYTES return h, false;
	memcpy(h.dh.data, m.data, 32);
	h.pn = get_u32(m, 32);
	h.n = get_u32(m, 36);
	return h, true;
}

// decrypt_skipped opens a message with a stored skipped key: the caller found it by (dh, n) and deletes it.
decrypt_skipped :: (s: *Session, mk: [32]u8, m: []u8, pt: []u8) -> bool {
	if m.count < HEADER_BYTES + TAG_BYTES || pt.count != m.count - HEADER_BYTES - TAG_BYTES return false;
	return open_message(s, mk, m, pt);
}

// decrypt advances s and fills pt (sized m.count - HEADER_BYTES - TAG_BYTES); keys it skips over are
// appended to skipped. Call it on a copy: on failure the copy is garbage, and the caller keeps the old
// state, as section 3.5 requires.
decrypt :: (s: *Session, m: []u8, pt: []u8, skipped: *[..]Skipped) -> bool {
	h, ok := parse_header(m);
	if !ok || pt.count != m.count - HEADER_BYTES - TAG_BYTES return false;
	mk: [32]u8;
	mk, ok = ratchet_mk(s, h, skipped, false);
	defer crypto.zero(*mk);
	return ok && open_message(s, mk, m, pt);
}

// ratchet_mk is RatchetDecrypt up to the message key (section 3.5): the DH ratchet step if the header names a new key,
// the chain advanced to message h.n, and that message's key. v3 picks the Triple Ratchet's SHA-512 chains.
ratchet_mk :: (s: *Session, h: Header, skipped: *[..]Skipped, v3: bool) -> [32]u8, bool {
	mk: [32]u8;
	r := *s.ratchet;
	if !r.has_dhr || !same(h.dh, r.dhr) {
		if !skip_keys(r, h.pn, skipped, v3) return mk, false;
		// DHRatchet.
		r.pn = r.ns;
		r.ns, r.nr = 0, 0;
		r.dhr, r.has_dhr = h.dh, true;
		dh, ok := crypto.x25519(r.dhs_priv, r.dhr);
		if !ok return mk, false;
		r.rk, r.ckr = kdf_rk(r.rk, dh, v3);
		r.has_ckr = true;
		crypto.zero(*r.dhs_priv);
		r.dhs_priv, r.dhs_pub = crypto.x25519_generate();
		dh, ok = crypto.x25519(r.dhs_priv, r.dhr);
		if !ok return mk, false;
		r.rk, r.cks = kdf_rk(r.rk, dh, v3);
		r.has_cks = true;
	}
	if !skip_keys(r, h.n, skipped, v3) return mk, false;
	r.ckr, mk = kdf_ck(r.ckr, v3);
	r.nr += 1;
	return mk, true;
}

same :: (a: []u8, b: []u8) -> bool { return crypto.constant_time_equal(a, b); }

// ---- Sender keys (E2E 8): a group's messages, after Signal's Sender Keys ----
//
// Each member sends under a chain of their own, given to every other member over the pairwise sessions
// (a Sender_Key message). A Group packet's message key is the chain's n-th (KDF_CK), its AD the binding of
// the conversation and the sender, and the whole packet is signed with the chain's Ed25519 key, so a
// member holding the chain key still can't forge another's messages.

Sender_Key :: struct {
	id: [16]u8;
	n: u32;
	ck: [32]u8;
	sign_pub: [32]u8;
	sign_priv: [64]u8; // Ours only.
}

new_sender_key :: () -> Sender_Key {
	k: Sender_Key;
	crypto.random_bytes(k.id);
	crypto.random_bytes(k.ck);
	k.sign_priv, k.sign_pub = crypto.ed25519_generate();
	return k;
}

// sender_key_body is what a Sender_Key message holds after its Content byte.
sender_key_body :: (k: Sender_Key) -> string {
	b := NewArray(SENDER_KEY_BYTES, u8,, temp);
	memcpy(b.data, k.id.data, 16);
	memcpy(b.data + 16, *k.n, 4);
	memcpy(b.data + 20, k.ck.data, 32);
	memcpy(b.data + 52, k.sign_pub.data, 32);
	return xx b;
}

sender_key_of :: (body: string) -> Sender_Key {
	k: Sender_Key;
	assert(body.count == SENDER_KEY_BYTES);
	memcpy(k.id.data, body.data, 16);
	memcpy(*k.n, body.data + 16, 4);
	memcpy(k.ck.data, body.data + 20, 32);
	memcpy(k.sign_pub.data, body.data + 52, 32);
	return k;
}

group_seal :: (k: *Sender_Key, bind: [32]u8, pt: []u8, out: *Packet) -> bool {
	if GROUP_OVERHEAD + pt.count > out.limit return false;
	mk: [32]u8;
	k.ck, mk = kdf_ck(k.ck);
	defer crypto.zero(*mk);
	out.count = 0;
	put(out, .[VERSION, xx Kind.Group]); put(out, k.id); put_u32(out, k.n);
	k.n += 1;
	header := array_view(bytes(out), 0, GROUP_PREFIX_BYTES);
	if !group_aead(true, mk, bind, header, pt, array_view(out.data, out.count, pt.count), array_view(out.data, out.count + pt.count, TAG_BYTES)) return false;
	out.count += pt.count + TAG_BYTES;
	sig := crypto.ed25519_sign(k.sign_priv, bytes(out));
	put(out, sig);
	return true;
}

// parse_group: a Group packet's key ID and n, once its length is possible.
parse_group :: (p: []u8) -> id: [16]u8, n: u32, ok: bool {
	id: [16]u8;
	if p.count < GROUP_OVERHEAD + 1 || p[0] != VERSION || p[1] != xx Kind.Group return id, 0, false;
	memcpy(id.data, p.data + 2, 16);
	return id, get_u32(p, 18), true;
}

// group_open checks the signature, then opens p with message key mk (from the chain, or a skipped one);
// pt is sized p.count - GROUP_OVERHEAD.
group_open :: (k: Sender_Key, mk: [32]u8, bind: [32]u8, p: []u8, pt: []u8) -> bool {
	body := array_view(p, 0, p.count - 64);
	if pt.count != p.count - GROUP_OVERHEAD || !crypto.ed25519_verify(k.sign_pub, body, array_view(p, p.count - 64, 64)) return false;
	ct := array_view(p, GROUP_PREFIX_BYTES, pt.count);
	return group_aead(false, mk, bind, array_view(p, 0, GROUP_PREFIX_BYTES), ct, pt, array_view(p, GROUP_PREFIX_BYTES + pt.count, TAG_BYTES));
}

// group_advance moves k's chain to message n, appending the keys it skips (at most MAX_SKIP), and returns
// n's message key; false when n is behind the chain or too far ahead.
group_advance :: (k: *Sender_Key, n: u32, skipped: *[..]Skipped) -> [32]u8, bool {
	mk: [32]u8;
	if n < k.n || n - k.n > MAX_SKIP return mk, false;
	while k.n < n {
		s := array_add(skipped);
		s.n = k.n;
		memcpy(s.dh.data, k.id.data, 16);
		k.ck, s.mk = kdf_ck(k.ck);
		k.n += 1;
	}
	k.ck, mk = kdf_ck(k.ck);
	k.n += 1;
	return mk, true;
}

// ---- Suite v2 handshake (FEDERATED.md 16.3, its wire encoding recorded in section 20) ----
//
// Packet version 5 holds suite v2's two handshake packets. Every other kind keeps version 4 and serves a
// session of either suite, as a session is the same Double Ratchet whichever handshake made its root key.
//     Hello: root[32] cert_len[u32 LE] cert signed_prekey_set
//     Init:  hello_id[32] cert_len[u32 LE] cert shares[16021] signature[6656] header[40] ciphertext tag[16]
// root comes first so a server checks a bundle's owner as it does a version 4 Hello's, at bytes 2 to 34. cert
// ties the sender's BLINCS signing key to its root (suite2.cert_verify); the prekey set and the shares are
// suite2's. hello_id is BLAKE3 of the whole Hello packet. The Init's signature is BLINCS over transcript2, made
// by the key in its cert and checked before any secret is derived; a session's ID is BLAKE3 of the Init up to
// its header, as in version 4. Both packets are larger than any message: they travel as attachments, up to
// MAX_HANDSHAKE, whatever limit the carrier names.
//
// A session made this way has AD roots as in version 4, with BLAKE3 of each side's BLINCS signing key where
// version 4 puts the X25519 identity key, and its root key is the first 32 bytes of suite2.session_key's output.

HELLO2_HEAD :: 2 + 32 + 4;
INIT2_HEAD :: 2 + 32 + 4;
INIT2_CONTEXT :: "fastcord 2026-12-16 e2e suite v2 init";
INIT3_CONTEXT :: "fastcord 2026-12-16 e2e suite v2 triple init";
INIT3_EXTRA :: 16 + 4; // A version 6 Init's prev_id and prev_epoch, after the signature.

// TRIPLE_CAP is the top bit of a Hello's prekey set ID: set when the sender reads Triple Ratchet (version 6) Inits. Clients from before
// it ignore the ID's bits (it is random and signed), so a Hello stays valid for them, and they never get a version 6 Init.
TRIPLE_CAP: u64 : 1 << 63;

Hello2 :: struct {
	triple: bool; // The Hello advertises Triple Ratchet support.
	id: [32]u8;
	root: [32]u8;
	signer: [crypto.BLINCS_PUBLIC_BYTES]u8;
	set: suite2.Prekey_Set;
	signed_set: []u8; // Points into the packet.
	cert: []u8;       // Points into the packet.
}

Init2 :: struct {
	triple: bool; // Version 6: the session is a Triple Ratchet one, and prev_id and prev_epoch are read.
	prev_id: [16]u8; // The session this re-handshake follows, or zeros: its anchor is mixed into the new session's keys.
	prev_epoch: u32;
	hello_id: [32]u8;
	root: [32]u8;
	signer: [crypto.BLINCS_PUBLIC_BYTES]u8;
	shares: suite2.Shares;
	signature: []u8; // Points into the packet.
	session: [16]u8;
	message: []u8;   // header, ciphertext and tag
}

unix_seconds :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970) / 1000; }

// make_signed_set makes one fresh signed prekey set good until expires (Unix seconds) and returns it, in temp, with its
// private halves for the caller to keep. Signing takes hundreds of milliseconds: it runs on the database thread.
make_signed_set :: (me: Identity, expires: s64) -> []u8, suite2.Prekey_Private, bool {
	priv: suite2.Prekey_Private;
	if !me.v2.present return .[], priv, false;
	set_id: u64;
	crypto.random_bytes(.{8, cast(*u8) *set_id});
	set_id = (set_id & ~TRIPLE_CAP) | (ifx legacy_v2_sessions then 0 else TRIPLE_CAP);
	set: suite2.Prekey_Set;
	set, priv = suite2.prekey_set_generate(me.root, set_id, expires);
	signed, ok := suite2.prekey_set_sign(*set, me.v2.sign_priv, me.v2.sign_pub, me.v2.cache,, temp);
	if !ok { crypto.zero(*priv); return .[], .{}, false; }
	return signed, priv, true;
}

// put_hello2 writes the Hello that holds a signed set: root, our certificate, the set.
put_hello2 :: (out: *Packet, root: [32]u8, cert: []u8, signed: []u8) {
	out.limit = MAX_HANDSHAKE;
	out.count = 0;
	put(out, .[VERSION2, xx Kind.Hello]);
	put(out, root); put_u32(out, xx cert.count); put(out, cert); put(out, signed);
}

// make_hello2 makes a Hello holding one fresh signed prekey set good until expires (Unix seconds), and returns the
// set's private halves for the caller to keep. Signing takes hundreds of milliseconds: it runs on the database thread.
make_hello2 :: (me: Identity, out: *Packet, expires: s64) -> suite2.Prekey_Private, bool {
	if !me.v2.present || HELLO2_HEAD + me.v2.cert.count + suite2.SIGNED_PREKEY_SET_BYTES > MAX_HANDSHAKE return .{}, false;
	signed, priv, ok := make_signed_set(me, expires);
	if !ok return .{}, false;
	put_hello2(out, me.root, me.v2.cert, signed);
	return priv, true;
}

// parse_hello2 checks a suite v2 Hello from the network end to end: its lengths, its certificate against its root,
// the set's signature by the certified key, and that the set names the same root. now (Unix seconds) also checks
// the set's expiry; 0 skips that, for showing a Hello rather than answering it.
parse_hello2 :: (p: []u8, now: s64) -> Hello2, bool {
	h: Hello2;
	if p.count < HELLO2_HEAD || p[0] != VERSION2 || p[1] != xx Kind.Hello return .{}, false;
	cert_len: int = xx get_u32(p, 34);
	if cert_len > suite2.MAX_CERT_BYTES || p.count != HELLO2_HEAD + cert_len + suite2.SIGNED_PREKEY_SET_BYTES return .{}, false;
	h.id = crypto.blake3(p);
	memcpy(h.root.data, p.data + 2, 32);
	h.cert = array_view(p, HELLO2_HEAD, cert_len);
	info, ok := suite2.cert_verify(h.cert);
	if !ok || !same(info.root, h.root) return .{}, false;
	h.signer = info.signing_pub;
	h.signed_set = array_view(p, HELLO2_HEAD + cert_len, suite2.SIGNED_PREKEY_SET_BYTES);
	h.set, ok = suite2.prekey_set_verify(h.signed_set, h.signer, now);
	if !ok || !same(h.set.owner_root, h.root) return .{}, false;
	h.triple = (h.set.set_id & TRIPLE_CAP) != 0;
	return h, true;
}

// ---- A prekey directory bundle (FEDERATED.md 16.3, Federation 8) ----
//
// What an owner leaves with a carrier that keeps things for them while they're offline, such as a DHT: their
// certificate once, then up to BUNDLE_MAX_SETS signed prekey sets. Set 0 is the reusable last-resort set; the others
// are single-use. A starter turns one set into a Hello (bundle2_hello) and answers it as any Hello.
//     version (1) | root[32] | seq (u64 LE) | expiry (s64 LE, Unix ms) | cert_len (u32 LE) | cert | count (u8, 1 to
//     BUNDLE_MAX_SETS) | count signed sets (SIGNED_PREKEY_SET_BYTES each) | signature (BLINCS, BUNDLE_CONTEXT then
//     every byte before it)
// The owner's signature binds seq and expiry, so a stale copy can't be re-filed under a higher number or a longer
// life, and no one else can take the owner's place. root, the certificate and every set are checked together, and no
// set may name another root. The carrier needs nothing but the bytes and the clock.

BUNDLE_VERSION :: 1;
BUNDLE_CONTEXT :: "fastcord 2026-12-16 e2e suite v2 directory bundle v1";
BUNDLE_MAX_SETS :: 8;
BUNDLE_HEAD :: 1 + 32 + 8 + 8 + 4;

Bundle2 :: struct {
	root: [32]u8;
	seq: u64;
	expiry: s64;                            // Unix ms.
	signer: [crypto.BLINCS_PUBLIC_BYTES]u8;
	cert: []u8;                             // Points into the bytes.
	count: int;
	sets: [BUNDLE_MAX_SETS][]u8;            // Signed sets, pointing into the bytes. Set 0 is the last-resort one.
}

// bundle_size is what a bundle of count sets under a certificate of cert_len bytes takes.
bundle_size :: (cert_len: int, count: int) -> int {
	return BUNDLE_HEAD + cert_len + 1 + count * suite2.SIGNED_PREKEY_SET_BYTES + crypto.BLINCS_SIGNATURE_BYTES;
}

bundle_message :: (body: []u8) -> []u8 {
	m := NewArray(BUNDLE_CONTEXT.count + body.count, u8, false,, temp);
	memcpy(m.data, BUNDLE_CONTEXT.data, BUNDLE_CONTEXT.count);
	memcpy(m.data + BUNDLE_CONTEXT.count, body.data, body.count);
	return m;
}

// make_bundle2 signs a bundle of sets (from make_signed_set; the first is the last-resort one), in temp. False when
// we have no suite 2 keys, the count is 0 or over BUNDLE_MAX_SETS, or the bundle is over max_bytes.
make_bundle2 :: (me: Identity, seq: u64, expiry: s64, sets: [][]u8, max_bytes: int) -> []u8, bool {
	if !me.v2.present || sets.count < 1 || sets.count > BUNDLE_MAX_SETS || bundle_size(me.v2.cert.count, sets.count) > max_bytes return .[], false;
	for sets if it.count != suite2.SIGNED_PREKEY_SET_BYTES return .[], false;
	out: [..]u8;
	out.allocator = temp;
	array_reserve(*out, bundle_size(me.v2.cert.count, sets.count));
	array_add(*out, xx BUNDLE_VERSION);
	array_add(*out, ..me.root);
	for 0..7 array_add(*out, xx (seq >> (8 * it)));
	for 0..7 array_add(*out, xx ((cast(u64) expiry) >> (8 * it)));
	for 0..3 array_add(*out, xx (cast(u32) me.v2.cert.count >> (8 * it)));
	array_add(*out, ..me.v2.cert);
	array_add(*out, xx sets.count);
	for sets array_add(*out, ..it);
	sig, ok := crypto.blincs_sign(me.v2.sign_priv, me.v2.sign_pub, bundle_message(out), me.v2.cache);
	if !ok return .[], false;
	array_add(*out, ..sig);
	return out, true;
}

// parse_bundle2 checks a bundle from the network end to end: its lengths, its certificate, the owner's signature
// over it, that it hasn't expired (now_ms, Unix ms) and every set (signature, expiry against now_ms, same root).
parse_bundle2 :: (b: []u8, now_ms: s64) -> Bundle2, bool {
	r: Bundle2;
	if b.count < BUNDLE_HEAD + 1 || b.count > MAX_HANDSHAKE || b[0] != BUNDLE_VERSION return .{}, false;
	memcpy(r.root.data, b.data + 1, 32);
	for 0..7 { r.seq |= (cast(u64) b[33 + it]) << (8 * it); }
	expiry: u64;
	for 0..7 { expiry |= (cast(u64) b[41 + it]) << (8 * it); }
	if expiry >> 63 != 0 return .{}, false;
	r.expiry = cast(s64) expiry;
	if r.expiry <= now_ms return .{}, false;
	cert_len: int = xx get_u32(b, 49);
	if cert_len > suite2.MAX_CERT_BYTES || b.count < BUNDLE_HEAD + cert_len + 1 return .{}, false;
	count: int = xx b[BUNDLE_HEAD + cert_len];
	if count < 1 || count > BUNDLE_MAX_SETS || b.count != bundle_size(cert_len, count) return .{}, false;
	r.cert = array_view(b, BUNDLE_HEAD, cert_len);
	info, ok := suite2.cert_verify(r.cert);
	if !ok || !same(info.root, r.root) return .{}, false;
	r.signer = info.signing_pub;
	sig_at := b.count - crypto.BLINCS_SIGNATURE_BYTES;
	if !crypto.blincs_verify(r.signer, bundle_message(array_view(b, 0, sig_at)), array_view(b, sig_at, crypto.BLINCS_SIGNATURE_BYTES)) return .{}, false;
	r.count = count;
	at := BUNDLE_HEAD + cert_len + 1;
	for 0..count - 1 {
		r.sets[it] = array_view(b, at, suite2.SIGNED_PREKEY_SET_BYTES);
		at += suite2.SIGNED_PREKEY_SET_BYTES;
		set, sok := suite2.prekey_set_verify(r.sets[it], r.signer, now_ms / 1000);
		if !sok || !same(set.owner_root, r.root) return .{}, false;
	}
	return r, true;
}

// bundle2_pick says which set to use, the index into b.sets: a random single-use set whose ID isn't in used (the
// ones we already started a session with), else 0, the last-resort set. A single-use set is only as good as its being
// unused, which a carrier that can't take it away can't promise, so the owner never reuses one it has answered and
// a starter that finds its choice answered goes back to set 0.
bundle2_pick :: (b: *Bundle2, used: []u64) -> int {
	candidates: [BUNDLE_MAX_SETS]int;
	n := 0;
	for 1..b.count - 1 {
		if b.count < 2 break;
		id := suite2.prekey_set_parse(b.sets[it]).set_id;
		taken := false;
		for used if it == id taken = true;
		if !taken { candidates[n] = it; n += 1; }
	}
	if !n return 0;
	r: u32;
	crypto.random_bytes(.{4, cast(*u8) *r});
	return candidates[r % cast(u32) n];
}

// bundle2_hello writes set i of b as a Hello into out, exactly the packet its owner stored when making the set.
bundle2_hello :: (b: *Bundle2, i: int, out: *Packet) -> bool {
	if i < 0 || i >= b.count || HELLO2_HEAD + b.cert.count + suite2.SIGNED_PREKEY_SET_BYTES > MAX_HANDSHAKE return false;
	put_hello2(out, b.root, b.cert, b.sets[i]);
	return true;
}

// signer_id is what a suite v2 session's AD holds for a party's signing key.
signer_id :: (pub: []u8) -> [32]u8 { return crypto.blake3(pub); }

// transcript2 is what the Init's sender signs and both sides hash into the session key (16.3 step 3): the suite,
// the conversation binding, the Hello's ID (BLAKE3 of its whole packet), both roots and signing keys, Bob's whole signed set and Alice's shares, each field
// length-prefixed.
transcript2 :: (bind: [32]u8, hello_id: [32]u8, alice_root: [32]u8, alice_signer: []u8, bob_root: [32]u8, bob_signer: []u8, signed_set: []u8, shares: *suite2.Shares, prev: []u8 = .[]) -> []u8 {
	t: [..]u8;
	t.allocator = temp;
	array_reserve(*t, 40000);
	assert(size_of(suite2.Shares) == suite2.SHARES_BYTES);
	suite2.transcript_field(*t, cast([]u8) (ifx prev.count then INIT3_CONTEXT else INIT2_CONTEXT));
	suite2.transcript_field(*t, bind);
	suite2.transcript_field(*t, hello_id);
	suite2.transcript_field(*t, alice_root);
	suite2.transcript_field(*t, alice_signer);
	suite2.transcript_field(*t, bob_root);
	suite2.transcript_field(*t, bob_signer);
	suite2.transcript_field(*t, signed_set);
	suite2.transcript_field(*t, .{suite2.SHARES_BYTES, cast(*u8) shares});
	if prev.count suite2.transcript_field(*t, prev);
	return t;
}

// accept2 is Alice's side (16.3 steps 2 to 4) against a Hello parse_hello2 accepted: her shares, her signature of
// the transcript, and the Init carrying the first ratchet message. False when me has no suite v2 keys, the Hello
// is our own reflected back, a share fails its check or the packet doesn't fit MAX_HANDSHAKE.
accept2 :: (me: Identity, hello: *Hello2, bind: [32]u8, first: []u8, out: *Packet) -> Session, bool {
	s: Session;
	if !me.v2.present || same(hello.root, me.root) return s, false;
	if INIT2_HEAD + me.v2.cert.count + suite2.SHARES_BYTES + crypto.BLINCS_SIGNATURE_BYTES + HEADER_BYTES + first.count + TAG_BYTES > MAX_HANDSHAKE return s, false;
	shares, secrets, ok := suite2.exchange_start(*hello.set);
	if !ok return s, false;
	t := transcript2(bind, hello.id, me.root, me.v2.sign_pub, hello.root, hello.signer, hello.signed_set, *shares);
	sig, signed := crypto.blincs_sign(me.v2.sign_priv, me.v2.sign_pub, t, me.v2.cache);
	if !signed { crypto.zero(*secrets); return s, false; }
	sk := suite2.session_key(*secrets, t);
	defer crypto.zero(*sk);

	out.limit = MAX_HANDSHAKE;
	out.count = 0;
	put(out, .[VERSION2, xx Kind.Init]);
	put(out, hello.id); put_u32(out, xx me.v2.cert.count); put(out, me.v2.cert);
	put(out, shares.x25519); put(out, shares.mlkem); put(out, shares.hqc);
	put(out, sig);
	s.id = session_id(bytes(out));
	set_ad(*s, me.root, signer_id(me.v2.sign_pub), hello.root, signer_id(hello.signer), bind);

	// Double Ratchet section 3.3, RatchetInitAlice, as in version 4: Bob's first ratchet key is his set's X25519 key.
	r := *s.ratchet;
	rk: [32]u8;
	memcpy(rk.data, sk.data, 32);
	r.dhs_priv, r.dhs_pub = crypto.x25519_generate();
	r.dhr, r.has_dhr = hello.set.x25519, true;
	dh, dok := crypto.x25519(r.dhs_priv, r.dhr);
	if !dok return s, false;
	r.rk, r.cks = kdf_rk(rk, dh);
	r.has_cks = true;
	crypto.zero(*rk);
	if !encrypt(*s, first, out) return s, false;
	return s, true;
}

// parse_init2 reads an Init from the network: its lengths and its certificate. The signature is checked by
// receive_init2, which has the transcript.
parse_init2 :: (p: []u8) -> Init2, bool {
	i: Init2;
	if p.count < INIT2_HEAD || (p[0] != VERSION2 && p[0] != VERSION3) || p[1] != xx Kind.Init return .{}, false;
	i.triple = p[0] == VERSION3;
	cert_len: int = xx get_u32(p, 34);
	if cert_len > suite2.MAX_CERT_BYTES return .{}, false;
	prefix := INIT2_HEAD + cert_len + suite2.SHARES_BYTES + crypto.BLINCS_SIGNATURE_BYTES + (ifx i.triple then INIT3_EXTRA else 0);
	if p.count < prefix + HEADER_BYTES + TAG_BYTES + 1 || p.count > MAX_HANDSHAKE return .{}, false;
	memcpy(i.hello_id.data, p.data + 2, 32);
	info, ok := suite2.cert_verify(array_view(p, INIT2_HEAD, cert_len));
	if !ok return .{}, false;
	i.root, i.signer = info.root, info.signing_pub;
	at := INIT2_HEAD + cert_len;
	memcpy(i.shares.x25519.data, p.data + at, 32);
	at += 32;
	memcpy(i.shares.mlkem.data, p.data + at, crypto.MLKEM1024_CIPHERTEXT_BYTES);
	at += crypto.MLKEM1024_CIPHERTEXT_BYTES;
	memcpy(i.shares.hqc.data, p.data + at, crypto.HQC256_CIPHERTEXT_BYTES);
	at += crypto.HQC256_CIPHERTEXT_BYTES;
	i.signature = array_view(p, at, crypto.BLINCS_SIGNATURE_BYTES);
	at += crypto.BLINCS_SIGNATURE_BYTES;
	if i.triple {
		memcpy(i.prev_id.data, p.data + at, 16);
		i.prev_epoch = get_u32(p, at + 16);
		at += INIT3_EXTRA;
	}
	assert(at == prefix);
	i.session = session_id(array_view(p, 0, prefix));
	i.message = array_view(p, prefix, p.count - prefix);
	return i, true;
}

// receive_init2 is Bob's side: the private halves of the set the Init answers and that set's Hello, as parsed from
// the packet he sent. It checks Alice's signature first, then derives the key, so a forged Init costs a verify
// and never a decapsulation. The caller then decrypts i.message with the returned session and deletes the
// set's private halves.
receive_init2 :: (me: Identity, pre: *suite2.Prekey_Private, hello: *Hello2, i: *Init2, bind: [32]u8) -> Session, bool {
	s: Session;
	if same(i.root, me.root) || !same(hello.root, me.root) || !same(i.hello_id, hello.id) return s, false;
	t := transcript2(bind, hello.id, i.root, i.signer, me.root, hello.signer, hello.signed_set, *i.shares);
	if !crypto.blincs_verify(i.signer, t, i.signature) return s, false;
	secrets, ok := suite2.exchange_finish(pre, *i.shares);
	if !ok return s, false;
	sk := suite2.session_key(*secrets, t);
	defer crypto.zero(*sk);
	s.id = i.session;
	set_ad(*s, i.root, signer_id(i.signer), me.root, signer_id(hello.signer), bind);
	r := *s.ratchet;
	r.dhs_priv = pre.x25519;
	r.dhs_pub = crypto.x25519_public(pre.x25519);
	memcpy(r.rk.data, sk.data, 32);
	return s, true;
}

// A group chain's public key is bound to its sender's identity once, by a BLINCS signature of the chain (16.5): the
// conversation and sender (bind, as group_seal's AD), the chain's ID and its Ed25519 public key. Messages inside the
// chain are still signed with the chain's Ed25519 key, which a quantum computer would break: it stops a member
// forging another's messages today, and the BLINCS signature is what survives. FEDERATED.md 16.5 records why.
chain_message :: (bind: [32]u8, k: *Sender_Key) -> []u8 {
	m := NewArray(SENDER_CHAIN_CONTEXT.count + 32 + 16 + 32, u8, false,, temp);
	memcpy(m.data, SENDER_CHAIN_CONTEXT.data, SENDER_CHAIN_CONTEXT.count);
	at := SENDER_CHAIN_CONTEXT.count;
	memcpy(m.data + at, bind.data, 32);
	memcpy(m.data + at + 32, k.id.data, 16);
	memcpy(m.data + at + 48, k.sign_pub.data, 32);
	return m;
}

chain_sign :: (me: Identity, bind: [32]u8, k: *Sender_Key) -> [crypto.BLINCS_SIGNATURE_BYTES]u8, bool {
	if !me.v2.present { sig: [crypto.BLINCS_SIGNATURE_BYTES]u8; return sig, false; }
	sig, ok := crypto.blincs_sign(me.v2.sign_priv, me.v2.sign_pub, chain_message(bind, k), me.v2.cache);
	return sig, ok;
}

chain_verify :: (signer: []u8, bind: [32]u8, k: *Sender_Key, sig: []u8) -> bool {
	return crypto.blincs_verify(signer, chain_message(bind, k), sig);
}

// ---- LMS chains (FEDERATED.md 16.5) ----
//
// A chain whose messages are signed with LMS. Its record, which BLINCS signs once, names the conversation and sender
// (bind), the chain's ID, the scheme byte, the LMS public key and the expiry; the chain key and n travel with it but
// are not signed, as a Sender_Key's aren't. A chain's LMS key lives in a state file (crypto.lms_*), never in
// the database. The same struct holds ours and a peer's: pub and expiry are all a receiver needs of the key.

Lms_Chain :: struct {
	id: [16]u8;
	n: u32;
	ck: [32]u8;
	pub: [crypto.LMS_PUBLIC_BYTES]u8;
	expiry: s64; // Unix seconds, signed in the record.
	created: s64; // Unix seconds, ours: when we made it, or a peer's when we took it.
}

// Lms_Home is where an installation's LMS state lives: dir holds one file per chain, and install is the installation's
// random ID, which every state file names (lms_home_open).
Lms_Home :: struct {
	dir: string;
	install: [32]u8;
	ok: bool;
}

// lms_home_open takes the keys folder: its install_id file is made on first use (written durably) and its lms folder
// holds the state. A file of another size is taken as damaged, and a new ID replaces it: every state file made under
// the old one then names another installation and ends its chain unused, which is the safe direction.
lms_home_open :: (keys_dir: string) -> Lms_Home {
	h: Lms_Home;
	h.dir = tprint("%/lms", keys_dir);
	if !make_directory_if_it_does_not_exist(h.dir, recursive = true) return h;
	path := tprint("%/install_id", keys_dir);
	data, found := read_entire_file(path, log_errors = false);
	if found && data.count == 32 {
		memcpy(h.install.data, data.data, 32);
		h.ok = true;
	} else {
		crypto.random_bytes(h.install);
		h.ok = keys.write_durable(path, h.install);
	}
	h.dir = copy_string(h.dir);
	return h;
}

lms_path :: (h: Lms_Home, id: [16]u8) -> string {
	hex: [32]u8;
	for i: 0..15 {
		hex[2 * i] = "0123456789abcdef"[id[i] >> 4];
		hex[2 * i + 1] = "0123456789abcdef"[id[i] & 15];
	}
	return tprint("%/%.lms", h.dir, cast(string) hex);
}

lms_chain_body :: (c: Lms_Chain, sig: []u8) -> string {
	b := NewArray(SENDER_KEY_LMS_BYTES, u8,, temp);
	memcpy(b.data, c.id.data, 16);
	memcpy(b.data + 16, *c.n, 4);
	memcpy(b.data + 20, c.ck.data, 32);
	b[52] = SCHEME_LMS;
	memcpy(b.data + 53, c.pub.data, crypto.LMS_PUBLIC_BYTES);
	for 0..7 b[53 + crypto.LMS_PUBLIC_BYTES + it] = xx ((c.expiry >> (8 * it)) & 0xFF);
	memcpy(b.data + SENDER_KEY_LMS_HEAD, sig.data, crypto.BLINCS_SIGNATURE_BYTES);
	return xx b;
}

// lms_chain_of reads a Sender_Key_Lms body; false for any scheme byte but LMS, or an expiry before the unix epoch.
lms_chain_of :: (body: string) -> c: Lms_Chain, ok: bool {
	c: Lms_Chain;
	if body.count != SENDER_KEY_LMS_BYTES || body[52] != SCHEME_LMS return c, false;
	memcpy(c.id.data, body.data, 16);
	memcpy(*c.n, body.data + 16, 4);
	memcpy(c.ck.data, body.data + 20, 32);
	memcpy(c.pub.data, body.data + 53, crypto.LMS_PUBLIC_BYTES);
	for 0..7 c.expiry |= (cast(s64) body[53 + crypto.LMS_PUBLIC_BYTES + it]) << (8 * it);
	return c, c.expiry > 0;
}

lms_chain_message :: (bind: [32]u8, c: *Lms_Chain) -> []u8 {
	m := NewArray(LMS_CHAIN_CONTEXT.count + 32 + 16 + 1 + crypto.LMS_PUBLIC_BYTES + 8, u8, false,, temp);
	at := 0;
	memcpy(m.data, LMS_CHAIN_CONTEXT.data, LMS_CHAIN_CONTEXT.count); at += LMS_CHAIN_CONTEXT.count;
	memcpy(m.data + at, bind.data, 32); at += 32;
	memcpy(m.data + at, c.id.data, 16); at += 16;
	m[at] = SCHEME_LMS; at += 1;
	memcpy(m.data + at, c.pub.data, crypto.LMS_PUBLIC_BYTES); at += crypto.LMS_PUBLIC_BYTES;
	for 0..7 m[at + it] = xx ((c.expiry >> (8 * it)) & 0xFF);
	return m;
}

lms_chain_sign :: (me: Identity, bind: [32]u8, c: *Lms_Chain) -> [crypto.BLINCS_SIGNATURE_BYTES]u8, bool {
	if !me.v2.present { sig: [crypto.BLINCS_SIGNATURE_BYTES]u8; return sig, false; }
	sig, ok := crypto.blincs_sign(me.v2.sign_priv, me.v2.sign_pub, lms_chain_message(bind, c), me.v2.cache);
	return sig, ok;
}

lms_chain_verify :: (signer: []u8, bind: [32]u8, c: *Lms_Chain, sig: []u8) -> bool {
	return crypto.blincs_verify(signer, lms_chain_message(bind, c), sig);
}

// lms_signed_message is what a group message's LMS signature covers: a context, then the packet before the signature.
lms_signed_message :: (packet_head: []u8) -> []u8 {
	m := NewArray(LMS_MESSAGE_CONTEXT.count + packet_head.count, u8, false,, temp);
	memcpy(m.data, LMS_MESSAGE_CONTEXT.data, LMS_MESSAGE_CONTEXT.count);
	memcpy(m.data + LMS_MESSAGE_CONTEXT.count, packet_head.data, packet_head.count);
	return m;
}

// group_seal_lms is group_seal for an LMS chain: the signature is made last, and only after the chain's state file
// holds the leaf (crypto.lms_sign), so false (and no packet) when that write fails. c.ck and c.n advance either way.
group_seal_lms :: (c: *Lms_Chain, l: crypto.Lms, bind: [32]u8, pt: []u8, out: *Packet) -> bool {
	if GROUP_LMS_OVERHEAD + pt.count > out.limit return false;
	mk: [32]u8;
	c.ck, mk = kdf_ck(c.ck);
	defer crypto.zero(*mk);
	out.count = 0;
	put(out, .[VERSION, xx Kind.Group_Lms]); put(out, c.id); put_u32(out, c.n);
	c.n += 1;
	header := array_view(bytes(out), 0, GROUP_PREFIX_BYTES);
	if !group_aead(true, mk, bind, header, pt, array_view(out.data, out.count, pt.count), array_view(out.data, out.count + pt.count, TAG_BYTES)) return false;
	out.count += pt.count + TAG_BYTES;
	sig, ok := crypto.lms_sign(l, lms_signed_message(bytes(out)));
	if !ok return false;
	put(out, sig);
	return true;
}

// parse_group_lms: a Group_Lms packet's chain ID, n and LMS leaf, once its length is possible. The leaf is unverified
// until group_open_lms.
parse_group_lms :: (p: []u8) -> id: [16]u8, n: u32, leaf: int, ok: bool {
	id: [16]u8;
	if p.count < GROUP_LMS_OVERHEAD + 1 || p[0] != VERSION || p[1] != xx Kind.Group_Lms return id, 0, -1, false;
	memcpy(id.data, p.data + 2, 16);
	return id, get_u32(p, 18), crypto.lms_leaf(array_view(p, p.count - crypto.LMS_SIGNATURE_BYTES, crypto.LMS_SIGNATURE_BYTES)), true;
}

// group_lms_verify checks a Group_Lms packet's signature under the chain's LMS key.
group_lms_verify :: (c: *Lms_Chain, p: []u8) -> bool {
	if p.count < GROUP_LMS_OVERHEAD + 1 return false;
	head := array_view(p, 0, p.count - crypto.LMS_SIGNATURE_BYTES);
	return crypto.lms_verify(c.pub, lms_signed_message(head), array_view(p, p.count - crypto.LMS_SIGNATURE_BYTES, crypto.LMS_SIGNATURE_BYTES));
}

// group_open_lms opens a packet group_lms_verify accepted, with message key mk; pt is sized p.count - GROUP_LMS_OVERHEAD.
group_open_lms :: (mk: [32]u8, bind: [32]u8, p: []u8, pt: []u8) -> bool {
	if pt.count != p.count - GROUP_LMS_OVERHEAD return false;
	ct := array_view(p, GROUP_PREFIX_BYTES, pt.count);
	return group_aead(false, mk, bind, array_view(p, 0, GROUP_PREFIX_BYTES), ct, pt, array_view(p, GROUP_PREFIX_BYTES + pt.count, TAG_BYTES));
}

// chain_advance moves a chain (its key ck and next n, with its id) to message n, as group_advance does for a Sender_Key.
chain_advance :: (id: [16]u8, cur: *u32, ck: *[32]u8, n: u32, skipped: *[..]Skipped) -> [32]u8, bool {
	mk: [32]u8;
	if n < cur.* || n - cur.* > MAX_SKIP return mk, false;
	while cur.* < n {
		s := array_add(skipped);
		s.n = cur.*;
		memcpy(s.dh.data, id.data, 16);
		ck.*, s.mk = kdf_ck(ck.*);
		cur.* += 1;
	}
	ck.*, mk = kdf_ck(ck.*);
	cur.* += 1;
	return mk, true;
}

#scope_module

PQXDH_INFO ::"fastcord_PQXDH_X25519_SHA-256_ML-KEM-768";
RK_INFO :: "fastcord_DoubleRatchet_RootKey";
RK_INFO3 :: "fastcord_TripleRatchet_RootKey";
MK_INFO :: "fastcord_DoubleRatchet_MessageKey";

put :: (p: *Packet, b: []u8) {
	assert(p.count + b.count <= p.limit);
	memcpy(p.data.data + p.count, b.data, b.count);
	p.count += b.count;
}

put_u32 :: (p: *Packet, v: u32) { put(p, .[xx (v & 0xFF), xx ((v >> 8) & 0xFF), xx ((v >> 16) & 0xFF), xx (v >> 24)]); }

get_u32 :: (b: []u8, at: int) -> u32 {
	return cast(u32) b[at] | ((cast(u32) b[at + 1]) << 8) | ((cast(u32) b[at + 2]) << 16) | ((cast(u32) b[at + 3]) << 24);
}

// take copies the next 32 bytes; callers have already checked the length.
take :: (r: *[]u8, out: *[32]u8) {
	memcpy(out.data, r.data, 32);
	r.data += 32;
	r.count -= 32;
}

session_id :: (init_prefix: []u8) -> [16]u8 {
	h := crypto.blake3(init_prefix);
	id: [16]u8;
	memcpy(id.data, h.data, 16);
	return id;
}

set_ad :: (s: *Session, root_a: [32]u8, ik_a: [32]u8, root_b: [32]u8, ik_b: [32]u8, bind: [32]u8) {
	memcpy(s.ad.data, root_a.data, 32);
	memcpy(s.ad.data + 32, ik_a.data, 32);
	memcpy(s.ad.data + 64, root_b.data, 32);
	memcpy(s.ad.data + 96, ik_b.data, 32);
	memcpy(s.ad.data + 128, bind.data, 32);
}

// PQXDH section 2.2: HKDF over F || KM with F = 32 0xFF bytes for X25519 and a zero salt. The info
// names the conversation too, so the shared secret itself differs for any other.
pqxdh_kdf :: (dh1: [32]u8, dh2: [32]u8, dh3: [32]u8, ss: [32]u8, bind: [32]u8) -> [32]u8 {
	km: [32 * 5]u8;
	memset(km.data, 0xFF, 32);
	memcpy(km.data + 32, dh1.data, 32);
	memcpy(km.data + 64, dh2.data, 32);
	memcpy(km.data + 96, dh3.data, 32);
	memcpy(km.data + 128, ss.data, 32);
	zero_salt: [32]u8;
	prk := crypto.hkdf_extract(zero_salt, km);
	info: [PQXDH_INFO.count + 32]u8;
	memcpy(info.data, PQXDH_INFO.data, PQXDH_INFO.count);
	memcpy(info.data + PQXDH_INFO.count, bind.data, 32);
	sk: [32]u8;
	crypto.hkdf_expand(prk, info, sk);
	crypto.zero(*km);
	crypto.zero(*prk);
	return sk;
}

// Double Ratchet section 5.2's recommended KDF_RK: HKDF with the root key as salt.
kdf_rk :: (rk: [32]u8, dh: [32]u8, v3 := false) -> rk: [32]u8, ck: [32]u8 {
	if v3 {
		out: [64]u8;
		ok := crypto.hkdf_sha512(rk, dh, xx RK_INFO3, out);
		assert(ok);
		new_rk, ck: [32]u8;
		memcpy(new_rk.data, out.data, 32);
		memcpy(ck.data, out.data + 32, 32);
		crypto.zero(*out);
		return new_rk, ck;
	}
	prk := crypto.hkdf_extract(rk, dh);
	out: [64]u8;
	crypto.hkdf_expand(prk, xx RK_INFO, out);
	new_rk, ck: [32]u8;
	memcpy(new_rk.data, out.data, 32);
	memcpy(ck.data, out.data + 32, 32);
	crypto.zero(*out);
	crypto.zero(*prk);
	return new_rk, ck;
}

// KDF_CK, section 5.2: HMAC with constant 0x02 for the next chain key and 0x01 for the message key.
kdf_ck :: (ck: [32]u8, v3 := false) -> ck: [32]u8, mk: [32]u8 {
	if v3 {
		next := hmac_sha512(ck, .[2]);
		mk := hmac_sha512(ck, .[1]);
		out_ck, out_mk: [32]u8;
		memcpy(out_ck.data, next.data, 32);
		memcpy(out_mk.data, mk.data, 32);
		crypto.zero(*next);
		crypto.zero(*mk);
		return out_ck, out_mk;
	}
	return crypto.hmac_sha256(ck, .[2]), crypto.hmac_sha256(ck, .[1]);
}

// ENCRYPT and DECRYPT with ChaCha20-Poly1305 instead of section 5.2's AES-CBC and HMAC: the key and
// nonce come from HKDF over the message key, which is used once, and the AD is the session's AD
// followed by the header.
aead :: (seal: bool, mk: [32]u8, ad: [AD_BYTES]u8, header: []u8, src: []u8, dst: []u8, tag: []u8) -> bool {
	zero_salt: [32]u8;
	prk := crypto.hkdf_extract(zero_salt, mk);
	kn: [44]u8;
	crypto.hkdf_expand(prk, xx MK_INFO, kn);
	defer { crypto.zero(*kn); crypto.zero(*prk); }
	full_ad: [AD_BYTES + HEADER_BYTES]u8;
	memcpy(full_ad.data, ad.data, AD_BYTES);
	memcpy(full_ad.data + AD_BYTES, header.data, HEADER_BYTES);
	a: crypto.Aead;
	if !crypto.aead_init(*a, .CHACHA20_POLY1305, array_view(kn, 0, 32)) return false;
	defer crypto.aead_destroy(*a);
	nonce := array_view(kn, 32, 12);
	if seal return crypto.seal(*a, dst, tag, nonce, full_ad, src);
	return crypto.open(*a, dst, nonce, full_ad, src, tag);
}

file_aead :: (seal: bool, key: [32]u8, src: []u8, dst: []u8, tag: []u8) -> bool {
	a: crypto.Aead;
	if !crypto.aead_init(*a, .CHACHA20_POLY1305, key) return false;
	defer crypto.aead_destroy(*a);
	nonce: [12]u8;
	if seal return crypto.seal(*a, dst, tag, nonce, xx FILE_CONTEXT, src);
	return crypto.open(*a, dst, nonce, xx FILE_CONTEXT, src, tag);
}

bottle_aead :: (seal: bool, key: [32]u8, src: []u8, dst: []u8, tag: []u8) -> bool {
	a: crypto.Aead;
	if !crypto.aead_init(*a, .CHACHA20_POLY1305, key) return false;
	defer crypto.aead_destroy(*a);
	nonce: [12]u8;
	if seal return crypto.seal(*a, dst, tag, nonce, xx BOTTLE_CONTEXT, src);
	return crypto.open(*a, dst, nonce, xx BOTTLE_CONTEXT, src, tag);
}

valid_utf8 :: (s: string) -> bool {
	i := 0;
	while i < s.count {
		c := s[i];
		n := ifx c < 0x80 then 1 else ifx (c & 0xE0) == 0xC0 then 2 else ifx (c & 0xF0) == 0xE0 then 3 else ifx (c & 0xF8) == 0xF0 then 4 else 0;
		if n == 0 || i + n > s.count return false;
		for 1..n-1 if (s[i + it] & 0xC0) != 0x80 return false;
		cp := ifx n == 1 then cast(u32) c else cast(u32) c & (cast(u32) 0xFF >> (n + 1));
		for 1..n-1 cp = (cp << 6) | (s[i + it] & 0x3F);
		if (n == 2 && cp < 0x80) || (n == 3 && cp < 0x800) || (n == 4 && (cp < 0x10000 || cp > 0x10FFFF)) || (cp >= 0xD800 && cp <= 0xDFFF) return false;
		i += n;
	}
	return true;
}

printable :: (s: string) -> bool {
	for cast([]u8) s if it < 0x20 || it > 0x7E return false;
	return true;
}

GROUP_MK_INFO :: "fastcord_SenderKey_MessageKey";

group_aead :: (seal: bool, mk: [32]u8, bind: [32]u8, header: []u8, src: []u8, dst: []u8, tag: []u8) -> bool {
	zero_salt: [32]u8;
	prk := crypto.hkdf_extract(zero_salt, mk);
	kn: [44]u8;
	crypto.hkdf_expand(prk, xx GROUP_MK_INFO, kn);
	defer { crypto.zero(*kn); crypto.zero(*prk); }
	full_ad: [32 + GROUP_PREFIX_BYTES]u8;
	memcpy(full_ad.data, bind.data, 32);
	memcpy(full_ad.data + 32, header.data, GROUP_PREFIX_BYTES);
	a: crypto.Aead;
	if !crypto.aead_init(*a, .CHACHA20_POLY1305, array_view(kn, 0, 32)) return false;
	defer crypto.aead_destroy(*a);
	nonce := array_view(kn, 32, 12);
	if seal return crypto.seal(*a, dst, tag, nonce, full_ad, src);
	return crypto.open(*a, dst, nonce, full_ad, src, tag);
}

open_message :: (s: *Session, mk: [32]u8, m: []u8, pt: []u8) -> bool {
	header := array_view(m, 0, HEADER_BYTES);
	ct := array_view(m, HEADER_BYTES, m.count - HEADER_BYTES - TAG_BYTES);
	tag := array_view(m, m.count - TAG_BYTES, TAG_BYTES);
	return aead(false, mk, s.ad, header, ct, pt, tag);
}

// SkipMessageKeys, section 3.5.
skip_keys :: (r: *Ratchet, until: u32, skipped: *[..]Skipped, v3 := false) -> bool {
	if !r.has_ckr return true;
	if until < r.nr return true;
	if until - r.nr > MAX_SKIP return false;
	while r.nr < until {
		mk: [32]u8;
		r.ckr, mk = kdf_ck(r.ckr, v3);
		array_add(skipped, .{dh = r.dhr, n = r.nr, mk = mk});
		r.nr += 1;
	}
	return true;
}
