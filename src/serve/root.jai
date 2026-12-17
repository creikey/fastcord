// A server's root (Hosting 5, FEDERATED.md 5 to 7, 13 and 14): its identity under suite 2 keys, whose authority log
// carries its address and certificate hash, so invites name the root and a certificate change no longer breaks a pin.
// The first half is the server's, the second the client's.

witness :: #import "witness";

// The server's root. keys is the genesis key material (its root) with the current signing and recovery keys put over
// it once either was rotated. meta "root_keys" is the genesis keys (identity_encode, never rewritten), "root_cur" the
// current ones (after a rotation), "root_log" the log (authority.update(log, 0)): the file holds all of it, so a copy
// of the file is the server.
Server_Root :: struct {
	keys: suite2.Keys2;
	log: auth.Log;
	mu: locks.Mutex;  // Guards record.
	record: []u8;     // authority.update(log, 0), the answer of RECORD_PATH.
	host: string;     // The address the log names (set by ensure_root), "" for none.
	port: int;
	pending: Rotation; // Under pending_mu: a rotation begun and awaiting its owner's signature.
	pending_mu: locks.Mutex;
}

Rotation :: struct {
	active: bool;
	kind: auth.Kind;     // Rotate2Owned: a key rotation. Owner: the log's owner follows the server's.
	sequence: u64;       // The checkpoint it lands in; a log that moved on since refuses it.
	target: [32]u8;      // For Owner: the root to name.
	recovery: bool; // Rotates the recovery key, else the signing key.
	priv: [crypto.BLINCS_PRIVATE_BYTES]u8;
	pub: [crypto.BLINCS_PUBLIC_BYTES]u8;
	cache: []u8;
	message: []u8;
}

RECORD_PATH :: "/api/v9/fc/record";
ROTATE_PATH :: "/api/v9/fc/root/rotate";
ROTATE_CONTEXT :: auth.OWNER_CONTEXT; // What an SLH-DSA owner key signs under; the message is auth.owner_message.
CUR_MAGIC :: "fcsrvcur";
MAX_RECORD :: 1 << 20; // The most a client reads of a server's record.

unix_ms :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970); }

// ensure_root gives the server a root if it has none, and brings its log in line with the file: the certificate's
// hash, and host:port as the address (host "" leaves the address alone), renewing a checkpoint near expiry. A
// new root takes several seconds (two BLINCS keys; pass preset to use keys made earlier, as the tests do); opening an
// existing one takes a few, to rebuild the signing key's tree. "" or why not. Never makes new keys for a file whose
// keys or log won't read.
ensure_root :: (s: *Server, host := "", port := 0, preset: *suite2.Keys2 = null) -> string {
	// The maintenance thread starts with listen and uses the same connection (backups), so the file's statements wait their turn.
	locks.guard(*s.db_mu);
	return ensure_root_locked(s, host, port, preset);
}

