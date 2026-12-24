// Layout constants measured from the official client (tools/probes/layout_geometry.js).
TITLE_BAR_H :: 33;
HEADER_TOOL_W :: 40; // channel header icon buttons (20px icons on a 40px pitch)
SEARCH_W :: 244; // header search box (official 1028..1272 at 1280 wide)
TITLE_SIDE_W :: 140; // back/forward on the left, inbox/help on the right
RAIL_W :: 72;
SIDEBAR_W :: 303; // default width, includes the 1px left border
// The official client clamps --custom-guild-sidebar-width (rail included) to 264..432 while dragging.
SIDEBAR_MIN_W :: 264 - RAIL_W;
SIDEBAR_MAX_W :: 432 - RAIL_W;
HEADER_H :: 49;
CATEGORY_ROW_H :: 24;
GUILD_ICON :: 40;
// Appearance > UI Density (kept on the device), measured from the official client: from Default, Compact
// and Spacious step channel rows (32 on a 34 pitch) by 4 px and rail slots (48) by 2; Compact halves the
// gap above a category. DM and member rows step like channel rows (a guess).
ui_density: int; // 0 Default, 1 Compact, 2 Spacious (settings.json)
density_step :: () -> float32 { return ifx ui_density == 1 then -1.0 else ifx ui_density == 2 then 1.0 else 0; }
channel_row_h :: () -> float32 { return 32 + 4 * density_step(); }
channel_row_pitch :: () -> float32 { return channel_row_h() + 2; }
category_gap :: () -> float32 { return ifx ui_density == 1 then 8.0 else 16; }
rail_slot :: () -> float32 { return GUILD_ICON + 8 + 2 * density_step(); }
// The settings pages' vertical gaps (spacer) scale with it too: a quarter tighter or looser.
density_gaps :: () { spacer_scale_y = 1 + 0.25 * density_step(); }
USER_PANEL_H :: 58;
MEMBER_LIST_W :: 264; // default width (--custom-member-list-width), plus the 1px left border
MEMBER_LIST_MIN_W :: 224; // guesses: the official member list is not resizable
MEMBER_LIST_MAX_W :: 400;
CHAT_MIN_W :: 480; // narrower than this, the member list / profile column hides

Friends_Tab :: enum u8 {
	Online;
	All;
	Pending;
	Blocked;
	Add_Friend;
}

View_State :: struct {
	guild: dc.Snowflake; // 0 = home (friends / DMs)
	channel: dc.Snowflake; // selected channel in the current guild, or DM channel at home
	last_channel: Table(dc.Snowflake, dc.Snowflake); // guild -> last selected channel
	friends_tab: Friends_Tab;
	requests: bool; // home with no channel: Message Requests instead of Friends
	requests_spam: bool; // its Spam tab
	nsfw_agreed: Table(dc.Snowflake, bool); // guilds whose age-restricted channels you agreed to see (device-local)
	hide_members: bool;
	hide_dm_profile: bool; // 1:1 DM user profile column (header toggle)
	voice_chat: bool; // a voice channel's text chat beside its call view (header "chat", the row's chat button)
	call_full: bool; // the call view fills the window (its fullscreen button; Escape leaves)
	add_friend: ui.Editor;
	friends_search: ui.Editor; // Friends page search (filters the list)
	token_input: ui.Editor;
	back, fwd: [..][2]dc.Snowflake; // title-bar history: {guild, channel} places left / gone back from
	sidebar_w, member_w: float32; // dragged column widths (persisted; 0 = default)
	resizing: bool; // a column edge is being dragged
	resize_from: float32;
}

view_init :: (v: *View_State) {
	v.friends_tab = .Online;
	if v.sidebar_w == 0 v.sidebar_w = SIDEBAR_W;
	if v.member_w == 0 v.member_w = MEMBER_LIST_W;
}

// Drag handle on a column's edge, a floating child of the column at x (official
// .sidebarResizeHandle: 4px wide, ew-resize, --background-mod-strong while hovered or dragged).
// Dragging sets width (clamped, whole points); returns true when the drag ends.
resize_handle :: (id: string, x: float32, width: *float32, lo: float32, hi: float32, grows_left := false) -> bool {
	b := ui.box(id, .Clickable | .Click_On_Release | .Floating_X | .Floating_Y | .Draw_Background | .Hot_Animation | .Active_Animation);
	b.semantic_size = .[ui.px(4), ui.pct(1)];
	b.fixed_pos = .{x, 0};
	b.hover_cursor = .Resize_H;
	strong := T("--background-mod-strong");
	b.style.bg = with_alpha(strong, 0);
	b.style.bg_hot = strong;
	b.style.bg_active = strong;
	sig := ui.signal(b);
	if sig.pressed app.view.resize_from = width.*;
	if sig.dragging {
		d := ifx grows_left then -sig.drag_delta.x else sig.drag_delta.x;
		width.* = clamp(floor(app.view.resize_from + d + 0.5), lo, hi);
		app.view.resizing = true;
	}
	if sig.released app.view.resizing = false;
	return sig.released;
}


// Shortcut modifier: Cmd on macOS, Ctrl elsewhere.
PRIMARY_MOD :: #run ifx OS == .MACOS then ui.Mod.Cmd else ui.Mod.Ctrl;

store :: () -> *dc.Store {
	if app.client != null { return *app.client.store; }
	return *app.offline_store;
}

T :: (name: string) -> ui.Color {return tok(*app.theme, name);}

with_alpha :: (c: ui.Color, a: float32) -> ui.Color {return .{c.x, c.y, c.z, c.w * a};}

// The tag after a bot's or webhook's name (official BotTag): "APP" since bots became apps.
app_tag :: () {
	spacer(.X, 4);
	pill := row("apptag", .Draw_Background);
	pill.semantic_size = .[ui.children(), ui.px(15)];
	pill.style.bg = T("--background-brand");
	pill.style.radius = all4(3);
	ui.parent(pill); defer ui.pop_parent();
	spacer(.X, 4);
	label(L("APP"), .Semibold, 10, .{1, 1, 1, 1}, 15);
	spacer(.X, 4);
}

// A user's server tag after their name (primary_guild): the guild's badge and its tag on a soft pill.
server_tag :: (u: *dc.User) {
	if u == null || u.tag == "" return;
	spacer(.X, 4);
	pill := row("servertag", .Draw_Background);
	pill.semantic_size = .[ui.children(), ui.px(18)];
	pill.style.bg = T("--background-mod-normal");
	pill.style.radius = all4(4);
	ui.parent(pill); defer ui.pop_parent();
	spacer(.X, 4);
	if u.tag_badge && u.tag_guild {
		b := ui.box("badge");
		b.semantic_size = .[ui.px(12), ui.px(12)];
		set_remote_image(b, dc.clan_badge_url(u.tag_guild, u.tag_badge));
		spacer(.X, 3);
	}
	label(u.tag, .Semibold, 12, T("--text-default"), 18);
	spacer(.X, 4);
}

sized :: (id: string, w: float32, h: float32, flags: ui.Box_Flags = 0) -> *ui.Box {
	b := ui.box(id, flags);
	b.semantic_size = .[ui.px(w), ui.px(h)];
	return b;
}

row :: (id: string, flags: ui.Box_Flags = 0) -> *ui.Box {
	b := ui.box(id, flags);
	b.layout_axis = .X;
	b.cross_align = .Center;
	return b;
}

// Settings pages set it for UI Density (density_gaps), so their vertical gaps tighten or open up.
spacer_scale_y: float32 = 1;
spacer :: (axis: ui.Axis, v: float32) {
	b := ui.box("");
	b.semantic_size[axis] = ui.px(ifx axis == .Y && spacer_scale_y != 1 then floor(v * spacer_scale_y + 0.5) else v);
	b.semantic_size[ifx axis == .X then ui.Axis.Y else .X] = ui.px(0);
}

filler :: (axis: ui.Axis) {
	b := ui.box("");
	b.semantic_size[axis] = ui.fill();
	b.semantic_size[ifx axis == .X then ui.Axis.Y else .X] = ui.px(0);
}

// text cut with "…" to fit max_w (single line).
ellipsize :: (text: string, font: Font_Id, size: float32, max_w: float32) -> string {
	tl := ui.layout_text(F(font), size, text, -1);
	if tl.width <= max_w { return text; }
	dots := ui.layout_text(F(font), size, "…", -1).width;
	cut := 0;
	for g: tl.run.glyphs {
		if g.x + g.advance + dots > max_w { break; }
		cut = g.cluster_end;
	}
	kept := text;
	kept.count = cut;
	return join(trim_right(kept), "…",, temp);
}

// ellipsize to box b's width from last frame (the text as is on its first frame), for a line in a fill() column.
ellipsize_in :: (text: string, font: Font_Id, size: float32, b: *ui.Box) -> string {
	w := b.rect.x1 - b.rect.x0;
	return ifx w > 0 then ellipsize(text, font, size, w) else text;
}

label :: (text: string, font: Font_Id, size: float32, color: ui.Color, line_h: float32 = 0) -> *ui.Box {
	st := ui.st();
	saved := st.*;
	st.font = F(font);
	st.font_size = size;
	st.text_color = color;
	st.line_height = line_h;
	b := ui.box(text, .Draw_Text);
	b.semantic_size = .[ui.text_size(0, 0), ui.text_size()];
	st.* = saved;
	return b;
}

// The open server went away (kicked, banned, left from another device) or the open channel was
// deleted: go where the client goes, home, or the server's first text channel.
view_gone_check :: () {
	if !app.client || app.client != app.discord || !app.client.store.ready return; // hosted servers keep their down page
	s := store();
	gid, cid := app.view.guild, app.view.channel;
	if gid && !dc.guild_get(s, gid) {
		go_home();
	} else if cid && !dc.channel_get(s, cid) {
		table_remove(*app.view.last_channel, gid);
		if gid select_guild(gid); else select_channel(0, 0);
	}
}

go_home :: () {
	_, ch := table_find(*app.view.last_channel, 0);
	select_channel(0, ch);
}

select_guild :: (gid: dc.Snowflake) {
	_, ch := table_find(*app.view.last_channel, gid);
	if ch == 0 {
		for id: dc.guild_channels_sorted(store(), gid) {
			c := dc.channel_get(store(), id);
			if c != null && (c.kind == .Guild_Text || c.kind == .Guild_Announcement) {
				ch = id;
				break;
			}
		}
	}
	select_channel(gid, ch);
}

// source: where the route change came from, as channel_opened reports it ("Thread Browser").
// prefetch: a sidebar row (channel or DM): the official mousedown preload (dc.select_channel).
select_channel :: (gid: dc.Snowflake, cid: dc.Snowflake, source := "", prefetch := false) {
	if gid != app.view.guild || cid != app.view.channel {
		history_push(*app.view.back, .[app.view.guild, app.view.channel]);
		array_reset_keeping_memory(*app.view.fwd);
	}
	go_to(gid, cid, source, prefetch);
}

HISTORY_MAX :: 50;

// Back / forward (title bar arrows "Go back" / "Go forward", Cmd/Ctrl+[ and ]):
// places whose guild or channel no longer exists are skipped. The move is a
// normal route change (same requests as opening that place); science
// keyboard_shortcut_used (keys only) and app_back_forward_navigated (fixture history_nav).
history_step :: (forward: bool, trigger := "nav_button") {
	from, to := *app.view.back, *app.view.fwd;
	if forward { from, to = to, from; }
	while from.count > 0 {
		place := pop(from);
		// A place may be on another connection: home and DMs are Discord's, a hosted guild its server's, a secondary account's guild its own.
		keep := app.client;
		c := client_of_guild(place[0]);
		if !c && app.discord c = app.discord;
		if c app.client = c;
		if (place[0] != 0 && dc.guild_get(store(), place[0]) == null) || (place[1] != 0 && dc.channel_get(store(), place[1]) == null) {
			app.client = keep;
			continue;
		}
		history_push(to, .[app.view.guild, app.view.channel]);
		if keep != null { dc.track_back_forward(keep, forward, trigger); }
		go_to(place[0], place[1]);
		return;
	}
}

