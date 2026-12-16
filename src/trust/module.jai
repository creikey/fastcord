/// The trust store (TODO.md "Trust store"): every root fastcord trusts, kept in fastcord.db, and exported, imported and removed from Settings.
// A server root's entry holds its newest authority history (and the conflicting one if it showed two), which is what
// makes a rollback refused after a restart; a DM peer's entry is the root its conversation was made with and whether
// its safety number was compared (the e2e peers table owns that, and this module only reads and marks it).
// Nothing here is a certificate store: the only anchors are roots the person was handed (an invite) or compared.

#import "Basic";
#import "String";
authority :: #import "authority";
witness :: #import "witness";
crypto :: #import "crypto";
suite2 :: #import "suite2";
sqlite :: #import "sqlite";
keys :: #import "keys";

Kind :: enum u8 { None; Server; Peer; }

// How a root came to be trusted.
How :: enum u8 {
	None;
	Invite;     // Pinned from an invite that named it.
	Verified;   // A DM peer whose safety number was compared.
	First_Seen; // A DM peer's root, taken when the conversation began and never compared.
	Imported;   // Brought in from a trust export.
	Delegated;  // Named by a root already trusted (Federation 2): the invite's name led to it, and the name is pinned.
}

Entry :: struct {
	kind: Kind;
	how: How;
	id: []u8;       // A server: its root. A peer: the e2e party (carrier, a zero byte, the carrier's name for them).
	root: [32]u8;
	added: s64;     // Unix ms.
	label: string;
	update: []u8;   // A server: authority.update(log, 0) of the newest history held.
	other: []u8;    // A server that showed two histories: the one that conflicts with update.
}

// The root a member of a server was first seen under (hosted_authors): the host can't give their name another key later.
Pin :: struct {
	server: [32]u8;
	author: string;
	root: [32]u8;
}

// A name pinned: under anchor (a root trusted already), path leads to root, because it did when the person saw it
// (names.Pin). If the grants later lead somewhere else, resolving reports it.
Name_Pin :: struct {
	anchor: [32]u8;
	path: string;
	root: [32]u8;
	added: s64;
}

// A name the person gave a root themselves; it shows beside the root wherever fastcord shows it.
Alias :: struct {
	root: [32]u8;
	text: string;
}

Store :: struct {
	entries: [..]Entry;
	pins: [..]Pin;
	names: [..]Name_Pin;
	aliases: [..]Alias;
}

MAX_ENTRIES :: 4096;
MAX_PINS :: 65536;
MAX_NAMES :: 4096;
MAX_ALIAS :: 128;
MAX_BLOB :: 1 << 20;      // One history, as witness.MAX_UPDATE.
MAX_ID :: 512;
MAX_LABEL :: 256;
MAX_EXPORT :: 64 << 20;

unix_ms :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970); }

bytes_equal :: (a: []u8, b: []u8) -> bool {
	return a.count == b.count && (a.count == 0 || memcmp(a.data, b.data, a.count) == 0);
}

find_entry :: (s: *Store, kind: Kind, id: []u8) -> *Entry {
	for *s.entries if it.kind == kind && bytes_equal(it.id, id) return it;
	return null;
}

copy_entry :: (e: Entry) -> Entry {
	c := e;
	c.id, c.update, c.other = array_copy(e.id), array_copy(e.update), array_copy(e.other);
	c.label = copy_string(e.label);
	return c;
}

free_entry :: (e: *Entry) {
	array_free(e.id);
	array_free(e.update);
	array_free(e.other);
	free(e.label);
	e.* = .{};
}

copy_store :: (s: Store) -> Store {
	out: Store;
	for s.entries array_add(*out.entries, copy_entry(it));
	for s.pins { p := it; p.author = copy_string(it.author); array_add(*out.pins, p); }
	for s.names { p := it; p.path = copy_string(it.path); array_add(*out.names, p); }
	for s.aliases { p := it; p.text = copy_string(it.text); array_add(*out.aliases, p); }
	return out;
}

free_store :: (s: *Store) {
	for *s.entries free_entry(it);
	array_free(s.entries);
	for s.pins free(it.author);
	array_free(s.pins);
	for s.names free(it.path);
	array_free(s.names);
	for s.aliases free(it.text);
	array_free(s.aliases);
	s.* = .{};
}

// ---- fastcord.db ----

