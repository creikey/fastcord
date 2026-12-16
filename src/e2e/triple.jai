// The Triple Ratchet (FEDERATED.md 16.4): the Double Ratchet of protocol.jai with Signal's Sparse Post-Quantum Ratchet (SPQR,
// "ML-KEM Braid", https://signal.org/docs/specifications/mlkembraid/) beside it, for suite v2 sessions only.
//
// A Session3 is a Session and, for a session made as a Triple Ratchet one (v3), the SPQR state. A stored v2 session of
// before this file stays a bare Session and keeps its version 4 Msg packets; the sessions table holds either size.
//
// SPQR here is the Braid's epoch scheme with ML-KEM-1024, with these differences from the specification:
//   - No incremental ML-KEM. The vendored ML-KEM has no split encapsulation, so the whole encapsulation key goes out in
//     chunks (the Braid's header and ek_vector together), the encapsulator waits for all of it, and the whole ciphertext
//     (the Braid's ct1 and ct2) comes back in chunks. An epoch costs PQ_CHUNKS messages each way, not fewer.
//   - No erasure code: a message carries the next chunk of a cycle, so a lost chunk is sent again one cycle later. Loss
//     slows an epoch, which the Braid's Reed-Solomon code would not, and an attacker who drops chosen chunks stalls it.
//   - No separate MAC: every message is sealed under a key made from the Double Ratchet's and the SPQR chain's, so a
//     chunk is authentic exactly when the message is (the Braid allows dropping its MAC for this reason).
// Each epoch's key joins a chain of roots (the Braid's KDF_AUTH idea applied to the keys themselves), so epoch n's key
// depends on every earlier epoch's encapsulation. Epoch 0's key comes from the handshake's second 32 bytes, so the first
// message already holds an SPQR key.
//
// A message key is HKDF-SHA-512 over the Double Ratchet's message key and the SPQR chain's. The chain is per epoch and
// direction, indexed (epoch, n) in the packet, so a message arriving late or out of order finds its key whatever the
// Double Ratchet did in between. A sender uses the newest epoch it knows its peer has (send_epoch): the sampler once it
// decapsulated, the encapsulator once the peer's messages show it moved to the next epoch.
//
// Msg (version 6): session[16] header[40] pq ciphertext tag[16]
//     pq = chain_epoch[u32 LE] n[u32 LE] epoch[u32 LE] type[u8], then for type Ek or Ct: idx[u8] chunk[64]
// header and pq are authenticated as associated data. Init (version 6) is the version 5 Init with prev_id[16]
// prev_epoch[u32 LE] after the signature, and its first message is a Msg's header, pq, ciphertext and tag.

PQ_CHUNK :: 64;
PQ_CHUNKS :: (crypto.MLKEM1024_PUBLIC_BYTES + PQ_CHUNK - 1) / PQ_CHUNK;
PQ_BUF :: PQ_CHUNKS * PQ_CHUNK;
PQ_KEEP :: 4; // Epochs whose chains a session keeps: a message from an older one can't be opened.
PQ_HEAD :: 13;
PQ_HEAD_CHUNK :: PQ_HEAD + 1 + PQ_CHUNK;
PQ_ALL :: (cast(u32) 1 << PQ_CHUNKS) - 1;
REHANDSHAKE_SECONDS :: 7 * 24 * 3600; // A session this old, or one that carried REHANDSHAKE_MESSAGES, is due a new handshake (16.4).
REHANDSHAKE_MESSAGES :: 1000;

#run assert(crypto.MLKEM1024_PUBLIC_BYTES == crypto.MLKEM1024_CIPHERTEXT_BYTES && PQ_CHUNKS <= 32);

Pq_Type :: enum u8 { None :: 0; Ek :: 1; Ct :: 2; }

Pq_Msg :: struct {
	chain_epoch: u32; // The epoch whose chain keyed this message.
	n: u32;           // Its position in that chain.
	epoch: u32;       // The sender's current epoch (what it negotiates now), which tells the peer how far it got.
	type: Pq_Type;
	idx: u8;
	chunk: [PQ_CHUNK]u8;
}

