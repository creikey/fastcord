// Delegated names in the app (TODO.md Federation 2, FEDERATED.md 4 and 5). A name is "anchor/path": an identity we already
// trust (the anchor) said that path leads to a root. The hosted servers we are logged in to are the only place grants come
// from, and they are untrusted: every answer is checked again here (names.check_proof, inside names.resolve), and the
// whole resolution runs on a thread, never the UI thread. What a person pinned and the names they gave roots themselves
// live in the Trust store (fastcord.db); the verdicts of lookups are per run.

NAMES_FRESH_S :: 120.0;

Name_Verdict :: struct {
	res: names.Result;
	root: [32]u8;          // Where the name led, when it did.
	flags: names.Label_Flags;
	at: float64;
	pending: bool;
	no_hosts: bool;        // No hosted server to ask.
}

Name_Job :: struct {
	thread: *Thread;
	key: string;
	anchor: [32]u8;
	path: string;
	expect: [32]u8;        // The root the name should lead to (an invite's), if has_expect.
	has_expect: bool;
	hosts: [..]serve.Names_Host;
	view: []serve.Names_Host;
	pins: [..]names.Pin;
	out: names.Resolved;
	res: names.Result;
}

// A grant for one of our servers, made and filed on a thread (BLINCS signing takes a while).
Name_Publish :: struct {
	thread: *Thread;
	host: serve.Names_Host;
	label: string;
	server: [32]u8;
	identity: int;
	k2: *suite2.Keys2;
	anchor: [32]u8;
	ok: bool;
	why: string;
}

Names_State :: struct {
	jobs: [..]*Name_Job;
	verdicts: Table(string, Name_Verdict);
	checked: [..][32]u8;     // Servers whose invite's name was looked up this run.
	publish: *Name_Publish;
	publish_message: string; // Heap.
	publish_ok: bool;
	label_ed: ui.Editor;
	alias_ed: ui.Editor;
	alias_root: [32]u8;
	alias_open: bool;
}
nms: Names_State;

same_root :: (a: [32]u8, b: [32]u8) -> bool { return memcmp(a.data, b.data, 32) == 0; }

// names_anchor_trusted: a root that may vouch for names: one of our own identities, or any root in the trust store.
names_anchor_trusted :: (anchor: [32]u8) -> bool {
	for idk.list if same_root(it.root, anchor) return true;
	for trs.store.entries if same_root(it.root, anchor) return true;
	return false;
}

// names_root_text is how a root is called in a sentence: "you", the name we gave it, its server's name, or its first digits.
names_root_text :: (root: [32]u8) -> string {
	for idk.list if same_root(it.root, root) return L("your identity");
	for trs.store.aliases if same_root(it.root, root) return it.text;
	for trs.store.entries if same_root(it.root, root) && it.label.count return it.label;
	return tprint("%…", slice(keys.root_hex(root), 0, 12));
}

// names_title is the name shown for a trusted root: the one we gave it, else a name pinned for it, else what it calls itself.
names_title :: (e: trust.Entry) -> string {
	for trs.store.aliases if same_root(it.root, e.root) return it.text;
	for trs.store.names if same_root(it.root, e.root) return it.path;
	return ifx e.label then e.label else tprint("%…", slice(keys.root_hex(e.root), 0, 16));
}

names_alias_of :: (root: [32]u8) -> string {
	for trs.store.aliases if same_root(it.root, root) return it.text;
	return "";
}

