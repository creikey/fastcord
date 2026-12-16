// Trust store check: jai build.jai - run src/tests/trust.jai, then build/trust.exe. Server histories and author pins
// persist in fastcord.db so a rollback is refused after a restart (and a fork stays a fork); an export signed by an
// identity imports on another computer with its changes planned first; tampered, truncated and random files never
// import. Writes only under build/trust_test.
#import "Basic";
#import "File";
#import "File_Utilities";
#import "String";
#import "Random";
crypto :: #import "crypto";
e2e :: #import "e2e";
keys :: #import "keys";
authority :: #import "authority";
witness :: #import "witness";
suite2 :: #import "suite2";
sqlite :: #import "sqlite";
trust :: #import "trust";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32";
}

DIR :: "build/trust_test";
DAY :: 24 * 3600 * 1000;
failed := 0;
check :: (ok: bool, what: string) {
	if !ok { print("FAIL: %\n", what); failed += 1; }
}

Op :: enum { Save; Load; Remove; Verify; Insert_Peer; }
Tj :: struct {
	#as using job: e2e.Job;
	op: Op;
	store: trust.Store;
	kind: trust.Kind;
	id: []u8;
	root: [32]u8;
	verified: bool;
	peers: []trust.Entry;
	ok: bool;
}

now_ms :: () -> s64 { return trust.unix_ms(); }

run :: (d: *e2e.Db, op: Op, store := trust.Store.{}) -> *Tj {
	j := New(Tj);
	j.op, j.store = op, store;
	j.run = (d: *e2e.Db, jj: *e2e.Job) {
		j := cast(*Tj) jj;
		if j.op == {
			case .Save; j.ok = trust.db_save(d.sql, j.store);
			case .Load; j.store = trust.db_load(d.sql); j.ok = true;
			case .Remove; j.ok = trust.db_remove(d.sql, j.kind, j.id);
			case .Verify; j.ok = trust.db_verify_peers(d.sql, j.peers);
			case .Insert_Peer; j.ok = sqlite.run(d.sql, "INSERT INTO peers(party, root, verified) VALUES(?, ?, ?);", j.id, cast([]u8) j.root, cast(s64) ifx j.verified then 1 else 0);
		}
	};
	e2e.submit(d, j);
	while !e2e.is_done(j) sleep_milliseconds(1);
	check(!j.failed, "a job ran");
	return j;
}

// restart closes the database and opens it again, as a restart of the app does.
restart :: (d: *e2e.Db, path: string) -> *e2e.Db {
	e2e.stop(d);
	while !e2e.stopped(d) sleep_milliseconds(1);
	e2e.destroy(d);
	return e2e.start(path);
}

// branch continues the history in update with one more checkpoint (as tests/witness.jai does).
branch :: (k: keys.Keypair, update: []u8, host: string) -> []u8 {
	log, ok := authority.load(k.root, update);
	check(ok, "a branch loads");
	authority.add(*log, authority.address_entry(4, host));
	check(authority.sign(*log, k.signing, .Signing, now_ms() + 30 * DAY), "a checkpoint");
	out := array_copy(authority.update(*log, 0));
	authority.free_log(*log);
	return out;
}

peer :: (carrier: string, id: string) -> []u8 {
	return array_copy(cast([]u8) tprint("%\0%", carrier, id));
}