// The middle-click autoscroll anchor (ui core): a round marker, as Chrome draws it, with a center dot
// between an up and a down chevron.
autoscroll_marker :: () {
	at, on := ui.autoscroll_anchor();
	if !on return;
	m := ui.box("autoscroll", .Draw_Background | .Draw_Border | .Floating_X | .Floating_Y | .Overlay);
	m.semantic_size = .[ui.px(28), ui.px(28)];
	m.fixed_pos = at - .{14, 14};
	m.layout_axis = .Y;
	m.cross_align = .Center;
	m.style.bg = T("--background-surface-high");
	m.style.border = 1;
	m.style.border_color = T("--border-strong");
	m.style.radius = all4(14);
	ui.parent(m); defer ui.pop_parent();
	icon("up", "chevron-small-up", 12, T("--interactive-icon-default"));
	dot := ui.box("dot", .Draw_Background);
	dot.semantic_size = .[ui.px(4), ui.px(4)];
	dot.style.radius = all4(2);
	dot.style.bg = T("--interactive-icon-default");
	icon("down", "chevron-small-down", 12, T("--interactive-icon-default"));
}

build_ui :: () {
	root := ui.top_parent();
	root.layout_axis = .Y;
	autoscroll_marker(); // an overlay: drawn last wherever it is declared
	app.ui.scrollbar_thin_thumb = T("--scrollbar-thin-thumb");
	app.ui.scrollbar_auto_thumb = T("--scrollbar-auto-thumb");
	app.ui.scrollbar_auto_track = T("--scrollbar-auto-track");
	if app.needs_login {
		#if OS != .MACOS if platform.draws_caption() {
			b := row("titlebar");
			b.semantic_size = .[ui.pct(1), ui.px(TITLE_BAR_H)];
			ui.parent(b);
			filler(.X);
			caption_buttons();
			ui.pop_parent();
		}
		login_view();
		return;
	}
	prof.zone("app.build_ui");
	view_gone_check();
	title_bar();
	streamer_notice();
	connection_notice();
	install_notice(); // update.jai
	if call_fullscreen() {
		call_view(app.view.channel);
		overlays();
		for * app.ui.events if it.kind == .Key_Down && it.key == .Escape { app.view.call_full = false; it.consumed = true; }
		return;
	}
	body := row("body");
	body.semantic_size = .[ui.pct(1), ui.fill()];
	body.cross_align = .Start;
	{ ui.parent(body); defer ui.pop_parent();
		{
			prof.zone("app.rail");
			rail_view(); // view_rail_folders.jai (folders, badges, DM unreads, drag)
		}
		{
			prof.zone("app.sidebar");
			sidebar();
		}
		{
			prof.zone("app.page");
			page();
		}
	}
	user_panel();
	{
		prof.zone("app.overlays");
		overlays();
	}
	if app.view.resizing app.ui.cursor = .Resize_H; // also off the handle while dragging
}

title_bar :: () {
	side_w: float32 = TITLE_SIDE_W;
	#if OS != .MACOS if platform.draws_caption() side_w += 3 * CAPTION_BUTTON_W;
	b := row("titlebar");
	b.semantic_size = .[ui.pct(1), ui.px(TITLE_BAR_H)];
	{ ui.parent(b); defer ui.pop_parent();
		// equal-width sides keep the title centered on the window
		left := row("left");
		left.semantic_size = .[ui.px(side_w), ui.pct(1)];
		{ ui.parent(left); defer ui.pop_parent();
			lead: float32 = 85; // the macOS traffic lights sit here
			#if OS == .MACOS if platform.is_fullscreen() lead = 14; // they are gone in full screen
			spacer(.X, lead);
			for fwd: (bool.[false, true]) {
				n := ifx fwd then app.view.fwd.count else app.view.back.count;
				nb := ui.box(ifx fwd then "fwd" else "back", ifx n > 0 then ui.Box_Flag.Clickable else 0);
				nb.semantic_size = .[ui.px(24), ui.px(24)];
				nb.layout_axis = .X;
				nb.cross_align = .Center;
				sig := ui.signal(nb);
				c := T("--interactive-icon-default");
				if n == 0 { c = with_alpha(c, 0.3); } else if sig.hovering { c = T("--interactive-icon-hover"); }
				{ ui.parent(nb); defer ui.pop_parent();
					spacer(.X, 3);
					icon("i", ifx fwd then "arrow-large-right" else "arrow-large-left", 18, c);
				}
				if sig.hovering { tooltip_below(ifx fwd then L("Go forward") else L("Go back"), nb.rect); }
				if sig.clicked { history_step(fwd); }
			}
		}
		// the official binds: Cmd+[ / Cmd+] on macOS, Alt+Left / Alt+Right elsewhere
		BACK :: #run ifx OS == .MACOS then ui.Key_Code.Left_Bracket else .Left;
		FWD :: #run ifx OS == .MACOS then ui.Key_Code.Right_Bracket else .Right;
		NAV_MOD :: #run ifx OS == .MACOS then ui.Mod.Cmd else .Alt;
		for * e: app.ui.events {
			if e.consumed || e.kind != .Key_Down || e.mods != NAV_MOD || (e.key != BACK && e.key != FWD) { continue; }
			history_step(e.key == FWD, "keybind");
			e.consumed = true;
		}
		// mouse back / forward buttons: the desktop host's NAVIGATE_BACK / _FORWARD ("native")
		for * e: app.ui.events {
			if e.consumed || e.kind != .Mouse_Up || (e.button != .X1 && e.button != .X2) { continue; }
			history_step(e.button == .X2, "native");
			e.consumed = true;
		}
		filler(.X);
		title := L("Friends");
		glyph := "friends";
		g: *dc.Guild;
		if app.view.guild != 0 {
			g = dc.guild_get(store(), app.view.guild);
			if g != null { title = g.name; }
		} else if app.view.channel != 0 {
			title, glyph = L("Direct Messages"), "logo";
		}
		if g != null {
			gi := ui.box("gicon", .Draw_Background | .Draw_Text);
			gi.semantic_size = .[ui.px(16), ui.px(16)];
			gi.style.radius = all4(4);
			gi.style.bg = T("--background-mod-subtle");
			gi.style.text_color = T("--text-default");
			gi.style.text_align = .Center;
			gi.style.font = F(.Medium);
			gi.style.font_size = 6;
			gi.text = guild_initials(g.name);
			if g.icon != "" {
				set_remote_image(gi, guild_icon_url(g.id, g.icon, 32));
				gi.text = "";
			}
		} else {
			icon("gicon", glyph, 16, T("--text-default"));
		}
		spacer(.X, 8);
		label(title, .Medium, 14, T("--text-default"), 18);
		filler(.X);
		update_button();
		right := row("right");
		right.semantic_size = .[ui.px(side_w), ui.pct(1)];
		{ ui.parent(right); defer ui.pop_parent();
			filler(.X);
			inbox_button(); // view_inbox.jai
			spacer(.X, 16);
			help_button();
			spacer(.X, 14);
			#if OS != .MACOS if platform.draws_caption() caption_buttons();
		}
	}
}

// We own the window frame (macOS, platform_windows.jai, and Wayland without server-side decorations): the
// title bar's empty space drags the window.
window_hit :: (p: Vector2) -> platform.Window_Hit {
	if p.y >= TITLE_BAR_H return .Client;
	k := ui.hit_box(p);
	if k == 0 return .Caption;
	#if OS != .MACOS if k == caption_max_key return .Maximize;
	return .Client;
}

#if OS != .MACOS {
	CAPTION_BUTTON_W :: 46; // Windows 11's own caption buttons

	caption_max_key: ui.Key;

	// Minimize, maximize or restore, and close, drawn as Windows draws them.
	caption_buttons :: () {
		Glyph :: enum u8 { Minimize; Maximize; Restore; Close; }
		Glyph_Draw :: struct { glyph: Glyph; color: ui.Color; }
		glyph_draw :: (b: *ui.Box, user: *void) {
			d := cast(*Glyph_Draw) user;
			c := cast(gfx.Color) d.color;
			c.w *= b.opacity;
			x := floor((b.rect.x0 + b.rect.x1) / 2 - 5);
			y := floor((b.rect.y0 + b.rect.y1) / 2 - 5);
			if d.glyph == {
				case .Minimize; gfx.rect(.{x, y + 5, x + 10, y + 6}, c);
				case .Maximize; gfx.rect_border(.{x, y, x + 10, y + 10}, c, 1);
				case .Restore;
					gfx.rect_border(.{x, y + 2, x + 8, y + 10}, c, 1);
					gfx.rect(.{x + 2, y, x + 10, y + 1}, c);
					gfx.rect(.{x + 9, y + 1, x + 10, y + 8}, c);
			}
		}
		set_glyph :: (b: *ui.Box, glyph: Glyph, color: ui.Color) {
			d := New(Glyph_Draw,, temp);
			d.* = .{glyph, color};
			b.custom_draw = glyph_draw;
			b.custom_user = d;
		}
		for id: string.["minimize", "maximize", "close"] {
			b := row(id, .Clickable | .Draw_Background);
			b.semantic_size = .[ui.px(CAPTION_BUTTON_W), ui.pct(1)];
			sig := ui.signal(b);
			c := ifx sig.hovering then T("--interactive-icon-hover") else T("--interactive-icon-default");
			b.style.bg = ifx sig.hovering then T("--background-mod-subtle") else .{};
			if id == {
				case "minimize";
					if sig.clicked platform.window_minimize();
					set_glyph(b, .Minimize, c);
				case "maximize";
					caption_max_key = b.key;
					if sig.clicked platform.window_toggle_maximize();
					set_glyph(b, ifx platform.window_maximized() then .Restore else .Maximize, c);
				case "close";
					if sig.hovering {
						b.style.bg = .{0.769, 0.169, 0.110, 1}; // #C42B1C, Windows' close red
						c = .{1, 1, 1, 1};
					}
					if sig.clicked platform.window_close();
					ui.parent(b); defer ui.pop_parent();
					filler(.X);
					icon("x", "x-large", 16, c);
					filler(.X);
			}
		}
	}
}

// Guilds in sidebar order, like the client: guilds missing from
// settings.guild_folders first (newest join first), then the folders flattened.
guild_order :: () -> []dc.Snowflake {
	s := store();
	out: [..]dc.Snowflake;
	out.allocator = temp;
	seen: Table(dc.Snowflake, bool);
	seen.allocator = temp;
	for f: s.settings.guild_folders {
		for f.guild_ids table_set(*seen, it, true);
	}
	Joined :: struct {
		at: string;
		id: dc.Snowflake;
	}
	loose: [..]Joined;
	loose.allocator = temp;
	for id: s.guild_order {
		g := table_find_pointer(*s.guilds, id);
		if g && !table_contains(*seen, id) { array_add(*loose, .{g.joined_at, id}); }
	}
	quick_sort(loose, (a: Joined, b: Joined) -> int {
		if a.at != b.at { return compare(b.at, a.at); }
		return ifx a.id > b.id then -1 else ifx a.id < b.id then 1 else 0;
	});
	for loose array_add(*out, it.id);
	table_reset_keeping_memory(*seen);
	for out table_set(*seen, it, true);
	for f: s.settings.guild_folders {
		for id: f.guild_ids {
			if table_contains(*s.guilds, id) && !table_contains(*seen, id) {
				array_add(*out, id);
				table_set(*seen, id, true);
			}
		}
	}
	return out;
}