Pq_Chain :: struct {
	live: bool;
	epoch: u32;
	secret: [32]u8;
	ck_send, ck_recv: [32]u8;
	n_send, n_recv: u32;
}

// Pq is plain bytes and zero is a valid empty state, as a Session is. The sampler of an epoch makes the ML-KEM key and sends
// it; the encapsulator answers with the ciphertext; they swap roles each epoch, the initiator (the side that answered the
// Hello) sampling the odd ones.
Pq :: struct {
	initiator: bool;
	sampled: bool; // Sampler: seed and ek are made.
	ct_seen: bool; // Sampler: a Ct chunk arrived, so no more Ek chunks go out.
	step: u8;      // Encapsulator: 1 once ct is made.
	epoch: u32;    // Under negotiation, from 1.
	send_epoch: u32;
	next_chunk: u32;
	have: u32;     // Bit i: chunk i of buf arrived.
	count: u32;    // Messages sent and received, for the re-handshake.
	created: s64;  // Unix seconds, for the re-handshake.
	root: [32]u8;
	seed: [64]u8;
	ek: [crypto.MLKEM1024_PUBLIC_BYTES]u8;
	ct: [crypto.MLKEM1024_CIPHERTEXT_BYTES]u8;
	buf: [PQ_BUF]u8;
	chains: [PQ_KEEP]Pq_Chain;
}

Session3 :: struct {
	#as using s: Session;
	v3: bool;
	pq: Pq;
}

// Prev is the session a re-handshake follows: its id and the SPQR epoch secret both sides hold, mixed into the new keys.
Prev :: struct {
	present: bool;
	id: [16]u8;
	epoch: u32;
	anchor: [32]u8;
}

plain :: (s: Session) -> Session3 {
	r: Session3;
	r.s = s;
	return r;
}

// begin_msg writes a Msg's prefix: the version its session speaks, the kind and the session's ID.
begin_msg :: (s: *Session3, p: *Packet) {
	p.data[0] = xx (ifx s.v3 then VERSION3 else VERSION);
	p.data[1] = xx Kind.Msg;
	memcpy(p.data.data + 2, s.id.data, 16);
	p.count = MSG_PREFIX_BYTES;
}

encrypt_msg :: (s: *Session3, pt: []u8, p: *Packet) -> bool {
	if s.v3 return encrypt3(s, pt, p);
	return encrypt(*s.s, pt, p);
}

// msg_room is the largest plaintext (padding included) a Msg of s holds on a carrier whose largest packet is limit.
msg_room :: (s: *Session3, limit: int) -> int {
	return limit - MSG_PREFIX_BYTES - HEADER_BYTES - TAG_BYTES - (ifx s.v3 then PQ_HEAD_CHUNK else 0);
}

// pq_due: the session has lived REHANDSHAKE_SECONDS or carried REHANDSHAKE_MESSAGES.
pq_due :: (s: *Session3, now: s64) -> bool {
	return s.v3 && (now - s.pq.created >= REHANDSHAKE_SECONDS || s.pq.count >= REHANDSHAKE_MESSAGES);
}

hmac_sha512 :: (key: []u8, msg: []u8) -> [64]u8 {
	block: [128]u8;
	if key.count > 128 {
		h := crypto.sha512(key);
		memcpy(block.data, h.data, 64);
	} else {
		memcpy(block.data, key.data, key.count);
	}
	buf := NewArray(128 + max(msg.count, 64), u8,, temp);
	for 0..127 buf[it] = block[it] ^ 0x36;
	memcpy(buf.data + 128, msg.data, msg.count);
	inner := crypto.sha512(array_view(buf, 0, 128 + msg.count));
	for 0..127 buf[it] = block[it] ^ 0x5C;
	memcpy(buf.data + 128, inner.data, 64);
	out := crypto.sha512(array_view(buf, 0, 192));
	crypto.zero(*block);
	crypto.zero(buf);
	return out;
}

// ---- The SPQR state machine ----