ensure_root_locked :: (s: *Server, host: string, port: int, preset: *suite2.Keys2) -> string {
	if s.root return "";
	r := New(Server_Root);
	blob := meta_get(s, "root_keys");
	if blob.count {
		k, ok := suite2.identity_decode(blob);
		if !ok { free(r); return "The server's root keys can't be read."; }
		r.keys = k;
		cur := meta_get(s, "root_cur");
		if cur.count {
			if !decode_current(*r.keys, cur) { free(r); return "The server's current root keys can't be read."; }
		}
		if !suite2.identity_open(*r.keys) { free(r); return "The server's root signing key doesn't match its file."; }
	} else {
		if preset {
			r.keys = preset.*;
			r.keys.cert = array_copy(preset.cert);
			r.keys.cache = array_copy(preset.cache);
		} else {
			r.keys = suite2.identity_generate();
		}
		if !meta_put(s, "root_keys", suite2.identity_encode(r.keys)) { free(r); return "Couldn't save the server's root keys."; }
	}
	now := unix_ms();
	logb := meta_get(s, "root_log");
	if logb.count {
		l, ok := auth.load(r.keys.root, logb);
		if !ok { free(r); return "The server's authority log can't be read."; }
		r.log = l;
	} else {
		l, ok := auth.create2(*r.keys, now + auth.LOG_LIFETIME);
		if !ok { free(r); return "Couldn't sign the server's authority log."; }
		r.log = l;
	}
	st := *r.log.view.state;
	grew := !logb.count;
	if memcmp(st.certificate.data, s.pin.data, 32) != 0 {
		auth.add(*r.log, auth.certificate_entry(s.pin));
		grew = true;
	}
	if host {
		family := ifx contains(host, ":") then 6 else 4;
		want := ifx family == 6 then tprint("[%]:%", host, port) else tprint("%:%", host, port);
		if auth.address(st, family) != want {
			auth.add(*r.log, auth.address_entry(family, want));
			grew = true;
		}
		r.host, r.port = copy_string(host), port;
	}
	// A member who owns the server is named in the log, by the recovery key's word: from then on only that owner's
	// approval, which clients check, rotates the root's keys. Taking seconds, so it happens once, at the first start with an owner.
	zero: [32]u8;
	owner := owner_root_locked(s);
	claim := memcmp(owner.data, zero.data, 32) != 0 && memcmp(st.owner.data, zero.data, 32) == 0 && st.has2;
	if claim { auth.add(*r.log, auth.owner_entry(owner)); grew = true; }
	// The record says this server speaks fc/2, so a client with suite 2 keys that read it refuses a login below that.
	if st.floor < 2 && !s.legacy_login { auth.add(*r.log, auth.floor_entry(2)); grew = true; }
	renew := r.log.view.checkpoint.expiry < now + auth.LOG_RENEW_WITHIN;
	if (grew && cast(u64) r.log.entries.count > r.log.view.checkpoint.size) || renew {
		signed := false;
		if claim signed = auth.sign2(*r.log, r.keys.recovery, r.keys.recovery_pub, .[], .Recovery2, now + auth.LOG_LIFETIME);
		else signed = auth.sign2(*r.log, r.keys.signing, r.keys.signing_pub, r.keys.cache, .Signing2, now + auth.LOG_LIFETIME);
		if !signed { free(r); return "Couldn't sign the server's authority log."; }
		grew = true;
	}
	r.record = array_copy(auth.update(*r.log, 0));
	if grew && !meta_put(s, "root_log", r.record) { free(r); return "Couldn't save the server's authority log."; }
	s.root = r;
	return "";
}

// renew_certificate gives a server file a new TLS key and certificate. The server must not be running. Invites that
// pin the old hash stop working; a root invite keeps working, since the next ensure_root logs the new hash in the
// server's record and clients learn it from there.
renew_certificate :: (path: string) -> string {
	db, ok, err := sqlite.open(path, exclusive = true);
	if !ok return err;
	defer sqlite.close(db);
	priv, _, made := crypto.p256_generate();
	if !made return "Couldn't make a key.";
	cert := tls.selfsigned_cert(priv,, temp);
	key := array_copy(cast([]u8) priv,, temp);
	if !sqlite.exec(db, "BEGIN;") return "Couldn't write the file.";
	good := sqlite.run(db, "INSERT OR REPLACE INTO meta(k, v) VALUES('tls_key', ?);", key) && sqlite.run(db, "INSERT OR REPLACE INTO meta(k, v) VALUES('tls_cert', ?);", cert);
	sqlite.exec(db, ifx good then "COMMIT;" else "ROLLBACK;");
	return ifx good then "" else "Couldn't write the file.";
}

root_hex :: (s: *Server, allocator := temp) -> string {
	if !s.root return "";
	return hex(s.root.keys.root,, allocator);
}

root_from_hex :: (text: string) -> [32]u8, bool {
	r: [32]u8;
	ok := unhex(text, r);
	return r, ok;
}

