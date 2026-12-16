// The trust store in the app (src/trust): the database job that reads and writes it in fastcord.db, the worker thread that
// exports and imports a signed file, and Settings > Trusted Identities. Nothing here waits on disk or on signature checks
// on the UI thread: the database thread and a worker do that, and the frame polls them.

Trust_Op :: enum u8 { Load; Refresh; Save; Remove; Verify; Forget_Alias; }

Trust_Job :: struct {
	#as using job: e2e.Job;
	op: Trust_Op;
	store: trust.Store;
	kind: trust.Kind;
	id: []u8;
	peers: []trust.Entry;
	ok: bool;
}

Work_Kind :: enum u8 { Export; Preview; Apply; }

// One export or import at a time, on a thread. Everything in it is heap.
Trust_Work :: struct {
	thread: *Thread;
	kind: Work_Kind;
	path: string;
	store: trust.Store;      // A copy, for the plan.
	owners: [..][32]u8;      // The roots of the keypairs we hold: a file must be signed by one of them.
	k2: suite2.Keys2;        // Export: the identity that signs.
	have_k2: bool;
	root: [32]u8;
	ex: trust.Export;        // Preview: the parsed file; Apply: the same file.
	plan: trust.Plan;
	message: string;
	ok: bool;
}

Trust_State :: struct {
	store: trust.Store;
	started: bool;
	loaded: s32;             // Atomic: set once what fastcord.db holds is in the witness, which logins wait for.
	jobs: [..]*Trust_Job;
	work: *Trust_Work;
	path_ed: ui.Editor;
	message: string;         // The last result, heap.
	message_ok: bool;
	have_plan: bool;
	ex: trust.Export;
	plan: trust.Plan;
	refreshed: float64;
}
trs: Trust_State;

trust_say :: (text: string, ok: bool) {
	free(trs.message);
	trs.message, trs.message_ok = copy_string(text), ok;
}

trust_submit :: (op: Trust_Op, store := trust.Store.{}, kind := trust.Kind.None, id: []u8 = .[], peers: []trust.Entry = .[]) {
	if !e2e_db return;
	push_allocator(context.default_allocator);
	j := New(Trust_Job);
	j.op, j.store, j.kind, j.id, j.peers = op, store, kind, id, peers;
	j.run = (d: *e2e.Db, jj: *e2e.Job) {
		j := cast(*Trust_Job) jj;
		if j.op == {
			case .Load; #through;
			case .Refresh; j.store = trust.db_load(d.sql);
			case .Save; j.ok = trust.db_save(d.sql, j.store);
			case .Remove; j.ok = trust.db_remove(d.sql, j.kind, j.id);
			case .Verify; j.ok = trust.db_verify_peers(d.sql, j.peers);
			case .Forget_Alias; j.ok = j.id.count == 32 && trust.db_forget_alias(d.sql, (cast(*[32]u8) j.id.data).*);
		}
	};
	array_add(*trs.jobs, j);
	e2e.submit(e2e_db, j);
}

// trust_save writes the server entries and pins (a copy goes to the database thread).
trust_save :: () {
	push_allocator(context.default_allocator);
	trust_submit(.Save, trust.copy_store(trs.store));
}

// trust_frame starts the first read, merges what the jobs and the worker finished, and is called every frame.
trust_frame :: () {
	if !trs.started && e2e_db {
		trs.started = true;
		trust_submit(.Load);
	}
	for < trs.jobs {
		j := it;
		if !e2e.is_done(j) continue;
		array_unordered_remove_by_index(*trs.jobs, it_index);
		if j.op == .Load {
			if !j.failed trust_merge_first(j.store);
			atomic_store(*trs.loaded, 1);
		} else if j.op == .Refresh && !j.failed {
			trust_merge_peers(j.store);
		} else if (j.op == .Remove || j.op == .Verify) && !j.failed {
			trust_submit(.Refresh);
		}
		if j.op == .Save || j.op == .Remove || j.op == .Verify || j.op == .Forget_Alias if !j.ok || j.failed trust_say(L("Couldn't save the trust store."), false);
		if j.op == .Save trust.free_store(*j.store);
		for *j.peers trust.free_entry(it);
		free(j.peers.data);
		free(j.id.data);
		free(j);
	}
	if trs.work && thread_is_done(trs.work.thread) trust_work_done();
	names_frame();
}