// db_load reads every server root, author pin and DM peer. Run it on the database thread.
db_load :: (db: *sqlite.DB) -> Store {
	s: Store;
	st := sqlite.prepare(db, "SELECT id, root, how, added, label, history, other FROM trust_roots ORDER BY added;");
	if st {
		while sqlite.step(st) == .Row {
			e: Entry;
			e.kind = .Server;
			e.id = array_copy(sqlite.col_blob(st, 0));
			r := sqlite.col_blob(st, 1);
			if r.count != 32 continue;
			memcpy(e.root.data, r.data, 32);
			e.how, e.added = xx sqlite.col_int(st, 2), sqlite.col_int(st, 3);
			e.label = copy_string(sqlite.col_text(st, 4));
			e.update, e.other = array_copy(sqlite.col_blob(st, 5)), array_copy(sqlite.col_blob(st, 6));
			array_add(*s.entries, e);
		}
		sqlite.finalize(st);
	}
	st = sqlite.prepare(db, "SELECT server, author, root FROM trust_authors;");
	if st {
		while sqlite.step(st) == .Row {
			p: Pin;
			a, b := sqlite.col_blob(st, 0), sqlite.col_blob(st, 2);
			if a.count != 32 || b.count != 32 continue;
			memcpy(p.server.data, a.data, 32);
			memcpy(p.root.data, b.data, 32);
			p.author = copy_string(sqlite.col_text(st, 1));
			array_add(*s.pins, p);
		}
		sqlite.finalize(st);
	}
	st = sqlite.prepare(db, "SELECT anchor, path, root, added FROM trust_names ORDER BY added;");
	if st {
		while sqlite.step(st) == .Row && s.names.count < MAX_NAMES {
			p: Name_Pin;
			a, b := sqlite.col_blob(st, 0), sqlite.col_blob(st, 2);
			if a.count != 32 || b.count != 32 continue;
			memcpy(p.anchor.data, a.data, 32);
			memcpy(p.root.data, b.data, 32);
			p.path = copy_string(sqlite.col_text(st, 1));
			p.added = sqlite.col_int(st, 3);
			array_add(*s.names, p);
		}
		sqlite.finalize(st);
	}
	st = sqlite.prepare(db, "SELECT root, alias FROM trust_aliases;");
	if st {
		while sqlite.step(st) == .Row && s.aliases.count < MAX_NAMES {
			p: Alias;
			a := sqlite.col_blob(st, 0);
			if a.count != 32 continue;
			memcpy(p.root.data, a.data, 32);
			p.text = copy_string(sqlite.col_text(st, 1));
			array_add(*s.aliases, p);
		}
		sqlite.finalize(st);
	}
	st = sqlite.prepare(db, "SELECT party, root, verified FROM peers;");
	if st {
		while sqlite.step(st) == .Row {
			e: Entry;
			e.kind = .Peer;
			e.id = array_copy(sqlite.col_blob(st, 0));
			r := sqlite.col_blob(st, 1);
			if r.count != 32 continue;
			memcpy(e.root.data, r.data, 32);
			e.how = ifx sqlite.col_int(st, 2) != 0 then How.Verified else How.First_Seen;
			e.label = peer_label(e.id);
			array_add(*s.entries, e);
		}
		sqlite.finalize(st);
	}
	return s;
}

// peer_label is a party as text: "carrier: name", with a hosted server's carrier shortened.
peer_label :: (party: []u8) -> string {
	z := -1;
	for party if it == 0 { z = it_index; break; }
	if z < 0 return copy_string(cast(string) party);
	carrier := slice(cast(string) party, 0, z);
	who := advance(cast(string) party, z + 1);
	if begins_with(carrier, "fc:") carrier = "self-hosted";
	return copy_string(tprint("%: %", carrier, who));
}