// root_of is the server's root, or zeros without one.
root_of :: (s: *Server) -> [32]u8 {
	if !s.root { z: [32]u8; return z; }
	return s.root.keys.root;
}

// decode_current puts the keys a rotation made over the genesis ones: signing seed and public key, recovery seed and
// public key, then BLAKE3 of the rest.
decode_current :: (k: *suite2.Keys2, b: []u8) -> bool {
	P :: crypto.BLINCS_PRIVATE_BYTES;
	U :: crypto.BLINCS_PUBLIC_BYTES;
	n := 8 + 2 * P + 2 * U;
	if b.count != n + 32 || to_string(b.data, 8) != CUR_MAGIC || !crypto.constant_time_equal(crypto.blake3(.{n, b.data}), array_view(b, n, 32)) return false;
	memcpy(k.signing.data, b.data + 8, P);
	memcpy(k.signing_pub.data, b.data + 8 + P, U);
	memcpy(k.recovery.data, b.data + 8 + P + U, P);
	memcpy(k.recovery_pub.data, b.data + 8 + 2 * P + U, U);
	return true;
}

encode_current :: (k: suite2.Keys2) -> []u8 {
	P :: crypto.BLINCS_PRIVATE_BYTES;
	U :: crypto.BLINCS_PUBLIC_BYTES;
	n := 8 + 2 * P + 2 * U;
	out := NewArray(n + 32, u8,, temp);
	memcpy(out.data, CUR_MAGIC.data, 8);
	memcpy(out.data + 8, k.signing.data, P);
	memcpy(out.data + 8 + P, k.signing_pub.data, U);
	memcpy(out.data + 8 + P + U, k.recovery.data, P);
	memcpy(out.data + 8 + 2 * P + U, k.recovery_pub.data, U);
	h := crypto.blake3(.{n, out.data});
	memcpy(out.data + n, h.data, 32);
	return out;
}

// owner_root_locked is the identity root of the member who owns the server, zeros for none. The caller holds db_mu.
owner_root_locked :: (s: *Server) -> [32]u8 {
	root: [32]u8;
	id := owner_id(s);
	if !id return root;
	st := sqlite.prepare(s.db, "SELECT root FROM users WHERE id = ?;");
	defer sqlite.finalize(st);
	sqlite.bind(st, 1, id);
	if sqlite.step(st) == .Row && sqlite.col_blob(st, 0).count == 32 memcpy(root.data, sqlite.col_blob(st, 0).data, 32);
	return root;
}

// user_root_locked is a member's identity root, zeros if unknown. The caller holds db_mu.
user_root_locked :: (s: *Server, user: s64) -> [32]u8 {
	root: [32]u8;
	st := sqlite.prepare(s.db, "SELECT root FROM users WHERE id = ?;");
	defer sqlite.finalize(st);
	sqlite.bind(st, 1, user);
	if sqlite.step(st) == .Row && sqlite.col_blob(st, 0).count == 32 memcpy(root.data, sqlite.col_blob(st, 0).data, 32);
	return root;
}

is_zero32 :: (a: [32]u8) -> bool {
	z: [32]u8;
	return memcmp(a.data, z.data, 32) == 0;
}

// root_rotate_begin makes a new signing key (or recovery key) and returns what the owner must sign to approve
// it: auth.owner_message over the server's root, the checkpoint it will land in, and the new public key. Takes
// seconds. Only one rotation (or owner change) is pending; a new begin replaces it.
root_rotate_begin :: (s: *Server, recovery: bool) -> []u8, string {
	r := s.root;
	if !r return .[], "The server has no root.";
	rot: Rotation;
	rot.active, rot.recovery, rot.kind = true, recovery, auth.Kind.Rotate2Owned;
	if recovery {
		rot.priv, rot.pub = crypto.blincs_generate();
	} else {
		rot.cache = NewArray(crypto.BLINCS_CACHE_BYTES, u8, false);
		rot.priv, rot.pub = crypto.blincs_generate(rot.cache);
	}
	rot.sequence = r.log.view.checkpoint.sequence + 1;
	rot.message = array_copy(auth.owner_message(r.keys.root, rot.sequence, .Rotate2Owned, auth.owner_body_rotate(recovery, rot.pub)));
	locks.guard(*r.pending_mu);
	clear_pending(r);
	r.pending = rot;
	return rot.message, "";
}