// trust_merge_first takes what fastcord.db held: its histories go into the witness (which refuses anything older from
// now on), a root only settings.json knew (from before the trust store) gets its entry, and the pins come back.
trust_merge_first :: (loaded: trust.Store) {
	locks.lock(*hosted_recs.mu);
	trust.restore(*hosted_recs.w, *loaded);
	trs.store = loaded;
	changed := trust.sync_from_witness(*hosted_recs.w, *trs.store, .Invite);
	locks.unlock(*hosted_recs.mu);
	for trs.store.pins {
		key := tprint("%/%", keys.root_hex(it.server), it.author);
		if !table_find_pointer(*hosted_authors, key) table_set(*hosted_authors, copy_string(key), copy_string(keys.root_hex(it.root)));
	}
	if changed.count trust_save();
}

// trust_merge_peers replaces the DM peers with a fresh read; the servers are the witness's, not the database's, here.
trust_merge_peers :: (fresh: trust.Store) {
	for < trs.store.entries if it.kind == .Peer {
		trust.free_entry(*trs.store.entries[it_index]);
		array_ordered_remove_by_index(*trs.store.entries, it_index);
	}
	for *fresh.entries { // Peers move over; the rest of the read is dropped.
		if it.kind == .Peer array_add(*trs.store.entries, it.*);
		else trust.free_entry(it);
	}
	array_free(fresh.entries);
	for fresh.pins free(it.author);
	array_free(fresh.pins);
	for fresh.names free(it.path);
	array_free(fresh.names);
	for fresh.aliases free(it.text);
	array_free(fresh.aliases);
	trs.refreshed = platform.time_now();
}

// trust_note_server files a joined server's root after a login moved its record, with its name.
trust_note_server :: (h: *Hosted_Server) {
	if !h.inv.has_root return;
	locks.lock(*hosted_recs.mu);
	changed := trust.sync_from_witness(*hosted_recs.w, *trs.store, .Invite);
	locks.unlock(*hosted_recs.mu);
	dirty := changed.count > 0;
	e := trust.find_entry(*trs.store, .Server, cast([]u8) h.inv.root);
	name := ifx h.title then h.title else tprint("%:%", h.inv.host, h.inv.port);
	if e && e.label != name {
		free(e.label);
		e.label = copy_string(name);
		dirty = true;
	}
	if dirty trust_save();
	names_check_joined(h);
}

// trust_note_author pins the root a member of a server was first seen under (the caller checked it isn't pinned yet).
trust_note_author :: (server: [32]u8, author: string, root: [32]u8) {
	p := trust.Pin.{server = server, author = copy_string(author), root = root};
	array_add(*trs.store.pins, p);
	trust_save();
}

trust_remove :: (e: trust.Entry) {
	id := array_copy(e.id,, context.default_allocator); // forget_server frees e's own copy.
	joined := false;
	for hosted if it.inv.has_root && memcmp(it.inv.root.data, e.root.data, 32) == 0 joined = true;
	if e.kind == .Server {
		locks.lock(*hosted_recs.mu);
		trust.forget_server(*hosted_recs.w, *trs.store, e.root);
		locks.unlock(*hosted_recs.mu);
		prefix := tprint("%/", keys.root_hex(e.root));
		stale: [..]string;
		stale.allocator = temp;
		for v, k: hosted_authors if begins_with(k, prefix) array_add(*stale, k);
		for stale table_remove(*hosted_authors, it);
		trust_say(ifx joined then L("Removed. You are still in that server, and its invite pins it again the next time it connects.") else L("Removed."), true);
		settings_save(); // The legacy copy in settings.json goes with it.
	} else {
		trust_say(L("Removed: that person is no longer marked verified. The conversation keeps working."), true);
	}
	push_allocator(context.default_allocator);
	trust_submit(.Remove, kind = e.kind, id = id);
}

// ---- Export and import (a worker thread) ----

trust_work_start :: (kind: Work_Kind) {
	if trs.work return;
	path := trim(ui.editor_text(*trs.path_ed));
	if !path && kind != .Apply { trust_say(L("Type the file's path first."), false); return; }
	push_allocator(context.default_allocator);
	w := New(Trust_Work);
	w.kind, w.path = kind, copy_string(path);
	w.store = trust.copy_store(trs.store);
	for idk.list array_add(*w.owners, it.root);
	if kind == .Export {
		i := identity_for(default_key);
		k2 := identity_k2(i);
		if i < 0 || !k2 { trust_say(L("Your keys aren't ready: signing needs the new keys (Settings > Keys)."), false); free(w); return; }
		w.k2, w.have_k2, w.root = k2.*, true, idk.list[i].root;
	}
	if kind == .Apply {
		w.ex, w.plan = trs.ex, trs.plan;
		trs.ex, trs.plan, trs.have_plan = .{}, .{}, false;
	}
	w.thread = dc.spawn(w, trust_work_run);
	trs.work = w;
}

