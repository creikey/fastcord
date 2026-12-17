/// Authority logs (FEDERATED.md §6, TODO.md "Federation 1"): an identity's append-only history of its key rotations, addresses and certificate, its current state, and the checkpoints it signs over both.
#import "Basic";
#import "String";
#import "File";
#import "File_Utilities";
crypto :: #import "crypto";
keys :: #import "keys";
suite2 :: #import "suite2";

// Every format here is frozen once shipped: changing one makes every stored log and checkpoint unreadable.
//
// Suite v2 (FEDERATED.md 16.2) only adds. Every log written before it parses, checks and hashes as it did;
// tests/data/authority/v1 keeps one as a fixture. What is new:
//     Genesis2:    algorithm (Alg.BLINCS_128), the BLINCS-128 signing and recovery public keys (48 bytes each),
//                  then the policy value (32 bytes). The first entry of a native suite v2 identity, whose root is
//                  suite2.native_root of them. Its checkpoint is signed by a BLINCS key.
//     Move2:       algorithm, the new BLINCS signing and recovery public keys, then each key's signature over
//                  suite2.rotate_message(root, signing, recovery) to prove possession (6656 bytes each). Moves a
//                  suite v1 identity under the v1 policy to BLINCS keys. Only in a checkpoint the SLH-DSA recovery
//                  key signs, and the last one: from then on every checkpoint is signed by a BLINCS key.
//     Rotate2:     a leaf (0 Signing, 1 Recovery), the algorithm, then the new BLINCS public key. Only in a
//                  checkpoint the BLINCS recovery key signs.
//     Owner:       the server owner's identity root (32 bytes), in a checkpoint the BLINCS recovery key signs. The first
//                  one is the recovery key's word alone. Changing or clearing it (root of zeros) then needs the
//                  current owner's approval: a u16 proof length, the proof (the owner's own log, update(log, 0)), then
//                  the owner's signature over owner_message. The owner's signing key is the one that log names, so an
//                  owner who rotated or recovered their identity still signs. Not allowed inside a proof log.
//     Rotate2Owned: Rotate2's leaf, algorithm and key, then the same approval. Once a log names an owner a plain
//                  Rotate2 is refused: a thief holding the server file has the recovery key but not the owner's.
//     Floor:       the oldest login the server stands behind, one byte: 2 says it speaks fc/2 (FEDERATED.md 16.9). It only
//                  rises, any key of the identity may raise it, and a client that holds suite 2 keys and read it in a
//                  record it verified refuses to log in below it, so a man in the middle can't offer it only fc/1.
// A BLINCS checkpoint's signer byte is Signing2 or Recovery2, its signature is 6656 bytes instead of 7856, and
// it signs SIGNATURE_CONTEXT2 followed by the checkpoint bytes. The state root gains "key2/signing" and
// "key2/recovery" (algorithm byte, then the key) once an identity has them, and a native identity has no
// "key/signing", "key/exchange" or "key/recovery"; a suite v1 identity's state root is unchanged.
// An entry is its Kind byte, then:
//     Genesis:     the identity's four leaf keys (signing, exchange, recovery, policy), 32 bytes each. The
//                  first entry, and only there: they must hash to the identity's root (keys.root_of).
//     Rotate:      a keys.Leaf (Signing, Exchange or Recovery), then its new public key, 32 bytes. Only in a
//                  checkpoint the recovery key signs (FEDERATED.md §26.4): a stolen everyday key rotates nothing.
//     Address:     family (4 or 6), then "host:port" (u8 length, printable ASCII); empty removes it.
//     Certificate: the TLS certificate's hash, 32 bytes; zeros remove it.
//     Policy:      a policy document: version 1, the threshold m, the key count n, then n recovery public keys
//                  (32 bytes each). Only in a recovery-signed checkpoint, and only a stricter one (below).
//
// The policy leaf is 32 zero bytes (the v1 policy: the one recovery key alone signs rotations) or the hash
// derive_key(POLICY_CONTEXT, document) of the policy the last Policy entry set. A policy entry must have
// 2 <= m <= n <= MAX_POLICY_KEYS, name the current recovery key among its keys and have a threshold above the
// policy in force (the v1 policy counts as 1). Nothing can loosen a policy: no entry lowers m, and a genesis
// that already carries a hash can't be tightened further, since its document isn't known. Checking m
// recovery signatures per checkpoint is a later step; the format is what's frozen here.
//
// The history is a Merkle Mountain Range: leaf = derive_key(LEAF_CONTEXT, entry), node =
// derive_key(NODE_CONTEXT, left || right), each peak a perfect tree, and its root
// derive_key(HISTORY_CONTEXT, size u64 LE || bag), where bag folds the peaks right to left as node(peak, bag).
// The state is a sparse Merkle tree over 256-bit keys derive_key(STATE_KEY_CONTEXT, name), MSB first, with
// leaf derive_key(STATE_LEAF_CONTEXT, key || value) and empty subtrees hashing to empty[h] = node(empty[h-1],
// empty[h-1]) from 32 zero bytes. Names: "key/signing", "key/exchange", "key/recovery", "key/policy",
// "address/4", "address/6", "certificate", "owner" and "floor", the last five only while set.
//
// A checkpoint is root[32] sequence[u64] size[u64] history[32] state[32] previous[32] expiry[s64 ms]
// signer[u8], all LE, then the SLH-DSA signature over those bytes under SIGNATURE_CONTEXT. Sequence 1 holds
// the genesis entry and has zeros for previous; each later one names the hash (derive_key(CHECKPOINT_CONTEXT,
// bytes)) of the one before, so a history can only grow. It's signed by a key of the state before its
// entries: the signing key, or the recovery key, which alone may rotate (itself included).
LEAF_CONTEXT :: "fastcord 2026-10-30 authority entry v1";
NODE_CONTEXT :: "fastcord 2026-10-30 authority node v1";
HISTORY_CONTEXT :: "fastcord 2026-10-30 authority history v1";
STATE_KEY_CONTEXT :: "fastcord 2026-10-30 authority state key v1";
STATE_LEAF_CONTEXT :: "fastcord 2026-10-30 authority state leaf v1";
STATE_NODE_CONTEXT :: "fastcord 2026-10-30 authority state node v1";
CHECKPOINT_CONTEXT :: "fastcord 2026-10-30 authority checkpoint v1";
SIGNATURE_CONTEXT :: "fastcord 2026-10-30 authority checkpoint signature v1";
SIGNATURE_CONTEXT2 :: "fastcord 2026-12-16 authority checkpoint signature v2";
POLICY_CONTEXT :: "fastcord 2026-12-15 authority policy v1";
DEVICE_CONTEXT :: "fastcord 2026-12-15 device certificate v1";
OWNER_CONTEXT :: "fastcord 2026-12-17 server owner approval v1";

Kind :: enum u8 { Genesis :: 0; Rotate :: 1; Address :: 2; Certificate :: 3; Policy :: 4; Genesis2 :: 5; Move2 :: 6; Rotate2 :: 7; Owner :: 8; Rotate2Owned :: 9; Floor :: 10; }
MAX_POLICY_KEYS :: 16;
Signer :: enum u8 { Signing :: 0; Recovery :: 1; Signing2 :: 2; Recovery2 :: 3; }

BLINCS_KEY :: crypto.BLINCS_PUBLIC_BYTES;
BLINCS_SIG :: crypto.BLINCS_SIGNATURE_BYTES;
GENESIS2_BYTES :: 2 + 2 * BLINCS_KEY + 32;
MOVE2_BYTES :: 2 + 2 * BLINCS_KEY + 2 * BLINCS_SIG;
ROTATE2_BYTES :: 3 + BLINCS_KEY;
OWNER_HEAD :: 33;
MAX_OWNER_PROOF :: 48000; // An entry's length is a u16: the proof leaves room for the signature (at most 7856 bytes).

// signer_signature_bytes is the size of a checkpoint's signature, by who signs it.
signer_signature_bytes :: (s: Signer) -> int { return ifx s >= .Signing2 then BLINCS_SIG else crypto.SLHDSA_SIGNATURE_BYTES; }

MAX_ADDRESS :: 128;
MAX_BATCH :: 256;       // Entries in one checkpoint.
MAX_UPDATE :: 4096;     // Checkpoints in one update.
MAX_ENTRIES :: 1 << 32; // A history's size, so its MMR never has more than 32 peaks.
GENESIS_BYTES :: 1 + 4 * 32;
CHECKPOINT_BYTES :: 32 + 8 + 8 + 32 + 32 + 32 + 8 + 1;
SIGNED_BYTES :: CHECKPOINT_BYTES + crypto.SLHDSA_SIGNATURE_BYTES;

State :: struct {
	key: [4][32]u8; // By keys.Leaf. A native suite v2 identity has only the Policy one.
	address: [2][MAX_ADDRESS]u8; // IPv4, IPv6.
	address_count: [2]u8;
	certificate: [32]u8;
	policy_m: u8; // The threshold of the policy in force, from the history: it isn't in the state root.
	key2: [2][BLINCS_KEY]u8; // BLINCS-128 signing and recovery, once has2.
	has2: bool;   // Checkpoints are signed by BLINCS keys.
	native: bool; // Born suite v2 (Genesis2): there are no suite v1 keys.
	owner: [32]u8; // The owner's identity root, zeros for none. In the state root as "owner" only while set.
	floor: u8;     // The login floor, 0 for none. In the state root as "floor" only while set.
}