// db_save writes the server entries and author pins, which only ever grow or change in place. DM peers are never
// written here: the e2e core owns that table, and a stale copy here must not undo a verification someone removed.
db_save :: (db: *sqlite.DB, s: Store) -> bool {
	if !sqlite.exec(db, "BEGIN;") return false;
	ok := true;
	for s.entries if it.kind == .Server {
		ok = ok && sqlite.run(db, "INSERT INTO trust_roots(id, kind, root, how, added, label, history, other) VALUES(?, 1, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET how = excluded.how, label = excluded.label, history = excluded.history, other = excluded.other;",
			it.id, cast([]u8) it.root, cast(s64) it.how, it.added, it.label, it.update, it.other);
	}
	for s.pins {
		ok = ok && sqlite.run(db, "INSERT OR IGNORE INTO trust_authors(server, author, root) VALUES(?, ?, ?);", cast([]u8) it.server, it.author, cast([]u8) it.root);
	}
	for s.names {
		ok = ok && sqlite.run(db, "INSERT INTO trust_names(anchor, path, root, added) VALUES(?, ?, ?, ?) ON CONFLICT(anchor, path) DO UPDATE SET root = excluded.root;", cast([]u8) it.anchor, it.path, cast([]u8) it.root, it.added);
	}
	for s.aliases {
		ok = ok && sqlite.run(db, "INSERT INTO trust_aliases(root, alias) VALUES(?, ?) ON CONFLICT(root) DO UPDATE SET alias = excluded.alias;", cast([]u8) it.root, it.text);
	}
	if ok return sqlite.exec(db, "COMMIT;");
	sqlite.exec(db, "ROLLBACK;");
	return false;
}

// db_remove forgets a server root with its pins, or marks a DM peer not verified (the conversation keeps working).
db_remove :: (db: *sqlite.DB, kind: Kind, id: []u8) -> bool {
	if kind == .Peer return sqlite.run(db, "UPDATE peers SET verified = 0 WHERE party = ?;", id);
	if !sqlite.exec(db, "BEGIN;") return false;
	ok := sqlite.run(db, "DELETE FROM trust_roots WHERE id = ?;", id) && sqlite.run(db, "DELETE FROM trust_authors WHERE server = ?;", id);
	ok = ok && sqlite.run(db, "DELETE FROM trust_names WHERE root = ? OR anchor = ?;", id, id) && sqlite.run(db, "DELETE FROM trust_aliases WHERE root = ?;", id);
	if ok return sqlite.exec(db, "COMMIT;");
	sqlite.exec(db, "ROLLBACK;");
	return false;
}

// db_verify_peers marks peers verified, only while the root on record is the one named (a changed key stays flagged).
db_verify_peers :: (db: *sqlite.DB, peers: []Entry) -> bool {
	ok := true;
	for peers ok = ok && sqlite.run(db, "UPDATE peers SET verified = 1, changed = 0, rotated = 0 WHERE party = ? AND root = ?;", it.id, cast([]u8) it.root);
	return ok;
}

// db_forget_alias drops a root's local name (db_save only writes names, so a cleared one goes this way).
db_forget_alias :: (db: *sqlite.DB, root: [32]u8) -> bool {
	return sqlite.run(db, "DELETE FROM trust_aliases WHERE root = ?;", cast([]u8) root);
}

// ---- The witness ----

// restore gives a witness what the store holds, checking each history against its root. The witness refuses anything
// older than that from then on.
restore :: (w: *witness.Witness, s: *Store) {
	for s.entries if it.kind == .Server && it.update.count {
		if witness.observe(w, it.root, it.update) == .Invalid continue;
		if it.other.count witness.observe_evidence(w, .{it.root, it.update, it.other});
	}
}

// sync_from_witness brings the store's server entries in line with what the witness holds (a new root gets how_new)
// and says which entries changed, to be written.
sync_from_witness :: (w: *witness.Witness, s: *Store, how_new: How) -> []int {
	changed: [..]int;
	changed.allocator = temp;
	for e: w.entries {
		id := cast([]u8) e.root;
		en := find_entry(s, .Server, id);
		other: []u8;
		if e.forked other = e.other;
		if en {
			if bytes_equal(en.update, e.update) && bytes_equal(en.other, other) continue;
			array_free(en.update);
			array_free(en.other);
			en.update, en.other = array_copy(e.update), array_copy(other);
			array_add(*changed, en - s.entries.data);
			continue;
		}
		n: Entry;
		n.kind = .Server;
		n.how, n.id, n.root, n.added = how_new, array_copy(id), e.root, unix_ms();
		n.update, n.other = array_copy(e.update), array_copy(other);
		array_add(*s.entries, n);
		array_add(*changed, s.entries.count - 1);
	}
	return changed;
}

// import_labels gives entries the file's names for them, where they have none.
import_labels :: (s: *Store, ex: *Export) {
	for e: ex.entries {
		en := find_entry(s, e.kind, e.id);
		if en && !en.label.count en.label = copy_string(e.label);
	}
}