// The first character of each space-separated word, at most 5. An emoji (with its joiners and modifiers)
// is one character.
guild_initials :: (name: string) -> string {
	out := talloc_string(name.count); // never longer than the name
	out.count = 0;
	chars := 0;
	i := 0;
	while i < name.count && chars < 5 {
		if is_space(name[i]) { i += 1; continue; }
		c := name[i];
		w := ifx c >= 0xF0 then 4 else ifx c >= 0xE0 then 3 else ifx c >= 0xC0 then 2 else 1;
		seg, is_emoji := emoji_next(name, i);
		if is_emoji && seg.start == i { w = seg.end - i; }
		w = min(w, name.count - i);
		memcpy(out.data + out.count, name.data + i, w);
		out.count += w;
		chars += 1;
		while i < name.count && !is_space(name[i]) { i += 1; }
	}
	return out;
}

// One 72x48 rail slot: unread/selection pill on the left edge and a 40x40 squircle.
rail_item :: (id: string, selected: bool, text: string, icon_name: string, guild_id: dc.Snowflake) -> ui.Signal {
	slot := ui.box(id);
	slot.semantic_size = .[ui.pct(1), ui.px(rail_slot())];
	sig: ui.Signal;
	if ui.offscreen(slot) { return sig; } // box nil: the caller skips its own additions too
	{ ui.parent(slot); defer ui.pop_parent();
		pill := ui.box("pill", .Draw_Background | .Floating_X | .Floating_Y);
		ic := ui.box("icon", .Clickable | .Draw_Background | .Floating_X | .Floating_Y | .Draw_Text | .Hot_Animation);
		ic.semantic_size = .[ui.px(GUILD_ICON), ui.px(GUILD_ICON)];
		ic.fixed_pos = .{16, 0};
		ic.style.radius = all4(12);
		ic.style.text_align = .Center;
		ic.style.font = F(.Medium);
		ic.style.font_size = guild_acronym_size(text);
		ic.text = text;
		sig = ui.signal(ic);
		unread := guild_id != 0 && guild_unread_shown(guild_id);
		target: float32 = ifx selected then 40 else (ifx sig.hovering then 20 else (ifx unread then 8.0 else 0.0));
		ui.animate(*pill.user_t, target, 25);
		h := pill.user_t;
		pill.semantic_size = .[ui.px(4), ui.px(h)];
		pill.fixed_pos = .{0, (GUILD_ICON - h) / 2};
		pill.style.bg = T("--text-strong");
		pill.style.radius = .[0, 4, 0, 4];
		if h < 0.5 { pill.flags &= ~ui.Box_Flag.Draw_Background; }

		if id == {
		case "home";
			ic.style.bg = ifx selected then T("--background-brand") else T("--background-mod-subtle");
			ic.style.bg_hot = T("--background-brand");
		case "add"; #through; case "discover";
			ic.style.bg = T("--background-mod-subtle");
			ic.style.bg_hot = ifx id == "add" then T("--background-brand") else T("--status-positive");
		case;
			ic.style.bg = ifx selected then T("--background-brand") else T("--background-mod-subtle");
			ic.style.bg_hot = ifx selected then ic.style.bg else T("--background-brand");
			g := dc.guild_get(store(), guild_id);
			if g != null && g.icon != "" {
				set_remote_image(ic, guild_icon_url(guild_id, g.icon, 96));
				ic.text = "";
				ic.flags &= ~ui.Box_Flag.Draw_Background; // a transparent icon shows the rail through, never the fill
			}
		}
		ic.style.text_color = T("--text-default");
		if icon_name != "" {
			ic.layout_axis = .X;
			ic.cross_align = .Center;
			{ ui.parent(ic); defer ui.pop_parent();
				spacer(.X, 8);
				g := T("--interactive-icon-default");
				if (id == "home" && selected) || sig.hovering { g = T("--text-overlay-light"); } // white only on the brand fill
				icon("glyph", icon_name, 24, g);
			}
		}
		if sig.hovering && guild_id != 0 {
			g := dc.guild_get(store(), guild_id);
			if g != null { guild_tooltip(g); }
		}
	}
	return sig;
}

// Acronym font size on a guild icon without an image (official: "DB" 18px, "DBst" 16px).
guild_acronym_size :: (text: string) -> float32 {
	n := 0;
	for 0..text.count-1 { if (text[it] & 0xC0) != 0x80 { n += 1; } } // code points, not bytes
	if n <= 2 {
		return 18;
	} else if n <= 4 {
		return 16;
	}
	return 12;
}

PERM_MANAGE_GUILD_EXPRESSIONS :: dc.PERM_MANAGE_GUILD_EXPRESSIONS;

// Guild-level permissions of the current user (owner / administrator = everything).
my_guild_permissions :: (gid: dc.Snowflake) -> u64 {
	return dc.guild_permissions(store(), gid);
}

// What the rail shows: a muted server and muted channels show no unread pill.
guild_unread_shown :: (gid: dc.Snowflake) -> bool {
	s := store();
	g := dc.guild_get(s, gid);
	if g == null || notify_prefs.lotus { return false; }
	now := wall_ms();
	if dc.guild_is_muted(s, gid, now) { return false; }
	for id: g.channels {
		if unread_counts(s, id) && !dc.channel_effectively_muted(s, gid, id, now) { return true; }
	}
	return false;
}

guild_has_unread :: (gid: dc.Snowflake) -> bool {
	s := store();
	g := dc.guild_get(s, gid);
	if g == null { return false; }
	for id: g.channels {
		if unread_counts(s, id) { return true; }
	}
	return false;
}

// An unread channel the server's pill counts: a thread only while joined and active (the client's
// unread state skips the rest; they have no read state of their own).
unread_counts :: (s: *dc.Store, id: dc.Snowflake) -> bool {
	if !dc.channel_unread(s, id) return false;
	if !dc.is_thread(dc.channel_get(s, id)) return true;
	tm := dc.thread_meta(store(), id);
	return tm != null && tm.joined && !tm.archived;
}

// The official guild list's and channel list's unread bars: a pill over the top or bottom edge of a
// scrolling list while rows marked this frame (jump_mark) are out of view there; a click scrolls to the
// nearest. Uses last frame's rects; the list's bar_inset_bottom is covered by the user panel.
Jump_Pills :: struct {
	list: *ui.Box;
	above: float32 = -1; // content y of the nearest hidden row's top, -1: none
	below: float32 = -1; // and of the nearest hidden row's bottom under the view
	above_mention, below_mention: bool;
}

jump_mark :: (j: *Jump_Pills, row: *ui.Box, mention: bool) {
	r, l := row.rect, j.list.rect;
	if r.y1 <= r.y0 || l.y1 <= l.y0 return; // not laid out yet
	off := j.list.view_off.y - l.y0;
	mid := (r.y0 + r.y1) / 2;
	if mid < l.y0 {
		j.above = max(j.above, r.y0 + off);
		j.above_mention ||= mention;
	} else if mid > l.y1 - j.list.bar_inset_bottom {
		if j.below < 0 || r.y1 + off < j.below j.below = r.y1 + off;
		j.below_mention ||= mention;
	}
}

// Declared after the list, in its parent. unread is the text when no hidden row has mentions.
jump_pills :: (j: *Jump_Pills, unread: string, mention: string) {
	if notify_prefs.lotus return;
	l, p := j.list.rect, ui.top_parent().rect;
	view := l.y1 - l.y0 - j.list.bar_inset_bottom;
	for below: bool.[false, true] {
		y := ifx below then j.below else j.above;
		if y < 0 continue;
		m := ifx below then j.below_mention else j.above_mention;
		text := ifx m then mention else unread;
		w := ui.layout_text(F(.Bold), 12, text, -1).width + 20;
		b := ui.box(ifx below then "jump_below" else "jump_above", .Clickable | .Draw_Background | .Draw_Text | .Floating_X | .Floating_Y | .Hot_Animation);
		b.semantic_size = .[ui.px(w), ui.px(JUMP_PILL_H)];
		b.fixed_pos = .{l.x0 - p.x0 + (l.x1 - l.x0 - w) / 2, l.y0 - p.y0 + ifx below then view - JUMP_PILL_H - 8 else 8.0};
		b.text = text;
		b.style.font = F(.Bold);
		b.style.font_size = 12;
		b.style.text_align = .Center;
		b.style.text_color = .{1, 1, 1, 1};
		b.style.bg = ifx m then T("--status-danger") else T("--background-brand");
		b.style.bg_hot = with_alpha(b.style.bg, 0.85);
		b.style.radius = all4(JUMP_PILL_H / 2);
		if ui.signal(b).clicked j.list.view_off_target.y = ifx below then y - view + JUMP_PILL_H + 16 else y - JUMP_PILL_H - 16;
	}
}

JUMP_PILL_H :: 24;

sidebar :: () {
	b := ui.box("sidebar", .Draw_Background | .Draw_Border | .Clip);
	b.semantic_size = .[ui.px(app.view.sidebar_w), ui.pct(1)];
	b.style.bg = T("--background-base-lowest"); // same as the rail in the visual refresh
	b.style.border_color = T("--border-subtle");
	b.style.border = 1;
	b.style.radius = .[12, 0, 0, 0];
	b.layout_axis = .Y;
	{ ui.parent(b); defer ui.pop_parent();
		spacer(.Y, 1); // under the top border
		if app.view.guild == 0 {
			home_sidebar();
		} else {
			channel_sidebar(app.view.guild);
		}
		if resize_handle("resize", app.view.sidebar_w - 4, *app.view.sidebar_w, SIDEBAR_MIN_W, SIDEBAR_MAX_W) && app.client != null {
			dc.track_channel_sidebar_resized(app.client, cast(int) app.view.sidebar_w + RAIL_W);
		}
	}
}

page :: () {
	p := ui.box("page", .Draw_Background | .Clip);
	p.semantic_size = .[ui.fill(), ui.pct(1)];
	p.style.bg = T("--background-base-lower");
	p.layout_axis = .Y;
	{ ui.parent(p); defer ui.pop_parent();
		if server_page() return; // view_onboarding.jai
		ch := ifx app.view.channel != 0 then dc.channel_get(store(), app.view.channel) else null;
		if ch == null {
			if app.view.requests requests_page(); else friends_page();
			return;
		}
		chat_header(ch);
		if ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice {
			cb := row("callbody");
			cb.semantic_size = .[ui.pct(1), ui.fill()];
			cb.cross_align = .Start;
			ui.parent(cb); defer ui.pop_parent();
			call_view(ch.id);
			if app.view.voice_chat {
				// text in voice: the channel's chat beside the call
				col := ui.box("voicechat", .Draw_Background | .Draw_Border | .Clip);
				// the call keeps room for its compact controls; the chat stays wide enough to read
				page_w := app.ui.window.x - RAIL_W - app.view.sidebar_w;
				col.semantic_size = .[ui.px(clamp(page_w - 340, 320, 480)), ui.pct(1)];
				col.layout_axis = .Y;
				col.style.bg = T("--background-base-lower");
				col.style.border_color = T("--border-subtle");
				col.style.border = 1;
				ui.parent(col); defer ui.pop_parent();
				chat_view(ch.id);
			}
			return;
		}
		if ch.guild_id == 0 && app.voice_channel == ch.id { dm_call_panel(ch.id); } else if ch.guild_id == 0 { dm_call_banner(ch); }
		body := row("chatbody");
		body.semantic_size = .[ui.pct(1), ui.fill()];
		body.cross_align = .Start;
		{ ui.parent(body); defer ui.pop_parent();
			if nsfw_gated(ch) { nsfw_gate(ch); return; }
			if ch.kind == .Guild_Forum || ch.kind == .Guild_Media { forum_view(ch); } else { chat_view(ch.id); }
			// side columns only when the chat keeps a usable width (narrow windows
			// used to squeeze the composer until its placeholder wrapped per letter)
			room := app.ui.window.x - RAIL_W - app.view.sidebar_w - CHAT_MIN_W;
			if search_panel_open() { search_panel(); } else if room < app.view.member_w + 1 {} else if ch.guild_id != 0 && !app.view.hide_members && !dc.is_thread(ch) { member_list(ch); } else if ch.kind == .Group_DM && !app.view.hide_members { group_dm_members(ch); } else if ch.kind == .DM && !app.view.hide_dm_profile && ch.recipient_ids.count == 1 && room >= DMP_COL_W { dm_profile_panel(ch.recipient_ids[0]); }
		}
	}
}