Checkpoint :: struct {
	root: [32]u8; // The identity's.
	sequence: u64;
	size: u64;    // Entries in the history.
	history: [32]u8;
	state: [32]u8;
	previous: [32]u8;
	expiry: s64;  // Unix ms after which it's no longer current.
	signer: Signer;
}

// A View is all that checking the next checkpoint needs: the last one, its history's peaks and its state.
View :: struct {
	checkpoint: Checkpoint;
	hash: [32]u8; // Zeros before the first.
	peaks: [32][32]u8; // Left (tallest) to right, as many as size has set bits.
	state: State;
	proof: bool; // An owner's proof log (load_proof): Owner entries are refused in it, so a proof never holds another proof.
}

Result :: enum u8 {
	Ok;
	Overridden;    // The recovery key signed a history other than the one held, which it replaced.
	Expired;       // Accepted, but the latest checkpoint has expired: the identity's record is stale.
	Malformed;
	Bad_Signature;
	Not_Extending; // A rollback or a fork: it doesn't grow the history held.
}

address :: (s: *State, family: int) -> string {
	i := ifx family == 6 then 1 else 0;
	return to_string(s.address[i].data, s.address_count[i]);
}

rotate_entry :: (leaf: keys.Leaf, key: [32]u8) -> []u8 {
	e := NewArray(34, u8,, temp);
	e[0], e[1] = xx Kind.Rotate, xx leaf;
	memcpy(e.data + 2, key.data, 32);
	return e;
}

address_entry :: (family: int, host_port: string) -> []u8 {
	e := NewArray(3 + host_port.count, u8,, temp);
	e[0], e[1], e[2] = xx Kind.Address, xx family, xx host_port.count;
	memcpy(e.data + 3, host_port.data, host_port.count);
	return e;
}

certificate_entry :: (hash: [32]u8) -> []u8 {
	e := NewArray(33, u8,, temp);
	e[0] = xx Kind.Certificate;
	memcpy(e.data + 1, hash.data, 32);
	return e;
}

genesis2_entry :: (signing_pub: []u8, recovery_pub: []u8, policy: [32]u8) -> []u8 {
	e := NewArray(GENESIS2_BYTES, u8,, temp);
	e[0], e[1] = xx Kind.Genesis2, xx Alg.BLINCS_128;
	memcpy(e.data + 2, signing_pub.data, BLINCS_KEY);
	memcpy(e.data + 2 + BLINCS_KEY, recovery_pub.data, BLINCS_KEY);
	memcpy(e.data + 2 + 2 * BLINCS_KEY, policy.data, 32);
	return e;
}

move2_entry :: (signing_pub: []u8, recovery_pub: []u8, signing_sig: []u8, recovery_sig: []u8) -> []u8 {
	e := NewArray(MOVE2_BYTES, u8,, temp);
	e[0], e[1] = xx Kind.Move2, xx Alg.BLINCS_128;
	memcpy(e.data + 2, signing_pub.data, BLINCS_KEY);
	memcpy(e.data + 2 + BLINCS_KEY, recovery_pub.data, BLINCS_KEY);
	memcpy(e.data + 2 + 2 * BLINCS_KEY, signing_sig.data, BLINCS_SIG);
	memcpy(e.data + 2 + 2 * BLINCS_KEY + BLINCS_SIG, recovery_sig.data, BLINCS_SIG);
	return e;
}

rotate2_entry :: (recovery: bool, pub: []u8) -> []u8 {
	e := NewArray(ROTATE2_BYTES, u8,, temp);
	e[0], e[1], e[2] = xx Kind.Rotate2, ifx recovery then cast(u8) 1 else cast(u8) 0, xx Alg.BLINCS_128;
	memcpy(e.data + 3, pub.data, BLINCS_KEY);
	return e;
}

floor_entry :: (value: int) -> []u8 {
	e := NewArray(2, u8,, temp);
	e[0], e[1] = xx Kind.Floor, xx value;
	return e;
}

// owner_entry names an owner for the first time (no approval: the recovery key's word alone); owner_change_entry
// replaces or clears (root of zeros) the one in force, with that owner's approval of owner_message(..., .Owner, root).
owner_entry :: (root: [32]u8) -> []u8 {
	e := NewArray(OWNER_HEAD, u8,, temp);
	e[0] = xx Kind.Owner;
	memcpy(e.data + 1, root.data, 32);
	return e;
}

owner_change_entry :: (root: [32]u8, proof: []u8, sig: []u8) -> []u8 {
	e := NewArray(OWNER_HEAD + 2 + proof.count + sig.count, u8,, temp);
	e[0] = xx Kind.Owner;
	memcpy(e.data + 1, root.data, 32);
	put_approval(e, OWNER_HEAD, proof, sig);
	return e;
}

rotate2_owned_entry :: (recovery: bool, pub: []u8, proof: []u8, sig: []u8) -> []u8 {
	e := NewArray(ROTATE2_BYTES + 2 + proof.count + sig.count, u8,, temp);
	e[0], e[1], e[2] = xx Kind.Rotate2Owned, ifx recovery then cast(u8) 1 else cast(u8) 0, xx Alg.BLINCS_128;
	memcpy(e.data + 3, pub.data, BLINCS_KEY);
	put_approval(e, ROTATE2_BYTES, proof, sig);
	return e;
}

put_approval :: (e: []u8, at: int, proof: []u8, sig: []u8) {
	e[at], e[at + 1] = xx (proof.count & 0xFF), xx (proof.count >> 8);
	memcpy(e.data + at + 2, proof.data, proof.count);
	memcpy(e.data + at + 2 + proof.count, sig.data, sig.count);
}

// owner_body_rotate is the body an owner approves in a Rotate2Owned entry: its bytes between the kind and the approval.
// An Owner entry's body is the 32-byte root it names.
owner_body_rotate :: (recovery: bool, pub: []u8) -> []u8 {
	b := NewArray(2 + pub.count, u8,, temp);
	b[0], b[1] = ifx recovery then cast(u8) 1 else cast(u8) 0, xx Alg.BLINCS_128;
	memcpy(b.data + 2, pub.data, pub.count);
	return b;
}

// owner_message is what the owner signs to approve an Owner or Rotate2Owned entry as the sequence-th checkpoint of the
// log of server_root: BLINCS signs it as it is, SLH-DSA with OWNER_CONTEXT again as its context. Bound to the sequence, so
// an approval isn't a standing permission.
owner_message :: (server_root: [32]u8, sequence: u64, kind: Kind, body: []u8) -> []u8 {
	m := NewArray(OWNER_CONTEXT.count + 32 + 8 + 1 + body.count, u8,, temp);
	p := m.data;
	memcpy(p, OWNER_CONTEXT.data, OWNER_CONTEXT.count); p += OWNER_CONTEXT.count;
	memcpy(p, server_root.data, 32); p += 32;
	for 0..7 { p[0] = xx ((sequence >> (8 * it)) & 0xFF); p += 1; }
	p[0] = xx kind; p += 1;
	memcpy(p, body.data, body.count);
	return m;
}

// verify_owner_sig checks sig over msg against the signing key the owner's own log (proof) names: a BLINCS key once the
// identity has them, else its SLH-DSA one.
verify_owner_sig :: (owner_root: [32]u8, proof: []u8, sig: []u8, msg: []u8) -> bool {
	l, ok := load_proof(owner_root, proof);
	if !ok return false;
	defer free_log(*l);
	s := *l.view.state;
	if s.has2 return sig.count == BLINCS_SIG && crypto.blincs_verify(s.key2[0], msg, sig);
	return sig.count == crypto.SLHDSA_SIGNATURE_BYTES && crypto.slhdsa_verify(s.key[keys.Leaf.Signing], OWNER_CONTEXT, msg, sig);
}

encode_checkpoint :: (checkpoint: Checkpoint) -> [CHECKPOINT_BYTES]u8 {
	c := checkpoint;
	b: [CHECKPOINT_BYTES]u8;
	at := 0;
	put :: (p: *void, n: int) #expand { memcpy(`b.data + `at, p, n); `at += n; }
	put(c.root.data, 32); put(*c.sequence, 8); put(*c.size, 8); put(c.history.data, 32); put(c.state.data, 32);
	put(c.previous.data, 32); put(*c.expiry, 8); put(*c.signer, 1);
	return b;
}

decode_checkpoint :: (b: []u8) -> Checkpoint, bool {
	c: Checkpoint;
	if b.count != CHECKPOINT_BYTES return c, false;
	at := 0;
	get :: (p: *void, n: int) #expand { memcpy(p, `b.data + `at, n); `at += n; }
	get(c.root.data, 32); get(*c.sequence, 8); get(*c.size, 8); get(c.history.data, 32); get(c.state.data, 32);
	get(c.previous.data, 32); get(*c.expiry, 8); get(*c.signer, 1);
	return c, c.signer <= .Recovery2 && c.size <= MAX_ENTRIES;
}

checkpoint_hash :: (c: Checkpoint) -> [32]u8 {
	b := encode_checkpoint(c);
	return crypto.blake3_derive(CHECKPOINT_CONTEXT, b);
}

