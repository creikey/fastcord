// Settings > Keys (FEDERATED.md §26): the identity keypairs: create, rename, export, import, rotate, the
// recovery key's export, the default and which keypair each self-hosted server uses. The work runs as key
// jobs (identity.jai); this page only draws and starts them.

Keys_Page :: struct {
	sel: int;
	name_ed, path_ed, pass_ed: ui.Editor;
	message: string; // The last job's result, heap.
	message_ok: bool;
}
kp: Keys_Page;

keys_page :: () {
	if !set_page_begin("keyspage") return;
	defer set_page_end();
	set_heading(L("Keys"));
	if !atomic_load(*idk.done) {
		set_para("loading", L("Loading your keys…"), .Normal, 14, 18, T("--text-muted"));
		return;
	}
	busy := key_job_busy();
	bad := T("--text-feedback-critical");
	if idk.problems.count {
		label(L("Your keys can't be opened"), .Semibold, 16, bad, 20);
		spacer(.Y, 8);
		for idk.problems set_para(tprint("problem%", it_index), tprint("%: %", ifx it.file then it.file else L("The keys folder"), it.reason), .Normal, 14, 18, T("--text-default"));
		spacer(.Y, 8);
		set_para("problemhelp", L("fastcord leaves the files alone and makes no new identity while they exist. Fix the cause, or move them away yourself, then try again."), .Normal, 14, 18, T("--text-muted"));
		spacer(.Y, 12);
		if set_button(L("Retry##keyretry"), .Primary, !busy) identity_reload();
		set_divider();
	}
	if idk.save_error {
		set_para("saveerr", idk.save_error, .Normal, 14, 18, bad);
		spacer(.Y, 8);
		if set_button(L("Retry saving##keysave"), .Primary, !busy) key_job_start(.Save);
		set_divider();
	}
	if idk.log_error {
		set_para("logerr", idk.log_error, .Normal, 14, 18, bad);
		spacer(.Y, 16);
	}
	if idk.list.count == 0 return;
	kp.sel = clamp(kp.sel, 0, idk.list.count - 1);

	set_para("keyshelp", L("A keypair is your account on self-hosted servers. Keep a passphrase-protected export somewhere safe: it is the only backup that survives losing this computer."), .Normal, 14, 18, T("--text-muted"));
	spacer(.Y, 16);
	dflt := identity_for(default_key);
	for k, i: idk.list {
		sel := i == kp.sel;
		r := row(tprint("key%", i), .Clickable | .Draw_Background | .Hot_Animation);
		r.semantic_size = .[ui.pct(1), ui.px(72)];
		r.style.radius = all4(8);
		r.style.bg = ifx sel then T("--background-mod-normal") else .{};
		r.style.bg_hot = ifx sel then r.style.bg else T("--background-mod-subtle");
		if ui.signal(r).clicked kp.sel = i;
		{ ui.parent(r); defer ui.pop_parent();
			spacer(.X, 12);
			col := ui.box("col");
			col.semantic_size = .[ui.fill(), ui.children()];
			col.layout_axis = .Y;
			{ ui.parent(col); defer ui.pop_parent();
				set_para("name", tprint("%%", k.name, ifx i == dflt then L(" (default)") else ""), .Semibold, 16, 20, T("--text-strong"));
				set_para("root", tprint("%…", slice(keys.root_hex(k.root), 0, 24)), .Normal, 12, 16, T("--text-muted"));
				status := tprint("%, %", ifx k.has_recovery then L("recovery key on this computer") else L("recovery key not on this computer"), ifx k.rotated then L("rotated") else L("never rotated"));
				if i < idk.logs.count && idk.logs[i].view.checkpoint.sequence status = tprint("%, %", status, tprint(L("log at checkpoint %"), idk.logs[i].view.checkpoint.sequence));
				set_para("status", status, .Normal, 12, 16, T("--text-muted"));
				if i < idk.v2.count {
					s2 := idk.v2[i];
					if s2.status == .Working set_para("suite2", L("New keys (suite 2): making them, about half a minute. Nothing is lost; messages you could read stay readable."), .Normal, 12, 16, T("--text-muted"));
					else if s2.status == .Ready set_para("suite2", L("New keys (suite 2): in use. Older messages stay readable."), .Normal, 12, 16, T("--text-muted"));
					else if s2.status == .Failed set_para("suite2", tprint(L("New keys (suite 2) couldn't be made: %"), s2.message), .Normal, 12, 16, bad);
				}
			}
			spacer(.X, 12);
		}
		spacer(.Y, 4);
	}
	if kp.message {
		spacer(.Y, 8);
		set_para("message", kp.message, .Normal, 14, 18, ifx kp.message_ok then T("--text-feedback-positive") else bad);
	}
	if busy {
		spacer(.Y, 8);
		set_para("busy", L("Working… this takes a few seconds."), .Normal, 14, 18, T("--text-muted"));
	}
	set_divider();

	set_para("selected", tprint(L("Selected: %"), idk.list[kp.sel].name), .Semibold, 16, 20, T("--text-strong"));
	spacer(.Y, 12);
	set_para("namelabel", L("NAME"), .Bold, 12, 16, T("--text-default"));
	spacer(.Y, 4);
	set_input("name", *kp.name_ed, L("Name for a new keypair, or the new name"), max_runes = 60);
	spacer(.Y, 8);
	n := trim(ui.editor_text(*kp.name_ed));
	if set_button(L("Create a New Keypair##keycreate"), .Primary, !busy && n != "" && idk.list.count < MAX_KEYS) key_job_start(.Create, name = n);
	spacer(.Y, 8);
	if set_button(L("Rename the Selected Keypair##keyrename"), .Secondary, !busy && n != "") key_job_start(.Rename, kp.sel, name = n);
	spacer(.Y, 8);
	if set_button(L("Make the Selected Keypair the Default##keydefault"), .Secondary, kp.sel != dflt) {
		free(default_key);
		default_key = copy_string(keys.root_hex(idk.list[kp.sel].root));
	}
	set_divider();

	set_para("aboutlabel", L("ENCRYPTED MESSAGES WHILE YOU'RE AWAY"), .Bold, 12, 16, T("--text-default"));
	spacer(.Y, 4);
	set_para("abouthelp", L("Your signed key bundle is filed on the self-hosted servers you're in, so others can start an encrypted chat with you while you're offline. On Discord they find you by a line in your About Me. Adding it shows everyone that this account uses fastcord."), .Normal, 14, 18, T("--text-muted"));
	spacer(.Y, 8);
	if set_button(L("Copy the About Me Line##keyabout"), .Secondary) platform.clipboard_set(keydir.fingerprint_line(idk.list[kp.sel].root));
	set_divider();

	set_para("filelabel", L("FILE, AND PASSPHRASE"), .Bold, 12, 16, T("--text-default"));
	spacer(.Y, 4);
	set_input("path", *kp.path_ed, L("A new file's path, or an export to import"));
	spacer(.Y, 8);
	set_input("pass", *kp.pass_ed, L("Passphrase (used as typed)"), password = true);
	spacer(.Y, 8);
	path, pass := trim(ui.editor_text(*kp.path_ed)), ui.editor_text(*kp.pass_ed);
	ready := !busy && path != "" && pass != "";
	if set_button(L("Export the Selected Keypair##keyexport"), .Primary, ready) key_job_start(.Export, kp.sel, path = path, password = pass);
	spacer(.Y, 8);
	if set_button(L("Import a Keypair##keyimport"), .Secondary, ready) key_job_start(.Import, path = path, password = pass);
	spacer(.Y, 8);
	if idk.list[kp.sel].has_recovery {
		set_para("recoveryhelp", L("The recovery key signs key rotations. It sits beside your signing key now, where a thief would take both. Export it, then it is removed from this computer."), .Normal, 14, 18, T("--text-muted"));
		spacer(.Y, 8);
		if set_button(L("Export the Recovery Key and Remove It From This Computer##keyrecovery"), .Danger, ready) key_job_start(.Export_Recovery, kp.sel, path = path, password = pass);
	}
	set_divider();

	set_para("rotatehelp", L("Rotate replaces one key, signed by the recovery key. Everyday keys can't rotate themselves."), .Normal, 14, 18, T("--text-muted"));
	spacer(.Y, 8);
	s2 := idk.v2[kp.sel];
	can_rotate := !busy && idk.list[kp.sel].has_recovery && s2.status != .Ready && s2.status != .Working; // Once moved to suite 2, rotating the old keys is over.
	if s2.status == .Ready {
		set_para("rotatemoved", L("This keypair has new keys (suite 2). Rotating the old ones is over; new messages use the new keys, and what you have is kept."), .Normal, 14, 18, T("--text-muted"));
		spacer(.Y, 8);
	}
	if s2.status == .Failed {
		if set_button(L("Try the New Keys Again##keysuite2"), .Primary, !busy) { s2.status = .None; }
		spacer(.Y, 8);
	}
	if set_button(L("Rotate the Signing Key##rotsign"), .Secondary, can_rotate) key_job_start(.Rotate, kp.sel, leaf = .Signing);
	spacer(.Y, 8);
	if set_button(L("Rotate the Exchange Key##rotexch"), .Secondary, can_rotate) key_job_start(.Rotate, kp.sel, leaf = .Exchange);
	spacer(.Y, 8);
	if set_button(L("Rotate the Recovery Key##rotrec"), .Secondary, can_rotate) key_job_start(.Rotate, kp.sel, leaf = .Recovery);

	if hosted.count {
		set_divider();
		set_heading(L("Keypair for Each Server"));
		names: [..]string;
		names.allocator = temp;
		for idk.list array_add(*names, it.name);
		for h: hosted if !h.forget {
			set_para(tprint("srv%", h.inv.id_hex), ifx h.title then h.title else h.name, .Medium, 16, 20, T("--text-strong"));
			spacer(.Y, 8);
			pick := select_field(tprint("srvkey%", h.inv.id_hex), array_copy(names,, temp), identity_for(h.key_root));
			if pick >= 0 && pick < idk.list.count {
				free(h.key_root);
				h.key_root = copy_string(keys.root_hex(idk.list[pick].root));
			}
			spacer(.Y, 16);
		}
		set_para("srvhelp", L("A change applies the next time fastcord logs in to that server."), .Normal, 12, 16, T("--text-muted"));
	}
}