pq_open :: (initiator: bool, root: [32]u8, now: s64) -> Pq {
	pq: Pq;
	pq.initiator, pq.epoch, pq.created, pq.root = initiator, 1, now, root;
	zero_salt: [64]u8;
	secret: [32]u8;
	ok := crypto.hkdf_sha512(zero_salt, root, xx "fastcord_SPQR_epoch0", secret);
	assert(ok);
	pq_add_epoch(*pq, 0, secret);
	crypto.zero(*secret);
	return pq;
}

pq_sampler :: (pq: *Pq) -> bool { return ((pq.epoch & 1) == 1) == pq.initiator; }

pq_find :: (pq: *Pq, epoch: u32) -> *Pq_Chain {
	for i: 0..PQ_KEEP-1 if pq.chains[i].live && pq.chains[i].epoch == epoch return *pq.chains[i];
	return null;
}

// pq_anchor is the secret of the epoch this side last knew both had, for a re-handshake to mix in.
pq_anchor :: (s: *Session3) -> Prev {
	p: Prev;
	c := pq_find(*s.pq, s.pq.send_epoch);
	if !s.v3 || !c return p;
	p.present, p.id, p.epoch, p.anchor = true, s.id, c.epoch, c.secret;
	return p;
}

// pq_anchor_at is pq_anchor for an epoch the peer named; false when it is gone.
pq_anchor_at :: (s: *Session3, epoch: u32) -> Prev {
	p: Prev;
	c := pq_find(*s.pq, epoch);
	if !s.v3 || !c return p;
	p.present, p.id, p.epoch, p.anchor = true, s.id, c.epoch, c.secret;
	return p;
}

pq_chain_key :: (secret: [32]u8, epoch: u32, from_initiator: bool) -> [32]u8 {
	PREFIX :: "fastcord_SPQR_chain";
	info: [PREFIX.count + 5]u8;
	memcpy(info.data, PREFIX.data, PREFIX.count);
	info[PREFIX.count] = ifx from_initiator then cast(u8) 1 else cast(u8) 0;
	for 0..3 info[PREFIX.count + 1 + it] = xx (epoch >> (8 * it));
	zero_salt: [64]u8;
	out: [32]u8;
	ok := crypto.hkdf_sha512(zero_salt, secret, info, out);
	assert(ok);
	return out;
}

pq_add_epoch :: (pq: *Pq, epoch: u32, secret: [32]u8) {
	slot, oldest := -1, -1;
	for i: 0..PQ_KEEP-1 {
		if !pq.chains[i].live { slot = i; break; }
		if oldest < 0 || pq.chains[i].epoch < pq.chains[oldest].epoch oldest = i;
	}
	if slot < 0 { slot = oldest; crypto.zero(*pq.chains[slot]); }
	c := *pq.chains[slot];
	c.* = .{};
	c.live, c.epoch, c.secret = true, epoch, secret;
	c.ck_send = pq_chain_key(secret, epoch, pq.initiator);
	c.ck_recv = pq_chain_key(secret, epoch, !pq.initiator);
}

// pq_derive_epoch folds an epoch's shared secret into the root chain: HKDF-SHA-512 with the root as salt, whose output is the
// next root and the epoch's secret. Both sides derive every epoch, in order.
pq_derive_epoch :: (pq: *Pq, epoch: u32, ss: [32]u8) -> [32]u8 {
	PREFIX :: "fastcord_SPQR_epoch";
	info: [PREFIX.count + 4]u8;
	memcpy(info.data, PREFIX.data, PREFIX.count);
	for 0..3 info[PREFIX.count + it] = xx (epoch >> (8 * it));
	out: [64]u8;
	ok := crypto.hkdf_sha512(pq.root, ss, info, out);
	assert(ok);
	memcpy(pq.root.data, out.data, 32);
	secret: [32]u8;
	memcpy(secret.data, out.data + 32, 32);
	crypto.zero(*out);
	return secret;
}