// checkpoint_message is what a BLINCS key signs: the checkpoint's bytes under SIGNATURE_CONTEXT2 (BLINCS takes no context).
checkpoint_message :: (c: Checkpoint) -> []u8 {
	b := encode_checkpoint(c);
	m := NewArray(SIGNATURE_CONTEXT2.count + CHECKPOINT_BYTES, u8, false,, temp);
	memcpy(m.data, SIGNATURE_CONTEXT2.data, SIGNATURE_CONTEXT2.count);
	memcpy(m.data + SIGNATURE_CONTEXT2.count, b.data, CHECKPOINT_BYTES);
	return m;
}

history_root :: (peaks: [32][32]u8, size: u64) -> [32]u8 {
	n := popcount(size);
	bag: [32]u8;
	if n == 0 return bag;
	bag = peaks[n - 1];
	for < i: 0..n - 2 bag = node(NODE_CONTEXT, peaks[i], bag);
	b: [40]u8;
	s := size;
	memcpy(b.data, *s, 8);
	memcpy(b.data + 8, bag.data, 32);
	return crypto.blake3_derive(HISTORY_CONTEXT, b);
}

state_root :: (s: *State) -> [32]u8 {
	empty := empty_table();
	return smt(state_items(s), 0, *empty);
}

// A state proof: a bit per depth (MSB first), set where that depth's sibling isn't an empty subtree, then
// those siblings, deepest first.
State_Proof :: struct {
	bits: [32]u8;
	siblings: [..][32]u8;
}

// state_proof proves name's value in s, or that it has none. The siblings are in temp.
state_proof :: (s: *State, name: string) -> State_Proof {
	p: State_Proof;
	p.siblings.allocator = temp;
	empty := empty_table();
	items := state_items(s);
	key := crypto.blake3_derive(STATE_KEY_CONTEXT, xx name);
	for < d: 0..255 {
		other: [..]Item;
		other.allocator = temp;
		for items if bit(it.key, d) != bit(key, d) && same_prefix(it.key, key, d) array_add(*other, it);
		if !other continue;
		p.bits[d / 8] |= cast(u8) (0x80 >> (d % 8));
		array_add(*p.siblings, smt(other, d + 1, *empty));
	}
	return p;
}

// verify_state checks that name holds value under root or, with value empty, that it holds nothing.
verify_state :: (root: [32]u8, name: string, value: []u8, p: State_Proof) -> bool {
	empty := empty_table();
	key := crypto.blake3_derive(STATE_KEY_CONTEXT, xx name);
	h := ifx value.count then state_leaf(key, value) else empty[0];
	used := 0;
	for < d: 0..255 {
		sib := empty[255 - d];
		if p.bits[d / 8] & cast(u8) (0x80 >> (d % 8)) {
			if used >= p.siblings.count return false;
			sib = p.siblings[used];
			used += 1;
		}
		h = ifx bit(key, d) then node(STATE_NODE_CONTEXT, sib, h) else node(STATE_NODE_CONTEXT, h, sib);
	}
	return used == p.siblings.count && same32(h, root);
}

// apply checks c, its signature and its entries against v and, if they all hold, moves v to c.
apply :: (v: *View, c: Checkpoint, sig: []u8, entries: [][]u8) -> Result {
	if !same32(c.root, v.checkpoint.root) || c.sequence != v.checkpoint.sequence + 1 || !same32(c.previous, v.hash) return .Not_Extending;
	if entries.count > MAX_BATCH || c.size != v.checkpoint.size + cast(u64) entries.count return .Malformed;
	first := v.checkpoint.sequence == 0;
	n := v.*;
	if !step(*n, entries, c.signer, first) return .Malformed;
	if first && n.state.native {
		if !same32(suite2.native_root(n.state.key2[0], suite2.identity_leaf(.Recovery, n.state.key2[1]), suite2.identity_leaf(.Policy, n.state.key[keys.Leaf.Policy])), c.root) return .Malformed;
	} else if first {
		l: [4][32]u8;
		for 0..3 l[it] = keys.leaf_hash(xx it, n.state.key[it]);
		if !same32(keys.root_of(l), c.root) return .Malformed;
	}
	before := ifx first then *n.state else *v.state; // The genesis checkpoint rotates nothing.
	// Once an identity has BLINCS keys only they sign, and until then only SLH-DSA keys do.
	blincs := c.signer >= .Signing2;
	if blincs != before.has2 || sig.count != signer_signature_bytes(c.signer) return .Bad_Signature;
	if blincs {
		m := checkpoint_message(c);
		if !crypto.blincs_verify(before.key2[ifx c.signer == .Recovery2 then 1 else 0], m, sig) return .Bad_Signature;
	} else {
		signer := before.key[ifx c.signer == .Recovery then keys.Leaf.Recovery else .Signing];
		if !crypto.slhdsa_verify(signer, SIGNATURE_CONTEXT, encode_checkpoint(c), sig) return .Bad_Signature;
	}
	if !same32(history_root(n.peaks, n.checkpoint.size), c.history) || !same32(state_root(*n.state), c.state) return .Malformed;
	n.checkpoint, n.hash = c, checkpoint_hash(c);
	v.* = n;
	return .Ok;
}

// An identity's own log: every entry and signed checkpoint, kept to hand followers what they missed.
Log :: struct {
	view: View;
	entries: [..][]u8;
	signed: [..][]u8; // Each checkpoint's bytes, then its signature.
}

// create starts k's log with its genesis checkpoint, signed by the recovery key while k holds it.
create :: (k: keys.Keypair, expiry: s64) -> Log, bool {
	log: Log;
	log.view.checkpoint.root = k.root;
	g := NewArray(GENESIS_BYTES, u8,, temp);
	g[0] = xx Kind.Genesis;
	memcpy(g.data + 1, k.signing_pub.data, 32);
	memcpy(g.data + 33, k.exchange_pub.data, 32);
	memcpy(g.data + 65, k.recovery_pub.data, 32);
	memcpy(g.data + 97, k.policy.data, 32);
	add(*log, g);
	ok := ifx k.has_recovery then sign(*log, k.recovery, .Recovery, expiry) else sign(*log, k.signing, .Signing, expiry);
	return log, ok;
}

// genesis_leaves are the four public keys a suite v1 identity's root was made from (its log's first entry), which
// a rotated identity needs to prove its root. false for a log with no suite v1 genesis.
genesis_leaves :: (log: *Log) -> [4][32]u8, bool {
	l: [4][32]u8;
	if !log.entries.count || log.entries[0].count != GENESIS_BYTES || log.entries[0][0] != xx Kind.Genesis return l, false;
	for 0..3 memcpy(l[it].data, log.entries[0].data + 1 + 32 * it, 32);
	return l, true;
}

// create2 starts a native suite v2 identity's log with its genesis checkpoint, signed by its BLINCS signing key
// (k2.cache must be filled: suite2.identity_generate or identity_open does it).
create2 :: (k2: *suite2.Keys2, expiry: s64) -> Log, bool {
	log: Log;
	if k2.rotated return log, false;
	log.view.checkpoint.root = k2.root;
	zero: [32]u8;
	add(*log, genesis2_entry(k2.signing_pub, k2.recovery_pub, zero));
	ok := sign2(*log, k2.signing, k2.signing_pub, k2.cache, .Signing2, expiry);
	return log, ok;
}

// move_to_suite2 logs a suite v1 identity's move to the BLINCS keys of k2 (suite2.identity_rotate): a Move2 entry in
// a checkpoint k's SLH-DSA recovery key signs, which must be the log's current one. false, with the log unchanged,
// if it isn't allowed. From then on the log is extended with sign2.
move_to_suite2 :: (log: *Log, k: keys.Keypair, k2: suite2.Keys2, expiry: s64) -> bool {
	signing_pub, recovery_pub, signing_sig, recovery_sig, ok := suite2.rotated_parts(k2.cert);
	if !ok || !k.has_recovery || !same32(k2.root, log.view.checkpoint.root) return false;
	add(log, move2_entry(signing_pub, recovery_pub, signing_sig, recovery_sig));
	return sign(log, k.recovery, .Recovery, expiry);
}

// sync_log2 brings an identity's log in line with its BLINCS keys at startup: moves a suite v1 log to them when k2 is
// a rotation of it (k is that identity's suite v1 keys; unused for a native k2), checks the log names k2's keys, and
// renews a checkpoint near expiry with the BLINCS signing key, whose tree k2.cache must hold. "" or why not.
sync_log2 :: (dir: string, log: *Log, k: keys.Keypair, k2: *suite2.Keys2, now_ms: s64) -> string {
	if !same32(k2.root, log.view.checkpoint.root) return "The log is of another identity.";
	if !log.view.state.has2 {
		if !k2.rotated || !move_to_suite2(log, k, k2.*, now_ms + LOG_LIFETIME) return "The move to the new keys couldn't be logged.";
		if !save_log(dir, k2.root, log) return "The authority log couldn't be saved.";
	}
	s := *log.view.state;
	if memcmp(s.key2[0].data, k2.signing_pub.data, BLINCS_KEY) return "This identity's authority log names other new keys.";
	if log.view.checkpoint.expiry < now_ms + LOG_RENEW_WITHIN {
		if k2.cache.count != crypto.BLINCS_CACHE_BYTES || !sign2(log, k2.signing, k2.signing_pub, k2.cache, .Signing2, now_ms + LOG_LIFETIME) return "The authority log couldn't be renewed.";
		if !save_log(dir, k2.root, log) return "The authority log couldn't be saved.";
	}
	return "";
}

