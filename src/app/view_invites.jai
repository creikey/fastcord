// Invite links in messages: a card under the message (the client's invite embed) with the
// guild's icon, name, counts and age, and "Join Server" / "Go to Server". Clicking an invite
// link in the text opens the accept modal (or the guild, when we're in it).
// Errors stay with their widget, as in the client: a failed accept turns the card into its
// "You received an invite, but..." view, and the modal shows the reason above its button.
// A link to a scheduled event ("discord.gg/<code>?event=<id>") gets the event's card instead
// (view_events.jai). Codes below are preview keys (dc.invite_preview_key): the code, plus the
// event of an event link.

INVITE_HOSTS :: string.["discord.gg/", "discord.com/invite/", "discordapp.com/invite/"];

// invite_codes: the distinct invite keys linked in a message's text (temp).
invite_codes :: (content: string) -> []string {
	out: [..]string;
	out.allocator = temp;
	rest := content;
	while rest {
		i := find_index_of_any_from_left(rest, " \n\t<>()");
		word := ifx i < 0 then rest else slice(rest, 0, i);
		code := invite_link_code(word);
		if code != "" array_add_if_unique(*out, code);
		if i < 0 break;
		advance(*rest, i + 1);
	}
	return out;
}

// invite_link_code: the preview key of an invite URL ("" when it isn't one).
invite_link_code :: (url: string) -> string {
	for INVITE_HOSTS {
		i := find_index_from_left(url, it);
		if i < 0 continue;
		code := dc.invite_code_from_input(slice(url, i, url.count - i));
		if code == "" return "";
		event: dc.Snowflake;
		q := find_index_from_left(url, #char "?");
		if q >= 0 for split(advance(url, q + 1), "&",, temp) {
			if !begins_with(it, "event=") continue;
			v, ok := string_to_int(advance(it, "event=".count), T = u64);
			if ok event = v;
		}
		return dc.invite_preview_key(code, event);
	}
	return "";
}

// invite_instance: the instance id of a key's invite in a message.
invite_instance :: (message_id: dc.Snowflake, key: string) -> string { return dc.invite_instance_id(message_id, dc.invite_key_parts(key)); }

invite_preview :: (code: string, message_id: dc.Snowflake) -> dc.Invite_Preview {
	return dc.invite_preview(app.client, code, message_id, store().guild_order);
}

is_member_of :: (p: dc.Invite_Preview) -> bool { return p.guild_id != 0 && dc.guild_get(store(), p.guild_id) != null; }

// go_to_invite: transitionToInvite: the invite's channel, else the guild.
go_to_invite :: (p: dc.Invite_Preview) {
	ch := dc.channel_get(store(), p.channel_id);
	if ch && ch.guild_id == p.guild_id select_channel(p.guild_id, p.channel_id); else select_guild(p.guild_id);
}

// A click on an invite link (markdown link handler): a guild we're in opens directly,
// anything else (to join, unresolved, expired) opens the invite modal.
invite_link_clicked :: (code: string, message_id: dc.Snowflake) {
	if app.client == null || !net_action() return;
	p := invite_preview(code, message_id);
	if p.state == .Ok && is_member_of(p) {
		go_to_invite(p);
		return;
	}
	free(iam.code);
	free(iam.instance);
	iam.code = copy_string(code);
	iam.instance = copy_string(invite_instance(message_id, code));
	iam.joined = false;
}

invite_cards_view :: (m: *dc.Message) {
	if app.client == null || (m.flags & 4) return; // SUPPRESS_EMBEDS
	for code: invite_codes(m.content) {
		id := tprint("invite%", it_index);
		p := invite_preview(code, m.id);
		// a finished or canceled event shows the plain invite (the client's isGuildEventEnded check)
		if p.state == .Ok && p.event.id != 0 && p.event.status != .Completed && p.event.status != .Canceled event_invite_card(id, code, p, m);
		else invite_card(id, code, p, m);
	}
}

invite_card :: (id: string, code: string, p: dc.Invite_Preview, m: *dc.Message) {
	W :: 432.0;
	BANNER :: 64.0;
	ICON :: 64.0;
	spacer(.Y, 4);
	card := ui.box(id, .Draw_Background | .Draw_Border);
	card.semantic_size = .[ui.px(W), ui.children()];
	card.layout_axis = .Y;
	card.style.bg = T("--embed-background");
	card.style.border_color = T("--border-subtle");
	card.style.border = 1;
	card.style.radius = all4(12);
	ui.parent(card); defer ui.pop_parent();
	if p.state == .Ok {
		banner := ui.box("banner", .Draw_Background);
		banner.semantic_size = .[ui.pct(1), ui.px(BANNER)];
		banner.style.bg = T("--background-mod-strong");
		banner.style.radius = .[12, 12, 0, 0];
		// the icon overlaps the banner's bottom edge, framed in the card's colour
		frame := ui.box("iconframe", .Draw_Background | .Floating_X | .Floating_Y);
		frame.semantic_size = .[ui.px(ICON + 8), ui.px(ICON + 8)];
		frame.fixed_pos = .{12, BANNER - ICON / 2 - 4};
		frame.style.bg = T("--embed-background");
		frame.style.radius = all4(20);
		{ ui.parent(frame); defer ui.pop_parent(); guild_tile(p, ICON, .{4, 4}); }
	}
	body := row("body");
	body.semantic_size = .[ui.pct(1), ui.children()];
	{ ui.parent(body); defer ui.pop_parent();
		spacer(.X, 16);
		col := ui.box("col");
		col.semantic_size = .[ui.fill(), ui.children()];
		col.layout_axis = .Y;
		{ ui.parent(col); defer ui.pop_parent();
			mine := m.author_id == store().me;
			if p.state != .Ok {
				// header, then a title and line (the client's oU / di / oK views)
				header, title, text: string;
				if p.state == {
				case .Loading; header = L("Resolving Invite");
				case .Error;
					header = ifx mine then L("You sent an invite, but...") else L("You received an invite, but...");
					title, text = invite_error_info(p);
				case;
					header = ifx mine then L("You sent an invite, but") else L("You've been invited, but");
					title = L("Invalid Invite");
					text = ifx mine then L("Try sending a new invite") else ifx p.state == .Banned then L("Uh-oh. Looks like you've been banned.") else L("Ask for a new invite");
				}
				spacer(.Y, 16);
				label(header, .Medium, 14, T("--text-muted"), 18);
				if title != "" {
					spacer(.Y, 8);
					label(title, .Semibold, 16, T("--text-feedback-critical"), 20);
					spacer(.Y, 2);
					set_para("text", text, .Normal, 14, 18, T("--text-muted"));
				}
				spacer(.Y, 16);
				return;
			}
			spacer(.Y, ICON / 2 + 12);
			label(p.name, .Semibold, 20, T("--text-strong"), 24);
			spacer(.Y, 4);
			invite_counts(p);
			spacer(.Y, 2);
			t := utc_calendar(local_ms(dc.snowflake_time_ms(p.guild_id)));
			label(tprint(L("Est. %"), date_format(replace(i18n_fmt().my, "{month}", "{mon}",, temp), t)), .Normal, 14, T("--text-muted"), 18);
			spacer(.Y, 16);
			member := is_member_of(p);
			if wide_button("join", ifx member then L("Go to Server") else ifx p.joining then L("Joining…") else L("Join Server"), T("--status-positive-background")) && !p.joining && net_action() {
				if member go_to_invite(p);
				else dc.join_invite_preview(app.client, code, dc.INVITE_LOC_EMBED, invite_instance(m.id, code));
			}
			spacer(.Y, 16);
		}
		spacer(.X, 16);
	}
}

// The failed accept's title and line: module 4274 `g` (title + description) for the codes it
// knows, else "Invalid Invite" and the server's message.
invite_error_info :: (p: dc.Invite_Preview) -> title: string, text: string {
	if p.error_code == {
	case 30001;
		u := dc.user_get(store(), store().me);
		return tprint(L("You are at the % server limit."), ifx u && u.premium_type > 0 then 200 else 100), L("You must leave a server first to join.");
	case 30019; return L("This server is currently full."), L("Please try again later.");
	case 400002; return L("This server's features are limited"), L("Please try again later.");
	}
	return L("Invalid Invite"), p.error;
}

// The accept modal's line under a failed accept: module 4274 `d`.
invite_modal_error :: (code: int) -> string {
	if code == {
	case 30001; return L("You must leave a server first to join.");
	case 30019; return L("This server is currently full. Please try again later.");
	case 50095; return L("This server is not available in your location.");
	case 40069; return L("Invites are currently paused for this server. Please try again later.");
	}
	return L("Unable to accept invite");
}

guild_tile :: (p: dc.Invite_Preview, size: float32, pos: Vector2) {
	gi := ui.box("icon", .Draw_Background | .Draw_Text | .Floating_X | .Floating_Y);
	gi.semantic_size = .[ui.px(size), ui.px(size)];
	gi.fixed_pos = pos;
	gi.style.radius = all4(size / 4);
	gi.style.bg = T("--background-mod-subtle");
	gi.style.text_color = T("--text-default");
	gi.style.text_align = .Center;
	gi.style.font = F(.Medium);
	gi.style.font_size = size * 0.3;
	gi.text = guild_initials(p.name);
	if p.icon != "" {
		set_remote_image(gi, guild_icon_url(p.guild_id, p.icon, 128));
		gi.text = "";
	}
}

invite_counts :: (p: dc.Invite_Preview) {
	counts := row("counts");
	counts.semantic_size = .[ui.children(), ui.px(18)];
	ui.parent(counts); defer ui.pop_parent();
	dot :: (id: string, c: ui.Color) {
		d := ui.box(id, .Draw_Background);
		d.semantic_size = .[ui.px(8), ui.px(8)];
		d.style.bg = c;
		d.style.radius = all4(4);
		spacer(.X, 4);
	}
	dot("on", T("--status-positive"));
	label(tprint(L("% Online"), num_text(p.online)), .Normal, 14, T("--text-muted"), 18);
	spacer(.X, 12);
	dot("all", T("--text-muted"));
	label(tprint(Lp("% Member", "% Members", p.members), num_text(p.members)), .Normal, 14, T("--text-muted"), 18);
}

// ---- fc:// invites (self-hosted servers) ----

// fc_invites: the distinct fc:// invites in a message's text (temp).
fc_invites :: (content: string) -> []string {
	out: [..]string;
	out.allocator = temp;
	rest := content;
	while rest {
		i := find_index_of_any_from_left(rest, " \n\t<>()");
		word := trim_right(ifx i < 0 then rest else slice(rest, 0, i), ".,:;!?'\"");
		if begins_with(word, "fc://") {
			_, ok := serve.parse_invite(word);
			if ok array_add_if_unique(*out, word);
		}
		if i < 0 break;
		advance(*rest, i + 1);
	}
	return out;
}

// A card per fc:// invite. Nothing reaches the server until Join is clicked: resolving its name on sight
// would show every reader's IP to whoever posted the link.
fc_invite_cards_view :: (m: *dc.Message) {
	if m.flags & 4 return; // SUPPRESS_EMBEDS
	for url: fc_invites(m.content) {
		inv := serve.parse_invite(url);
		h: *Hosted_Server;
		for hosted if it.inv.id_hex == inv.id_hex h = it;
		spacer(.Y, 4);
		card := ui.box(tprint("fcinvite%", it_index), .Draw_Background | .Draw_Border);
		card.semantic_size = .[ui.px(432), ui.children()];
		card.layout_axis = .Y;
		card.style.bg = T("--embed-background");
		card.style.border_color = T("--border-subtle");
		card.style.border = 1;
		card.style.radius = all4(12);
		ui.parent(card); defer ui.pop_parent();
		body := row("body");
		body.semantic_size = .[ui.pct(1), ui.children()];
		ui.parent(body); defer ui.pop_parent();
		spacer(.X, 16);
		col := ui.box("col");
		col.semantic_size = .[ui.fill(), ui.children()];
		col.layout_axis = .Y;
		{ ui.parent(col); defer ui.pop_parent();
			spacer(.Y, 16);
			label(ifx m.author_id == store().me then L("You sent an invite to a self-hosted server") else L("You've been invited to a self-hosted server"), .Medium, 14, T("--text-muted"), 18);
			spacer(.Y, 8);
			ready := h && h.client && h.client.store.ready && h.client.store.guild_order.count;
			name := "";
			if ready {
				g := dc.guild_get(*h.client.store, h.client.store.guild_order[0]);
				if g name = g.name;
			}
			label(ifx name then name else tprint("%:%", inv.host, inv.port), .Semibold, 20, T("--text-strong"), 24);
			if inv.has_root names_card(url, inv.root);
			spacer(.Y, 16);
			text := ifx ready then L("Go to Server") else ifx h then L("Joining…") else L("Join Server");
			if wide_button("join", text, T("--status-positive-background")) {
				if ready {
					app.client = h.client;
					select_guild(h.client.store.guild_order[0]);
				} else if !h {
					ok, why := hosted_join(url);
					if !ok toast_show(why, false);
				}
			}
			spacer(.Y, 16);
		}
		spacer(.X, 16);
	}
}

wide_button :: (id: string, text: string, bg: ui.Color) -> bool {
	b := row(id, .Clickable | .Draw_Background | .Hot_Animation);
	b.semantic_size = .[ui.pct(1), ui.px(40)];
	b.style.radius = all4(8);
	b.style.bg = bg;
	b.style.bg_hot = with_alpha(bg, 0.85);
	b.hover_cursor = .Pointer;
	{ ui.parent(b); defer ui.pop_parent();
		filler(.X);
		label(text, .Medium, 14, .{1, 1, 1, 1}, 18);
		filler(.X);
	}
	return ui.signal(b).clicked;
}

// ---- The invite modal (INVITE_MODAL_OPEN from a link click) ----

iam: struct {
	code: string; // heap; "" = closed
	instance: string; // invite_instance_id of the clicked link
	joined: bool; // accepted from the modal: closes when the guild arrives
};

invite_accept_open :: () -> bool { return iam.code != ""; }

invite_accept_close :: (dismissed: bool, p: dc.Invite_Preview) {
	// onCloseRequest (Escape, the X, outside) tracks the dismissal; closing after a join doesn't
	if dismissed && app.client != null {
		dc.analytics_track(app.client, "invite_accept_dismissed", tprint("\"invite_code\":%,\"guild_id\":%", dc.json_quote(dc.invite_key_parts(iam.code)), ifx p.guild_id then tprint("\"%\"", p.guild_id) else "null"));
	}
	free(iam.code);
	free(iam.instance);
	iam = .{};
}

// Per frame (overlay pass).
// The rules screen (member verification): a member of a server with MEMBER_VERIFICATION_GATE_ENABLED who
// hasn't agreed yet (member.pending) can't talk; Complete shows the server's rules (its TERMS field) and
// Submit agrees: PUT /guilds/{id}/requests/@me {version, form_fields} with the field's response true, after
// which GUILD_MEMBER_UPDATE clears pending. Forms with questions (Apply to Join) go to the browser.
rules: struct {
	guild: dc.Snowflake;
	loading, failed, agreed, submitting: bool;
	form: string; // heap: the GET's body as JSON, read each frame (parsed into temp)
};

rules_pending :: (gid: dc.Snowflake) -> bool {
	s := store();
	g := dc.guild_get(s, gid);
	if !g || !array_find(g.features, "MEMBER_VERIFICATION_GATE_ENABLED") return false;
	m := dc.member_get(s, gid, s.me);
	return m && m.pending;
}

rules_open :: (gid: dc.Snowflake) {
	free(rules.form);
	rules.form, rules.guild, rules.loading, rules.failed, rules.agreed, rules.submitting = "", gid, true, false, false, false;
	if net_action() dc.feature_submit(app.client, .Member_Verify, "GET", tprint("/guilds/%/member-verification?with_guild=false", gid), tag = 0);
	else rules.loading, rules.failed = false, true;
}

rules_receive :: (r: *dc.Feature_Result) {
	if r.tag == 0 {
		rules.loading = false;
		rules.failed = !r.ok || r.body.kind != .Map;
		if rules.failed return;
		sb: String_Builder;
		sb.allocator = temp;
		etf.to_json(r.body, *sb);
		free(rules.form);
		rules.form = copy_string(builder_to_string(*sb,, temp));
		return;
	}
	rules.submitting = false;
	if !r.ok { toast_show(L("Something went wrong. Please try again."), false); return; }
	m := dc.member_get(store(), rules.guild, store().me);
	if m m.pending = false; // GUILD_MEMBER_UPDATE says so too
	rules.guild = 0;
}

rules_modal :: () {
	if !rules.guild return;
	g := dc.guild_get(store(), rules.guild);
	if !g || !adm_modal_begin("rules", 440, g.name, L("Read and agree to the server rules")) { rules.guild = 0; return; }
	defer adm_modal_end();
	if adm_escape() { rules.guild = 0; return; }
	form, err := etf.from_json(rules.form,, temp);
	fields: []etf.Value;
	if rules.form && err == .None && form.kind == .Map fields = dc.flist(form.map, "form_fields");
	terms: etf.Map;
	questions := false;
	for fields if it.kind == .Map {
		if dc.fstr(it.map, "field_type") == "TERMS" terms = it.map;
		else questions = true;
	}
	pad :: (id: string, text: string, size: float32, color: ui.Color, weight := Font_Id.Normal) {
		r := row(id);
		r.semantic_size = .[ui.pct(1), ui.children()];
		ui.parent(r); defer ui.pop_parent();
		spacer(.X, 25);
		b := ui.box("t", .Wrap_Text | .Selectable_Text);
		b.semantic_size = .[ui.fill(), ui.text_size()];
		ui.set_spans(b, ui.Span.[.{text = text, font = F(weight), size = size, color = color}]);
		spacer(.X, 25);
	}
	spacer(.Y, 16);
	if rules.loading || rules.failed || !fields {
		pad("state", ifx rules.loading then L("Loading…") else L("Couldn't load the server's rules."), 14, T("--text-muted"));
		spacer(.Y, 24);
		return;
	}
	desc := ifx form.kind == .Map then dc.fstr(form.map, "description") else "";
	if desc { pad("desc", desc, 14, T("--text-default")); spacer(.Y, 12); }
	for dc.flist(terms, "values") {
		if it_index >= 64 break;
		pad(tprint("rule%", it_index), tprint("%. %", it_index + 1, dc.vstr(it)), 16, T("--text-default"));
		spacer(.Y, 8);
	}
	spacer(.Y, 8);
	if questions {
		pad("q", L("This server asks a few questions before you can join. Answer them on discord.com."), 14, T("--text-muted"));
		spacer(.Y, 16);
		br := row("btns");
		br.semantic_size = .[ui.pct(1), ui.px(38)];
		ui.parent(br); defer ui.pop_parent();
		filler(.X);
		if adm_button("web", L("Open in Browser"), .Primary) open_url(tprint("https://discord.com/channels/%", g.id));
		spacer(.X, 25);
		spacer(.Y, 24);
		return;
	}
	ar := row("agree", .Clickable);
	ar.semantic_size = .[ui.pct(1), ui.px(24)];
	ar.cross_align = .Center;
	ar.hover_cursor = .Pointer;
	if ui.signal(ar).clicked rules.agreed = !rules.agreed;
	{ ui.parent(ar); defer ui.pop_parent();
		spacer(.X, 25);
		cb := ui.box("box", .Draw_Background | .Draw_Border);
		cb.semantic_size = .[ui.px(20), ui.px(20)];
		cb.style.radius = all4(4);
		cb.style.border = 1;
		cb.style.border_color = ifx rules.agreed then T("--background-brand") else T("--border-strong");
		cb.style.bg = ifx rules.agreed then T("--background-brand") else T("--input-background-default");
		if rules.agreed { ui.parent(cb); defer ui.pop_parent(); icon("ok", "checkmark-small", 20, .{1, 1, 1, 1}); }
		spacer(.X, 8);
		label(L("I have read and agree to the rules"), .Medium, 14, T("--text-default"), 18);
	}
	spacer(.Y, 24);
	br := row("btns");
	br.semantic_size = .[ui.pct(1), ui.px(38)];
	{ ui.parent(br); defer ui.pop_parent();
		filler(.X);
		if adm_button("submit", ifx rules.submitting then L("Submitting") else L("Submit"), .Primary, enabled = rules.agreed && !rules.submitting) && net_action() {
			// the form as fetched, each field with its response (the rules: true)
			sb: String_Builder;
			sb.allocator = temp;
			append(*sb, "{\"version\":");
			v, _ := etf.map_get(form.map, "version");
			etf.to_json(v, *sb);
			append(*sb, ",\"form_fields\":[");
			for fields {
				fb: String_Builder;
				fb.allocator = temp;
				etf.to_json(it, *fb);
				f := builder_to_string(*fb,, temp);
				if it_index append(*sb, ",");
				append(*sb, slice(f, 0, f.count - 1)); // its closing brace takes the response before it
				append(*sb, ",\"response\":true}");
			}
			append(*sb, "]}");
			rules.submitting = true;
			dc.feature_submit(app.client, .Member_Verify, "PUT", tprint("/guilds/%/requests/@me", g.id), builder_to_string(*sb,, temp), tag = 1);
		}
		spacer(.X, 25);
	}
	spacer(.Y, 24);
}

invite_accept_overlay :: () {
	if !invite_accept_open() return;
	if app.client == null {
		invite_accept_close(false, .{});
		return;
	}
	p := invite_preview(iam.code, 0);
	if is_member_of(p) {
		// joined here (the library opens the channel on GUILD_CREATE), or already a member
		if !iam.joined go_to_invite(p);
		invite_accept_close(false, p);
		return;
	}
	scrim := ui.box("iam_scrim", .Draw_Background | .Clickable | .Floating_X | .Floating_Y | .Overlay);
	scrim.semantic_size = .[ui.px(app.ui.window.x), ui.px(app.ui.window.y)];
	scrim.style.bg = .{0, 0, 0, 0.7};
	if ui.signal(scrim).clicked {
		invite_accept_close(true, p);
		return;
	}
	for * e: app.ui.events if e.kind == .Key_Down && e.key == .Escape && !e.consumed {
		e.consumed = true;
		invite_accept_close(true, p);
		return;
	}
	W :: 440.0;
	d := ui.box("iam", .Draw_Background | .Draw_Border | .Floating_X | .Floating_Y | .Overlay | .Clickable);
	d.semantic_size = .[ui.px(W), ui.children()];
	d.fixed_pos = .{(app.ui.window.x - W) / 2, max((app.ui.window.y - (d.rect.y1 - d.rect.y0)) / 2, 16)};
	d.style.bg = T("--modal-background");
	d.style.border_color = T("--border-subtle");
	d.style.border = 1;
	d.style.radius = all4(12);
	d.layout_axis = .Y;
	ui.signal(d);
	ui.parent(d); defer ui.pop_parent();
	x := ui.box("close", .Clickable | .Floating_X | .Floating_Y);
	x.semantic_size = .[ui.px(24), ui.px(24)];
	x.fixed_pos = .{W - 16 - 24, 16};
	xs := ui.signal(x);
	set_icon(x, "x-large", ifx xs.hovering then T("--interactive-icon-hover") else T("--interactive-icon-default"));
	if xs.clicked {
		invite_accept_close(true, p);
		return;
	}
	body := row("body");
	body.semantic_size = .[ui.pct(1), ui.children()];
	ui.parent(body); defer ui.pop_parent();
	spacer(.X, 24);
	col := ui.box("col");
	col.semantic_size = .[ui.fill(), ui.children()];
	col.layout_axis = .Y;
	{ ui.parent(col); defer ui.pop_parent();
		spacer(.Y, 32);
		if p.state == .Loading || p.state == .Expired || p.state == .Banned {
			centered("title", ifx p.state == .Loading then L("Resolving Invite") else L("Invite Invalid"), .Semibold, 24, 30, T("--text-strong"));
			if p.state != .Loading {
				spacer(.Y, 8);
				centered("text", ifx p.state == .Banned then L("Uh-oh. Looks like you've been banned.") else L("This invite may be expired, or you might not have permission to join."), .Normal, 16, 20, T("--text-muted"));
				spacer(.Y, 24);
				if wide_button("ok", L("Okay"), T("--background-brand")) invite_accept_close(true, p);
			}
			spacer(.Y, 24);
			return;
		}
		tile := ui.box("tile");
		tile.semantic_size = .[ui.pct(1), ui.px(64)];
		{ ui.parent(tile); defer ui.pop_parent(); guild_tile(p, 64, .{(W - 48 - 64) / 2, 0}); }
		spacer(.Y, 16);
		centered("sub", L("You've been invited to join"), .Normal, 16, 20, T("--text-muted"));
		spacer(.Y, 4);
		centered("name", p.name, .Semibold, 24, 30, T("--text-strong"));
		spacer(.Y, 8);
		cr := row("countsrow");
		cr.semantic_size = .[ui.pct(1), ui.px(18)];
		{ ui.parent(cr); defer ui.pop_parent(); filler(.X); invite_counts(p); filler(.X); }
		spacer(.Y, 24);
		if p.state == .Error {
			// INVITE_MODAL_ERROR: the reason above the button
			centered("err", invite_modal_error(p.error_code), .Normal, 14, 18, T("--text-feedback-critical"));
			spacer(.Y, 8);
		}
		if wide_button("accept", ifx p.joining then L("Joining…") else L("Accept Invite"), T("--background-brand")) && !p.joining && net_action() {
			iam.joined = true;
			dc.join_invite_preview(app.client, iam.code, dc.INVITE_LOC_MODAL, iam.instance);
		}
		spacer(.Y, 24);
	}
	spacer(.X, 24);
}