pq_next_epoch :: (pq: *Pq) {
	crypto.zero(*pq.seed);
	crypto.zero(*pq.ek);
	crypto.zero(*pq.ct);
	crypto.zero(*pq.buf);
	pq.sampled, pq.ct_seen, pq.step, pq.have, pq.next_chunk = false, false, 0, 0, 0;
	pq.epoch += 1;
}

pq_chunk_of :: (m: *Pq_Msg, from: []u8, idx: u32) {
	at := cast(int) idx * PQ_CHUNK;
	n := min(PQ_CHUNK, from.count - at);
	memcpy(m.chunk.data, from.data + at, n);
	m.idx = xx idx;
}

// pq_next steps the send chain and says what this message's SPQR part holds. False when there is no chain to send under.
pq_next :: (pq: *Pq) -> Pq_Msg, [32]u8, bool {
	m: Pq_Msg;
	mk: [32]u8;
	c := pq_find(pq, pq.send_epoch);
	if !c return m, mk, false;
	c.ck_send, mk = kdf_ck(c.ck_send, true);
	m.chain_epoch, m.n, m.epoch = c.epoch, c.n_send, pq.epoch;
	c.n_send += 1;
	if pq_sampler(pq) {
		if !pq.sampled {
			pq.seed, pq.ek = crypto.mlkem1024_generate();
			pq.sampled = true;
		}
		if !pq.ct_seen {
			m.type = .Ek;
			pq_chunk_of(*m, pq.ek, pq.next_chunk % PQ_CHUNKS);
			pq.next_chunk += 1;
		}
	} else if pq.step == 1 {
		m.type = .Ct;
		pq_chunk_of(*m, pq.ct, pq.next_chunk % PQ_CHUNKS);
		pq.next_chunk += 1;
	}
	return m, mk, true;
}

// pq_recv_key finds the chain key of an arriving message: the chain advanced to m.n, the keys it skips appended to skipped.
pq_recv_key :: (pq: *Pq, m: Pq_Msg, skipped: *[..]Skipped) -> [32]u8, bool {
	mk: [32]u8;
	c := pq_find(pq, m.chain_epoch);
	if !c || m.n < c.n_recv || m.n - c.n_recv > MAX_SKIP return mk, false;
	while c.n_recv < m.n {
		sk: Skipped;
		sk.dh = pq_skip_dh(m.chain_epoch);
		sk.n = c.n_recv;
		c.ck_recv, sk.mk = kdf_ck(c.ck_recv, true);
		array_add(skipped, sk);
		c.n_recv += 1;
	}
	c.ck_recv, mk = kdf_ck(c.ck_recv, true);
	c.n_recv += 1;
	return mk, true;
}

// pq_skip_dh is the skipped table's dh column for a skipped SPQR key: a marker, the epoch, then zeros.
pq_skip_dh :: (epoch: u32) -> [32]u8 {
	dh: [32]u8;
	memcpy(dh.data, "SPQR".data, 4);
	for 0..3 dh[4 + it] = xx (epoch >> (8 * it));
	return dh;
}

// pq_absorb takes the SPQR part of a message that opened, moving the state machine (see the file's top).
pq_absorb :: (pq: *Pq, m: Pq_Msg) {
	e := pq.epoch;
	if pq_sampler(pq) {
		if m.type != .Ct || m.epoch != e || !pq.sampled return;
		pq.ct_seen = true;
		at := cast(int) m.idx * PQ_CHUNK;
		memcpy(pq.buf.data + at, m.chunk.data, PQ_CHUNK);
		pq.have |= cast(u32) 1 << m.idx;
		if pq.have != PQ_ALL return;
		ss, ok := crypto.mlkem1024_decap(pq.seed, array_view(pq.buf, 0, crypto.MLKEM1024_CIPHERTEXT_BYTES));
		if !ok { pq.have = 0; return; }
		secret := pq_derive_epoch(pq, e, ss);
		pq_add_epoch(pq, e, secret);
		pq.send_epoch = e;
		crypto.zero(*ss);
		crypto.zero(*secret);
		pq_next_epoch(pq);
		return;
	}
	if pq.step == 0 {
		if m.type != .Ek || m.epoch != e return;
		at := cast(int) m.idx * PQ_CHUNK;
		memcpy(pq.buf.data + at, m.chunk.data, PQ_CHUNK);
		pq.have |= cast(u32) 1 << m.idx;
		if pq.have != PQ_ALL return;
		ct, ss, ok := crypto.mlkem1024_encap(array_view(pq.buf, 0, crypto.MLKEM1024_PUBLIC_BYTES));
		pq.have = 0;
		crypto.zero(*pq.buf);
		if !ok return;
		pq.ct = ct;
		secret := pq_derive_epoch(pq, e, ss);
		pq_add_epoch(pq, e, secret);
		crypto.zero(*ss);
		crypto.zero(*secret);
		pq.step, pq.next_chunk = 1, 0;
	} else if m.epoch == e + 1 {
		// The peer decapsulated and moved on, so it holds epoch e's key: it may be used to send, and we sample the next epoch.
		pq.send_epoch = e;
		pq_next_epoch(pq);
	}
}