chat_header :: (ch: *dc.Channel) {
	h := row("header", .Draw_Background);
	h.semantic_size = .[ui.pct(1), ui.px(HEADER_H - 1)];
	h.style.bg = T("--background-base-lower");
	{ ui.parent(h); defer ui.pop_parent();
		spacer(.X, 16);
		if ch.kind == .DM || ch.kind == .Group_DM {
			if ch.kind == .DM && ch.recipient_ids.count > 0 {
				avatar_box("av", ch.recipient_ids[0], 20);
				spacer(.X, 8);
			}
			label(dm_name(ch), .Medium, 16, T("--text-strong"), 20);
			// The root their session is with: an impostor's pasted About Me line starts a session with someone else's keys.
			if ch.kind == .DM && encrypted_dm(ch) && encrypted_channel(ch.id).has_peer {
				spacer(.X, 10);
				label(L("Key"), .Medium, 12, T("--text-muted"), 16);
				spacer(.X, 4);
				label(peer_fingerprint(encrypted_channel(ch.id).peer_root), .Mono, 12, T("--text-muted"), 16);
			}
		} else {
			thread_header_prefix(ch);
			icon("hash", channel_icon_name(ch), 20, T("--channel-icon"));
			spacer(.X, 8);
			label(ch.name, .Medium, 16, T("--text-strong"), 20).semantic_size[ui.Axis.X].strictness = 1;
			// a voice channel shows its status where a text channel has its topic
			topic := first_line(ifx ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice then ch.status else ch.topic);
			if topic != "" {
				spacer(.X, 12);
				d := ui.box("div", .Draw_Background);
				d.semantic_size = .[ui.px(1), ui.px(24)];
				d.style.bg = T("--border-subtle");
				spacer(.X, 12);
				// the topic gives way first on narrow windows (clipped by its wrapper;
				// a label can't clip its own text)
				tw := ui.box("topic", .Clip);
				tw.semantic_size = .[ui.px(ui.layout_text(F(.Medium), 14, topic, -1).width, 0), ui.px(18)];
				{ ui.parent(tw); defer ui.pop_parent();
					t := label(topic, .Medium, 14, T("--text-muted"), 18);
					t.semantic_size[ui.Axis.X].strictness = 1;
				}
			}
			follow_button(ch); // view_chat.jai
		}
		if vid.watches.count && app.voice_channel == ch.id {
			// watching a Go Live stream: LIVE and its quality, as the official call header shows
			spacer(.X, 12);
			live := row("live", .Draw_Background);
			live.semantic_size = .[ui.children(), ui.px(18)];
			live.style.bg = T("--status-danger");
			live.style.radius = all4(4);
			{ ui.parent(live); defer ui.pop_parent();
				spacer(.X, 5);
				label(L("LIVE"), .Bold, 11, .{1, 1, 1, 1}, 14);
				spacer(.X, 5);
			}
			q := watched_stream_quality();
			if q { spacer(.X, 8); label(q, .Medium, 14, T("--text-muted"), 18); }
		}
		filler(.X);
		tools: []string = string.["thread", "bell", "pin", "group"];
		if ch.guild_id == 0 { tools = .["phone-call", "pin", "group-plus", "user-circle"]; }
		if ch.kind == .Group_DM { tools = .["phone-call", "pin", "group-plus", "group"]; } // member list toggle
		encrypted := encrypting(ch);
		if encrypted_dm(ch) && ch.kind == .DM { tools = .["lock", "phone-call", "pin", "group-plus", "user-circle"]; }
		if encrypted_dm(ch) && ch.kind == .Group_DM { tools = .["lock", "phone-call", "pin", "group-plus", "group"]; }
		if encrypted_dm(ch) && on_hosted() { tools = .["group-plus", "user-circle"]; } // always encrypted; no calls or pins there yet
		if encrypted_dm(ch) && on_hosted() && ch.kind == .Group_DM { tools = .["group-plus", "group"]; }
		if ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice { tools = .["chat"]; } // the call view's header: Show Chat
		for name: tools {
			b := ui.box(name, .Clickable);
			b.semantic_size = .[ui.px(HEADER_TOOL_W), ui.px(24)];
			b.layout_axis = .X;
			b.cross_align = .Center;
			sig := ui.signal(b);
			active := (name == "group" && !app.view.hide_members) || (name == "user-circle" && !app.view.hide_dm_profile) || (name == "phone-call" && app.voice_channel == ch.id) || (name == "lock" && encrypted) || (name == "chat" && app.view.voice_chat);
			color := ifx sig.hovering || active then T("--interactive-icon-hover") else T("--icon-muted");
			{ ui.parent(b); defer ui.pop_parent();
				spacer(.X, (HEADER_TOOL_W - 20) / 2);
				icon("i", ifx name == "bell" then bell_icon_name(ch) else name, 20, color);
			}
			if sig.clicked && name == "bell" && !dc.is_thread(ch) { bell_popout_toggle(ch.id, b.rect); }
			if sig.clicked && name == "group" { app.view.hide_members = !app.view.hide_members; }
			if sig.clicked && name == "user-circle" { app.view.hide_dm_profile = !app.view.hide_dm_profile; }
			if name == "lock" && sig.hovering tooltip_below(ifx encrypted then L("Turn off encryption") else L("Encrypt this DM"), b.rect);
			if sig.clicked && name == "lock" { encrypted_toggle(ch); }
			if name == "chat" && sig.hovering tooltip_below(ifx app.view.voice_chat then L("Hide Chat") else L("Show Chat"), b.rect);
			if sig.clicked && name == "chat" { voice_chat_open(ch, !app.view.voice_chat); }
			if name == "pin" header_pin_rect = b.rect;
			if name == "thread" header_thread_rect = b.rect;
			if sig.clicked && name == "pin" { pins_toggle(ch.id, b.rect); }
			if sig.clicked && name == "phone-call" { dm_call_toggle(ch); }
			if sig.clicked && name == "thread" { threads_browser_toggle(ch.id, b.rect); }
			if sig.clicked && name == "group-plus" { group_dm_popout_open(b.rect, ch.id); }
		}
		spacer(.X, 8);
		search_hint := ch.name;
		if ch.guild_id != 0 {
			g := dc.guild_get(store(), ch.guild_id);
			if g != null { search_hint = g.name; }
		} else if ch.kind == .DM && ch.recipient_ids.count > 0 {
			u := dc.user_get(store(), ch.recipient_ids[0]);
			if u != null { search_hint = u.username; }
		} else {
			search_hint = dm_name(ch);
		}
		if !(on_hosted() && ch.guild_id == 0) search_box(ch, tprint(L("Search %"), search_hint)); // serve can't search what it can't read
		spacer(.X, 8);
	}
	line := ui.box("hline", .Draw_Background);
	line.semantic_size = .[ui.pct(1), ui.px(1)];
	line.style.bg = T("--border-subtle");
}