main :: () {
	crypto.random_bytes(.{8, cast(*u8) *seed});
	random_seed(seed);
	delete_directory(DIR);
	make_directory_if_it_does_not_exist(DIR, recursive = true);

	srv := keys.generate("Server");
	glog, gok := authority.create(srv, now_ms() + 30 * DAY);
	check(gok, "genesis");
	u0 := array_copy(authority.update(*glog, 0));
	u1 := branch(srv, u0, "203.0.113.1:4433");
	uA := branch(srv, u1, "203.0.113.2:4433");
	uB := branch(srv, u1, "203.0.113.3:4433");
	srv2 := keys.generate("Other server");
	log2, _ := authority.create(srv2, now_ms() + 30 * DAY);
	s2u := array_copy(authority.update(*log2, 0));

	// The first computer: follows the server up to history A, a member's key, and two DM peers.
	path := tprint("%/fastcord.db", DIR);
	d := e2e.start(path);
	pa, pb := keys.generate("Ann"), keys.generate("Bob");
	{
		j := New(Tj);
		j.id, j.root = peer("discord", "111"), pa.root;
		j.run = (d: *e2e.Db, jj: *e2e.Job) { j := cast(*Tj) jj; j.ok = sqlite.run(d.sql, "INSERT INTO peers(party, root, verified) VALUES(?, ?, ?);", j.id, cast([]u8) j.root, cast(s64) 1); };
		e2e.submit(d, j);
		while !e2e.is_done(j) sleep_milliseconds(1);
		check(j.ok, "a verified peer");
		j2 := New(Tj);
		j2.id, j2.root = peer("discord", "222"), pb.root;
		j2.run = (d: *e2e.Db, jj: *e2e.Job) { j := cast(*Tj) jj; j.ok = sqlite.run(d.sql, "INSERT INTO peers(party, root, verified) VALUES(?, ?, ?);", j.id, cast([]u8) j.root, cast(s64) 0); };
		e2e.submit(d, j2);
		while !e2e.is_done(j2) sleep_milliseconds(1);
		check(j2.ok, "an unverified peer");
	}
	w1: witness.Witness;
	check(witness.observe(*w1, srv.root, u1) == .New && witness.observe(*w1, srv.root, uA) == .Advanced, "the first computer sees history A");
	check(witness.observe(*w1, srv2.root, s2u) == .New, "and another server");
	store: trust.Store;
	changed := trust.sync_from_witness(*w1, *store, .Invite);
	check(changed.count == 2 && store.entries.count == 2, "two server entries");
	for *store.entries it.label = copy_string(ifx it_index == 0 then "Server" else "Other");
	pin := trust.Pin.{server = srv.root, author = "42", root = pa.root};
	array_add(*store.pins, pin);
	check(run(d, .Save, trust.copy_store(store)).ok, "saved");

	// Restart: what was saved is loaded, and a history older than it is refused.
	d = restart(d, path);
	loaded := run(d, .Load).store;
	servers, peers := 0, 0;
	for loaded.entries { if it.kind == .Server servers += 1; if it.kind == .Peer peers += 1; }
	check(servers == 2 && peers == 2 && loaded.pins.count == 1, tprint("loaded % servers, % peers, % pins", servers, peers, loaded.pins.count));
	e := trust.find_entry(*loaded, .Server, cast([]u8) srv.root);
	check(e != null && e.label == "Server" && e.how == .Invite && e.added > 0, "label, how and date survive");
	pe := trust.find_entry(*loaded, .Peer, peer("discord", "111"));
	check(pe != null && pe.how == .Verified && memcmp(pe.root.data, pa.root.data, 32) == 0, "a verified peer reads back");
	pe = trust.find_entry(*loaded, .Peer, peer("discord", "222"));
	check(pe != null && pe.how == .First_Seen, "an unverified one is first seen");
	w2: witness.Witness;
	trust.restore(*w2, *loaded);
	check(witness.observe(*w2, srv.root, u1) == .Older, "after a restart, the older history is refused (rollback)");
	check(witness.observe(*w2, srv.root, u0) == .Older, "so is the genesis");
	check(witness.observe(*w2, srv.root, uA) == .Same, "the held history is the same");
	check(witness.observe(*w2, srv.root, uB) == .Fork && witness.forked(*w2, srv.root), "a conflicting one is a fork");
	changed = trust.sync_from_witness(*w2, *loaded, .Invite);
	check(changed.count == 1, "only the forked entry changed");
	check(run(d, .Save, trust.copy_store(loaded)).ok, "the fork is saved");
	d = restart(d, path);
	loaded2 := run(d, .Load).store;
	w3: witness.Witness;
	trust.restore(*w3, *loaded2);
	check(witness.forked(*w3, srv.root), "a fork is still a fork after another restart");
	check(witness.observe(*w3, srv.root, uA) == .Blocked, "and the server stays blocked");

	// The export, signed by an identity.
	k2 := suite2.identity_generate();
	ilog, iok := authority.create2(*k2, now_ms() + 30 * DAY);
	check(iok, "an identity");
	ilog_update := array_copy(authority.update(*ilog, 0));
	_, lk := authority.load(k2.root, ilog_update);
	check(lk, tprint("the identity's own log loads (% bytes)", ilog_update.count));
	clean := trust.copy_store(store); // History A and its pin: the first computer's.
	for *clean.entries if it.kind == .Server it.label = copy_string("Server");
	for loaded.entries if it.kind == .Peer array_add(*clean.entries, trust.copy_entry(it));
	file, fok := trust.export_make(clean, *k2, ilog_update);
	check(fok && file.count > 0, "an export");
	ex, why := trust.export_parse(file);
	check(why == "" && memcmp(ex.signer.data, k2.root.data, 32) == 0, tprint("it parses and names its signer: %", why));
	check(ex.entries.count == 3 && ex.pins.count == 1, tprint("it holds the servers and the verified peer: % entries, % pins", ex.entries.count, ex.pins.count));
	for ex.entries if it.kind == .Peer check(it.how == .Verified, "only verified peers are exported");

	// A tampered, truncated or foreign file never imports.
	for 0..59 {
		bad := array_copy(file);
		pos := cast(int) (random_get() % cast(u64) bad.count);
		bad[pos] ^= xx (random_get() % 255 + 1);
		_, w := trust.export_parse(bad);
		check(w != "", tprint("a flipped byte at % was accepted", pos));
	}
	for 0..39 {
		cut := cast(int) (random_get() % cast(u64) file.count);
		_, w := trust.export_parse(array_view(file, 0, cut));
		check(w != "", tprint("a file cut to % was accepted", cut));
	}
	_, w0 := trust.export_parse(.[]);
	check(w0 != "", "an empty file");

	// Files that are signed but hold junk: the parser must stay inside the buffer and never import it.
	junk_ok := 0;
	for 0..299 {
		body: [..]u8;
		array_add(*body, ..cast([]u8) trust.EXPORT_MAGIC);
		array_add(*body, ..cast([]u8) k2.root);
		trust.put_bytes(*body, ilog_update);
		n := random_get() % 200;
		for 0..cast(s64) n { array_add(*body, xx random_get()); if random_get() % 3 == 0 array_add(*body, 0); }
		if random_get() % 2 {
			// A plausible header with a random count, to reach the entry loop.
			array_resize(*body, trust.EXPORT_MAGIC.count + 32 + 4 + ilog_update.count);
			trust.put_u32(*body, xx (random_get() % 8));
			for 0..cast(s64) (random_get() % 120) array_add(*body, xx random_get());
		}
		sig, sok := crypto.blincs_sign(k2.signing, k2.signing_pub, trust.signed_message(body), k2.cache);
		check(sok, "signed a junk body");
		array_add(*body, ..cast([]u8) sig);
		_, w := trust.export_parse(body);
		if w == "" junk_ok += 1;
	}
	check(junk_ok == 0, tprint("% junk bodies were accepted", junk_ok));

	// The second computer: knows nothing but Ann's peer row (unverified), and an older history of the server.
	path2 := tprint("%/second.db", DIR);
	d2 := e2e.start(path2);
	{
		j := New(Tj);
		j.id, j.root = peer("discord", "111"), pa.root;
		j.run = (d: *e2e.Db, jj: *e2e.Job) { j := cast(*Tj) jj; j.ok = sqlite.run(d.sql, "INSERT INTO peers(party, root, verified) VALUES(?, ?, 0);", j.id, cast([]u8) j.root); };
		e2e.submit(d2, j);
		while !e2e.is_done(j) sleep_milliseconds(1);
		check(j.ok, "a peer here");
	}
	cur := run(d2, .Load).store;
	plan := trust.plan_import(*cur, *ex);
	adds, verifies, skips, pins := 0, 0, 0, 0;
	for plan.changes {
		if it.kind == .Add adds += 1;
		if it.kind == .Verify verifies += 1;
		if it.kind == .Skip skips += 1;
		if it.kind == .Pin_Add pins += 1;
	}
	check(adds == 2 && verifies == 1 && skips == 0 && pins == 1, tprint("the plan: % adds, % verifies, % skips, % pin lines", adds, verifies, skips, pins));
	check(trust.has_changes(plan), "the plan changes something");
	check(cur.entries.count == 1, "nothing was applied by planning");
	wb: witness.Witness;
	trust.restore(*wb, *cur);
	check(wb.entries.count == 0, "planning left the witness alone");
	trust.import_observe(*wb, *ex);
	check(witness.observe(*wb, srv.root, u1) == .Older, "the imported history refuses a rollback at once");
	changed = trust.sync_from_witness(*wb, *cur, .Imported);
	trust.import_labels(*cur, *ex);
	for plan.pins array_add(*cur.pins, it);
	check(changed.count == 2, "two entries to save");
	check(run(d2, .Save, trust.copy_store(cur)).ok, "saved on the second computer");
	{
		j := New(Tj);
		j.peers = plan.verify;
		j.run = (d: *e2e.Db, jj: *e2e.Job) { j := cast(*Tj) jj; j.ok = trust.db_verify_peers(d.sql, j.peers); };
		e2e.submit(d2, j);
		while !e2e.is_done(j) sleep_milliseconds(1);
		check(j.ok, "the peer is marked verified");
	}
	d2 = restart(d2, path2);
	back := run(d2, .Load).store;
	e = trust.find_entry(*back, .Server, cast([]u8) srv.root);
	check(e != null && e.how == .Imported && e.label == "Server", "the import is kept, marked imported");
	pe = trust.find_entry(*back, .Peer, peer("discord", "111"));
	check(pe != null && pe.how == .Verified, "the peer is verified after a restart");
	check(back.pins.count == 1, "the pin is kept");
	wc: witness.Witness;
	trust.restore(*wc, *back);
	check(witness.observe(*wc, srv.root, u1) == .Older && witness.observe(*wc, srv.root, uA) == .Same, "rollback is refused across the restart there too");

	// A file with an older history than ours changes nothing; a conflicting one is shown as one.
	plan = trust.plan_import(*back, *ex);
	same := 0;
	for plan.changes if it.kind == .Same same += 1;
	check(same >= 3 && !trust.has_changes(plan), "importing the same file again changes nothing");
	older, _ := make_old_export(*k2, ilog_update, srv, u1);
	plan = trust.plan_import(*back, *older);
	check(plan.changes.count >= 1 && plan.changes[0].kind == .Older, "an older history stays older");
	conflict, _ := make_old_export(*k2, ilog_update, srv, uB);
	plan = trust.plan_import(*back, *conflict);
	check(plan.changes.count >= 1 && plan.changes[0].kind == .Conflict, "a conflicting history is shown as a conflict");
	trust.import_observe(*wc, *conflict);
	check(witness.forked(*wc, srv.root), "applying it blocks the server");
	// A history that doesn't verify against its root is left out.
	forged, _ := make_old_export(*k2, ilog_update, srv2, uB);
	plan = trust.plan_import(*back, *forged);
	check(plan.changes.count >= 1 && plan.changes[0].kind == .Invalid, "a history that isn't the root's is left out");

	// Removing a server root drops its history and pins; removing a peer unverifies it.
	trust.forget_server(*wc, *back, srv.root);
	check(trust.find_entry(*back, .Server, cast([]u8) srv.root) == null && back.pins.count == 0 && wc.entries.count == 1, "forgotten in memory");
	rj := New(Tj);
	rj.kind = .Server;
	rj.id = array_copy(cast([]u8) srv.root);
	rj.run = (d: *e2e.Db, jj: *e2e.Job) { j := cast(*Tj) jj; j.ok = trust.db_remove(d.sql, j.kind, j.id); };
	e2e.submit(d2, rj);
	while !e2e.is_done(rj) sleep_milliseconds(1);
	check(rj.ok, "removed on disk");
	pj := New(Tj);
	pj.kind = .Peer;
	pj.id = peer("discord", "111");
	pj.run = rj.run;
	e2e.submit(d2, pj);
	while !e2e.is_done(pj) sleep_milliseconds(1);
	d2 = restart(d2, path2);
	gone := run(d2, .Load).store;
	check(trust.find_entry(*gone, .Server, cast([]u8) srv.root) == null && gone.pins.count == 0, "the server is gone after a restart");
	pe = trust.find_entry(*gone, .Peer, peer("discord", "111"));
	check(pe != null && pe.how == .First_Seen, "the peer is unverified but still known");

	e2e.stop(d);
	e2e.stop(d2);
	if failed { print("trust: % failed\n", failed); exit(1); }
	print("trust: ok\n");
}

// make_old_export is a signed export of one server's history, from the same identity.
make_old_export :: (k2: *suite2.Keys2, log: []u8, root: keys.Keypair, update: []u8) -> trust.Export, bool {
	s: trust.Store;
	e: trust.Entry;
	e.kind = .Server;
	e.how = .Invite;
	e.id, e.root, e.update, e.added = array_copy(cast([]u8) root.root), root.root, update, now_ms();
	array_add(*s.entries, e);
	f, ok := trust.export_make(s, k2, log);
	ex, why := trust.export_parse(f);
	check(ok && why == "", tprint("a small export: %", why));
	return ex, ok;
}

seed: u64;