add :: (log: *Log, entry: []u8) { array_add(*log.entries, array_copy(entry)); }

// sign puts every entry added since the last checkpoint into a new one. SLH-DSA signing takes hundreds of
// milliseconds: batch changes, and keep it off the UI thread. false drops those entries.
sign :: (log: *Log, priv: [crypto.SLHDSA_PRIVATE_BYTES]u8, signer: Signer, expiry: s64) -> bool {
	if signer >= .Signing2 return false;
	none: [crypto.BLINCS_PRIVATE_BYTES]u8;
	return sign_with(log, signer, expiry, priv, none, .[], .[]);
}

// sign2 is sign for a BLINCS key (signer Signing2 or Recovery2), with its public key and, to make signing fast, the
// cached tree (BLINCS_CACHE_BYTES; empty works and takes seconds).
sign2 :: (log: *Log, priv: [crypto.BLINCS_PRIVATE_BYTES]u8, pub: []u8, cache: []u8, signer: Signer, expiry: s64) -> bool {
	if signer < .Signing2 return false;
	slh: [crypto.SLHDSA_PRIVATE_BYTES]u8;
	return sign_with(log, signer, expiry, slh, priv, pub, cache);
}

sign_with :: (log: *Log, signer: Signer, expiry: s64, priv: [crypto.SLHDSA_PRIVATE_BYTES]u8, priv2: [crypto.BLINCS_PRIVATE_BYTES]u8, pub2: []u8, cache: []u8) -> bool {
	from := cast(int) log.view.checkpoint.size;
	batch := array_view(log.entries, from, log.entries.count - from);
	v := log.view;
	c := Checkpoint.{root = v.checkpoint.root, sequence = v.checkpoint.sequence + 1, previous = v.hash, expiry = expiry, signer = signer};
	ok := step(*v, batch, signer, c.sequence == 1);
	sig: []u8;
	if ok {
		c.size, c.history, c.state = v.checkpoint.size, history_root(v.peaks, v.checkpoint.size), state_root(*v.state);
		if signer >= .Signing2 {
			s, sok := crypto.blincs_sign(priv2, pub2, checkpoint_message(c), cache);
			sig = NewArray(BLINCS_SIG, u8,, temp);
			memcpy(sig.data, s.data, BLINCS_SIG);
			ok = sok;
		} else {
			sig = crypto.slhdsa_sign(priv, SIGNATURE_CONTEXT, encode_checkpoint(c),, temp);
		}
		ok = ok && apply(*log.view, c, sig, batch) == .Ok;
	}
	if !ok {
		for log.entries if it_index >= from array_free(it);
		log.entries.count = from;
		return false;
	}
	b := encode_checkpoint(c);
	s := NewArray(CHECKPOINT_BYTES + sig.count, u8);
	memcpy(s.data, b.data, CHECKPOINT_BYTES);
	memcpy(s.data + CHECKPOINT_BYTES, sig.data, sig.count);
	array_add(*log.signed, s);
	return true;
}

free_log :: (log: *Log) {
	for log.entries array_free(it);
	for log.signed array_free(it);
	array_free(log.entries);
	array_free(log.signed);
	log.* = .{};
}

// rotate replaces one of k's keys (Signing, Exchange or Recovery) with a new one: a Rotate entry in a
// checkpoint the old recovery key signs, which k must still hold. On success k holds the new key and is
// marked rotated; on any failure k and the log are unchanged. Signing takes hundreds of milliseconds.
rotate :: (k: *keys.Keypair, log: *Log, leaf: keys.Leaf, expiry: s64) -> bool {
	if !k.has_recovery || leaf == .Policy return false;
	n := k.*;
	pub: [32]u8;
	if leaf == {
		case .Signing;  n.signing, n.signing_pub = crypto.slhdsa_generate(); pub = n.signing_pub;
		case .Exchange; n.exchange, n.exchange_pub = crypto.x25519_generate(); pub = n.exchange_pub;
		case .Recovery; n.recovery, n.recovery_pub = crypto.slhdsa_generate(); pub = n.recovery_pub;
	}
	add(log, rotate_entry(leaf, pub));
	if !sign(log, k.recovery, .Recovery, expiry) {
		crypto.zero(*n);
		return false;
	}
	n.rotated = true;
	crypto.zero(*k.signing); crypto.zero(*k.exchange); crypto.zero(*k.recovery);
	k.* = n;
	return true;
}

// policy_entry is the document of a Policy entry: threshold m of the given recovery keys.
policy_entry :: (m: int, recovery_keys: [][32]u8) -> []u8 {
	e := NewArray(4 + 32 * recovery_keys.count, u8,, temp);
	e[0], e[1], e[2] = xx Kind.Policy, 1, xx m;
	e[3] = xx recovery_keys.count;
	for recovery_keys memcpy(e.data + 4 + 32 * it_index, it.data, 32);
	return e;
}

// tighten_policy moves k to a stricter policy: m of its recovery key and `others`, signed by the recovery key.
// false, with k and the log unchanged, if the policy isn't stricter than the one in force or k has no
// recovery key. It doesn't change what signs checkpoints yet (see the format notes at the top).
tighten_policy :: (k: *keys.Keypair, log: *Log, m: int, others: [][32]u8, expiry: s64) -> bool {
	if !k.has_recovery || others.count + 1 > MAX_POLICY_KEYS return false;
	all: [..][32]u8;
	all.allocator = temp;
	array_add(*all, k.recovery_pub);
	for others array_add(*all, it);
	add(log, policy_entry(m, all));
	if !sign(log, k.recovery, .Recovery, expiry) return false;
	k.policy = log.view.state.key[keys.Leaf.Policy];
	k.rotated = true;
	return true;
}

// Persistence. An identity's log lives beside its key file as <dir>/<root>.log and <dir>/copy/<root>.log:
//     "fclogv1\n", update(log, 0), then BLAKE3 of everything before it.
// It holds only public data, so it isn't wrapped. The log of an identity that has never rotated can be
// remade from its keys; one that has rotated can't, so a missing or damaged one is an error, not a repair.
LOG_MAGIC :: "fclogv1\n";
DAY_MS :: 24 * 3600 * 1000;
LOG_LIFETIME :: 400 * DAY_MS;
LOG_RENEW_WITHIN :: 60 * DAY_MS;

Log_Status :: enum u8 { Ok; Missing; Damaged; }

save_log :: (dir: string, root: [32]u8, log: *Log) -> bool {
	body := update(log, 0);
	data := NewArray(8 + body.count + 32, u8,, temp);
	memcpy(data.data, LOG_MAGIC.data, 8);
	memcpy(data.data + 8, body.data, body.count);
	h := crypto.blake3(array_view(data, 0, 8 + body.count));
	memcpy(data.data + 8 + body.count, h.data, 32);
	ok := true;
	for sub: string.["", "/copy"] {
		d := tprint("%1%2", dir, sub);
		make_directory_if_it_does_not_exist(d, recursive = true);
		ok &&= keys.write_durable(tprint("%/%.log", d, keys.root_hex(root)), data);
	}
	return ok;
}

// read_log loads the log from either copy and repairs the other one.
read_log :: (dir: string, root: [32]u8) -> Log, Log_Status {
	name := tprint("%.log", keys.root_hex(root));
	main, copy := tprint("%/%", dir, name), tprint("%/copy/%", dir, name);
	a, sa := read_log_file(main, root);
	b, sb := read_log_file(copy, root);
	if sa == .Missing && sb == .Missing return a, .Missing;
	if sa == .Ok && sb == .Ok { free_log(*b); return a, .Ok; }
	if sa != .Ok && sb != .Ok { free_log(*a); free_log(*b); return .{}, .Damaged; }
	good := ifx sa == .Ok then *a else *b;
	if sa == .Damaged || sb == .Damaged {
		bad := ifx sa == .Ok then copy else main;
		make_directory_if_it_does_not_exist(tprint("%/trash", dir), recursive = true);
		file_move(bad, tprint("%/trash/%-damaged-%", dir, current_ms(), name));
	}
	save_log(dir, root, good);
	log := good.*;
	free_log(ifx sa == .Ok then *b else *a);
	return log, .Ok;
}