// ---- Msg and Init packets ----

pq_put :: (out: *Packet, m: Pq_Msg) {
	put_u32(out, m.chain_epoch); put_u32(out, m.n); put_u32(out, m.epoch);
	put(out, .[xx m.type]);
	if m.type != .None { put(out, .[m.idx]); put(out, m.chunk); }
}

// parse_msg3 reads the header and SPQR part at the start of a version 6 message (m: header, pq, ciphertext, tag), and says how
// many bytes the two take.
parse_msg3 :: (m: []u8) -> Header, Pq_Msg, int, bool {
	q: Pq_Msg;
	h, ok := parse_header(m);
	if !ok || m.count < HEADER_BYTES + PQ_HEAD + TAG_BYTES return h, q, 0, false;
	b := array_view(m, HEADER_BYTES, m.count - HEADER_BYTES);
	q.chain_epoch, q.n, q.epoch = get_u32(b, 0), get_u32(b, 4), get_u32(b, 8);
	if b[12] > cast(u8) Pq_Type.Ct return h, q, 0, false;
	q.type = xx b[12];
	plen := PQ_HEAD;
	if q.type != .None {
		if b.count < PQ_HEAD_CHUNK + TAG_BYTES || b[13] >= PQ_CHUNKS return h, q, 0, false;
		q.idx = b[13];
		memcpy(q.chunk.data, b.data + 14, PQ_CHUNK);
		plen = PQ_HEAD_CHUNK;
	}
	return h, q, HEADER_BYTES + plen, true;
}

// encrypt3 appends header, SPQR part, ciphertext and tag to out. The SPQR state advances even if the seal then fails, as
// the Double Ratchet's does.
encrypt3 :: (s: *Session3, pt: []u8, out: *Packet) -> bool {
	r := *s.ratchet;
	if !r.has_cks || out.count + HEADER_BYTES + PQ_HEAD_CHUNK + pt.count + TAG_BYTES > out.limit return false;
	pm, pmk, ok := pq_next(*s.pq);
	defer crypto.zero(*pmk);
	if !ok return false;
	mk: [32]u8;
	r.cks, mk = kdf_ck(r.cks, true);
	defer crypto.zero(*mk);
	start := out.count;
	put(out, r.dhs_pub); put_u32(out, r.pn); put_u32(out, r.ns);
	r.ns += 1;
	pq_put(out, pm);
	header := array_view(bytes(out), start, out.count - start);
	ct := array_view(out.data, out.count, pt.count);
	tag := array_view(out.data, out.count + pt.count, TAG_BYTES);
	if !aead3(true, mk, pmk, s.ad, header, pt, ct, tag) return false;
	out.count += pt.count + TAG_BYTES;
	s.pq.count += 1;
	return true;
}