// root_owner_begin starts moving the log's owner to the server's current one (an ownership transfer happened in the
// server, which only the log's owner can ratify): it returns what the log's current owner must sign, which is empty
// when the log names no owner yet.
root_owner_begin :: (s: *Server) -> []u8, string {
	r := s.root;
	if !r return .[], "The server has no root.";
	target: [32]u8;
	{
		locks.guard(*s.db_mu);
		target = owner_root_locked(s);
	}
	if is_zero32(target) return .[], "The server has no owner.";
	if memcmp(target.data, r.log.view.state.owner.data, 32) == 0 return .[], "The server's record already names this owner.";
	rot: Rotation;
	rot.active, rot.kind, rot.target = true, auth.Kind.Owner, target;
	rot.sequence = r.log.view.checkpoint.sequence + 1;
	rot.message = array_copy(auth.owner_message(r.keys.root, rot.sequence, .Owner, target));
	locks.guard(*r.pending_mu);
	clear_pending(r);
	r.pending = rot;
	return rot.message, "";
}

clear_pending :: (r: *Server_Root) {
	crypto.zero(r.pending.priv);
	array_free(r.pending.cache);
	array_free(r.pending.message);
	r.pending = .{};
}

// root_rotate_finish puts the pending rotation, or owner change, in the log in a recovery-signed checkpoint. A log that names
// an owner (or a server that has one, which then gets named in the same checkpoint) takes it only with that owner's
// approval: owner_sig over the begun message, and owner_proof, the owner's own authority log, which names the key that
// signed. Clients check the same thing when they follow the log, so a server file alone, which holds the recovery key,
// rotates nothing they accept. A server with no owner rotates on the file holder's word. "" or why not.
root_rotate_finish :: (s: *Server, owner_sig: []u8, owner_proof: []u8) -> string {
	r := s.root;
	if !r return "The server has no root.";
	locks.guard(*r.pending_mu);
	if !r.pending.active return "No rotation is waiting.";
	rot := r.pending;
	if rot.sequence != r.log.view.checkpoint.sequence + 1 {
		clear_pending(r);
		return "The server's record changed since this began. Begin again.";
	}
	db_owner: [32]u8;
	{
		locks.guard(*s.db_mu);
		db_owner = owner_root_locked(s);
	}
	log_owner := r.log.view.state.owner;
	claim := is_zero32(log_owner) && !is_zero32(db_owner);
	approver := ifx is_zero32(log_owner) then db_owner else log_owner;
	approved := false;
	if !is_zero32(approver) && (rot.kind == .Rotate2Owned || !is_zero32(log_owner)) {
		approved = auth.verify_owner_sig(approver, owner_proof, owner_sig, rot.message);
		if !approved return "The owner hasn't approved this.";
	}
	now := unix_ms();
	k := r.keys;
	if claim auth.add(*r.log, auth.owner_entry(db_owner));
	if rot.kind == .Owner {
		if !claim auth.add(*r.log, auth.owner_change_entry(rot.target, owner_proof, owner_sig));
	} else if approved || claim {
		auth.add(*r.log, auth.rotate2_owned_entry(rot.recovery, rot.pub, owner_proof, owner_sig));
	} else {
		auth.add(*r.log, auth.rotate2_entry(rot.recovery, rot.pub));
	}
	if !auth.sign2(*r.log, k.recovery, k.recovery_pub, .[], .Recovery2, now + auth.LOG_LIFETIME) {
		clear_pending(r);
		return "Couldn't sign the change.";
	}
	ok := true;
	if rot.kind == .Rotate2Owned {
		if rot.recovery {
			r.keys.recovery, r.keys.recovery_pub = rot.priv, rot.pub;
		} else {
			r.keys.signing, r.keys.signing_pub = rot.priv, rot.pub;
			array_free(r.keys.cache);
			r.keys.cache = array_copy(rot.cache);
		}
		// The new keys reach the file before the log that names them, so a crash between leaves keys that are not yet
		// used rather than a log nobody can extend.
		locks.guard(*s.db_mu);
		ok = meta_put(s, "root_cur", encode_current(r.keys));
	}
	record := array_copy(auth.update(*r.log, 0));
	{
		locks.guard(*s.db_mu);
		ok = ok && meta_put(s, "root_log", record);
	}
	{
		locks.guard(*r.mu);
		array_free(r.record);
		r.record = record;
	}
	clear_pending(r);
	return ifx ok then "" else "Couldn't save the change.";
}