first_line :: (s: string) -> string {
	line := s;
	i := find_index_from_left(s, #char "\n");
	if i >= 0 { line.count = i; }
	return line;
}

// A private channel's icon carries a lock (icon_texture's "+badge").
channel_icon_name :: (ch: *dc.Channel) -> string {
	lock := dc.channel_private(store(), ch);
	if ch.kind == {
	case .Guild_Voice;
		return ifx lock then "voice-normal+thread-lock" else "voice-normal";
	case .Guild_Announcement;
		return ifx lock then "announcements+thread-lock" else "announcements";
	case .Guild_Forum; #through; case .Guild_Media;
		return ifx lock then "forum+thread-lock" else "forum";
	case .Guild_Stage_Voice;
		return ifx lock then "stage+thread-lock" else "stage";
	case .Public_Thread; #through; case .Private_Thread; #through; case .Announcement_Thread;
		return ifx lock then "thread+thread-lock" else "thread";
	}
	return ifx lock then "text+thread-lock" else "text";
}

channel_sidebar :: (gid: dc.Snowflake) {
	s := store();
	g := dc.guild_get(s, gid);
	if g == null { return; }
	hdr := row("guildheader", .Clickable | .Draw_Background | .Hot_Animation);
	hdr.semantic_size = .[ui.pct(1), ui.px(HEADER_H - 1)];
	hdr.style.bg_hot = T("--background-mod-subtle");
	if ui.signal(hdr).clicked { guild_menu_toggle(gid, hdr.rect); }
	if ui.mouse_over(hdr) { hdr.style.bg = hdr.style.bg_hot; } // also while over the invite button
	{ ui.parent(hdr); defer ui.pop_parent();
		spacer(.X, 16);
		label(ellipsize(g.name, .Semibold, 16, app.view.sidebar_w - 86), .Semibold, 16, T("--text-strong"), 20);
		spacer(.X, 5);
		icon("chev", "chevron-small-down", 18, T("--interactive-icon-hover"));
		filler(.X);
		if ui.signal(icon("invite", "group-plus", 20, T("--interactive-icon-hover"), .Clickable)).clicked { invite_open(gid, 0, dc.INVITE_LOC_HEADER_BUTTON); }
		spacer(.X, 14);
	}
	line := ui.box("hline", .Draw_Background);
	line.semantic_size = .[ui.pct(1), ui.px(1)];
	line.style.bg = T("--border-subtle");
	if on_lowered_server() {
		// FEDERATED.md 16.9: one quiet row, there as long as the server stays on v1, with no popup or toast.
		bar := row("lowered");
		bar.semantic_size = .[ui.pct(1), ui.px(40)];
		{ ui.parent(bar); defer ui.pop_parent();
			spacer(.X, 12);
			icon("warn", "warning", 16, T("--status-warning"));
			spacer(.X, 6);
			p := ui.box(L("Lowered-security v1 server: ask its owner to update.##lowered"), .Draw_Text | .Wrap_Text);
			p.semantic_size = .[ui.fill(), ui.text_size()];
			p.style.font = F(.Normal);
			p.style.font_size = 12;
			p.style.line_height = 16;
			p.style.text_color = T("--text-muted");
			spacer(.X, 12);
		}
	}

	if on_forked_server() {
		// FEDERATED.md 7: the server showed two histories; nothing new is trusted from it until its recovery key settles them.
		bar := row("forked");
		bar.semantic_size = .[ui.pct(1), ui.px(40)];
		{ ui.parent(bar); defer ui.pop_parent();
			spacer(.X, 12);
			icon("warn", "warning", 16, T("--status-danger"));
			spacer(.X, 6);
			p := ui.box(L("This server has two histories. Don't trust it until its owner fixes it.##forked"), .Draw_Text | .Wrap_Text);
			p.semantic_size = .[ui.fill(), ui.text_size()];
			p.style.font = F(.Normal);
			p.style.font_size = 12;
			p.style.line_height = 16;
			p.style.text_color = T("--text-muted");
			spacer(.X, 12);
		}
	}

	list := ui.box("channels", .Scroll_Y | .Clip);
	list.semantic_size = .[ui.pct(1), ui.fill()];
	list.bar_inset_bottom = USER_PANEL_H + voice_panel_height() + 16; // the panel floats over the list's end
	list.layout_axis = .Y;
	ui.signal(list);
	chan_jump = .{list = list};
	{ ui.parent(list); defer ui.pop_parent();
		spacer(.Y, 12);
		if array_find(g.features, "GUILD_SERVER_GUIDE") && guild_action_row("guide", "flag", L("Server Guide"), onb.page == .Guide).clicked server_page_open(gid, .Guide);
		if guild_action_row("events", "calendar", events_row_label(gid)).clicked { events_open(gid); }
		if array_find(g.features, "GUILD_ONBOARDING") {
			if guild_action_row("customize", "user-check", L("Channels & Roles"), onb.page == .Customize).clicked server_page_open(gid, .Customize);
			if guild_action_row("browse", "menu", L("Browse Channels"), onb.page == .Browse).clicked server_page_open(gid, .Browse);
		}
		spacer(.Y, ifx ui_density == 1 then 8.0 else ifx ui_density == 2 then 17.0 else 11); // measured per density
		sep := row("sep");
		sep.semantic_size = .[ui.pct(1), ui.px(1)];
		{ ui.parent(sep); defer ui.pop_parent();
			spacer(.X, 16);
			l := ui.box("l", .Draw_Background);
			l.semantic_size = .[ui.fill(), ui.px(1)];
			l.style.bg = T("--border-subtle");
			spacer(.X, 16);
		}
		now := wall_ms();
		hide := hide_muted(gid);
		for cid: dc.guild_channels_sorted(s, gid) {
			ch := dc.channel_get(s, cid);
			if ch == null || undo_hides(cid) { continue; } // deleted, behind Undo
			// Hide Muted Channels: muted channels (own or category mute) go, the open one stays
			if hide && cid != app.view.channel && dc.channel_effectively_muted(s, gid, cid, now) { continue; }
			{ ui.id_scope(cast(u64)(cid)); defer ui.pop_seed();
				if ch.kind == .Guild_Category {
					category_row(ch);
					continue;
				}
				// a collapsed category keeps the open channel, unread ones and voice channels with people in them
				if ch.parent_id != 0 && cid != app.view.channel && dc.category_collapsed(s, gid, ch.parent_id) {
					shown := dc.channel_unread(s, cid) && !dc.channel_effectively_muted(s, gid, cid, now);
					if !shown && (ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice) for v: s.voice_states if v.channel_id == cid { shown = true; break; }
					if !shown continue;
				}
				if dc.is_thread(ch) { continue; } // drawn under their parent
				channel_row(ch, gid);
				sidebar_thread_rows(ch, gid);
			}
		}
		spacer(.Y, USER_PANEL_H + voice_panel_height() + 16);
	}
	jump_pills(*chan_jump, L("New Unreads"), L("New Mentions"));
	channel_drag(gid);
}

chan_jump: Jump_Pills; // the channel list's unread bars, marked by channel_row

// ---- drag to reorder channels and categories (Manage Channels) ----

cdrag: struct {
	id: dc.Snowflake; // the row pressed, then dragged
	from: ui.Vec2;
	down, active: bool;
	target: dc.Snowflake; // the row under the mouse this frame
	after: bool; // in its lower half
};

// A row's press starts a possible drag; while dragging, the row under the mouse marks where it would go.
channel_drag_row :: (ch: *dc.Channel, sig: ui.Signal, b: *ui.Box) {
	if sig.pressed && can_manage_channels(ch.guild_id) {
		cdrag.id, cdrag.from, cdrag.down, cdrag.active = ch.id, app.ui.mouse, true, false;
	}
	if !cdrag.active return;
	r := b.rect;
	m := app.ui.mouse;
	if m.y < r.y0 || m.y >= r.y1 || m.x < r.x0 - 8 || m.x >= r.x1 + 8 || cdrag.id == ch.id return;
	cdrag.target, cdrag.after = ch.id, m.y >= (r.y0 + r.y1) / 2;
	ui.parent(b); defer ui.pop_parent();
	line := ui.box("dropline", .Draw_Background | .Floating_X | .Floating_Y);
	line.semantic_size = .[ui.px(r.x1 - r.x0), ui.px(2)];
	line.fixed_pos = .{0, ifx cdrag.after && ch.kind != .Guild_Category then (r.y1 - r.y0) else -2};
	line.style.bg = T("--background-brand");
}

// After the rows: the threshold, and on release the PATCH of the new order.
channel_drag :: (gid: dc.Snowflake) {
	if !cdrag.down return;
	released := !app.ui.mouse_down[0]; // also a release this view never saw
	for app.ui.events if it.kind == .Mouse_Up && it.button == .Left released = true;
	d := app.ui.mouse - cdrag.from;
	if !cdrag.active && d.x * d.x + d.y * d.y > DRAG_THRESHOLD * DRAG_THRESHOLD cdrag.active = true;
	if cdrag.active app.ui.animating = true;
	if released {
		if cdrag.active && cdrag.target && net_action() {
			body, parent := dc.channel_move_body(store(), gid, cdrag.id, cdrag.target, cdrag.after);
			if body && dc.move_asks_sync(store(), cdrag.id, parent) channel_sync_prompt(gid, cdrag.id, cdrag.target, cdrag.after); // view_guild_admin.jai
			else if body dc.reorder_channels(app.client, gid, body);
		}
		cdrag.down, cdrag.active = false, false;
	}
	cdrag.target = 0;
}

// "Events" row above the channel list (32px on a 34px pitch).
guild_action_row :: (id: string, icon_name: string, text: string, selected := false) -> ui.Signal {
	sig: ui.Signal;
	outer := row(id);
	outer.semantic_size = .[ui.pct(1), ui.px(channel_row_pitch())];
	{ ui.parent(outer); defer ui.pop_parent();
		spacer(.X, 8);
		item := row("item", .Clickable | .Draw_Background | .Hot_Animation);
		item.semantic_size = .[ui.fill(), ui.px(channel_row_h())];
		item.style.radius = all4(8);
		item.style.bg_hot = T("--background-mod-subtle");
		if selected item.style.bg = T("--background-mod-normal");
		sig = ui.signal(item);
		color := ifx sig.hovering || selected then T("--interactive-text-hover") else T("--channels-default");
		{ ui.parent(item); defer ui.pop_parent();
			spacer(.X, 8);
			icon("ic", icon_name, 20, color);
			spacer(.X, 8);
			label(text, .Medium, 16, color, 20);
		}
		spacer(.X, 9);
	}
	return sig;
}

category_set_collapsed :: (gid: dc.Snowflake, cid: dc.Snowflake, collapsed: bool) {
	if net_action() dc.set_category_collapsed(app.client, gid, cid, collapsed);
	else dc.store_set_collapsed(store(), gid, cid, collapsed);
}

// Category: 16px gap, then a 24px row (14px medium name, chevron, "create channel" plus).
category_row :: (ch: *dc.Channel) {
	spacer(.Y, category_gap());
	r := row("cat", .Clickable);
	r.semantic_size = .[ui.pct(1), ui.px(CATEGORY_ROW_H)];
	if can_manage_channels(ch.guild_id) r.flags |= .Click_On_Release; // a press may start a drag, not a collapse
	sig := ui.signal(r);
	channel_drag_row(ch, sig, r);
	collapsed := dc.category_collapsed(store(), ch.guild_id, ch.id);
	if sig.clicked category_set_collapsed(ch.guild_id, ch.id, !collapsed);
	if sig.right_clicked channel_menu_open(ch.id, app.ui.mouse);
	color := ifx sig.hovering then T("--interactive-text-hover") else T("--channels-default");
	{ ui.parent(r); defer ui.pop_parent();
		spacer(.X, 16);
		label(ch.name, .Medium, 14, color, 18);
		spacer(.X, 4);
		icon("chev", ifx collapsed then "chevron-small-right" else "chevron-small-down", 12, color);
		filler(.X);
		if can_manage_channels(ch.guild_id) {
			// "Create Channel" in this category (not a collapse toggle)
			plus := ui.box("createchan", .Clickable);
			plus.semantic_size = .[ui.px(18), ui.px(18)];
			ps := ui.signal(plus);
			set_icon(plus, "plus-small", ifx ps.hovering then T("--interactive-icon-hover") else T("--interactive-icon-default"));
			if ps.clicked { create_channel_open(ch.guild_id, ch.id); }
		}
		spacer(.X, 16);
	}
	if cdrag.active && cdrag.id == ch.id pk_fade(r, 0.4);
}

channel_row :: (ch: *dc.Channel, gid: dc.Snowflake) {
	selected := app.view.channel == ch.id;
	// muted channels are drawn dimmed and show no unread state (official --interactive-muted)
	muted := dc.channel_effectively_muted(store(), gid, ch.id, wall_ms());
	unread := dc.channel_unread(store(), ch.id) && !muted;
	mentions := 0;
	outer := row("chan");
	outer.semantic_size = .[ui.pct(1), ui.px(channel_row_pitch())];
	{ ui.parent(outer); defer ui.pop_parent();
		spacer(.X, 8);
		item := row("item", .Clickable | .Draw_Background | .Hot_Animation);
		item.semantic_size = .[ui.fill(), ui.px(channel_row_h())];
		item.style.radius = all4(8);
		item.style.bg = ifx selected then T("--background-mod-normal") else .{};
		item.style.bg_hot = ifx selected then item.style.bg else T("--background-mod-subtle");
		vocal := ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice;
		if vocal && can_manage_channels(gid) item.flags |= .Click_On_Release; // a press may start a drag, not a join
		sig := ui.signal(item);
		channel_drag_row(ch, sig, item);
		sig.hovering ||= ui.mouse_over(item); // stays hovered over its invite / settings buttons
		if sig.right_clicked channel_menu_open(ch.id, app.ui.mouse);
		if sig.hovering && !selected { item.style.bg = item.style.bg_hot; }
		if sig.clicked {
			if ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice {
				join_voice(gid, ch.id);
			} else {
				select_channel(gid, ch.id, prefetch = true);
			}
		}
		color := T("--channels-default");
		if selected || unread {
			color = T("--interactive-text-active");
		} else if sig.hovering {
			color = T("--interactive-text-hover");
		} else if muted {
			color = T("--interactive-muted");
		}
		{ ui.parent(item); defer ui.pop_parent();
			spacer(.X, 8);
			icon("ic", channel_icon_name(ch), 20, ifx selected || sig.hovering || muted then color else T("--channel-icon"));
			spacer(.X, 8);
			buttons := selected || sig.hovering || ui.mouse_over(item);
			limit_text: string;
			if !buttons && ch.kind == .Guild_Voice && ch.user_limit > 0 {
				n := 0;
				for v: store().voice_states if v.channel_id == ch.id n += 1;
				limit_text = tprint("%/%", formatInt(n, minimum_digits = 2), formatInt(ch.user_limit, minimum_digits = 2));
			}
			mentions = ifx selected || notify_prefs.lotus then 0 else channel_mentions(ch.id);
			badge_text := ifx mentions > 99 then "99+" else tprint("%", mentions);
			badge_w := max(16.0, cast(float32)(badge_text.count) * 7 + 8);
			// a long name ends in "…" short of the buttons, the N/limit or the mention badge (issue #31)
			trail := 12.0; // the 8px right edge and a 4px gap
			if buttons {
				trail += 16;
				if vocal trail += 20;
				if can_manage_channel(ch) trail += 20;
			} else if limit_text {
				trail += ui.layout_text(F(.Medium), 12, limit_text, -1).width + 8;
			}
			if mentions > 0 trail += 4 + badge_w;
			name_w := item.rect.x1 - item.rect.x0 - 36 - trail;
			font := ifx unread || selected then Font_Id.Semibold else .Medium;
			label(ifx name_w > 0 then ellipsize(ch.name, font, 16, name_w) else ch.name, font, 16, color, 20);
			filler(.X);
			if buttons {
				// invite / settings, shown on the selected or hovered row (in place of a voice channel's N/limit);
				// a voice channel's chat opens without joining
				if vocal {
					chat := ui.box("openchat", .Clickable);
					chat.semantic_size = .[ui.px(16), ui.px(16)];
					cs := ui.signal(chat);
					set_icon(chat, "chat", ifx cs.hovering then T("--interactive-icon-active") else T("--interactive-icon-hover"));
					if cs.hovering tooltip_below(L("Open Chat"), chat.rect);
					if cs.clicked voice_chat_open(ch, true);
					spacer(.X, 4);
				}
				if ui.signal(icon("invite", "group-plus", 16, T("--interactive-icon-hover"), .Clickable)).clicked { invite_open(gid, ch.id, dc.INVITE_LOC_CHANNELS); }
				if can_manage_channel(ch) {
					spacer(.X, 4);
					cog := ui.box("chansettings", .Clickable);
					cog.semantic_size = .[ui.px(16), ui.px(16)];
					cs := ui.signal(cog); // its own click: the row doesn't select the channel
					set_icon(cog, "settings", ifx cs.hovering then T("--interactive-icon-active") else T("--interactive-icon-hover"));
					if cs.clicked { channel_settings_open(ch); }
				}
			} else if limit_text {
				// N/limit, in place of the hover buttons
				lim := row("limit", .Draw_Background);
				lim.semantic_size = .[ui.children(), ui.px(16)];
				lim.style.bg = T("--background-mod-normal");
				lim.style.radius = all4(4);
				{ ui.parent(lim); defer ui.pop_parent();
					spacer(.X, 4);
					label(limit_text, .Medium, 12, T("--channels-default"), 16);
					spacer(.X, 4);
				}
			}
			if mentions > 0 {
				spacer(.X, 4);
				b := ui.box(tprint("%##chanbadge", badge_text), .Draw_Background | .Draw_Text);
				b.semantic_size = .[ui.px(badge_w), ui.px(16)];
				b.style.bg = T("--status-danger");
				b.style.radius = all4(8);
				b.style.font = F(.Bold);
				b.style.font_size = 12;
				b.style.text_color = .{1, 1, 1, 1};
				b.style.text_align = .Center;
			}
			spacer(.X, 8);
		}
		if unread && !selected && !notify_prefs.lotus {
			dot := ui.box("unread", .Draw_Background | .Floating_X | .Floating_Y);
			dot.semantic_size = .[ui.px(4), ui.px(8)];
			dot.fixed_pos = .{0, 13};
			dot.style.bg = T("--text-strong");
			dot.style.radius = .[0, 4, 0, 4];
		}
		spacer(.X, 9);
	}
	if (unread || mentions > 0) && !selected jump_mark(*chan_jump, outer, mentions > 0);
	if cdrag.active && cdrag.id == ch.id pk_fade(outer, 0.4);
	if ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice {
		s := store();
		if ch.status != "" {
			// the channel status, one line under the name
			st := row("status");
			st.semantic_size = .[ui.pct(1), ui.px(18)];
			ui.parent(st); defer ui.pop_parent();
			spacer(.X, 44);
			text := first_line(ch.status);
			label(tprint("%##status", ellipsize(text, .Medium, 12, app.view.sidebar_w - 60)), .Medium, 12, T("--channels-default"), 16);
		}
		for vs, uid: s.voice_states {
			if vs.channel_id != ch.id { continue; }
			{ ui.id_scope(cast(u64)(uid)); defer ui.pop_seed();
				vr := row("voiceuser", .Clickable);
				vr.semantic_size = .[ui.pct(1), ui.px(32)];
				vsig := ui.signal(vr);
				if vsig.right_clicked open_voice_user_menu(uid, app.ui.mouse);
				if vsig.clicked open_profile(uid, vr.rect);
				if vsig.hovering && vs.self_stream && uid != s.me stream_preview_card(uid, ch.guild_id, vr.rect);
				{ ui.parent(vr); defer ui.pop_parent();
					spacer(.X, 44);
					voice_avatar("av", uid, 24, T("--background-base-lower"));
					spacer(.X, 8);
					name_color := ifx voice_is_speaking(uid) then T("--interactive-text-active") else T("--channels-default");
					// Room for the icons after the name; the name is cut with "…" to fit, like the official client.
					icons_w: float32 = 16;
					if vs.self_video icons_w += 20;
					if vs.mute || vs.self_mute icons_w += 20;
					if vs.deaf || vs.self_deaf icons_w += 20;
					if vs.self_stream icons_w += 12 + ui.layout_text(F(.Bold), 11, L("LIVE"), -1).width;
					name := ellipsize(dc.user_name(s, uid, ch.guild_id, L("unknown")), .Medium, 14, app.view.sidebar_w - 76 - 8 - icons_w);
					label(tprint("%##name", name), .Medium, 14, name_color, 18);
					filler(.X);
					if vs.self_video { icon("cam", "video", 16, T("--channels-default")); spacer(.X, 4); }
					// Server mute and deafen are drawn red, like the official client.
					if vs.mute || vs.self_mute { icon("mute", "microphone-slash", 16, ifx vs.mute then T("--status-danger") else T("--channels-default")); spacer(.X, 4); }
					if vs.deaf || vs.self_deaf { icon("deaf", "headphones-slash", 16, ifx vs.deaf then T("--status-danger") else T("--channels-default")); spacer(.X, 4); }
					if vs.self_stream {
						live := row("live", .Draw_Background);
						live.semantic_size = .[ui.children(), ui.px(16)];
						live.style.bg = T("--status-danger");
						live.style.radius = all4(8);
						{ ui.parent(live); defer ui.pop_parent();
							spacer(.X, 6);
							label(L("LIVE"), .Bold, 11, .{1, 1, 1, 1}, 14);
							spacer(.X, 6);
						}
					}
					spacer(.X, 16);
				}
			}
		}
	}
}

user_panel :: () {
	s := store();
	vh := voice_panel_height();
	panel := ui.box("userpanel", .Draw_Background | .Draw_Border | .Floating_X | .Floating_Y);
	panel.layout_axis = .Y;
	panel.semantic_size = .[ui.px(RAIL_W + app.view.sidebar_w - 16), ui.px(USER_PANEL_H + vh)]; // spans the rail and sidebar, 8px inset
	panel.fixed_pos = .{8, app.ui.window.y - USER_PANEL_H - vh - 8};
	panel.style.bg = T("--background-base-low");
	panel.style.border_color = T("--border-muted");
	panel.style.border = 1;
	panel.style.radius = all4(8);
	{ ui.parent(panel); defer ui.pop_parent();
		if vh > 0 { voice_panel(); }
		p := row("userrow");
		p.semantic_size = .[ui.pct(1), ui.px(USER_PANEL_H)];
		{ ui.parent(p); defer ui.pop_parent();
			spacer(.X, 8);
			who := row("who", .Clickable | .Draw_Background | .Hot_Animation);
			who.semantic_size = .[ui.fill(), ui.px(42)];
			who.style.radius = all4(8);
			who.style.bg_hot = T("--background-mod-subtle");
			// your own profile card (the client also lists status options there)
			if ui.signal(who).clicked && dc.user_get(s, s.me) != null {
				open_profile(s.me, panel.rect, .Account_Panel);
				app.profile_above = true;
			}
			u := dc.user_get(s, s.me);
			if u == null { // before READY: placeholders, not a made-up name and status
				who.flags &= ~.Clickable;
				ui.parent(who); defer ui.pop_parent();
				spacer(.X, 4);
				skel("av", 32, 32, true);
				spacer(.X, 8);
				names := ui.box("names");
				names.semantic_size = .[ui.fill(), ui.children()];
				ui.parent(names); defer ui.pop_parent();
				skel("name", 90, 12);
				spacer(.Y, 6);
				skel("status", 50, 10);
			} else { ui.parent(who); defer ui.pop_parent();
				spacer(.X, 4);
				avatar_with_status("av", s.me, 32, T("--background-base-low"));
				spacer(.X, 8);
				names := ui.box("names");
				names.semantic_size = .[ui.fill(), ui.children()];
				{ ui.parent(names); defer ui.pop_parent();
					label(ellipsize_in(dc.display_name(u), .Medium, 14, names), .Medium, 14, T("--text-strong"), 18);
					status := ifx s.settings.status == .Invisible then L("Invisible") else status_text(user_status(s.me));
					// a timed status ends in the client's tick: wake for it
					if s.settings.status_expires_ms request_wake(app.ui.time + cast(float64) max(0, s.settings.status_expires_ms - wall_ms()) / 1000 + 0.05);
					custom := custom_status_line();
					if custom != "" { status = custom; }
					label(ellipsize_in(status, .Normal, 12, names), .Normal, 12, T("--text-muted"), 14);
				}
			}
			for name: (string.["microphone", "headphones", "settings"]) {
				// mic / headphones carry a device-menu chevron (official: 54px wide, 3px apart)
				has_chev := name != "settings";
				b := ui.box(name, .Clickable | .Draw_Background | .Hot_Animation);
				b.semantic_size = .[ui.px(ifx has_chev then 54.0 else 32.0), ui.px(32)];
				b.style.radius = all4(8);
				b.style.bg_hot = T("--background-mod-subtle");
				b.layout_axis = .X;
				b.cross_align = .Center;
				sig := ui.signal(b);
				ic := name;
				smute, sdeaf := server_muted();
				server := (name == "microphone" && smute) || (name == "headphones" && sdeaf);
				muted := server || (name == "microphone" && (app.self_mute || app.self_deaf)) || (name == "headphones" && app.self_deaf);
				if muted { ic = tprint("%-slash", name); }
				recording := name == "microphone" && recording_voice(); // the button is off until the recording stops
				if recording && dictation.thread && sig.hovering tooltip_below(ifx app.voice_channel then L("You're dictating, so the call can't hear you. Click to stop.") else L("You're dictating. Click to stop."), b.rect, above = true);
				else if recording && sig.hovering tooltip_below(ifx app.voice_channel then L("You're recording a voice message, so the call can't hear you. Click to go to it.") else L("You're recording a voice message. Click to go to it."), b.rect, above = true);
				if server && !recording && sig.hovering tooltip_below(ifx name == "microphone" then L("Server Muted") else L("Server Deafened"), b.rect, above = true);
				{ ui.parent(b); defer ui.pop_parent();
					spacer(.X, 6);
					color := ifx muted then T("--status-danger") else (ifx sig.hovering then T("--interactive-icon-hover") else T("--interactive-icon-default"));
					if recording ic, color = "microphone", T("--status-warning");
					icon("i", ic, 20, color);
					if has_chev {
						// the chevron is its own button: input / output device settings
						spacer(.X, 3);
						cb := ui.box("chev", .Clickable);
						cb.semantic_size = .[ui.px(24), ui.px(32)];
						cb.layout_axis = .X;
						cb.cross_align = .Center;
						csig := ui.signal(cb);
						{ ui.parent(cb); defer ui.pop_parent();
							spacer(.X, 4);
							icon("i", "chevron-small-down", 16, ifx sig.hovering || csig.hovering then T("--interactive-icon-hover") else T("--interactive-icon-default"));
						}
						if csig.clicked {
							settings_page = "Voice & Video";
							app.settings_open = true;
						}
					}
				}
				if has_chev { spacer(.X, 3); }
				if sig.clicked {
					if name == {
					case "microphone";
						if recording && dictation.thread dictation_stop(); else if recording voice_message_return(); else toggle_self_mute();
					case "headphones";
						app.self_deaf = !app.self_deaf;
					case "settings";
						settings_page = "Account"; // the gear opens on Account, like the client
						app.settings_open = true;
					}
				}
			}
			spacer(.X, 13);
		}
	}
}

// Deafened implies muted: the mic shows muted, and clicking it undeafens and unmutes, as in the client.
// Off while a voice message records or you dictate: the call hears nothing from us then, and unmuting would seem to do nothing.
toggle_self_mute :: () {
	if dictation.thread { toast_show(L("You can't mute or unmute while you dictate."), false); return; }
	if recording_voice() { toast_show(L("You can't mute or unmute while you record a voice message."), false); return; }
	if app.self_deaf {
		app.self_deaf = false;
		app.self_mute = false;
	} else {
		app.self_mute = !app.self_mute;
	}
}

status_text :: (st: dc.Status) -> string {
	if st == {
	case .Online;
		return L("Online");
	case .Idle;
		return L("Idle");
	case .Dnd;
		return L("Do Not Disturb");
	case .Invisible;
		return L("Invisible");
	case .Offline;
		return L("Offline");
	}
	return L("Online");
}

status_color :: (st: dc.Status) -> ui.Color {
	if st == {
	case .Online;
		return T("--icon-status-online");
	case .Idle;
		return T("--icon-status-idle");
	case .Dnd;
		return T("--icon-status-dnd");
	case .Offline; #through; case .Invisible;
		return T("--icon-status-offline");
	}
	return T("--icon-status-offline");
}

// Someone's custom status as one line ("" for none or while they're offline); yours from your settings.
user_custom_status :: (uid: dc.Snowflake) -> string {
	s := store();
	if uid == s.me return custom_status_line();
	p := table_find_pointer(*s.presences, uid);
	return ifx p && user_status(uid) != .Offline then p.custom else "";
}

// What someone is doing ("Playing X", "Listening to Spotify"), "" for nothing or while offline.
user_game :: (uid: dc.Snowflake) -> string {
	p := table_find_pointer(*store().presences, uid);
	return ifx p && user_status(uid) != .Offline then p.game else "";
}

user_status :: (uid: dc.Snowflake) -> dc.Status {
	s := store();
	if uid == s.me {
		if s.settings.status == {
		case .Invisible;
			return .Offline;
		case .Idle; #through; case .Dnd;
			return s.settings.status;
		}
		return .Online;
	}
	p := table_find_pointer(*s.presences, uid);
	return ifx p then p.status else .Offline;
}

// Tooltip to the right of the current parent (guild names on the rail).
tooltip_right :: (text: string) {
	tip := row("tooltip", .Draw_Background | .Draw_Shadow | .Floating_X | .Floating_Y | .Overlay);
	tip.semantic_size = .[ui.children(), ui.px(36)];
	tip.fixed_pos = .{16 + GUILD_ICON + 12, (GUILD_ICON - 36) / 2};
	tip.style.bg = T("--background-surface-highest");
	tip.style.radius = all4(8);
	tip.style.shadow_color = .{0, 0, 0, 0.3};
	tip.style.shadow_blur = 8;
	tip.style.shadow_offset = .{0, 4};
	{ ui.parent(tip); defer ui.pop_parent();
		spacer(.X, 12);
		label(text, .Semibold, 16, T("--text-strong"), 20);
		spacer(.X, 12);
	}
}

// The rail's server tooltip: the name, then each voice channel with people in it and their avatars.
guild_tooltip :: (g: *dc.Guild) {
	s := store();
	MAX_AVATARS :: 8;
	tip := ui.box("tooltip", .Draw_Background | .Draw_Shadow | .Floating_X | .Floating_Y | .Overlay);
	tip.semantic_size = .[ui.children(), ui.children()];
	tip.layout_axis = .Y;
	tip.fixed_pos = .{16 + GUILD_ICON + 12, (GUILD_ICON - 36) / 2};
	tip.style.bg = T("--background-surface-highest");
	tip.style.radius = all4(8);
	tip.style.shadow_color = .{0, 0, 0, 0.3};
	tip.style.shadow_blur = 8;
	tip.style.shadow_offset = .{0, 4};
	ui.parent(tip); defer ui.pop_parent();
	nr := row("name");
	nr.semantic_size = .[ui.children(), ui.px(36)];
	{ ui.parent(nr); defer ui.pop_parent();
		spacer(.X, 12);
		label(g.name, .Semibold, 16, T("--text-strong"), 20);
		spacer(.X, 12);
	}
	any := false;
	for cid: g.channels {
		ch := dc.channel_get(s, cid);
		if !ch || !(ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice) continue;
		ids: [..]dc.Snowflake;
		ids.allocator = temp;
		for v, uid: s.voice_states if v.channel_id == cid array_add(*ids, uid);
		if !ids.count continue;
		any = true;
		ui.id_scope(cast(u64)(cid)); defer ui.pop_seed();
		cr := row("ch");
		cr.semantic_size = .[ui.children(), ui.px(20)];
		{ ui.parent(cr); defer ui.pop_parent();
			spacer(.X, 12);
			icon("ic", channel_icon_name(ch), 16, T("--text-muted"));
			spacer(.X, 4);
			label(ellipsize(ch.name, .Medium, 14, 220), .Medium, 14, T("--text-muted"), 18);
			spacer(.X, 12);
		}
		spacer(.Y, 4);
		ar := row("avs");
		ar.semantic_size = .[ui.children(), ui.px(24)];
		ar.style.child_gap = 4;
		{ ui.parent(ar); defer ui.pop_parent();
			spacer(.X, 8); // with the gap: 12 in
			for ids {
				if it_index == MAX_AVATARS break;
				ui.id_scope(cast(u64)(it)); defer ui.pop_seed();
				avatar_box("av", it, 24);
			}
			if ids.count > MAX_AVATARS label(tprint("+%", ids.count - MAX_AVATARS), .Semibold, 12, T("--text-muted"), 16);
			spacer(.X, 8);
		}
		spacer(.Y, 8);
	}
	if any spacer(.Y, 4);
}

// A voice channel's row joins it and opens its call view (the join already loads
// the channel's text page, so no channel select goes out).
// voice_chat_open: a voice channel's text chat beside its call view, without joining; opening it loads the
// channel like any other (go_to).
voice_chat_open :: (ch: *dc.Channel, open: bool) {
	app.view.voice_chat = open;
	if open select_channel(ch.guild_id, ch.id, prefetch = true);
}

// call_fullscreen: the call view fills the window while the open channel is a call.
call_fullscreen :: () -> bool {
	ch := dc.channel_get(store(), app.view.channel);
	if !ch || !(ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice || app.voice_channel == ch.id) app.view.call_full = false;
	return app.view.call_full;
}

join_voice :: (gid: dc.Snowflake, cid: dc.Snowflake) {
	voice_join_channel(gid, cid);
	app.view.guild = gid;
	app.view.channel = cid;
}

// Alt+Up/Down: the previous / next channel in the open server (or DM at home); with Shift, the
// previous / next unread one, with Ctrl+Shift the previous / next one with mentions.
// Ctrl+Alt+Up/Down: the previous / next server. All wrap around.
navigate_step :: (dir: int, unread: bool, servers: bool, mentions := false) {
	s := store();
	ids: [..]dc.Snowflake;
	ids.allocator = temp;
	cur := app.view.channel;
	owners: [..]*dc.Client; // Per server: the connection it is on, in the rail's order.
	owners.allocator = temp;
	if servers {
		keep := app.client;
		if app.discord app.client = app.discord;
		for e: rail_entries() for e.guilds { array_add(*ids, it); array_add(*owners, app.client); }
		app.client = keep;
		for h: hosted {
			if !h.client || !h.client.store.ready continue;
			for h.client.store.guild_order { array_add(*ids, it); array_add(*owners, h.client); }
		}
		cur = app.view.guild;
	} else if app.view.guild == 0 {
		array_add(*ids, ..dc.private_channels_sorted(s));
	} else {
		now := wall_ms();
		for cid: dc.guild_channels_sorted(s, app.view.guild) {
			ch := dc.channel_get(s, cid);
			if !ch || dc.is_thread(ch) || (ch.kind != .Guild_Text && ch.kind != .Guild_Announcement && ch.kind != .Guild_Forum) continue;
			if unread && cid != cur && (!dc.channel_unread(s, cid) || dc.channel_effectively_muted(s, app.view.guild, cid, now)) continue;
			array_add(*ids, cid);
		}
	}
	if unread && app.view.guild == 0 && !servers {
		kept: [..]dc.Snowflake;
		kept.allocator = temp;
		for ids if it == cur || dc.channel_unread(s, it) array_add(*kept, it);
		ids = kept;
	}
	if mentions {
		kept: [..]dc.Snowflake;
		kept.allocator = temp;
		for ids if it == cur || channel_mentions(it) > 0 array_add(*kept, it);
		ids = kept;
	}
	if !ids return;
	found, i := array_find(ids, cur);
	n := ids.count;
	next := ifx !found then (ifx dir > 0 then 0 else n - 1) else (i + dir + n) % n;
	if ids[next] == cur return;
	if servers { app.client = owners[next]; select_guild(ids[next]); }
	else select_channel(app.view.guild, ids[next]);
}

header_pin_rect, header_thread_rect: ui.Rect;
shortcuts_open: bool;

// The shortcuts fastcord handles, as pairs of what and keys: the Ctrl+/ modal and Settings > Keybinds.
SHORTCUT_MOD :: #run ifx OS == .MACOS then "Cmd" else "Ctrl";
DEFAULT_SHORTCUTS :: string.[
	"Find or start a conversation", // i18n
		#run tprint("%+K", SHORTCUT_MOD),
	"Back / forward", // i18n
		#run ifx OS == .MACOS then "Cmd+[ / Cmd+]" else "Alt+Left / Alt+Right",
	"Previous / next channel", // i18n
		"Alt+Up / Alt+Down",
	"Previous / next unread channel", // i18n
		"Alt+Shift+Up / Down",
	"Previous / next channel with mentions", // i18n
		#run tprint("%+Alt+Shift+Up / Down", SHORTCUT_MOD),
	"Previous / next server", // i18n
		#run tprint("%+Alt+Up / Down", SHORTCUT_MOD),
	"Return to the connected call", // i18n
		#run tprint("%+Alt+A", SHORTCUT_MOD),
	"Toggle inbox", // i18n
		#run tprint("%+I", SHORTCUT_MOD),
	"Toggle pins", // i18n
		#run tprint("%+P", SHORTCUT_MOD),
	"Toggle member list", // i18n
		#run tprint("%+U", SHORTCUT_MOD),
	"Mark channel read", // i18n
		"Escape",
	"Mark server read", // i18n
		"Shift+Escape",
	"Jump to oldest unread message", // i18n
		"Shift+Page Up",
	"Scroll chat", // i18n
		"Page Up / Page Down",
	"Edit your last message", // i18n
		"Up",
	"Mark a message unread", // i18n
		"Alt+Click",
	"Toggle mute", // i18n
		#run tprint("%+Shift+M", SHORTCUT_MOD),
	"Toggle deafen", // i18n
		#run tprint("%+Shift+D", SHORTCUT_MOD),
	"Emoji / GIF / sticker picker", // i18n
		#run tprint("%+E / G / S", SHORTCUT_MOD),
	"Upload a file", // i18n
		#run tprint("%+Shift+U", SHORTCUT_MOD),
	"Bold / italic / underline", // i18n
		#run tprint("%+B / I / U", SHORTCUT_MOD),
	"Keyboard shortcuts", // i18n
		#run tprint("%+/", SHORTCUT_MOD),
];

// Ctrl+/: the keyboard shortcuts fastcord handles, in two columns of key caps.
shortcuts_modal :: () {
	scrim := ui.box("sc_scrim", .Draw_Background | .Clickable | .Floating_X | .Floating_Y | .Overlay);
	scrim.semantic_size = .[ui.px(app.ui.window.x), ui.px(app.ui.window.y)];
	scrim.style.bg = .{0, 0, 0, 0.7};
	if ui.signal(scrim).clicked {
		shortcuts_open = false;
		return;
	}
	W :: 560;
	PAD :: 24;
	d := ui.box("scmodal", .Draw_Background | .Draw_Border | .Floating_X | .Floating_Y | .Overlay | .Clickable);
	d.semantic_size = .[ui.px(W), ui.children()];
	d.fixed_pos = .{(app.ui.window.x - W) / 2, (app.ui.window.y - (d.rect.y1 - d.rect.y0)) / 2};
	d.style.bg = T("--modal-background");
	d.style.border_color = T("--border-subtle");
	d.style.border = 1;
	d.style.radius = all4(12);
	d.layout_axis = .Y;
	ui.signal(d);
	ui.push_parent(d);
	defer ui.pop_parent();
	spacer(.Y, PAD);
	trow := row("t");
	trow.semantic_size = .[ui.pct(1), ui.px(24)];
	{ ui.parent(trow); defer ui.pop_parent();
		spacer(.X, PAD);
		label(L("Keyboard Shortcuts"), .Semibold, 20, T("--text-strong"), 24);
	}
	spacer(.Y, 16);
	sc := ui.box("list", .Scroll_Y | .Clip);
	sc.semantic_size = .[ui.pct(1), ui.px(clamp(sc.content_size.y, 32, max(app.ui.window.y - 160, 32)))];
	sc.layout_axis = .Y;
	ui.signal(sc);
	{ ui.parent(sc); defer ui.pop_parent();
		for i: 0..DEFAULT_SHORTCUTS.count / 2 - 1 {
			r := row(tprint("sc%", i));
			r.semantic_size = .[ui.pct(1), ui.px(36)];
			r.cross_align = .Center;
			ui.parent(r); defer ui.pop_parent();
			spacer(.X, PAD);
			label(tr(DEFAULT_SHORTCUTS[2 * i]), .Normal, 15, T("--text-default"), 20);
			filler(.X);
			key_caps(DEFAULT_SHORTCUTS[2 * i + 1]);
			spacer(.X, PAD);
		}
	}
	spacer(.Y, PAD - 8);
	for * e: app.ui.events {
		if !e.consumed && e.kind == .Key_Down && e.key == .Escape {
			e.consumed = true;
			shortcuts_open = false;
		}
	}
}

overlays :: () {
	// Escape is a global keybind in the official client (MARK_CHANNEL_READ, or
	// POP_LAYER over settings); it is tracked whatever layer it closes, but MARK_CHANNEL_READ only with a
	// channel open (on Home it isn't tracked: site recording status_change).
	// Shift+Escape is MARK_SERVER_READ: the open guild's Mark As Read.
	if app.client != null { for e: app.ui.events { if e.kind == .Key_Down && e.key == .Escape {
		if e.mods == .Shift && !app.settings_open {
			dc.analytics_keyboard_shortcut(app.client, "MARK_SERVER_READ", "shift+esc");
			gid := app.view.guild;
			if gid != 0 && guild_has_unread(gid) mark_guild_read(gid, source = "");
		} else if app.settings_open || app.view.channel != 0 {
			dc.analytics_keyboard_shortcut(app.client, ifx app.settings_open then "POP_LAYER" else "MARK_CHANNEL_READ", "esc");
		}
	} } }
	group_dm_overlay();
	profile_full_overlay();
	for * e: app.ui.events {
		// Alt+arrows also move the composer's caret first; the editor has no Alt+Up meaning, so they still count.
		if e.kind == .Key_Down && (e.key == .Up || e.key == .Down) && (e.mods & .Alt) && !modal_open() && !app.settings_open {
			all := e.mods == .Alt | .Shift | PRIMARY_MOD;
			navigate_step(ifx e.key == .Up then -1 else 1, (e.mods & .Shift) != 0 && !all, (e.mods & PRIMARY_MOD) != 0 && !all, mentions = all);
			e.consumed = true;
		}
		if !e.consumed && e.kind == .Key_Down && e.key == .A && e.mods == PRIMARY_MOD | .Alt && !modal_open() && !app.settings_open {
			voice_return();
			e.consumed = true;
		}
		// The composer takes Ctrl+I / Ctrl+U first while text is selected.
		if !e.consumed && e.kind == .Key_Down && e.mods == PRIMARY_MOD && (e.key == .I || e.key == .P || e.key == .U) && !modal_open() && !app.settings_open {
			ch := dc.channel_get(store(), app.view.channel);
			if e.key == .I inbox_toggle();
			else if !ch {}
			else if e.key == .P pins_toggle(ch.id, header_pin_rect);
			else if ch.kind == .DM app.view.hide_dm_profile = !app.view.hide_dm_profile;
			else app.view.hide_members = !app.view.hide_members;
			e.consumed = true;
		}
		if !e.consumed && e.kind == .Key_Down && e.key == .K && (e.mods & PRIMARY_MOD) != 0 {
			if !sw.open && app.client != null {
				dc.analytics_keyboard_shortcut(app.client, "QUICKSWITCHER_SHOW", "mod+k");
				dc.analytics_quickswitcher_opened(app.client, app.view.guild, app.view.channel);
			}
			switcher_toggle();
			e.consumed = true;
		}
		// The client's mod+plus / mod+minus / mod+0 (zoom), also with Shift, as Electron's accelerators take them.
		if !e.consumed && e.kind == .Key_Down && (e.key == .Equals || e.key == .Minus || e.key == .N0) && (e.mods == PRIMARY_MOD || e.mods == PRIMARY_MOD | .Shift) {
			if e.key == .N0 zoom_set(ZOOM_DEFAULT);
			else zoom_step(ifx e.key == .Equals then 1 else -1);
			e.consumed = true;
		}
		if !e.consumed && e.kind == .Key_Down && e.key == .Slash && e.mods == PRIMARY_MOD && !(modal_open() && !shortcuts_open) {
			shortcuts_open = !shortcuts_open;
			e.consumed = true;
		}
		if !e.consumed && e.kind == .Key_Down && (e.key == .M || e.key == .D) && e.mods == PRIMARY_MOD | .Shift {
			if e.key == .M toggle_self_mute();
			else app.self_deaf = !app.self_deaf;
			e.consumed = true;
		}
	}
	server_settings_layer(); // view_server_settings.jai: under the modals that open over it
	if sw.open { quick_switcher(); }
	if edit_menu_state.open { edit_menu(); }
	if fnick.user != 0 { friend_nick_modal(); }
	if accts.manage_open manage_accounts_modal();
	if modr.user != 0 {
		moderation_modal();
		if modr.user != 0 && modr.history_open ban_history_list();
	}
	if tsg.channel != 0 { timestamp_gen_modal(); }
	if cstatus.open { custom_status_modal(); }
	if fwd.msg != 0 { forward_modal(); }
	if bottles.msg != 0 bottle_modal();
	if shortcuts_open { shortcuts_modal(); }
	if view_reactions.msg != 0 { view_reactions_modal(); }
	if app.profile_user != 0 { profile_popout(); }
	user_context_menu(); // view_profile_full.jai: above the profile popout it may come from
	user_roles_popout();
	media_overlays(); // view_media.jai: image viewer, media context menu
	incoming_call_popout(); // view_voice.jai
	if app.settings_open { settings_modal(); } else { settings_closed(); }
	account_logout_modal(); // view_settings_account.jai
	account_modal();
	guild_privacy_modal(); // view_settings_user.jai
	mfa_modal();
	add_server_overlay(); // view_add_server.jai
	invite_accept_overlay(); // view_invites.jai
	rules_modal();
	voice_user_menu();
	voice_info_popout(); // view_voice.jai
	new_member_popout(); // view_chat.jai
	follow_modal(); // view_chat.jai
	call_pip(); // view_call.jai
	screen_picker(); // view_call.jai
	soundboard_overlay(); // soundboard.jai
	pins_popout();
	threads_browser_popout();
	if plus_menu.channel composer_plus_menu(); // view_chat.jai
	poll_create_modal(); // polls.jai
	inbox_popout();
	picker_overlay(); // above the popouts, whose cards' menus open it too
	guild_menu_overlays();
	update_menu(); // update.jai
	rail_folder_overlays();
	search_suggestions();
	// above the pins and inbox popouts, whose cards open them too
	if ma.menu_msg != 0 { message_menu(); }
	if ma.emoji_menu != 0 { emoji_reactions_menu(); } // view_message_actions.jai: Remove Reactions' list
	if ma.confirming != 0 { confirm_modal(); }
	events_modal();
	guild_admin_overlays();
	sound_settings_modal(); // view_server_soundboard.jai: over the Server Settings layer
	attachments_overlays(); // attachments.jai: Modify modal, drag target, limit notices
	ownership_prompt(); // view_server_settings.jai: a hosted server offered to us
	ratify_prompt(); // root_key_app.jai: a hosted server we handed on, whose record still names us
	voice_message_risk_modal();
	voice_message_discard_modal();
	dictation_model_modal();
	leaving_modal(); // view_chat.jai: a masked link to an untrusted host
	undo_toast(); // undo.jai: a held destructive action
	req_toast(); // requests.jai: a failed request, on top
	video_fullscreen(); // view_media.jai: a fullscreen video covers everything, its popout too
	// Escape that no layer took (the composer hands it on): the keybind is global, so it acts on the
	// open channel wherever the focus is
	ch := dc.channel_get(store(), app.view.channel);
	if ch && !modal_open() for * e: app.ui.events {
		if e.consumed || e.kind != .Key_Down || e.key != .Escape || e.mods != 0 continue;
		e.consumed = true;
		channel_escape(ch);
	}
}

#scope_file

history_push :: (h: *[..][2]dc.Snowflake, place: [2]dc.Snowflake) {
	if h.count >= HISTORY_MAX { array_ordered_remove_by_index(h, 0); }
	array_add(h, place);
}

go_to :: (gid: dc.Snowflake, cid: dc.Snowflake, source := "", prefetch := false) {
	was_home := app.view.guild == 0 && app.view.channel == 0;
	if cid != app.view.channel {
		// the "NEW" divider and new-messages bar start again from the read state on every visit
		cs := table_find_pointer(*app.chats, cid);
		if cs cs.opened = false;
		replies_switch(app.view.channel, cid);
	}
	opened := gid != app.view.guild;
	app.view.guild = gid;
	app.view.channel = cid;
	table_set(*app.view.last_channel, gid, cid);
	onb.page = .None; // a server page gives way to the channel (view_onboarding.jai)
	if opened onboarding_check(gid);
	if app.client != null {
		limit := dc.initial_message_limit(cast(int)(app.ui.window.y));
		dc.select_channel(app.client, gid, cid, limit, prefetch = prefetch, source = source);
		if gid == 0 && cid == 0 && !was_home { dc.friends_page_viewed(app.client); } // the Friends page renders
	}
}