// decrypt3 is decrypt for a version 6 message, on a copy as there. dr_skipped and pq_skipped are the stored keys for this
// message's Double Ratchet and SPQR positions when it was skipped over earlier (or null); each part otherwise advances its
// chain and appends what it skips. pt is sized m.count minus what parse_msg3 counted and the tag.
decrypt3 :: (s: *Session3, m: []u8, pt: []u8, skipped: *[..]Skipped, dr_skipped: *[32]u8, pq_skipped: *[32]u8) -> bool {
	h, pm, hlen, ok := parse_msg3(m);
	if !ok || pt.count != m.count - hlen - TAG_BYTES return false;
	mk, pmk: [32]u8;
	defer { crypto.zero(*mk); crypto.zero(*pmk); }
	if dr_skipped {
		mk = dr_skipped.*;
	} else {
		mk, ok = ratchet_mk(*s.s, h, skipped, true);
		if !ok return false;
	}
	if pq_skipped {
		pmk = pq_skipped.*;
	} else {
		pmk, ok = pq_recv_key(*s.pq, pm, skipped);
		if !ok return false;
	}
	ct := array_view(m, hlen, pt.count);
	tag := array_view(m, m.count - TAG_BYTES, TAG_BYTES);
	if !aead3(false, mk, pmk, s.ad, array_view(m, 0, hlen), ct, pt, tag) return false;
	pq_absorb(*s.pq, pm);
	s.pq.count += 1;
	return true;
}

TRIPLE_MK_INFO :: "fastcord_TripleRatchet_MessageKey";

aead3 :: (seal: bool, mk: [32]u8, pmk: [32]u8, ad: [AD_BYTES]u8, header: []u8, src: []u8, dst: []u8, tag: []u8) -> bool {
	ikm: [64]u8;
	memcpy(ikm.data, mk.data, 32);
	memcpy(ikm.data + 32, pmk.data, 32);
	zero_salt: [64]u8;
	kn: [44]u8;
	ok := crypto.hkdf_sha512(zero_salt, ikm, xx TRIPLE_MK_INFO, kn);
	crypto.zero(*ikm);
	defer crypto.zero(*kn);
	if !ok || header.count > HEADER_BYTES + PQ_HEAD_CHUNK return false;
	full_ad: [AD_BYTES + HEADER_BYTES + PQ_HEAD_CHUNK]u8;
	memcpy(full_ad.data, ad.data, AD_BYTES);
	memcpy(full_ad.data + AD_BYTES, header.data, header.count);
	full := array_view(full_ad, 0, AD_BYTES + header.count);
	a: crypto.Aead;
	if !crypto.aead_init(*a, .CHACHA20_POLY1305, array_view(kn, 0, 32)) return false;
	defer crypto.aead_destroy(*a);
	nonce := array_view(kn, 32, 12);
	if seal return crypto.seal(*a, dst, tag, nonce, full, src);
	return crypto.open(*a, dst, nonce, full, src, tag);
}

REHANDSHAKE_INFO :: "fastcord_TripleRatchet_Rehandshake";

prev_extra :: (prev: Prev) -> [INIT3_EXTRA]u8 {
	e: [INIT3_EXTRA]u8;
	if prev.present {
		memcpy(e.data, prev.id.data, 16);
		for 0..3 e[16 + it] = xx (prev.epoch >> (8 * it));
	}
	return e;
}

// triple_keys turns the handshake's 64-byte key into the session's: the Double Ratchet's root key and the SPQR root. A
// re-handshake first mixes in the epoch secret of the session before it, so the new keys depend on that session's whole
// SPQR history as well as on the fresh exchange.
triple_keys :: (sk: [suite2.SESSION_KEY_BYTES]u8, prev: Prev) -> [64]u8 {
	if !prev.present return sk;
	out: [64]u8;
	ok := crypto.hkdf_sha512(prev.anchor, sk, xx REHANDSHAKE_INFO, out);
	assert(ok);
	return out;
}