// forget_server drops a root's history, evidence and author pins from the witness and the store.
forget_server :: (w: *witness.Witness, s: *Store, root: [32]u8) {
	for w.entries if memcmp(it.root.data, root.data, 32) == 0 { array_ordered_remove_by_index(*w.entries, it_index); break; }
	for < s.entries if it.kind == .Server && it.id.count == 32 && memcmp(it.id.data, root.data, 32) == 0 {
		free_entry(*s.entries[it_index]);
		array_ordered_remove_by_index(*s.entries, it_index);
	}
	for < s.pins if memcmp(it.server.data, root.data, 32) == 0 {
		free(it.author);
		array_ordered_remove_by_index(*s.pins, it_index);
	}
	for < s.names if memcmp(it.root.data, root.data, 32) == 0 || memcmp(it.anchor.data, root.data, 32) == 0 {
		free(it.path);
		array_ordered_remove_by_index(*s.names, it_index);
	}
	for < s.aliases if memcmp(it.root.data, root.data, 32) == 0 {
		free(it.text);
		array_ordered_remove_by_index(*s.aliases, it_index);
	}
}

// ---- The export file ----
//
// "fctrust1", the signer's root, the signer's history (to find its signing key), the entries, the pins, and a BLINCS
// signature over all of that under a context string. An import accepts a file only from an identity it is told is
// the person's own (the caller compares signer with the keys it holds), so a file someone else made changes nothing.

EXPORT_MAGIC :: "fctrust1";
EXPORT_CONTEXT :: "fastcord 2026-12-16 trust export v1";

Export :: struct {
	signer: [32]u8;
	entries: [..]Entry;
	pins: [..]Pin;
}

put_u32 :: (b: *[..]u8, v: u32) { for 0..3 array_add(b, xx ((v >> (8 * it)) & 0xFF)); }
put_u64 :: (b: *[..]u8, v: u64) { for 0..7 array_add(b, xx ((v >> (8 * it)) & 0xFF)); }
put_bytes :: (b: *[..]u8, v: []u8) { put_u32(b, xx v.count); array_add(b, ..v); }

Reader :: struct { b: []u8; pos: int; bad: bool; }

take :: (r: *Reader, n: int) -> []u8 {
	if r.bad || n < 0 || n > r.b.count - r.pos { r.bad = true; return .[]; }
	v := array_view(r.b, r.pos, n);
	r.pos += n;
	return v;
}

get_u8 :: (r: *Reader) -> u8 {
	v := take(r, 1);
	return ifx v.count then v[0] else 0;
}

get_u32 :: (r: *Reader) -> u32 {
	v := take(r, 4);
	if v.count != 4 return 0;
	return (cast(u32) v[0]) | ((cast(u32) v[1]) << 8) | ((cast(u32) v[2]) << 16) | ((cast(u32) v[3]) << 24);
}

get_u64 :: (r: *Reader) -> u64 {
	v := take(r, 8);
	if v.count != 8 return 0;
	x: u64;
	for 0..7 x |= cast(u64) v[it] << (8 * it);
	return x;
}

get_bytes :: (r: *Reader, max: int) -> []u8 {
	n := get_u32(r);
	if n > cast(u32) max { r.bad = true; return .[]; }
	return array_copy(take(r, xx n));
}

// export_make is the file for store (server entries and pins, and the DM peers that were verified), signed with k2.
// log_update is authority.update(log, 0) of k2's identity, which is how a reader finds the signing key. The signature
// is made with the cached tree, so it takes milliseconds.
export_make :: (s: Store, k2: *suite2.Keys2, log_update: []u8) -> []u8, bool {
	b: [..]u8;
	b.allocator = temp;
	array_add(*b, ..cast([]u8) EXPORT_MAGIC);
	array_add(*b, ..cast([]u8) k2.root);
	put_bytes(*b, log_update);
	n := 0;
	for s.entries if it.kind == .Server || it.how == .Verified n += 1;
	put_u32(*b, xx n);
	for s.entries if it.kind == .Server || it.how == .Verified {
		array_add(*b, xx it.kind);
		array_add(*b, xx it.how);
		put_bytes(*b, it.id);
		array_add(*b, ..cast([]u8) it.root);
		put_u64(*b, xx it.added);
		put_bytes(*b, cast([]u8) it.label);
		put_bytes(*b, it.update);
		put_bytes(*b, it.other);
	}
	put_u32(*b, xx s.pins.count);
	for s.pins {
		array_add(*b, ..cast([]u8) it.server);
		put_bytes(*b, cast([]u8) it.author);
		array_add(*b, ..cast([]u8) it.root);
	}
	sig, ok := crypto.blincs_sign(k2.signing, k2.signing_pub, signed_message(b), k2.cache);
	if !ok return .[], false;
	array_add(*b, ..cast([]u8) sig);
	return b, true;
}