// names_text_flags are the look-alike signs in a name (a path is read label by label).
names_text_flags :: (text: string) -> names.Label_Flags {
	flags: names.Label_Flags;
	rest := text;
	while true {
		slash := find_index_from_left(rest, #char "/");
		flags |= names.label_flags(ifx slash >= 0 then slice(rest, 0, slash) else rest);
		if slash < 0 break;
		rest = advance(rest, slash + 1);
	}
	return flags;
}

// names_warnings: why the name of this root deserves a second look, in temp. Two names that read alike (their UTS 39
// skeletons are equal) belong to different roots only by accident or by design, and the person is told either way.
names_warnings :: (root: [32]u8) -> []string {
	out: [..]string;
	out.allocator = temp;
	shown: [..]string;
	shown.allocator = temp;
	for trs.store.aliases if same_root(it.root, root) array_add(*shown, it.text);
	for trs.store.names if same_root(it.root, root) array_add(*shown, it.path);
	flags: names.Label_Flags;
	for shown flags |= names_text_flags(it);
	if flags & .Mixed_Script array_add(*out, L("Its name mixes letters of different alphabets, a common way to fake a name."));
	if flags & .Looks_Ascii array_add(*out, L("Its name isn't plain ASCII but looks like it. Check that it is the name you meant."));
	others: [..]string;
	others.allocator = temp;
	for trs.store.aliases if !same_root(it.root, root) array_add(*others, it.text);
	for trs.store.names if !same_root(it.root, root) array_add(*others, it.path);
	for mine: shown for other: others {
		if mine == other || names.skeleton_of(mine) == names.skeleton_of(other) {
			array_add(*out, tprint(L("Its name looks like “%”, the name of another identity you trust."), other));
			break;
		}
	}
	return out;
}

// ---- Lookups (a thread each) ----

names_lookup :: (anchor: [32]u8, path: string, expect: *[32]u8 = null, extra: *serve.Names_Host = null) -> *Name_Verdict {
	key := tprint("%/%", keys.root_hex(anchor), path);
	v := table_find_pointer(*nms.verdicts, key);
	if v && (v.pending || platform.time_now() - v.at < NAMES_FRESH_S) return v;
	push_allocator(context.default_allocator);
	if !v {
		table_set(*nms.verdicts, copy_string(key), .{});
		v = table_find_pointer(*nms.verdicts, key);
	}
	v.at, v.flags = platform.time_now(), names_text_flags(path);
	j := New(Name_Job);
	j.anchor, j.path = anchor, copy_string(path);
	if expect { j.expect, j.has_expect = expect.*, true; }
	add :: (j: *Name_Job, h: serve.Names_Host) { array_add(*j.hosts, .{copy_string(h.host), h.port, h.pin, copy_string(h.sni), copy_string(h.token)}); }
	if extra add(j, extra.*);
	for c: connections() {
		h := c.cfg.hosted;
		if h.host && c.token add(j, .{h.host, h.port, h.pin, h.server_id, c.token});
	}
	for trs.store.names array_add(*j.pins, .{it.anchor, copy_string(it.path), it.root});
	if !j.hosts.count {
		v.res = .Not_Found;
		v.no_hosts, v.pending = true, false;
		names_job_free(j);
		return v;
	}
	v.pending, v.no_hosts = true, false;
	j.key, j.view = copy_string(key), j.hosts;
	array_add(*nms.jobs, j);
	j.thread = dc.spawn(j, names_run);
	return v;
}

names_run :: (j: *Name_Job) {
	ctx: names.Context;
	ctx.source = serve.names_source(*j.view);
	ctx.pins = j.pins;
	j.out, j.res = names.resolve(*ctx, j.anchor, j.path, names.REC_SERVER, serve.unix_ms());
	platform.request_frame();
}

names_job_free :: (j: *Name_Job) {
	for j.hosts { free(it.host); free(it.sni); free(it.token); }
	array_free(j.hosts);
	for j.pins free(it.path);
	array_free(j.pins);
	free(j.path);
	free(j.key);
	free(j);
}

// names_frame finishes the lookups and the publishing that ended. Called every frame by trust_frame.
names_frame :: () {
	root_key_frame();
	for < nms.jobs {
		j := it;
		if !thread_is_done(j.thread) continue;
		thread_deinit(j.thread);
		free(j.thread);
		v := table_find_pointer(*nms.verdicts, j.key);
		if v {
			v.pending, v.res, v.root, v.at = false, j.res, j.out.root, platform.time_now();
			v.flags |= j.out.flags;
		}
		if j.res == .Ok && j.has_expect && same_root(j.out.root, j.expect) names_adopt(j.anchor, j.path, j.out.root, true);
		names_job_free(j);
		array_unordered_remove_by_index(*nms.jobs, it_index);
		platform.request_frame();
	}
	p := nms.publish;
	if p && thread_is_done(p.thread) {
		nms.publish = null;
		thread_deinit(p.thread);
		free(p.thread);
		free(nms.publish_message);
		nms.publish_ok = p.ok;
		if p.ok {
			names_adopt(p.anchor, p.label, p.server, false);
			nms.publish_message = copy_string(tprint(L("Published. Invites you make for this server now carry the name %."), p.label));
		} else {
			nms.publish_message = copy_string(p.why);
		}
		free(p.host.host); free(p.host.sni); free(p.host.token);
		free(p.label);
		free(p.why);
		free(p);
	}
}

// names_adopt pins a name that led where it should, and (from an invite) marks the server's root as trusted through it.
names_adopt :: (anchor: [32]u8, path: string, root: [32]u8, delegated: bool) {
	p, r := names.normalize_path(path);
	if r != .Ok || !p.count return;
	dirty := false;
	found := false;
	for *trs.store.names if same_root(it.anchor, anchor) && it.path == p {
		found = true;
		if !same_root(it.root, root) { it.root = root; dirty = true; }
	}
	if !found {
		array_add(*trs.store.names, .{anchor, copy_string(p), root, trust.unix_ms()});
		dirty = true;
	}
	e := trust.find_entry(*trs.store, .Server, cast([]u8) root);
	if delegated && e && e.how == .Invite { e.how = .Delegated; dirty = true; }
	if dirty trust_save();
}

// names_check_joined looks up the name a joined server's invite carried, through the servers we are in and the one just
// joined (its token isn't in a client yet). If the name leads to the invite's root, it is pinned and the root is trusted
// as delegated.
names_check_joined :: (h: *Hosted_Server) {
	if !h.inv.has_root return;
	anchor, path, ok := serve.invite_name(h.invite);
	if !ok || !names_anchor_trusted(anchor) return;
	for nms.checked if same_root(it, h.inv.root) return;
	array_add(*nms.checked, h.inv.root);
	extra := serve.Names_Host.{h.inv.host, h.inv.port, h.pin, h.inv.id_hex, h.token};
	root := h.inv.root;
	names_lookup(anchor, path, *root, ifx h.token then *extra else null);
}

// ---- Naming a server we own ----

names_publish_start :: (h: *Hosted_Server, text: string) {
	if nms.publish return;
	free(nms.publish_message);
	nms.publish_message, nms.publish_ok = "", false;
	say :: (text: string) #expand { nms.publish_message = copy_string(text); }
	label, err := names.normalize_label(text);
	if err != .None { say(L("That isn't a name fastcord can keep: use letters, digits and dashes, up to 63 bytes.")); return; }
	if !h.inv.has_root || !h.client || !h.client.token { say(L("This server has no root yet, or isn't connected.")); return; }
	i := identity_of_client(h.client);
	k2 := identity_k2(i);
	if i < 0 || !k2 { say(L("Your keys aren't ready: signing a name needs the new keys (Settings > Keys).")); return; }
	push_allocator(context.default_allocator);
	p := New(Name_Publish);
	c := h.client.cfg.hosted;
	p.host = .{copy_string(c.host), c.port, c.pin, copy_string(c.server_id), copy_string(h.client.token)};
	p.label, p.server, p.identity, p.k2, p.anchor = copy_string(label), h.inv.root, i, k2, k2.root;
	nms.publish = p;
	nms.publish_message = copy_string(L("Signing and publishing…"));
	p.thread = dc.spawn(p, (p: *Name_Publish) {
		log, st := auth.read_log(app_data_dir("keys"), idk.list[p.identity].root);
		defer auth.free_log(*log);
		if st != .Ok { p.why = copy_string(L("Your identity's history can't be read.")); platform.request_frame(); return; }
		now := serve.unix_ms();
		spec := names.Spec.{label = p.label, child = p.server, types = names.REC_SERVER, seq = cast(u64) (now / 1000),
			issued = now - 10 * 60 * 1000, expiry = now + 90 * 24 * 3600 * 1000};
		grant := names.issue2(p.k2, spec);
		if !grant.count {
			p.why = copy_string(L("Couldn't sign the name."));
		} else if serve.names_put(p.host.host, p.host.port, p.host.pin, p.host.sni, p.host.token, grant, auth.update(*log, 0)) {
			p.ok = true;
		} else {
			p.why = copy_string(L("The server didn't take the name. It needs a DHT node, and room for your identity's history."));
		}
		array_free(grant);
		platform.request_frame();
	});
}

// names_invite adds the name we published for a server's root to an invite for it, if we did.
names_invite :: (url: string, root: [32]u8) -> string {
	n := names_published(root);
	if !n return url;
	for trs.store.names if same_root(it.root, root) && it.path == n return serve.invite_url_named(url, it.anchor, n);
	return url;
}

// names_published: the name one of our identities gave this server's root, "" if none.
names_published :: (root: [32]u8) -> string {
	for n: trs.store.names if same_root(n.root, root) for idk.list if same_root(n.anchor, it.root) return n.path;
	return "";
}

// ---- Local names ----

names_alias_set :: (root: [32]u8, text_in: string) {
	text := trim(text_in);
	if text.count > trust.MAX_ALIAS {
		n := trust.MAX_ALIAS;
		while n > 0 && (text[n] & 0xC0) == 0x80 n -= 1;
		text = slice(text, 0, n);
	}
	for *trs.store.aliases if same_root(it.root, root) {
		free(it.text);
		if text.count {
			it.text = copy_string(text);
			trust_save();
		} else {
			array_ordered_remove_by_index(*trs.store.aliases, it_index);
			push_allocator(context.default_allocator);
			trust_submit(.Forget_Alias, id = array_copy(cast([]u8) root));
		}
		return;
	}
	if !text.count return;
	array_add(*trs.store.aliases, .{root, copy_string(text)});
	trust_save();
}

// ---- Drawing ----

// names_owner_section is Server Info's "Server name" block: the owner publishes a name for this server under their identity.
names_owner_section :: () {
	h: *Hosted_Server;
	for hosted if app.client && it.client == app.client h = it;
	if !h || !h.inv.has_root return;
	label(L("Server name"), .Semibold, 16, T("--text-strong"), 20);
	spacer(.Y, 8);
	set_para("nhelp", L("Publish a name for this server under your identity. People who trust your identity can then find the server by it, and invites you copy carry it."), .Normal, 12, 16, T("--text-muted"));
	spacer(.Y, 8);
	have := names_published(h.inv.root);
	if have {
		set_para("nhave", tprint(L("Published as %."), have), .Normal, 14, 18, T("--text-default"));
		spacer(.Y, 8);
	}
	set_input("namelabel", *nms.label_ed, L("A name, such as my-server"));
	spacer(.Y, 8);
	if set_button(L("Publish Name##namepublish"), .Primary, !nms.publish && ui.editor_text(*nms.label_ed) != "") names_publish_start(h, trim(ui.editor_text(*nms.label_ed)));
	if nms.publish_message {
		spacer(.Y, 8);
		set_para("nmsg", nms.publish_message, .Normal, 14, 18, ifx nms.publish_ok then T("--text-feedback-positive") else T("--text-feedback-critical"));
	}
}

// names_card draws what an invite says about the server's name, under its title, for the invite card.
names_card :: (url: string, root: [32]u8) {
	anchor, path, ok := serve.invite_name(url);
	if !ok return;
	spacer(.Y, 4);
	flags := names_text_flags(path);
	label(tprint(L("Called %1 by %2"), path, names_root_text(anchor)), .Medium, 14, T("--text-default"), 18);
	if flags & .Mixed_Script || flags & .Looks_Ascii {
		spacer(.Y, 4);
		label(ifx flags & .Mixed_Script then L("Its name mixes letters of different alphabets.") else L("Its name looks like plain ASCII but isn't."), .Normal, 12, T("--text-feedback-critical"), 16);
	}
	spacer(.Y, 4);
	if !names_anchor_trusted(anchor) {
		label(L("You don't trust that identity yet, so the name is only a claim."), .Normal, 12, T("--text-muted"), 16);
		return;
	}
	v := names_lookup(anchor, path, *root);
	if v.pending {
		label(L("Checking the name…"), .Normal, 12, T("--text-muted"), 16);
	} else if v.res == .Ok && same_root(v.root, root) {
		label(L("The name checks out: it leads to this server."), .Normal, 12, T("--text-feedback-positive"), 16);
	} else if v.res == .Ok {
		label(L("That name leads to a different server. Don't join."), .Normal, 12, T("--text-feedback-critical"), 16);
	} else if v.no_hosts || v.res == .Not_Found {
		label(L("Can't check the name yet: no server you are in has it."), .Normal, 12, T("--text-muted"), 16);
	} else {
		label(tprint(L("The name doesn't check out (%). Don't join."), v.res), .Normal, 12, T("--text-feedback-critical"), 16);
	}
}