// accept3 is accept2 for a Triple Ratchet session: an Init of version 6 whose first message is a version 6 Msg's body.
// prev is the session of ours this follows, if any (a re-handshake).
accept3 :: (me: Identity, hello: *Hello2, bind: [32]u8, first: []u8, prev: Prev, out: *Packet) -> Session3, bool {
	s: Session3;
	if !me.v2.present || same(hello.root, me.root) return s, false;
	if INIT2_HEAD + me.v2.cert.count + suite2.SHARES_BYTES + crypto.BLINCS_SIGNATURE_BYTES + INIT3_EXTRA + HEADER_BYTES + PQ_HEAD_CHUNK + first.count + TAG_BYTES > MAX_HANDSHAKE return s, false;
	shares, secrets, ok := suite2.exchange_start(*hello.set);
	if !ok return s, false;
	extra := prev_extra(prev);
	t := transcript2(bind, hello.id, me.root, me.v2.sign_pub, hello.root, hello.signer, hello.signed_set, *shares, extra);
	sig, signed := crypto.blincs_sign(me.v2.sign_priv, me.v2.sign_pub, t, me.v2.cache);
	if !signed { crypto.zero(*secrets); return s, false; }
	sk := triple_keys(suite2.session_key(*secrets, t), prev);
	defer crypto.zero(*sk);

	out.limit = MAX_HANDSHAKE;
	out.count = 0;
	put(out, .[VERSION3, xx Kind.Init]);
	put(out, hello.id); put_u32(out, xx me.v2.cert.count); put(out, me.v2.cert);
	put(out, shares.x25519); put(out, shares.mlkem); put(out, shares.hqc);
	put(out, sig);
	put(out, extra);
	s.id = session_id(bytes(out));
	set_ad(*s.s, me.root, signer_id(me.v2.sign_pub), hello.root, signer_id(hello.signer), bind);

	r := *s.ratchet;
	rk, pq_root: [32]u8;
	memcpy(rk.data, sk.data, 32);
	memcpy(pq_root.data, sk.data + 32, 32);
	r.dhs_priv, r.dhs_pub = crypto.x25519_generate();
	r.dhr, r.has_dhr = hello.set.x25519, true;
	dh, dok := crypto.x25519(r.dhs_priv, r.dhr);
	if !dok return s, false;
	r.rk, r.cks = kdf_rk(rk, dh, true);
	r.has_cks = true;
	crypto.zero(*rk);
	s.v3 = true;
	s.pq = pq_open(true, pq_root, now_s());
	crypto.zero(*pq_root);
	if !encrypt3(*s, first, out) return s, false;
	return s, true;
}

// receive_init3 is Bob's side of a version 6 Init, as receive_init2. prev is the anchor the Init names (found by the caller
// when i.prev_id isn't zero); the signature, which covers it, is checked first.
receive_init3 :: (me: Identity, pre: *suite2.Prekey_Private, hello: *Hello2, i: *Init2, bind: [32]u8, prev: Prev) -> Session3, bool {
	s: Session3;
	if !i.triple || same(i.root, me.root) || !same(hello.root, me.root) || !same(i.hello_id, hello.id) return s, false;
	extra := prev_extra(prev);
	if !same(extra, prev_extra(.{present = true, id = i.prev_id, epoch = i.prev_epoch})) return s, false;
	t := transcript2(bind, hello.id, i.root, i.signer, me.root, hello.signer, hello.signed_set, *i.shares, extra);
	if !crypto.blincs_verify(i.signer, t, i.signature) return s, false;
	secrets, ok := suite2.exchange_finish(pre, *i.shares);
	if !ok return s, false;
	sk := triple_keys(suite2.session_key(*secrets, t), prev);
	defer crypto.zero(*sk);
	s.id = i.session;
	set_ad(*s.s, i.root, signer_id(i.signer), me.root, signer_id(hello.signer), bind);
	r := *s.ratchet;
	r.dhs_priv = pre.x25519;
	r.dhs_pub = crypto.x25519_public(pre.x25519);
	memcpy(r.rk.data, sk.data, 32);
	pq_root: [32]u8;
	memcpy(pq_root.data, sk.data + 32, 32);
	s.v3 = true;
	s.pq = pq_open(false, pq_root, now_s());
	crypto.zero(*pq_root);
	return s, true;
}