// open_log is an identity's log at startup: loaded and checked against k, renewed when its latest
// checkpoint nears expiry, or made for an identity that has none and never rotated. "" or why not.
open_log :: (dir: string, k: keys.Keypair, now_ms: s64) -> Log, string {
	log, st := read_log(dir, k.root);
	if st != .Ok {
		if st == .Damaged {
			make_directory_if_it_does_not_exist(tprint("%/trash", dir), recursive = true);
			for sub: string.["", "/copy"] {
				path := tprint("%1%2/%3.log", dir, sub, keys.root_hex(k.root));
				if file_exists(path) file_move(path, tprint("%/trash/%-damaged-%.log", dir, current_ms(), sub));
			}
		}
		if k.rotated return .{}, "This identity's authority log is missing or damaged, and it can't be remade after a key rotation.";
		ok: bool;
		log, ok = create(k, now_ms + LOG_LIFETIME);
		if !ok || !save_log(dir, k.root, *log) {
			free_log(*log);
			return .{}, "The authority log couldn't be made or saved.";
		}
		return log, "";
	}
	s := *log.view.state;
	if memcmp(s.key[keys.Leaf.Signing].data, k.signing_pub.data, 32) || memcmp(s.key[keys.Leaf.Exchange].data, k.exchange_pub.data, 32)
		|| memcmp(s.key[keys.Leaf.Recovery].data, k.recovery_pub.data, 32) || memcmp(s.key[keys.Leaf.Policy].data, k.policy.data, 32) {
		free_log(*log);
		return .{}, "This identity's authority log doesn't match its keys.";
	}
	if !s.has2 && log.view.checkpoint.expiry < now_ms + LOG_RENEW_WITHIN && sign(*log, k.signing, .Signing, now_ms + LOG_LIFETIME) save_log(dir, k.root, *log);
	return log, "";
}

// A device certificate (FEDERATED.md §5 capability rules): the identity's signing key vouches for one device
// key for a few weeks. It adds a device, and rotates nothing: capabilities are a bit set that never has
// the add-device, rotate or transfer bits, and every verifier refuses a certificate that does. There are no
// revoke records, so a lost device dies at its expiry; the issuer renews certificates of devices it still
// trusts before then. Algorithm IDs say how a key and a signature are made, so a new suite adds an ID
// without changing this format. The format, frozen:
//     version 1, root[32], signature algorithm, device key algorithm, device key length (u8), device key,
//     capabilities (u32 LE), issued (s64 LE ms), expiry (s64 LE ms), then the signature over those bytes
//     under DEVICE_CONTEXT, as long as the signature algorithm says.
Alg :: enum u8 {
	None :: 0;
	SLH_DSA_SHA2_128S :: 1; // 32-byte public keys, 7856-byte signatures: the identity's signing key today.
	BLINCS_128 :: 2; // 48-byte public keys, 6656-byte signatures: suite v2's signing key, and a new device's own key. Signs DEVICE_CONTEXT then the body, as BLINCS has no context.
	ED25519 :: 3; // A device's own signing key (E2E 8), before suite v2: those certificates stay valid.
}

CAP_LOGIN :: 1 << 0;         // Log in to servers as the identity.
CAP_SIGN_MESSAGES :: 1 << 1;
CAP_READ_DMS :: 1 << 2;      // Hold the identity's E2E sessions.
CAP_ALLOWED :: CAP_LOGIN | CAP_SIGN_MESSAGES | CAP_READ_DMS;
CAP_ADD_DEVICES :: 1 << 29;  // Never granted: these three are named so no one assigns them.
CAP_ROTATE :: 1 << 30;
CAP_TRANSFER :: 1 << 31;

DEVICE_DEFAULT_LIFETIME :: 28 * DAY_MS;
DEVICE_MAX_LIFETIME :: 56 * DAY_MS;
DEVICE_RENEW_WITHIN :: 10 * DAY_MS;
DEVICE_SKEW :: 5 * 60 * 1000;
MAX_DEVICE_KEY :: 64;

Device_Cert :: struct {
	root: [32]u8;
	signature_alg: Alg;
	device_alg: Alg;
	device_key: [MAX_DEVICE_KEY]u8;
	device_key_count: int;
	capabilities: u32;
	issued: s64;
	expiry: s64;
}

Cert_Result :: enum u8 { Ok; Malformed; Unknown_Algorithm; Forbidden; Too_Long; Wrong_Identity; Not_Yet; Expired; Bad_Signature; }

signature_bytes :: (alg: Alg) -> int {
	if alg == .SLH_DSA_SHA2_128S return crypto.SLHDSA_SIGNATURE_BYTES;
	if alg == .BLINCS_128 return BLINCS_SIG;
	return 0;
}

// issue_device_cert signs a certificate in context.allocator with k's signing key, which takes hundreds of
// milliseconds. Empty if the capabilities aren't all allowed, the lifetime is out of range, or the key
// doesn't fit.
issue_device_cert :: (k: keys.Keypair, device_alg: Alg, device_key: []u8, capabilities: u32, now_ms: s64, lifetime_ms := DEVICE_DEFAULT_LIFETIME) -> []u8 {
	out, body_n := device_cert_body(k.root, .SLH_DSA_SHA2_128S, device_alg, device_key, capabilities, now_ms, lifetime_ms);
	if !out.count return .[];
	sig := crypto.slhdsa_sign(k.signing, DEVICE_CONTEXT, array_view(out, 0, body_n),, temp);
	if sig.count != crypto.SLHDSA_SIGNATURE_BYTES {
		array_free(out);
		return .[];
	}
	memcpy(out.data + body_n, sig.data, sig.count);
	return out;
}

// issue_device_cert2 is issue_device_cert for an identity with BLINCS keys (k2's tree must be filled: suite2.identity_open).
// A device's own key may be BLINCS-128 too, for new devices.
issue_device_cert2 :: (k2: *suite2.Keys2, device_alg: Alg, device_key: []u8, capabilities: u32, now_ms: s64, lifetime_ms := DEVICE_DEFAULT_LIFETIME) -> []u8 {
	out, body_n := device_cert_body(k2.root, .BLINCS_128, device_alg, device_key, capabilities, now_ms, lifetime_ms);
	if !out.count return .[];
	sig, ok := crypto.blincs_sign(k2.signing, k2.signing_pub, device_message(array_view(out, 0, body_n)), k2.cache);
	if !ok {
		array_free(out);
		return .[];
	}
	memcpy(out.data + body_n, sig.data, BLINCS_SIG);
	return out;
}

// device_message is what a BLINCS key signs in a device certificate: DEVICE_CONTEXT, then the body.
device_message :: (body: []u8) -> []u8 {
	m := NewArray(DEVICE_CONTEXT.count + body.count, u8, false,, temp);
	memcpy(m.data, DEVICE_CONTEXT.data, DEVICE_CONTEXT.count);
	memcpy(m.data + DEVICE_CONTEXT.count, body.data, body.count);
	return m;
}

// device_cert_body makes a certificate's bytes with room for its signature, in context.allocator, and its signed length.
device_cert_body :: (root: [32]u8, sig_alg: Alg, device_alg: Alg, device_key: []u8, capabilities: u32, now_ms: s64, lifetime_ms: s64) -> []u8, int {
	if capabilities & ~cast(u32) CAP_ALLOWED || !capabilities || lifetime_ms <= 0 || lifetime_ms > DEVICE_MAX_LIFETIME return .[], 0;
	if (device_alg != .SLH_DSA_SHA2_128S && device_alg != .ED25519 && device_alg != .BLINCS_128) || device_key.count == 0 || device_key.count > MAX_DEVICE_KEY return .[], 0;
	n := device_key.count;
	body_n := 36 + n + 4 + 8 + 8;
	out := NewArray(body_n + signature_bytes(sig_alg), u8, false);
	out[0] = 1;
	memcpy(out.data + 1, root.data, 32);
	out[33], out[34], out[35] = xx sig_alg, xx device_alg, xx n;
	memcpy(out.data + 36, device_key.data, n);
	issued, expiry := now_ms, now_ms + lifetime_ms;
	memcpy(out.data + 36 + n, *capabilities, 4);
	memcpy(out.data + 40 + n, *issued, 8);
	memcpy(out.data + 48 + n, *expiry, 8);
	return out, body_n;
}

// parse_device_cert reads a certificate without checking its signature; body is the signed prefix.
parse_device_cert :: (data: []u8) -> Device_Cert, []u8, []u8, Cert_Result {
	c: Device_Cert;
	if data.count < 1 + 32 + 3 || data[0] != 1 return c, .[], .[], .Malformed;
	memcpy(c.root.data, data.data + 1, 32);
	c.signature_alg, c.device_alg = xx data[33], xx data[34];
	n := cast(int) data[35];
	if n == 0 || n > MAX_DEVICE_KEY return c, .[], .[], .Malformed;
	body_n := 36 + n + 4 + 8 + 8;
	if data.count < body_n return c, .[], .[], .Malformed;
	if c.signature_alg != .SLH_DSA_SHA2_128S && c.signature_alg != .BLINCS_128 return c, .[], .[], .Unknown_Algorithm;
	if c.device_alg != .SLH_DSA_SHA2_128S && c.device_alg != .ED25519 && c.device_alg != .BLINCS_128 return c, .[], .[], .Unknown_Algorithm;
	if data.count != body_n + signature_bytes(c.signature_alg) return c, .[], .[], .Malformed;
	memcpy(c.device_key.data, data.data + 36, n);
	c.device_key_count = n;
	memcpy(*c.capabilities, data.data + 36 + n, 4);
	memcpy(*c.issued, data.data + 40 + n, 8);
	memcpy(*c.expiry, data.data + 48 + n, 8);
	return c, array_view(data, 0, body_n), array_view(data, body_n, data.count - body_n), .Ok;
}