// record_get answers GET RECORD_PATH: the server's authority log as one update, which anyone may read, and which
// a client checks against the root its invite named, so no connection to this server needs trusting for it.
record_get :: (c: *Conn) -> bool {
	r := c.server.root;
	if !r || limited(c, .Login) return json_error(c, 404, 0, "404: Not Found");
	locks.lock(*r.mu);
	body := tprint("{\"log\": \"%\"}", base64_encode(cast(string) r.record,, temp));
	locks.unlock(*r.mu);
	return respond(c, 200, body);
}

// root_route answers ROTATE_PATH for the server's owner, or the owner its record names (after a transfer inside the
// server, the old owner must still ratify it): a POST with no "sig" begins a rotation (field "recovery": true rotates the
// recovery key; "owner": true instead moves the record's owner to the server's) and returns the hex message to sign; one
// with "sig" and "proof" (base64: the signature, and the owner's own authority log) finishes it.
root_route :: (c: *Conn, req: http.Request) -> bool {
	s := c.server;
	token, _ := http.header_get(req.headers, "authorization");
	user := session_user(c, token);
	if !user || !s.root return json_error(c, 401, 0, "401: Unauthorized");
	allowed := false;
	{
		locks.guard(*s.db_mu);
		root := user_root_locked(s, user);
		allowed = owner_id(s) == user || (!is_zero32(root) && memcmp(root.data, s.root.log.view.state.owner.data, 32) == 0);
	}
	if !allowed return json_error(c, 403, 50013, "Missing Permissions");
	v, err := etf.from_json(cast(string) req.body,, temp);
	if err != .None || v.kind != .Map return json_error(c, 400, 50035, "Invalid Form Body");
	sig, _ := etf.map_get(v.map, "sig");
	if sig.kind == .String {
		b, ok := base64_decode(sig.s,, temp);
		proof_v, _ := etf.map_get(v.map, "proof");
		p: string;
		pok := true;
		if proof_v.kind == .String p, pok = base64_decode(proof_v.s,, temp);
		why := ifx ok && pok then root_rotate_finish(s, cast([]u8) b, cast([]u8) p) else "Invalid Form Body";
		if why return json_error(c, 400, 50035, why);
		return respond(c, 200, "{}");
	}
	rec, _ := etf.map_get(v.map, "recovery");
	own, _ := etf.map_get(v.map, "owner");
	message: []u8;
	why: string;
	if own.kind == .Bool && own.b message, why = root_owner_begin(s);
	else message, why = root_rotate_begin(s, rec.kind == .Bool && rec.b);
	if why return json_error(c, 400, 50035, why);
	return respond(c, 200, tprint("{\"message\": \"%\"}", hex(message,, temp)));
}

// ---- The client's half ----

// Records are what a client keeps of the servers it follows: one witness, so each server's newest history is
// held with the evidence of any second one. The app persists the entries (records_export) and puts them back
// (records_import) so a rollback is refused after a restart.
Records :: struct {
	mu: locks.Mutex;
	w: witness.Witness;
}