trust_work_run :: (w: *Trust_Work) {
	if w.kind == {
		case .Export;
			log, st := auth.read_log(app_data_dir("keys"), w.root);
			defer auth.free_log(*log);
			if st != .Ok { w.message = copy_string(L("Your identity's history can't be read.")); return; }
			file, ok := trust.export_make(w.store, *w.k2, auth.update(*log, 0));
			if !ok { w.message = copy_string(L("Couldn't sign the export.")); return; }
			if !write_entire_file(w.path, cast(string) file) { w.message = copy_string(tprint(L("Couldn't write %."), w.path)); return; }
			n := 0;
			for w.store.entries if it.kind == .Server || it.how == .Verified n += 1;
			w.message, w.ok = copy_string(tprint(L("Exported % entries, signed by your identity."), n)), true;
		case .Preview;
			data, rok := read_entire_file(w.path);
			if !rok || data.count > trust.MAX_EXPORT { w.message = copy_string(tprint(L("Couldn't read %."), w.path)); return; }
			ex, why := trust.export_parse(cast([]u8) data);
			if why { w.message = copy_string(why); return; }
			mine := false;
			for w.owners if memcmp(it.data, ex.signer.data, 32) == 0 mine = true;
			if !mine { w.message = copy_string(L("That file was signed by an identity that isn't yours, so it is refused.")); trust.free_export(*ex); return; }
			w.ex = ex;
			w.plan = trust.plan_import(*w.store, *w.ex);
			w.ok = true;
		case .Apply;
			locks.lock(*hosted_recs.mu);
			trust.import_observe(*hosted_recs.w, *w.ex);
			locks.unlock(*hosted_recs.mu);
			w.ok = true;
	}
}

trust_work_done :: () {
	w := trs.work;
	trs.work = null;
	thread_deinit(w.thread);
	free(w.thread);
	if w.kind == .Export {
		trust_say(w.message, w.ok);
	} else if w.kind == .Preview {
		if w.ok {
			trs.ex, trs.plan, trs.have_plan = w.ex, w.plan, true;
			if !trust.has_changes(trs.plan) trust_say(L("Nothing in that file would change anything."), true);
			else trust_say(L("Check what would change, then apply it."), true);
		} else trust_say(w.message, false);
	} else if w.ok {
		changed := trust_apply_merge(w);
		trust_say(tprint(L("Imported: % trust entries changed."), changed), true);
	}
	free(w.message);
	free(w.path);
	free(w);
}

// trust_apply_merge files what an import put in the witness: entries, labels, pins, and the DM peers to mark verified.
trust_apply_merge :: (w: *Trust_Work) -> int {
	locks.lock(*hosted_recs.mu);
	changed := trust.sync_from_witness(*hosted_recs.w, *trs.store, .Imported);
	locks.unlock(*hosted_recs.mu);
	trust.import_labels(*trs.store, *w.ex);
	for w.plan.pins {
		array_add(*trs.store.pins, it);
		table_set(*hosted_authors, copy_string(tprint("%/%", keys.root_hex(it.server), it.author)), copy_string(keys.root_hex(it.root)));
	}
	n := changed.count + w.plan.pins.count + w.plan.verify.count;
	trust_save();
	if w.plan.verify.count {
		push_allocator(context.default_allocator);
		trust_submit(.Verify, peers = array_copy(w.plan.verify));
	}
	return n;
}

// ---- Settings > Trusted Identities ----

trust_how :: (e: trust.Entry) -> string {
	if e.how == {
		case .Invite; return L("Pinned from an invite.");
		case .Verified; return L("Verified: you compared safety numbers.");
		case .First_Seen; return L("Key taken when the conversation began; safety numbers not compared.");
		case .Imported; return L("Imported from your trust export.");
		case .Delegated; return L("Delegated: a name from an identity you trust led to it.");
	}
	return "";
}