// verify_device_cert checks a certificate against the signing key the identity's state holds (the log's
// View.state.key for Signing) at now_ms.
verify_device_cert :: (data: []u8, root: [32]u8, signing_pub: [32]u8, now_ms: s64) -> Device_Cert, Cert_Result {
	c, r := verify_device_cert_key(data, root, signing_pub, now_ms);
	return c, r;
}

// verify_device_cert_state checks a certificate against the signing key its own algorithm names in an identity's
// state: the SLH-DSA one, or the BLINCS one once the identity has moved.
verify_device_cert_state :: (data: []u8, root: [32]u8, s: *State, now_ms: s64) -> Device_Cert, Cert_Result {
	key: []u8 = s.key[keys.Leaf.Signing];
	if data.count > 33 && data[33] == xx Alg.BLINCS_128 key = s.key2[0];
	c, r := verify_device_cert_key(data, root, key, now_ms);
	return c, r;
}

// verify_device_cert_key is verify_device_cert for a signing key of either algorithm; its length must fit the certificate's.
verify_device_cert_key :: (data: []u8, root: [32]u8, signing_pub: []u8, now_ms: s64) -> Device_Cert, Cert_Result {
	c, body, sig, r := parse_device_cert(data);
	if r != .Ok return c, r;
	if !same32(c.root, root) return c, .Wrong_Identity;
	if c.capabilities & ~cast(u32) CAP_ALLOWED || !c.capabilities return c, .Forbidden;
	if c.expiry <= c.issued || c.expiry - c.issued > DEVICE_MAX_LIFETIME return c, .Too_Long;
	if c.signature_alg == .BLINCS_128 {
		if signing_pub.count != BLINCS_KEY || !crypto.blincs_verify(signing_pub, device_message(body), sig) return c, .Bad_Signature;
	} else if signing_pub.count != 32 || !crypto.slhdsa_verify(signing_pub, DEVICE_CONTEXT, body, sig) {
		return c, .Bad_Signature;
	}
	if c.issued > now_ms + DEVICE_SKEW return c, .Not_Yet;
	if c.expiry <= now_ms return c, .Expired;
	return c, .Ok;
}

device_cert_needs_renewal :: (c: Device_Cert, now_ms: s64) -> bool {
	return c.expiry - now_ms < DEVICE_RENEW_WITHIN;
}

// renew_device_cert re-issues a certificate that is near expiry, for the same device and capabilities (never
// more), and returns the old bytes unchanged when it isn't due. Empty if the old one isn't valid.
renew_device_cert :: (k: keys.Keypair, cert: []u8, now_ms: s64) -> []u8 {
	c, r := verify_device_cert(cert, k.root, k.signing_pub, now_ms);
	if r != .Ok return .[];
	if !device_cert_needs_renewal(c, now_ms) return cert;
	return issue_device_cert(k, c.device_alg, array_view(c.device_key, 0, c.device_key_count), c.capabilities, now_ms);
}

// A computer's own device state for one identity: a device key and the certificate the identity's signing key
// issued for it, kept as <dir>/device/<root>.dev and wrapped like a key file. Only the certificate is public. It
// isn't precious (a new device key does as well), so a damaged file is set aside and remade. Two layouts, each
// ending with BLAKE3 of everything before it:
//     "fcdevv1\n", the Ed25519 key (64 bytes), a u16 certificate length, the certificate.
//     "fcdevv2\n", the BLINCS-128 private key (64 bytes), its public key (u8 length, then it), a u16 certificate
//     length, the certificate. New devices use it once their identity has BLINCS keys; a v1 file stays readable.
DEVICE_MAGIC :: "fcdevv1\n";
DEVICE_MAGIC2 :: "fcdevv2\n";