// parse_invite_root reads fc://<root hex>/<code>?hint=<host:port>. host, id_hex and code point into url. Linear, no
// regex; the hint must come first, and the keys after it (anchor and name, read by invite_name) are skipped here.
parse_invite_root :: (url: string) -> Invite, bool {
	inv: Invite;
	if url.count > INVITE_MAX || !begins_with(url, "fc://") return inv, false;
	rest := advance(url, "fc://".count);
	if rest.count < 66 || rest[64] != #char "/" || !unhex(slice(rest, 0, 64), inv.root) return inv, false;
	inv.id_hex = slice(rest, 0, 64);
	rest = advance(rest, 65);
	q := find_index_from_left(rest, #char "?");
	inv.code = ifx q >= 0 then slice(rest, 0, q) else rest;
	if inv.code.count > 64 return inv, false;
	for inv.code if !is_alnum(it) return inv, false;
	if q < 0 return inv, false; // Without a hint there is nowhere to connect: that needs the DHT.
	query := advance(rest, q + 1);
	if !begins_with(query, "hint=") return inv, false;
	hostport := advance(query, "hint=".count);
	amp := find_index_from_left(hostport, #char "&");
	if amp >= 0 hostport = slice(hostport, 0, amp);
	colon := find_index_from_right(hostport, #char ":");
	if colon <= 0 return inv, false;
	inv.host = slice(hostport, 0, colon);
	if begins_with(inv.host, "[") && ends_with(inv.host, "]") inv.host = slice(inv.host, 1, inv.host.count - 2);
	port, ok := string_to_int(advance(hostport, colon + 1));
	if !ok || port <= 0 || port > 65535 || !inv.host return inv, false;
	for inv.host if it <= 32 || it >= 127 || it == #char "/" || it == #char "?" || it == #char "@" return inv, false;
	inv.port = port;
	inv.has_root = true;
	return inv, true;
}

INVITE_MAX :: 2048;

// An invite may carry a name: ...&anchor=<root hex>&name=<path>, where path is '/'-separated labels written with %XX
// for every byte but letters, digits and "-._~/". It says "under that anchor this server is called path". It proves
// nothing until the reader resolves it (FEDERATED.md 4) and finds that it leads to the invite's root.
invite_url_named :: (url: string, anchor: [32]u8, path: string, allocator := temp) -> string {
	b: String_Builder;
	b.allocator = temp;
	append(*b, url);
	append(*b, "&anchor=");
	append(*b, hex(anchor,, temp));
	append(*b, "&name=");
	digits := "0123456789abcdef";
	for path {
		if is_alnum(it) || it == #char "-" || it == #char "." || it == #char "_" || it == #char "~" || it == #char "/" {
			append(*b, string.{1, *path[it_index]});
		} else {
			append(*b, "%");
			append(*b, string.{1, *digits[it >> 4]});
			append(*b, string.{1, *digits[it & 15]});
		}
	}
	return copy_string(builder_to_string(*b,, temp),, allocator);
}

// invite_name reads the anchor and the name path an invite carries (path in temp). ok is false if it carries none, or a damaged one.
invite_name :: (url: string) -> anchor: [32]u8, path: string, ok: bool {
	anchor: [32]u8;
	if url.count > INVITE_MAX return anchor, "", false;
	q := find_index_from_left(url, #char "?");
	if q < 0 return anchor, "", false;
	have_anchor, path := false, "";
	rest := advance(url, q + 1);
	while rest.count {
		amp := find_index_from_left(rest, #char "&");
		part := ifx amp >= 0 then slice(rest, 0, amp) else rest;
		rest = ifx amp >= 0 then advance(rest, amp + 1) else "";
		if begins_with(part, "anchor=") {
			have_anchor = unhex(advance(part, "anchor=".count), anchor);
		} else if begins_with(part, "name=") {
			text := advance(part, "name=".count);
			out := alloc_string(text.count,, temp);
			n, i := 0, 0;
			while i < text.count {
				c := text[i];
				if c == #char "%" {
					v: [1]u8;
					if i + 2 >= text.count || !unhex(slice(text, i + 1, 2), v) return anchor, "", false;
					c = v[0];
					i += 2;
				}
				out[n] = c;
				n += 1;
				i += 1;
			}
			path = slice(out, 0, n);
		}
	}
	return anchor, path, have_anchor && path.count > 0;
}

// A Resolved is what resolve_record found out about a server's root.
Resolved :: struct {
	ok: bool;
	message: string;     // Why not, a plain sentence.
	forked: bool;        // The server shows two histories: blocked until its recovery key signs a continuation.
	observation: witness.Observation;
	pin: [32]u8;         // The certificate hash its record names.
	floor: u8;           // The login floor its record states: 2 means it speaks fc/2.
	address: string;     // The record's address ("host:port"), "" when it has none, in temp.
	update: []u8;        // The history held after this, in temp.
}

// record_state reads the newest history held for root: its certificate hash, address and expiry. found is false when
// none is held.
record_state :: (recs: *Records, root: [32]u8) -> pin: [32]u8, address: string, expiry: s64, found: bool {
	locks.guard(*recs.mu);
	e := witness.find(*recs.w, root);
	z: [32]u8;
	if !e || !e.update.count return z, "", 0, false;
	l, ok := auth.load(root, e.update);
	if !ok return z, "", 0, false;
	defer auth.free_log(*l);
	st := l.view.state;
	address := auth.address(*st, 4);
	if !address address = auth.address(*st, 6);
	return st.certificate, copy_string(address,, temp), l.view.checkpoint.expiry, true;
}

// record_signing_key is the BLINCS-128 key the newest history held for root names: what the server signs its fc/2 set with.
record_signing_key :: (recs: *Records, root: [32]u8) -> [crypto.BLINCS_PUBLIC_BYTES]u8, bool {
	k: [crypto.BLINCS_PUBLIC_BYTES]u8;
	locks.guard(*recs.mu);
	e := witness.find(*recs.w, root);
	if !e || !e.update.count return k, false;
	l, ok := auth.load(root, e.update);
	if !ok return k, false;
	defer auth.free_log(*l);
	if !l.view.state.has2 return k, false;
	memcpy(k.data, l.view.state.key2[0].data, k.count);
	return k, true;
}

// record_floor is the login floor the newest history held for root states, 0 for none (or none held).
record_floor :: (recs: *Records, root: [32]u8) -> u8 {
	locks.guard(*recs.mu);
	e := witness.find(*recs.w, root);
	if !e || !e.update.count return 0;
	l, ok := auth.load(root, e.update);
	if !ok return 0;
	defer auth.free_log(*l);
	return l.view.state.floor;
}

// record_owner is the owner the newest history held for root names; found is false with none held or none named.
record_owner :: (recs: *Records, root: [32]u8) -> [32]u8, bool {
	z: [32]u8;
	locks.guard(*recs.mu);
	e := witness.find(*recs.w, root);
	if !e || !e.update.count return z, false;
	l, ok := auth.load(root, e.update);
	if !ok return z, false;
	defer auth.free_log(*l);
	return l.view.state.owner, !is_zero32(l.view.state.owner);
}

// fetch_record dials host:port and reads the server's record. It doesn't check the server's certificate: the record
// proves itself against the root (observe checks every signature), and the connection that follows is pinned to
// the hash it names, so whoever answers here learns nothing a stranger couldn't. pin, if known, is tried first.
fetch_record :: (inv: Invite, pin: [32]u8, known: bool) -> []u8, string {
	tcp, derr := netio.dial_tcp(inv.host, inv.port);
	if derr != .None return .[], "Couldn't reach the server.";
	under := netio.tcp_stream(tcp);
	cfg := tls.Config.{alpn = .[ALPN], server_name = inv.id_hex};
	if known cfg.pin = pin; else cfg.insecure_skip_verify = true;
	session, _, terr := tls.connect(under, cfg);
	if !session {
		netio.close(under);
		return .[], ifx terr == .Untrusted_Certificate then "The server's certificate isn't the one its record names." else "Couldn't reach the server.";
	}
	defer tls.close(session);
	h: http.H1_Conn;
	http.h1_init(*h, tls.stream(session),, temp);
	defer http.h1_destroy(*h, false);
	resp, err := http.h1_round_trip(*h, .{method = "GET", path = RECORD_PATH, authority = inv.id_hex},, temp);
	if err != .None || resp.status != 200 || resp.body.count > MAX_RECORD return .[], "The server has no record for its root.";
	v, _ := etf.from_json(cast(string) resp.body,, temp);
	f: etf.Value;
	if v.kind == .Map f = etf.map_get(v.map, "log");
	b, ok := base64_decode(ifx f.kind == .String then f.s else "",, temp);
	if !ok || !b return .[], "The server's record is malformed.";
	return cast([]u8) b, "";
}

// resolve_record learns where inv's server is and which certificate it holds: it reads the server's record, has
// the witness check it against the root the invite names, and returns the certificate hash the newest history
// names, to pin. A record older than the one held is ignored (a rollback changes nothing), and a server with two
// histories is refused until its recovery key signs one continuing both. Several signature checks (milliseconds
// each): never on the UI thread.
resolve_record :: (inv: Invite, recs: *Records) -> Resolved {
	res: Resolved;
	pin, _, _, known := record_state(recs, inv.root);
	update, why := fetch_record(inv, pin, known);
	if why && known {
		// The held certificate may be an old one: ask again without it.
		update, why = fetch_record(inv, pin, false);
	}
	if why { res.message = why; return res; }
	locks.lock(*recs.mu);
	res.observation = witness.observe(*recs.w, inv.root, update);
	locks.unlock(*recs.mu);
	if res.observation == {
		case .Invalid; res.message = "The server's record doesn't verify against its root."; return res;
		case .Full; res.message = "Too many servers are followed."; return res;
		case .Fork; res.forked = true; res.message = "This server has two histories. It stays blocked until its recovery key signs a continuation."; return res;
		case .Blocked; res.forked = true; res.message = "This server has two histories. It stays blocked until its recovery key signs a continuation."; return res;
	}
	pin2, address, expiry, found := record_state(recs, inv.root);
	if !found { res.message = "The server's record can't be read."; return res; }
	if expiry < unix_ms() { res.message = "The server's record has expired: its owner needs to renew it."; return res; }
	z: [32]u8;
	if memcmp(pin2.data, z.data, 32) == 0 { res.message = "The server's record names no certificate."; return res; }
	res.ok, res.pin, res.address = true, pin2, address;
	res.floor = record_floor(recs, inv.root);
	return res;
}

// records_forked says whether root has two histories held.
records_forked :: (recs: *Records, root: [32]u8) -> bool {
	locks.guard(*recs.mu);
	return witness.forked(*recs.w, root);
}

// records_export lists what the witness holds as (root, newest update, the conflicting one or empty), for the app to
// keep in settings.json.
Held :: struct { root: [32]u8; update: []u8; other: []u8; }

records_export :: (recs: *Records) -> []Held {
	locks.guard(*recs.mu);
	out: [..]Held;
	out.allocator = temp;
	for e: recs.w.entries array_add(*out, .{e.root, array_copy(e.update,, temp), ifx e.forked then array_copy(e.other,, temp) else .[]});
	return out;
}

// records_import puts back what records_export listed, checking each history against its root. false for one that
// doesn't verify, which is then left out.
records_import :: (recs: *Records, held: Held) -> bool {
	locks.guard(*recs.mu);
	if witness.observe(*recs.w, held.root, held.update) == .Invalid return false;
	if held.other.count {
		ev := witness.Evidence.{held.root, held.update, held.other};
		return witness.observe_evidence(*recs.w, ev);
	}
	return true;
}