signed_message :: (body: []u8) -> []u8 {
	m: [..]u8;
	m.allocator = temp;
	array_add(*m, ..cast([]u8) EXPORT_CONTEXT);
	array_add(*m, ..body);
	return m;
}

// export_parse reads a file and checks its signature against the signing key its signer's history names. Untrusted
// input: every length is capped before it is allocated and nothing is read past the end. why is "" when it is whole
// and its signature holds; ex.signer then names who signed it.
export_parse :: (data: []u8) -> Export, string {
	ex: Export;
	if data.count > MAX_EXPORT || data.count < EXPORT_MAGIC.count + crypto.BLINCS_SIGNATURE_BYTES return ex, "That isn't a trust export.";
	body := array_view(data, 0, data.count - crypto.BLINCS_SIGNATURE_BYTES);
	sig := array_view(data, data.count - crypto.BLINCS_SIGNATURE_BYTES, crypto.BLINCS_SIGNATURE_BYTES);
	r := Reader.{b = body};
	if cast(string) take(*r, EXPORT_MAGIC.count) != EXPORT_MAGIC return ex, "That isn't a trust export.";
	memcpy(ex.signer.data, take(*r, 32).data, 32);
	log_bytes := get_bytes(*r, witness.MAX_UPDATE);
	if r.bad return ex, "That trust export is damaged.";
	log, lok := authority.load(ex.signer, log_bytes);
	if !lok return ex, "The identity that signed that export can't be checked.";
	defer authority.free_log(*log);
	if !log.view.state.has2 || !crypto.blincs_verify(log.view.state.key2[0], signed_message(body), sig) return ex, "That trust export's signature doesn't match.";
	// Signed, so from a real identity; now read it as untrusted anyway (the identity may be anyone's).
	n := get_u32(*r);
	if n > MAX_ENTRIES return ex, "That trust export is damaged.";
	for 0..cast(s64) n - 1 {
		e: Entry;
		e.kind, e.how = xx get_u8(*r), xx get_u8(*r);
		e.id = get_bytes(*r, MAX_ID);
		v := take(*r, 32);
		if v.count == 32 memcpy(e.root.data, v.data, 32);
		e.added = xx get_u64(*r);
		e.label = cast(string) get_bytes(*r, MAX_LABEL);
		e.update, e.other = get_bytes(*r, MAX_BLOB), get_bytes(*r, MAX_BLOB);
		if r.bad || e.kind != .Server && e.kind != .Peer || e.how > .Delegated || !e.id.count break;
		if e.kind == .Server && (e.id.count != 32 || !bytes_equal(e.id, cast([]u8) e.root) || !e.update.count) { r.bad = true; break; }
		array_add(*ex.entries, e);
	}
	m := get_u32(*r);
	if m > MAX_PINS r.bad = true;
	if !r.bad for 0..cast(s64) m - 1 {
		p: Pin;
		v := take(*r, 32);
		if v.count == 32 memcpy(p.server.data, v.data, 32);
		p.author = cast(string) get_bytes(*r, MAX_ID);
		v = take(*r, 32);
		if v.count == 32 memcpy(p.root.data, v.data, 32);
		if r.bad break;
		array_add(*ex.pins, p);
	}
	if r.bad || r.pos != body.count {
		free_export(*ex);
		return .{}, "That trust export is damaged.";
	}
	return ex, "";
}

free_export :: (ex: *Export) {
	for *ex.entries free_entry(it);
	array_free(ex.entries);
	for ex.pins free(it.author);
	array_free(ex.pins);
	ex.* = .{};
}

// ---- Importing ----