// open_device makes the device key and certificate on first use and renews the certificate when fewer than
// DEVICE_RENEW_WITHIN remain, or remakes it when it no longer verifies (expired, or the identity's signing key
// rotated). It returns the current certificate, and "" or why not. Signing takes hundreds of milliseconds, so
// call it off the UI thread, and not twice at once for one identity.
//
// With k2 (an identity's BLINCS keys, its tree filled) a new device key is BLINCS-128 and its certificate is signed
// by the BLINCS signing key; a device made before, with an Ed25519 key, is set aside beside its file (still
// verifiable, since nothing is deleted) and replaced, as an old signing key signs nothing new. Without k2 a
// BLINCS device is left alone and returned as it is.
open_device :: (dir: string, k: keys.Keypair, now_ms: s64, k2: *suite2.Keys2 = null) -> Device_Cert, string {
	path := tprint("%/device/%.dev", dir, keys.root_hex(k.root));
	priv: [64]u8;
	pub: [64]u8;
	pub_n := 0;
	dev_alg := Alg.None;
	defer crypto.zero(*priv);
	cert: []u8;
	defer array_free(cert);
	have := false;
	if file_exists(path) {
		data, ok := read_entire_file(path, log_errors = false);
		defer { crypto.zero(cast([]u8) data); free(data); }
		if !ok return .{}, "The device file can't be read.";
		plain, uok := keys.unwrap_secret(cast([]u8) data);
		defer if plain.data != data.data { crypto.zero(plain); array_free(plain); }
		if !uok return .{}, "This computer user can't unlock the device file.";
		n, cert_at := 0, 0;
		if plain.count >= 8 + 64 + 2 + 32 && to_string(plain.data, 8) == DEVICE_MAGIC {
			n = (cast(int) plain[72]) | ((cast(int) plain[73]) << 8);
			cert_at = 74;
			have = plain.count == 74 + n + 32;
			if have { dev_alg = .ED25519; pub_n = 32; memcpy(pub.data, plain.data + 40, 32); }
		} else if plain.count >= 8 + 64 + 1 + 2 + 32 && to_string(plain.data, 8) == DEVICE_MAGIC2 {
			pub_n = cast(int) plain[72];
			if pub_n == BLINCS_KEY && plain.count >= 8 + 64 + 1 + pub_n + 2 + 32 {
				n = (cast(int) plain[73 + pub_n]) | ((cast(int) plain[74 + pub_n]) << 8);
				cert_at = 75 + pub_n;
				have = plain.count == cert_at + n + 32;
				if have { dev_alg = .BLINCS_128; memcpy(pub.data, plain.data + 73, pub_n); }
			}
		}
		have = have && same32(crypto.blake3(array_view(plain, 0, plain.count - 32)), (cast(*[32]u8) (plain.data + plain.count - 32)).*);
		if have {
			memcpy(priv.data, plain.data + 8, 64);
			cert = array_copy(array_view(plain, cert_at, n));
		} else {
			file_move(path, tprint("%.damaged-%", path, now_ms));
		}
	}
	use2 := k2 != null && k2.cache.count == crypto.BLINCS_CACHE_BYTES && k2.cert.count > 0;
	if have && dev_alg == .BLINCS_128 && !use2 {
		c, _, _, r := parse_device_cert(cert);
		return c, ifx r == .Ok then "" else "The device certificate doesn't verify.";
	}
	if have && use2 && dev_alg != .BLINCS_128 {
		file_move(path, tprint("%.ed25519-%", path, now_ms));
		have = false;
	}
	fresh := !have;
	if !have {
		if use2 {
			bpriv, bpub := crypto.blincs_generate();
			priv = bpriv;
			dev_alg = .BLINCS_128;
			pub_n = BLINCS_KEY;
			memcpy(pub.data, bpub.data, BLINCS_KEY);
		} else {
			epriv, epub := crypto.ed25519_generate();
			priv = epriv;
			dev_alg = .ED25519;
			pub_n = 32;
			memcpy(pub.data, epub.data, 32);
		}
	}
	verify :: (cert: []u8) -> Device_Cert, Cert_Result #expand {
		key: []u8 = `k.signing_pub;
		if `use2 key = `k2.signing_pub;
		c, r := verify_device_cert_key(cert, `k.root, key, `now_ms);
		return c, r;
	}
	c, r := verify(cert);
	if r != .Ok || !have || memcmp(c.device_key.data, pub.data, pub_n) || c.device_key_count != pub_n {
		array_free(cert);
		cert = ifx use2 then issue_device_cert2(k2, dev_alg, array_view(pub, 0, pub_n), CAP_ALLOWED, now_ms) else issue_device_cert(k, dev_alg, array_view(pub, 0, pub_n), CAP_ALLOWED, now_ms);
		fresh = true;
	} else if device_cert_needs_renewal(c, now_ms) {
		renewed := ifx use2 then issue_device_cert2(k2, dev_alg, array_view(pub, 0, pub_n), c.capabilities, now_ms) else renew_device_cert(k, cert, now_ms);
		if renewed.count {
			array_free(cert);
			cert = renewed;
			fresh = true;
		}
	}
	if !cert.count return .{}, "The device certificate couldn't be made.";
	if fresh {
		v2 := dev_alg == .BLINCS_128;
		head := ifx v2 then 8 + 64 + 1 + pub_n + 2 else 74;
		plain := NewArray(head + cert.count + 32, u8, false);
		defer { crypto.zero(plain); array_free(plain); }
		memcpy(plain.data, (ifx v2 then DEVICE_MAGIC2 else DEVICE_MAGIC).data, 8);
		memcpy(plain.data + 8, priv.data, 64);
		at := 72;
		if v2 { plain[at] = xx pub_n; memcpy(plain.data + at + 1, pub.data, pub_n); at += 1 + pub_n; }
		plain[at], plain[at + 1] = xx (cert.count & 0xFF), xx (cert.count >> 8);
		memcpy(plain.data + at + 2, cert.data, cert.count);
		h := crypto.blake3(array_view(plain, 0, plain.count - 32));
		memcpy(plain.data + plain.count - 32, h.data, 32);
		wrapped, wok := keys.wrap_secret(plain);
		defer if wrapped.data != plain.data { crypto.zero(wrapped); array_free(wrapped); }
		make_directory_if_it_does_not_exist(tprint("%/device", dir), recursive = true);
		if !wok || !keys.write_durable(path, wrapped) return .{}, "The device key couldn't be written to disk.";
	}
	c, r = verify(cert);
	return c, ifx r == .Ok then "" else "The device certificate doesn't verify.";
}

// update is what a follower holding sequence `after` (0: nothing) lacks: every later checkpoint, each with
// its entries, in temp. The format: a u16 count, then each signed checkpoint, a u16 entry count and each
// entry (u16 length). load reads update(log, 0) back.
update :: (log: *Log, after: u64) -> []u8 { return update_to(log, after, log.signed.count); }

// update_v1 is update(log, 0) cut before the first checkpoint that holds a suite 2 entry or is signed by a suite 2
// key: the history a server that predates suite 2 can read (FEDERATED.md 16.9).
update_v1 :: (log: *Log) -> []u8 {
	end, start := 0, 0;
	for log.signed {
		c := decode_checkpoint(array_view(it, 0, CHECKPOINT_BYTES));
		if c.signer >= .Signing2 break;
		bad := false;
		for e: array_view(log.entries, start, cast(int) c.size - start) if e.count && e[0] >= xx Kind.Genesis2 bad = true;
		if bad break;
		start = cast(int) c.size;
		end = it_index + 1;
	}
	return update_to(log, 0, end);
}

update_to :: (log: *Log, after: u64, until: int) -> []u8 {
	out: [..]u8;
	out.allocator = temp;
	add_u16 :: (v: int) #expand { array_add(*`out, xx (v & 0xFF)); array_add(*`out, xx ((v >> 8) & 0xFF)); }
	from := cast(int) min(after, cast(u64) until);
	add_u16(until - from);
	start := 0;
	for log.signed {
		if it_index >= until break;
		c := decode_checkpoint(array_view(it, 0, CHECKPOINT_BYTES));
		end := cast(int) c.size;
		if it_index >= from {
			array_add(*out, ..it);
			add_u16(end - start);
			for e: array_view(log.entries, start, end - start) { add_u16(e.count); array_add(*out, ..e); }
		}
		start = end;
	}
	return out;
}

// load rebuilds an identity's log from update(log, 0), checking every checkpoint as a follower does.
load :: (root: [32]u8, data: []u8) -> Log, bool {
	log, ok := load_with(root, data, false);
	return log, ok;
}

// load_proof is load for a log offered as proof of an owner's key: it may not itself carry owner approvals.
load_proof :: (root: [32]u8, data: []u8) -> Log, bool {
	log, ok := load_with(root, data, true);
	return log, ok;
}

load_with :: (root: [32]u8, data: []u8, proof: bool) -> Log, bool {
	log: Log;
	log.view.checkpoint.root = root;
	log.view.proof = proof;
	items, ok := parse_update(data);
	if !ok || !items return log, false;
	for items {
		if apply(*log.view, it.checkpoint, it.signature, it.entries) != .Ok { free_log(*log); return log, false; }
		for e: it.entries add(*log, e);
		b := encode_checkpoint(it.checkpoint);
		s := NewArray(CHECKPOINT_BYTES + it.signature.count, u8);
		memcpy(s.data, b.data, CHECKPOINT_BYTES);
		memcpy(s.data + CHECKPOINT_BYTES, it.signature.data, it.signature.count);
		array_add(*log.signed, s);
	}
	return log, true;
}

// A Follower is what a client keeps per identity it trusts: the last checkpoint it accepted, and the last
// one the recovery key signed (or the genesis), from which only the recovery key may branch.
Follower :: struct {
	current: View;
	anchor: View;
}

follow :: (root: [32]u8) -> Follower {
	f: Follower;
	f.current.checkpoint.root, f.anchor.checkpoint.root = root, root;
	return f;
}

// accept checks an update and moves f to its latest checkpoint. It must extend what f holds; failing that,
// a history the recovery key signed from f's anchor replaces it, which is how an owner takes back an
// identity whose everyday key was stolen. Anything else is a rollback or a fork, and changes nothing.
// Each signature takes milliseconds to check: keep it off the UI thread.
accept :: (f: *Follower, data: []u8, now_ms: s64) -> Result {
	items, ok := parse_update(data);
	if !ok return .Malformed;
	result := extend(*f.current, *f.anchor, items, false);
	if result == .Not_Extending {
		v, a := f.anchor, f.anchor;
		result = extend(*v, *a, items, true);
		if result != .Ok return result;
		f.current, f.anchor, result = v, a, Result.Overridden;
	}
	if result <= .Overridden && f.current.checkpoint.expiry < now_ms return .Expired;
	return result;
}

#scope_file

Item :: struct {
	key: [32]u8;
	leaf: [32]u8;
}

Update_Item :: struct {
	checkpoint: Checkpoint;
	signature: []u8;
	entries: [][]u8;
}

// step applies entries to n: the state they set and the history they grow. false on any entry that is
// malformed or not allowed where it is.
step :: (n: *View, entries: [][]u8, signer: Signer, first: bool) -> bool {
	if first {
		if !entries.count || !entries[0].count return false;
		g := entries[0];
		if !(g[0] == xx Kind.Genesis && g.count == GENESIS_BYTES) && !(g[0] == xx Kind.Genesis2 && g.count == GENESIS2_BYTES) return false;
	}
	none: [32]u8;
	for e: entries {
		if !e.count return false;
		if cast(Kind) e[0] == {
			case .Genesis;
				if !first || it_index != 0 return false;
				for 0..3 memcpy(n.state.key[it].data, e.data + 1 + 32 * it, 32);
				n.state.policy_m = ifx same32(n.state.key[keys.Leaf.Policy], none) then cast(u8) 1 else cast(u8) 255;
			case .Genesis2;
				if !first || it_index != 0 || e[1] != xx Alg.BLINCS_128 return false;
				memcpy(n.state.key2[0].data, e.data + 2, BLINCS_KEY);
				memcpy(n.state.key2[1].data, e.data + 2 + BLINCS_KEY, BLINCS_KEY);
				memcpy(n.state.key[keys.Leaf.Policy].data, e.data + 2 + 2 * BLINCS_KEY, 32);
				n.state.policy_m = ifx same32(n.state.key[keys.Leaf.Policy], none) then cast(u8) 1 else cast(u8) 255;
				n.state.has2, n.state.native = true, true;
			case .Move2;
				if e.count != MOVE2_BYTES || e[1] != xx Alg.BLINCS_128 || signer != .Recovery || first || n.state.has2 || !same32(n.state.key[keys.Leaf.Policy], none) return false;
				signing_pub := array_view(e, 2, BLINCS_KEY);
				recovery_pub := array_view(e, 2 + BLINCS_KEY, BLINCS_KEY);
				m := suite2.rotate_message(n.checkpoint.root, signing_pub, recovery_pub);
				if !crypto.blincs_verify(signing_pub, m, array_view(e, 2 + 2 * BLINCS_KEY, BLINCS_SIG)) return false;
				if !crypto.blincs_verify(recovery_pub, m, array_view(e, 2 + 2 * BLINCS_KEY + BLINCS_SIG, BLINCS_SIG)) return false;
				memcpy(n.state.key2[0].data, signing_pub.data, BLINCS_KEY);
				memcpy(n.state.key2[1].data, recovery_pub.data, BLINCS_KEY);
				n.state.has2 = true;
			case .Rotate2;
				if e.count != ROTATE2_BYTES || e[1] > 1 || e[2] != xx Alg.BLINCS_128 || signer != .Recovery2 || first || !n.state.has2 || !same32(n.state.owner, none) return false;
				memcpy(n.state.key2[e[1]].data, e.data + 3, BLINCS_KEY);
			case .Rotate2Owned;
				if e.count < ROTATE2_BYTES + 2 || e[1] > 1 || e[2] != xx Alg.BLINCS_128 || signer != .Recovery2 || first || !n.state.has2 || n.proof return false;
				if same32(n.state.owner, none) || !owner_approved(n, e, ROTATE2_BYTES, .Rotate2Owned) return false;
				memcpy(n.state.key2[e[1]].data, e.data + 3, BLINCS_KEY);
			case .Floor;
				if e.count != 2 || first || e[1] <= n.state.floor return false;
				n.state.floor = e[1];
			case .Owner;
				if e.count < OWNER_HEAD || signer != .Recovery2 || first || !n.state.has2 || n.proof return false;
				root: [32]u8;
				memcpy(root.data, e.data + 1, 32);
				if same32(n.state.owner, none) {
					if e.count != OWNER_HEAD || same32(root, none) return false;
				} else if !owner_approved(n, e, OWNER_HEAD, .Owner) {
					return false;
				}
				n.state.owner = root;
			case .Rotate;
				if e.count != 34 || e[1] > xx keys.Leaf.Recovery || signer != .Recovery || first || n.state.has2 return false;
				memcpy(n.state.key[e[1]].data, e.data + 2, 32);
			case .Address;
				if e.count < 3 || (e[1] != 4 && e[1] != 6) || e[2] > MAX_ADDRESS || e.count != 3 + cast(int) e[2] return false;
				for 3..e.count - 1 if e[it] < 0x20 || e[it] > 0x7E return false;
				i := ifx e[1] == 6 then 1 else 0;
				memcpy(n.state.address[i].data, e.data + 3, e[2]);
				n.state.address_count[i] = e[2];
			case .Certificate;
				if e.count != 33 return false;
				memcpy(n.state.certificate.data, e.data + 1, 32);
			case .Policy;
				if first || signer != .Recovery || n.state.has2 || e.count < 4 || e[1] != 1 return false;
				m, count := cast(int) e[2], cast(int) e[3];
				if count > MAX_POLICY_KEYS || e.count != 4 + 32 * count || m < 2 || m > count || m <= cast(int) n.state.policy_m return false;
				mine := false;
				for 0..count - 1 if memcmp(e.data + 4 + 32 * it, n.state.key[keys.Leaf.Recovery].data, 32) == 0 mine = true;
				if !mine return false;
				n.state.key[keys.Leaf.Policy] = crypto.blake3_derive(POLICY_CONTEXT, array_view(e, 1, e.count - 1));
				n.state.policy_m = xx m;
			case;
				return false;
		}
		if n.checkpoint.size >= MAX_ENTRIES return false;
		append_leaf(n, e);
	}
	return true;
}

// owner_approved checks the approval at e[at...] (proof length, proof, signature) of the entry e against the owner in n's state,
// for the checkpoint n's next one will be.
owner_approved :: (n: *View, e: []u8, at: int, kind: Kind) -> bool {
	if e.count < at + 2 return false;
	plen := (cast(int) e[at]) | ((cast(int) e[at + 1]) << 8);
	if plen > MAX_OWNER_PROOF || e.count < at + 2 + plen return false;
	proof := array_view(e, at + 2, plen);
	sig := array_view(e, at + 2 + plen, e.count - (at + 2 + plen));
	m := owner_message(n.checkpoint.root, n.checkpoint.sequence + 1, kind, array_view(e, 1, at - 1));
	return verify_owner_sig(n.state.owner, proof, sig, m);
}

// append_leaf adds an entry to the history: equal-height peaks merge, as a binary counter carries.
append_leaf :: (v: *View, entry: []u8) {
	cur := crypto.blake3_derive(LEAF_CONTEXT, entry);
	n := popcount(v.checkpoint.size);
	s := v.checkpoint.size;
	while s & 1 { n -= 1; cur = node(NODE_CONTEXT, v.peaks[n], cur); s >>= 1; }
	v.peaks[n] = cur;
	v.checkpoint.size += 1;
}

// extend applies the items after v's checkpoint to copies of v and its anchor, and keeps them only if all
// hold. With need_recovery, one of them must be the recovery key's.
extend :: (v: *View, anchor: *View, items: []Update_Item, need_recovery: bool) -> Result {
	start := 0;
	if v.checkpoint.sequence {
		start = -1;
		for items if same32(checkpoint_hash(it.checkpoint), v.hash) { start = it_index + 1; break; }
		if start < 0 && items.count && items[0].checkpoint.sequence == v.checkpoint.sequence + 1 start = 0;
		if start < 0 return .Not_Extending;
	}
	n, a := v.*, anchor.*;
	recovered := false;
	for i: start..items.count - 1 {
		x := items[i];
		r := apply(*n, x.checkpoint, x.signature, x.entries);
		if r != .Ok return r;
		if x.checkpoint.signer == .Recovery || x.checkpoint.signer == .Recovery2 || x.checkpoint.sequence == 1 { a = n; recovered = true; }
	}
	if need_recovery && !recovered return .Not_Extending;
	v.*, anchor.* = n, a;
	return .Ok;
}

// parse_update reads an update without copying: its signatures and entries point into data.
parse_update :: (data: []u8) -> []Update_Item, bool {
	r := data;
	ok := true;
	bytes :: (n: int) -> []u8 #expand {
		if n > `r.count { `ok = false; return .[]; }
		v := array_view(`r, 0, n);
		`r.data += n; `r.count -= n;
		return v;
	}
	get_u16 :: () -> int #expand { b := bytes(2); return ifx b.count then b[0] | ((cast(int) b[1]) << 8) else 0; }
	n := get_u16();
	if !ok || n > MAX_UPDATE return .[], false;
	items := NewArray(n, Update_Item,, temp);
	for * items {
		c: bool;
		it.checkpoint, c = decode_checkpoint(bytes(CHECKPOINT_BYTES));
		it.signature = bytes(signer_signature_bytes(it.checkpoint.signer));
		m := get_u16();
		if !ok || !c || m > MAX_BATCH return .[], false;
		it.entries = NewArray(m, []u8,, temp);
		for * e: it.entries e.* = bytes(get_u16());
		if !ok return .[], false;
	}
	return items, r.count == 0;
}