trust_page :: () {
	if !set_page_begin("trustpage") return;
	defer set_page_end();
	set_heading(L("Trusted Identities"));
	set_para("trusthelp", L("Every root fastcord trusts: servers you joined by invite and people whose keys it holds. There is no certificate store and nothing is trusted by default. Removing a root drops what fastcord remembers of it."), .Normal, 14, 18, T("--text-muted"));
	spacer(.Y, 16);
	if !atomic_load(*trs.loaded) {
		set_para("loading", L("Loading…"), .Normal, 14, 18, T("--text-muted"));
		return;
	}
	if platform.time_now() - trs.refreshed > 3 && !trs.jobs.count {
		trs.refreshed = platform.time_now();
		trust_submit(.Refresh);
	}
	shown := 0;
	for e, i: trs.store.entries {
		if shown >= 200 break;
		shown += 1;
		r := ui.box(tprint("trust%", i));
		r.semantic_size = .[ui.pct(1), ui.children()];
		r.layout_axis = .Y;
		{ ui.parent(r); defer ui.pop_parent();
			name := names_title(e);
			set_para("name", tprint("%  %", ifx e.kind == .Server then L("Server") else L("Person"), name), .Semibold, 16, 20, T("--text-strong"));
			set_para("root", tprint("%…", slice(keys.root_hex(e.root), 0, 32)), .Normal, 12, 16, T("--text-muted"));
			set_para("how", trust_how(e), .Normal, 12, 16, T("--text-muted"));
			for n, ni: trs.store.names if same_root(n.root, e.root) set_para(tprint("named%", ni), tprint(L("Named %1 by %2."), n.path, names_root_text(n.anchor)), .Normal, 12, 16, T("--text-muted"));
			for w, wi: names_warnings(e.root) set_para(tprint("warn%", wi), w, .Normal, 12, 16, T("--text-feedback-critical"));
			if e.kind == .Server {
				if e.other.count set_para("forked", L("This server showed two histories. It stays blocked until its owner's recovery key signs a continuation."), .Normal, 12, 16, T("--text-feedback-critical"));
				for hosted if it.inv.has_root && memcmp(it.inv.root.data, e.root.data, 32) == 0 {
					set_para("joined", L("You are in this server."), .Normal, 12, 16, T("--text-muted"));
					break;
				}
				if e.added set_para("added", tprint(L("Trusted since %."), short_date(e.added)), .Normal, 12, 16, T("--text-muted"));
			}
			spacer(.Y, 4);
			if set_button(ifx e.kind == .Server then L("Remove##trustremove") else L("Mark Not Verified##trustremove"), .Secondary, !trs.work) trust_remove(e);
			spacer(.Y, 4);
			if nms.alias_open && same_root(nms.alias_root, e.root) {
				set_input("aliasinput",*nms.alias_ed, L("A name only you see"));
				spacer(.Y, 4);
				if set_button(L("Save Name##aliassave"), .Primary) {
					names_alias_set(e.root, ui.editor_text(*nms.alias_ed));
					nms.alias_open = false;
				}
				spacer(.Y, 4);
				if set_button(L("Cancel##aliascancel"), .Secondary) nms.alias_open = false;
			} else if set_button(L("Set Name##aliasset"), .Secondary) {
				nms.alias_open, nms.alias_root = true, e.root;
				ui.editor_set_text(*nms.alias_ed, names_alias_of(e.root));
			}
			spacer(.Y, 12);
		}
	}
	if !shown set_para("none", L("Nothing is trusted yet. Joining a server by invite, or verifying a person's safety number, adds it here."), .Normal, 14, 18, T("--text-default"));
	set_divider();

	set_para("filelabel", L("EXPORT OR IMPORT: FILE PATH"), .Bold, 12, 16, T("--text-default"));
	spacer(.Y, 4);
	set_input("trustpath", *trs.path_ed, L("A new file's path, or an export to import"));
	spacer(.Y, 8);
	busy := trs.work != null;
	if set_button(L("Export, Signed by Your Identity##trustexport"), .Primary, !busy) trust_work_start(.Export);
	spacer(.Y, 8);
	if set_button(L("Import: Show What Would Change##trustimport"), .Secondary, !busy) {
		trust_work_clear_plan();
		trust_work_start(.Preview);
	}
	if busy {
		spacer(.Y, 8);
		set_para("busy", L("Working…"), .Normal, 14, 18, T("--text-muted"));
	}
	if trs.message {
		spacer(.Y, 8);
		set_para("message", trs.message, .Normal, 14, 18, ifx trs.message_ok then T("--text-feedback-positive") else T("--text-feedback-critical"));
	}
	if trs.have_plan {
		spacer(.Y, 12);
		for c, i: trs.plan.changes {
			if i >= 12 {
				set_para("more", tprint(L("…and % more."), trs.plan.changes.count - 12), .Normal, 12, 16, T("--text-muted"));
				break;
			}
			bad := c.kind == .Conflict || c.kind == .Invalid;
			set_para(tprint("plan%", i), c.text, .Normal, 14, 18, ifx bad then T("--text-feedback-critical") else T("--text-default"));
			spacer(.Y, 4);
		}
		spacer(.Y, 8);
		if trust.has_changes(trs.plan) && set_button(L("Apply These Changes##trustapply"), .Primary, !busy) trust_work_start(.Apply);
		spacer(.Y, 8);
		if set_button(L("Cancel##trustcancel"), .Secondary, !busy) trust_work_clear_plan();
	}
}

trust_work_clear_plan :: () {
	trust.free_export(*trs.ex);
	trs.plan = .{};
	trs.have_plan = false;
}