Change_Kind :: enum u8 {
	Add;         // A root not trusted yet.
	Update;      // A newer history of a root already trusted.
	Same;
	Older;       // The file holds an older history: yours stays.
	Conflict;    // The file's history and yours conflict: both are kept as evidence, and the server is blocked.
	Invalid;     // A history that doesn't verify against its root: left out.
	Verify;      // A DM peer's safety number was compared on the other computer; the same key is on record here.
	Skip;        // A DM peer with no conversation here, or a different key on record: nothing changes.
	Pin_Add;
	Pin_Differs; // A member under another root than the one first seen: yours stays.
}

Change :: struct {
	kind: Change_Kind;
	text: string;
}

Plan :: struct {
	changes: [..]Change;
	pins: [..]Pin;     // The pins to add (author strings in the plan's allocator).
	verify: [..]Entry; // The peers to mark verified.
}

short :: (root: [32]u8) -> string { return tprint("%…", slice(keys.root_hex(root), 0, 16)); }

// plan_import says what applying ex to cur would do, without changing anything. Server histories are checked on a
// scratch witness holding what cur holds (a few signature checks each: off the UI thread).
plan_import :: (cur: *Store, ex: *Export) -> Plan {
	pl: Plan;
	sw: witness.Witness;
	restore(*sw, cur);
	// The text is copied: a plan made on a worker thread outlives that thread's temporary storage.
	add :: (pl: *Plan, kind: Change_Kind, text: string) #expand { array_add(*pl.changes, .{kind, copy_string(text)}); }
	for e: ex.entries {
		name := ifx e.label then tprint("% (%)", e.label, short(e.root)) else short(e.root);
		if e.kind == .Server {
			obs := witness.observe(*sw, e.root, e.update);
			if obs == {
				case .New; add(*pl, .Add, tprint("Trust server %.", name));
				case .Advanced; #through;
				case .Overridden; #through;
				case .Resolved; add(*pl, .Update, tprint("A newer history of server %.", name));
				case .Same; add(*pl, .Same, tprint("Server % is already trusted.", name));
				case .Older; add(*pl, .Older, tprint("The file's history of server % is older than yours; yours stays.", name));
				case .Fork; #through;
				case .Blocked; add(*pl, .Conflict, tprint("Server % has two histories: the file's conflicts with yours. It will be blocked.", name));
				case; add(*pl, .Invalid, tprint("Server %: its history doesn't verify, so it is left out.", name));
			}
			if e.other.count && obs != .Invalid && obs != .Full witness.observe_evidence(*sw, .{e.root, e.update, e.other});
		} else {
			mine := find_entry(cur, .Peer, e.id);
			if !mine add(*pl, .Skip, tprint("%: no conversation with them here, so nothing to mark.", name));
			else if !bytes_equal(cast([]u8) mine.root, cast([]u8) e.root) add(*pl, .Skip, tprint("%: a different key is on record here; it stays flagged.", name));
			else if mine.how == .Verified add(*pl, .Same, tprint("% is already verified.", name));
			else {
				add(*pl, .Verify, tprint("Mark % verified.", name));
				array_add(*pl.verify, copy_entry(e));
			}
		}
	}
	added, differs := 0, 0;
	for p: ex.pins {
		found := false;
		for cur.pins if memcmp(it.server.data, p.server.data, 32) == 0 && it.author == p.author {
			found = true;
			if memcmp(it.root.data, p.root.data, 32) != 0 differs += 1;
		}
		if found continue;
		added += 1;
		q := p;
		q.author = copy_string(p.author);
		array_add(*pl.pins, q);
	}
	if added add(*pl, .Pin_Add, tprint("Pin % member key(s) first seen on the other computer.", added));
	if differs add(*pl, .Pin_Differs, tprint("% member(s) have another key on record here than in the file; yours stay.", differs));
	return pl;
}

// import_observe puts the file's server histories into the real witness: the same checks plan_import did, now kept.
import_observe :: (w: *witness.Witness, ex: *Export) {
	for e: ex.entries if e.kind == .Server {
		obs := witness.observe(w, e.root, e.update);
		if e.other.count && obs != .Invalid && obs != .Full witness.observe_evidence(w, .{e.root, e.update, e.other});
	}
}

// has_changes: whether applying the plan would change anything.
has_changes :: (pl: Plan) -> bool {
	for pl.changes if it.kind == .Add || it.kind == .Update || it.kind == .Conflict || it.kind == .Verify || it.kind == .Pin_Add return true;
	return false;
}