state_items :: (s: *State) -> []Item {
	items: [..]Item;
	items.allocator = temp;
	put :: (name: string, value: []u8) #expand {
		k := crypto.blake3_derive(STATE_KEY_CONTEXT, xx name);
		array_add(*`items, .{k, state_leaf(k, value)});
	}
	if !s.native {
		put("key/signing", s.key[0]);
		put("key/exchange", s.key[1]);
		put("key/recovery", s.key[2]);
	}
	put("key/policy", s.key[3]);
	if s.has2 {
		v: [1 + BLINCS_KEY]u8;
		v[0] = xx Alg.BLINCS_128;
		memcpy(v.data + 1, s.key2[0].data, BLINCS_KEY);
		put("key2/signing", v);
		memcpy(v.data + 1, s.key2[1].data, BLINCS_KEY);
		put("key2/recovery", v);
	}
	if s.address_count[0] put("address/4", array_view(s.address[0], 0, s.address_count[0]));
	if s.address_count[1] put("address/6", array_view(s.address[1], 0, s.address_count[1]));
	none: [32]u8;
	if !same32(s.certificate, none) put("certificate", s.certificate);
	if !same32(s.owner, none) put("owner", s.owner);
	if s.floor { fb: [1]u8; fb[0] = s.floor; put("floor", fb); }
	return items;
}

state_leaf :: (key: [32]u8, value: []u8) -> [32]u8 {
	b := NewArray(32 + value.count, u8,, temp);
	memcpy(b.data, key.data, 32);
	memcpy(b.data + 32, value.data, value.count);
	return crypto.blake3_derive(STATE_LEAF_CONTEXT, b);
}

// smt hashes the subtree at depth over items, which share the path to it. It recurses once per key bit, so
// at most 256 deep.
smt :: (items: []Item, depth: int, empty: *[257][32]u8) -> [32]u8 {
	assert(depth <= 256);
	if !items.count return empty.*[256 - depth];
	if depth == 256 { assert(items.count == 1); return items[0].leaf; }
	left, right: [..]Item;
	left.allocator, right.allocator = temp, temp;
	for items array_add(ifx bit(it.key, depth) then *right else *left, it);
	return node(STATE_NODE_CONTEXT, smt(left, depth + 1, empty), smt(right, depth + 1, empty));
}

// empty_table holds the roots of empty subtrees by height, built per call (257 hashes) rather than shared
// between threads.
empty_table :: () -> [257][32]u8 {
	t: [257][32]u8;
	for 1..256 t[it] = node(STATE_NODE_CONTEXT, t[it - 1], t[it - 1]);
	return t;
}

bit :: (key: [32]u8, d: int) -> bool { return (key[d / 8] & cast(u8) (0x80 >> (d % 8))) != 0; }

same_prefix :: (a: [32]u8, b: [32]u8, d: int) -> bool {
	for 0..d - 1 if bit(a, it) != bit(b, it) return false;
	return true;
}

node :: (ctx: string, a: [32]u8, b: [32]u8) -> [32]u8 {
	ab: [64]u8;
	memcpy(ab.data, a.data, 32);
	memcpy(ab.data + 32, b.data, 32);
	return crypto.blake3_derive(ctx, ab);
}

same32 :: (a: [32]u8, b: [32]u8) -> bool { return memcmp(a.data, b.data, 32) == 0; }

current_ms :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970); }

read_log_file :: (path: string, root: [32]u8) -> Log, Log_Status {
	if !file_exists(path) return .{}, .Missing;
	data, ok := read_entire_file(path, log_errors = false);
	defer free(data);
	b := cast([]u8) data;
	if !ok || b.count < 8 + 32 || to_string(b.data, 8) != LOG_MAGIC return .{}, .Damaged;
	h := crypto.blake3(array_view(b, 0, b.count - 32));
	if memcmp(h.data, b.data + b.count - 32, 32) return .{}, .Damaged;
	log, lok := load(root, array_view(b, 8, b.count - 40));
	return log, ifx lok then Log_Status.Ok else .Damaged;
}

popcount :: (x: u64) -> int {
	n := 0;
	y := x;
	while y { n += 1; y &= y - 1; }
	return n;
}
