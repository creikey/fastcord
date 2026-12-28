// Settings > Voice & Video and the per-user voice context menu.
//
// Defaults follow the official client (MediaEngineStore): input volume 100,
// output volume 100 (0-200 %; fastcord goes to 400 %), input sensitivity automatic (manual threshold
// -60 dB), echo cancellation / noise suppression / AGC on. The mic level
// meter only runs while the page is open, and never in headless runs.

settings_page := "Appearance"; // selected page of the settings modal

Voice_Settings :: struct {
	input_volume: float32; // 0..400
	output_volume: float32; // 0..400
	auto_sens: bool;
	threshold_db: float32; // -100..0
	echo, noise, agc: bool; // Voice Processing
	soundboard_volume: float32 = 100; // 0..100 %, the sounds others play (soundboard.jai)
	soundboard_mic: bool; // our sounds go out through the mic instead of Discord's soundboard
	user_volume: Table(dc.Snowflake, float32); // 0..400 %
	user_muted: Table(dc.Snowflake, bool);
	stream_volume: Table(dc.Snowflake, float32); // a watched stream's sound, per streamer, apart from their voice
	stream_muted: Table(dc.Snowflake, bool);
	camera, camera_name: string; // heap: the chosen camera ("" = default)
	camera_bg: video.Background; // our camera's background effect (video.background_set)
	camera_image: string; // heap: its picture's path
	camera_height, camera_fps: int; // Video Quality (camera_quality): 0 = Default
	// UI state
	open_dropdown: int; // 0 none, 1 input, 2 output, 3 camera, 4 video quality
	meter_owner: bool; // the meter started the capture
	meter_vad: voice.Vad;
	meter_db: float32;
	meter_shown: float32; // the bar's level (0..1), smoothed toward meter_db every frame
	meter_open: bool;
	proc: voice.Mic_Processing; // the meter's and mic test's processing outside a call
	mic_test: bool; // Let's Check: the processed mic played back
	test_src: audio.Source;
	reset_armed: bool; // Reset Voice Settings was clicked once
	menu_user: dc.Snowflake; // a call participant's menu
	menu_stream: bool; // the menu is for their stream we watch (Stream Volume, Mute Stream, Stop Watching)
	menu_move: bool; // its Move To list is open
	dd_anchor: ui.Rect; // open dropdown's rect (popup drawn from overlays)
	menu_pos: ui.Vec2;
	inited: bool;
	// input mode (MediaEngineStore: mode VOICE_ACTIVITY | PUSH_TO_TALK, delay 20 ms)
	ptt_mode: bool;
	ptt_delay_ms: float32;
	ptt_held: bool; // a Push to Talk keybind is held (keybinds_frame)
	ptm_held: bool; // a Push to Mute one
}

vs: Voice_Settings;

// ---- persistence (settings_store.jai) ----

vs_reset_for_test :: () {
	deinit(*vs.user_volume);
	deinit(*vs.user_muted);
	deinit(*vs.stream_volume);
	deinit(*vs.stream_muted);
	vs = .{};
	vs_init();
}

voice_settings_restore :: (p: *Persisted_Voice) {
	vs_init();
	vs.input_volume = clamp(p.input_volume, 0, 400);
	vs.output_volume = clamp(p.output_volume, 0, 400);
	vs.auto_sens = p.auto_sens;
	vs.threshold_db = clamp(p.threshold_db, -100, 0);
	vs.echo, vs.noise, vs.agc = p.echo, p.noise, p.agc;
	vs.soundboard_volume, vs.soundboard_mic = clamp(p.soundboard_volume, 0, 100), p.soundboard_mic;
	vs.ptt_mode = p.mode == "PUSH_TO_TALK";
	vs.ptt_delay_ms = clamp(cast(float32) p.ptt_delay_ms, 0, 2000);
	vs.camera, vs.camera_name = copy_string(p.camera), copy_string(p.camera_name);
	vs.camera_bg = ifx p.camera_background == "image" && p.camera_image then .Image else ifx p.camera_background == "blur" || (p.camera_background == "" && p.camera_blur) then .Blur else .None;
	vs.camera_image = copy_string(p.camera_image);
	for CAMERA_QUALITIES if it[0] == p.camera_height && it[1] == p.camera_fps vs.camera_height, vs.camera_fps = it[0], it[1];
	video.background_set(vs.camera_bg, vs.camera_image);
	id := device_by_uid(true, p.input_device);
	if id != 0 audio.select_device(true, id);
	id = device_by_uid(false, p.output_device);
	if id != 0 audio.select_device(false, id);
	for v, k: p.user_volume {
		n, ok := dc.parse_u64(k);
		if ok table_set(*vs.user_volume, cast(dc.Snowflake) n, clamp(v, 0, 400));
	}
	for v, k: p.user_muted {
		n, ok := dc.parse_u64(k);
		if ok && v table_set(*vs.user_muted, cast(dc.Snowflake) n, true);
	}
	for v, k: p.stream_volume {
		n, ok := dc.parse_u64(k);
		if ok table_set(*vs.stream_volume, cast(dc.Snowflake) n, clamp(v, 0, 400));
	}
	for v, k: p.stream_muted {
		n, ok := dc.parse_u64(k);
		if ok && v table_set(*vs.stream_muted, cast(dc.Snowflake) n, true);
	}
}

voice_settings_snapshot :: (p: *Persisted_Voice) {
	vs_init();
	p.input_device = device_uid(true);
	p.output_device = device_uid(false);
	p.camera, p.camera_name = vs.camera, vs.camera_name;
	p.camera_blur = vs.camera_bg == .Blur; // what builds before the picture read
	p.camera_background = ifx vs.camera_bg == .Image then "image" else ifx vs.camera_bg == .Blur then "blur" else "none";
	p.camera_image = vs.camera_image;
	p.camera_height, p.camera_fps = vs.camera_height, vs.camera_fps;
	p.input_volume = vs.input_volume;
	p.output_volume = vs.output_volume;
	p.auto_sens = vs.auto_sens;
	p.threshold_db = vs.threshold_db;
	p.echo, p.noise, p.agc = vs.echo, vs.noise, vs.agc;
	p.soundboard_volume, p.soundboard_mic = vs.soundboard_volume, vs.soundboard_mic;
	p.mode = ifx vs.ptt_mode then "PUSH_TO_TALK" else "VOICE_ACTIVITY";
	p.ptt_delay_ms = cast(int) vs.ptt_delay_ms;
	p.user_volume, p.user_muted = .{}, .{};
	for v, k: vs.user_volume if v != 100 table_set(*p.user_volume, tprint("%", cast(u64) k), v);
	for v, k: vs.user_muted if v table_set(*p.user_muted, tprint("%", cast(u64) k), true);
	p.stream_volume, p.stream_muted = .{}, .{};
	for v, k: vs.stream_volume if v != 100 table_set(*p.stream_volume, tprint("%", cast(u64) k), v);
	for v, k: vs.stream_muted if v table_set(*p.stream_muted, tprint("%", cast(u64) k), true);
}

// voice_settings_frame: applies settings to the live connection / devices and
// runs the meter. Called from voice_frame every frame.
voice_settings_frame :: (conn: *voice.Conn, headless: bool, audio_ready: bool) {
	vs_init();
	was_held := vs.ptt_held;
	keybinds_frame();
	if vs.ptt_mode && vs.ptt_held != was_held && conn != null && !(app.self_mute || app.self_deaf) {
		sound_play(ifx vs.ptt_held then "ptt_start" else "ptt_stop");
	}
	if conn != null {
		voice.set_push_to_talk(conn, vs.ptt_mode || vs.ptm_held, vs.ptt_mode && vs.ptt_held && !vs.ptm_held, cast(int)(vs.ptt_delay_ms)); // Push to Mute gates either mode
		voice.set_input_gain(conn, vs.input_volume / 100);
		voice.set_input_sensitivity(conn, vs.auto_sens, vs.threshold_db);
		voice.set_processing(conn, vs.echo, vs.noise, vs.agc);
		for v, uid: vs.user_volume { voice.set_user_volume(conn, cast(u64)(uid), v / 100); }
		for m, uid: vs.user_muted { voice.set_user_mute(conn, cast(u64)(uid), m); }
	}
	// each watched stream's sound comes on its own connection, under the streamer's id
	for w: vid.watches if w.conn {
		v := table_find_pointer(*vs.stream_volume, w.user);
		_, m := table_find(*vs.stream_muted, w.user);
		voice.set_user_volume(w.conn, cast(u64) w.user, ifx v then v.* / 100 else 1);
		voice.set_user_mute(w.conn, cast(u64) w.user, m);
	}
	if audio_ready audio.set_volume(vs.output_volume / 100);

	page_open := app.settings_open && settings_page == "Voice & Video";
	if !page_open || headless || conn != null mic_test_stop();
	if !page_open || headless {
		if vs.meter_owner && conn == null audio.capture_stop();
		vs.meter_owner = false;
		if !page_open vs.reset_armed = false;
		voice.mic_processing_free(*vs.proc);
		return;
	}
	if conn != null {
		// the voice connection owns the mic; read its level
		vs.meter_owner = false;
		vs.meter_db, vs.meter_open = voice.input_level(conn);
	} else {
		if !vs.meter_owner {
			if !recording_voice() && audio.init() && audio.capture_start(false) vs.meter_owner = true;
		}
		if vs.meter_owner {
			buf: [960]float32;
			while audio.capture_available() >= 960 {
				audio.capture_read(buf);
				// processed as a call's mic is (voice.mic_process), so the switches can be heard and seen here
				voice.mic_process(*vs.proc, buf, vs.echo, vs.noise, vs.agc);
				g := vs.input_volume / 100;
				for * x: buf { x.* *= g; }
				if vs.mic_test {
					// Let's Check: what the mic sends, played back
					if !vs.test_src vs.test_src = audio.source_create();
					st: [1920]float32;
					for buf { st[it_index * 2], st[it_index * 2 + 1] = it, it; }
					if vs.test_src audio.source_write(vs.test_src, st);
				}
				vs.meter_vad.auto_threshold = vs.auto_sens;
				vs.meter_vad.threshold_db = vs.threshold_db;
				vs.meter_open, vs.meter_db = voice.vad_process(*vs.meter_vad, buf);
			}
		}
	}
	// every frame while the page is open: the level comes in 20 ms audio frames and is
	// eased toward each frame (fast rise, slower fall), so the bar moves smoothly
	target := clamp((vs.meter_db + 100) / 100, 0, 1);
	tau: float32 = ifx target > vs.meter_shown then 0.03 else 0.15;
	vs.meter_shown += (target - vs.meter_shown) * (1 - exp(-app.dt / tau));
	platform.request_frame();
}

mic_test_stop :: () {
	vs.mic_test = false;
	if vs.test_src audio.source_destroy(vs.test_src);
	vs.test_src = 0;
}

// voice_settings_reset: Reset Voice Settings: devices, volumes, input mode, sensitivity and processing back to
// their defaults. Per-user volumes and mutes stay.
voice_settings_reset :: () {
	mic_test_stop();
	voice.mic_processing_free(*vs.proc);
	audio.select_device(true, 0);
	audio.select_device(false, 0);
	keep_vol, keep_mute := vs.user_volume, vs.user_muted;
	keep_svol, keep_smute := vs.stream_volume, vs.stream_muted;
	vs.user_volume, vs.user_muted = .{}, .{};
	vs.stream_volume, vs.stream_muted = .{}, .{};
	vs_reset_for_test();
	video.background_set(.None, "");
	deinit(*vs.user_volume);
	deinit(*vs.user_muted);
	deinit(*vs.stream_volume);
	deinit(*vs.stream_muted);
	vs.user_volume, vs.user_muted = keep_vol, keep_mute;
	vs.stream_volume, vs.stream_muted = keep_svol, keep_smute;
}

// The page's column follows the window like the other settings pages (at most 660); the paired
// columns (devices, shortcut and delay) stack when side by side they'd be under 260 each.
voice_w :: () -> float32 { return min(660.0, set_content_w()); }
voice_stacked :: () -> bool { return voice_w() < 540; }
voice_half :: () -> float32 { return ifx voice_stacked() then voice_w() else (voice_w() - 20) / 2; }

toggle_row :: (id: string, text: string, help: string, value: *bool) -> bool {
	r := row(id, .Clickable);
	r.semantic_size = .[ui.px(voice_w()), ui.px(ifx help != "" then 52.0 else 32.0)];
	sig := ui.signal(r);
	{ ui.parent(r); defer ui.pop_parent();
		col := ui.box("col");
		col.semantic_size = .[ui.fill(), ui.children()];
		{ ui.parent(col); defer ui.pop_parent();
			label(text, .Medium, 16, T("--text-strong"), 20);
			if help != "" label(help, .Normal, 14, T("--text-muted"), 18);
		}
		sw := ui.box("switch", .Draw_Background);
		sw.semantic_size = .[ui.px(40), ui.px(24)];
		sw.style.radius = all4(12);
		sw.style.bg = ifx value.* then T("--status-positive") else T("--background-mod-strong");
		{ ui.parent(sw); defer ui.pop_parent();
			k := ui.box("k", .Draw_Background | .Floating_X | .Floating_Y);
			k.semantic_size = .[ui.px(18), ui.px(18)];
			k.fixed_pos = .{ifx value.* then 19.0 else 3.0, 3};
			k.style.radius = all4(9);
			k.style.bg = .{1, 1, 1, 1};
		}
	}
	if sig.clicked value.* = !value.*;
	return sig.clicked;
}

// ---------------------------------------------------------------------------
// Settings > Voice & Video

voice_settings_page :: () {
	vs_init();
	page := ui.box("voicepage", .Scroll_Y | .Clip);
	page.semantic_size = .[ui.pct(1), ui.fill()];
	page.layout_axis = .Y;
	page.scrollbar = .Auto;
	ui.signal(page);
	{ ui.parent(page); defer ui.pop_parent();
		spacer(.Y, 32); // as set_page_begin
		body := row("vbody");
		body.semantic_size = .[ui.pct(1), ui.children()];
		body.cross_align = .Start;
		{ ui.parent(body); defer ui.pop_parent();
			spacer(.X, 40);
			col := ui.box("vcol");
			col.semantic_size = .[ui.px(voice_w()), ui.children()];
			col.layout_axis = .Y;
			{ ui.parent(col); defer ui.pop_parent();
				devices := row("devices");
				devices.semantic_size = .[ui.pct(1), ui.children()];
				devices.cross_align = .Start;
				if voice_stacked() devices.layout_axis = .Y;
				{ ui.parent(devices); defer ui.pop_parent();
					for input: (bool.[true, false]) {
						c := ui.box(ifx input then "inputcol" else "outputcol");
						c.semantic_size = .[ui.px(voice_half()), ui.children()];
						c.layout_axis = .Y;
						{ ui.parent(c); defer ui.pop_parent();
							section_title(ifx input then L("INPUT DEVICE") else L("OUTPUT DEVICE"));
							device_dropdown(ifx input then 1 else 2, input, voice_half());
							spacer(.Y, 20);
							section_title(ifx input then L("INPUT VOLUME") else L("OUTPUT VOLUME"));
							if input {
								gain_slider("invol", *vs.input_volume, voice_half());
							} else {
								gain_slider("outvol", *vs.output_volume, voice_half());
							}
						}
						if input spacer(ifx voice_stacked() then .Y else .X, 20);
					}
				}
				spacer(.Y, 32);
				section_title(L("INPUT MODE"));
				mode_radio();
				if vs.ptt_mode {
					spacer(.Y, 16);
					keybind_row();
				}
				spacer(.Y, 32);
				section_title(L("INPUT SENSITIVITY"));
				toggle_row("autosens", L("Automatically determine input sensitivity"), "", *vs.auto_sens);
				spacer(.Y, 12);
				meter_bar();
				if !voice_conn() {
					// MIC TEST: Let's Check plays the processed mic back
					spacer(.Y, 12);
					if set_button(ifx vs.mic_test then L("Stop Testing##mictest") else L("Let's Check##mictest"), ifx vs.mic_test then .Danger else .Primary, true, 32) {
						if vs.mic_test mic_test_stop(); else vs.mic_test = true;
					}
				}
				if !vs.auto_sens {
					spacer(.Y, 8);
					slider("thresh", *vs.threshold_db, -100, 0, voice_w(), tprint("%dB", formatFloat(vs.threshold_db, trailing_width = 0, zero_removal = .NO)));
				}
				spacer(.Y, 32);
				section_title(L("VOICE PROCESSING"));
				toggle_row("echo", L("Echo Cancellation"), "", *vs.echo);
				spacer(.Y, 8);
				toggle_row("noise", L("Noise Suppression"), L("Suppress background noise from your mic."), *vs.noise);
				spacer(.Y, 8);
				toggle_row("agc", L("Automatic Gain Control"), "", *vs.agc);
				spacer(.Y, 32);
				section_title(L("SOUNDBOARD VOLUME"));
				slider("sbvol", *vs.soundboard_volume, 0, 100, voice_w(), percent(vs.soundboard_volume));
				spacer(.Y, 16);
				toggle_row("sbmic", L("Play Soundboard Through My Mic"), L("Your sounds go out with your voice, mixed into your microphone, instead of as soundboard sounds."), *vs.soundboard_mic);
				spacer(.Y, 32);
				transcribe_settings();
				if video.SUPPORTED {
					spacer(.Y, 32);
					camera_test_section();
				}
				spacer(.Y, 32);
				// Reset Voice Settings, with a second click to confirm
				if set_button(ifx vs.reset_armed then L("Click Again to Reset##vreset") else L("Reset Voice Settings##vreset"), .Danger, true, 32) {
					if vs.reset_armed voice_settings_reset();
					else vs.reset_armed = true;
				}
				spacer(.Y, 40);
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Right-click on a voice participant: volume 0-400 % and mute; on a stream we watch, the stream's own.

open_voice_user_menu :: (uid: dc.Snowflake, at: ui.Vec2, stream := false) {
	vs_init();
	vs.menu_user = uid;
	vs.menu_stream = stream;
	vs.menu_move = false;
	vs.menu_pos = at;
}

voice_dropdown_open :: () -> bool { return vs.open_dropdown != 0; }

voice_user_menu :: () {
	// device dropdown popup: drawn here so it lands above the settings modal
	// (closes on a press outside it, Escape, or leaving the page)
	if !app.settings_open || settings_page != "Voice & Video" vs.open_dropdown = 0;
	if vs.open_dropdown != 0 && vs.dd_anchor.x1 > vs.dd_anchor.x0 {
		if outside_pressed("dd_scrim") || escape_pressed() {
			vs.open_dropdown = 0;
		} else {
			r := vs.dd_anchor;
			devs := dd_devices(vs.open_dropdown);
			device_list(vs.open_dropdown, devs, dd_selected(vs.open_dropdown, devs), r.x1 - r.x0, .{r.x0, r.y1 + 4});
		}
	}
	if vs.menu_user == 0 return;
	uid := vs.menu_user;
	st := store();
	v := table_find_pointer(*st.voice_states, uid);
	if outside_pressed("vmenu_scrim") || !v || (vs.menu_stream && !watch_of(uid)) {
		vs.menu_user = 0;
		return;
	}
	W :: cast(float32) 220;
	p := vs.menu_pos;
	menu := menu_panel("vmenu", p, W);
	h := menu.rect.y1 - menu.rect.y0; // last frame's
	if p.y + h > app.ui.window.y - 8 p.y = max(8.0, app.ui.window.y - 8 - h);
	if p.x + W > app.ui.window.x - 8 p.x = app.ui.window.x - 8 - W;
	menu.fixed_pos = p;
	if vs.menu_stream {
		// the stream's sound, apart from the streamer's voice, and leaving it
		{ ui.parent(menu); defer ui.pop_parent();
			spacer(.Y, 8);
			menu_volume(L("Stream Volume"), *vs.stream_volume, uid, W);
			_, m := table_find(*vs.stream_muted, uid);
			if menu_item("smute", L("Mute Stream"), ifx m then .Check_On else .Check_Off).clicked table_set(*vs.stream_muted, uid, !m);
			menu_sep("s0");
			if menu_item("stopwatch", L("Stop Watching"), danger = true).clicked {
				vs.menu_user = 0;
				watch_stop(uid);
				return;
			}
			spacer(.Y, 8);
		}
		for * e: app.ui.events { if e.kind == .Key_Down && e.key == .Escape { vs.menu_user = 0; e.consumed = true; } }
		return;
	}
	perms := ifx v.guild_id then dc.channel_permissions(st, v.channel_id) else 0;
	{ ui.parent(menu); defer ui.pop_parent();
		spacer(.Y, 8);
		if menu_item("profile", L("Profile")).clicked {
			vs.menu_user = 0;
			open_profile(uid, .{p.x, p.y, p.x + W, p.y + 1});
			return;
		}
		if uid != st.me {
			menu_sep("s0");
			menu_volume(L("User Volume"), *vs.user_volume, uid, W);
			_, m := table_find(*vs.user_muted, uid);
			if menu_item("mute", L("Mute"), ifx m then .Check_On else .Check_Off).clicked table_set(*vs.user_muted, uid, !m);
		}
		// a moderator's tools, each with its permission (PATCH /guilds/{id}/members/{user})
		can_mute := dc.has_permission(perms, dc.PERM_MUTE_MEMBERS);
		can_deafen := dc.has_permission(perms, dc.PERM_DEAFEN_MEMBERS);
		can_move := dc.has_permission(perms, dc.PERM_MOVE_MEMBERS);
		if can_mute || can_deafen || can_move menu_sep("s1");
		if can_mute && menu_item("smute", L("Server Mute"), ifx v.mute then .Check_On else .Check_Off, danger = true).clicked && net_action()
			dc.set_member_voice(app.client, v.guild_id, uid, tprint("{\"mute\":%}", !v.mute));
		if can_deafen && menu_item("sdeaf", L("Server Deafen"), ifx v.deaf then .Check_On else .Check_Off, danger = true).clicked && net_action()
			dc.set_member_voice(app.client, v.guild_id, uid, tprint("{\"deaf\":%}", !v.deaf));
		ch := dc.channel_get(st, v.channel_id);
		if ch && ch.kind == .Guild_Stage_Voice && stage_moderator(v.channel_id) {
			// a stage's audience is invited to speak; a speaker goes back to the audience
			if menu_item("stage", ifx v.suppress then L("Invite to Speak") else L("Move to Audience")).clicked {
				vs.menu_user = 0;
				if net_action() dc.stage_set_suppress(app.client, v.guild_id, v.channel_id, uid, !v.suppress);
				return;
			}
		}
		if can_move {
			if menu_item("disconnect", L("Disconnect"), danger = true).clicked {
				vs.menu_user = 0;
				if net_action() dc.set_member_voice(app.client, v.guild_id, uid, "{\"channel_id\":null}");
				return;
			}
			if menu_item("move", L("Move To"), .Chevron, open = vs.menu_move).clicked vs.menu_move = !vs.menu_move;
			if vs.menu_move for cid: dc.guild_channels_sorted(st, v.guild_id) {
				ch := dc.channel_get(st, cid);
				if !ch || (ch.kind != .Guild_Voice && ch.kind != .Guild_Stage_Voice) || cid == v.channel_id continue;
				if !dc.has_permission(dc.channel_permissions(st, cid), dc.PERM_CONNECT) continue;
				ui.id_scope(cast(u64) cid); defer ui.pop_seed();
				if menu_item("to", ch.name, icon_name = channel_icon_name(ch)).clicked {
					vs.menu_user = 0;
					if net_action() dc.set_member_voice(app.client, v.guild_id, uid, tprint("{\"channel_id\":\"%\"}", cid));
					return;
				}
			}
		}
		spacer(.Y, 8);
	}
	for * e: app.ui.events { if e.kind == .Key_Down && e.key == .Escape { vs.menu_user = 0; e.consumed = true; } }
}

// menu_volume: a menu's volume title and its 0-400 % slider for uid's entry in t (100 when it has none).
menu_volume :: (title: string, t: *Table(dc.Snowflake, float32), uid: dc.Snowflake, w: float32) {
	hdr := row("hdr");
	hdr.semantic_size = .[ui.pct(1), ui.px(24)];
	{ ui.parent(hdr); defer ui.pop_parent();
		spacer(.X, 16);
		label(title, .Medium, 14, T("--interactive-text-default"), 18);
	}
	sr := row("sl");
	sr.semantic_size = .[ui.pct(1), ui.px(32)];
	ui.parent(sr); defer ui.pop_parent();
	spacer(.X, 16);
	vp := table_find_pointer(t, uid);
	vol := ifx vp then vp.* else 100.0;
	if gain_slider("uvol", *vol, w - 32) table_set(t, uid, vol);
}

// gain_slider: a 0-400 % gain on the media volume_slider's cubic curve (100 % at 63 % of the track).
gain_slider :: (id: string, value: *float32, w: float32) -> bool {
	pos := pow(value.* / 400, 1.0 / 3);
	if !slider(id, *pos, 0, 1, w, percent(value.*)) return false;
	value.* = pos * pos * pos * 400;
	return true;
}

// Headless runs (UI scripts, the control sweep) list fixed devices instead of
// this machine's, so screenshots and sweep descriptors match everywhere.
vs_list_devices :: (input: bool) -> []audio.Device_Info {
	if !platform.is_headless() return audio.list_devices(input, temp);
	out := NewArray(1, audio.Device_Info,, temp);
	out[0] = .{id = 1001, name = ifx input then "Test Microphone" else "Test Speakers", uid = "test", is_default = true};
	return out;
}

// slider: horizontal track, returns true while the value changes (also Accessibility's Zoom level).
slider :: (id: string, value: *float32, lo: float32, hi: float32, w: float32, fmt_value: string = "") -> bool {
	track := ui.box(id, .Clickable);
	track.semantic_size = .[ui.px(w), ui.px(24)];
	sig := ui.signal(track);
	changed := false;
	if sig.pressed || sig.dragging {
		r := track.rect;
		if r.x1 > r.x0 {
			t := clamp((app.ui.mouse.x - r.x0) / (r.x1 - r.x0), 0, 1);
			nv := lo + t * (hi - lo);
			if nv != value.* {
				value.* = nv;
				changed = true;
			}
		}
	}
	t := (value.* - lo) / (hi - lo);
	{ ui.parent(track); defer ui.pop_parent();
		bar := ui.box("bar", .Draw_Background | .Floating_X | .Floating_Y);
		bar.semantic_size = .[ui.px(w), ui.px(8)];
		bar.fixed_pos = .{0, 8};
		bar.style.bg = T("--background-mod-strong");
		bar.style.radius = all4(4);
		fill := ui.box("fill", .Draw_Background | .Floating_X | .Floating_Y);
		fill.semantic_size = .[ui.px(max(w * t, 1)), ui.px(8)];
		fill.fixed_pos = .{0, 8};
		fill.style.bg = T("--background-brand");
		fill.style.radius = all4(4);
		knob := ui.box("knob", .Draw_Background | .Draw_Shadow | .Floating_X | .Floating_Y);
		knob.semantic_size = .[ui.px(10), ui.px(24)];
		knob.fixed_pos = .{w * t - 5, 0};
		knob.style.bg = .{1, 1, 1, 1};
		knob.style.radius = all4(3);
		knob.style.shadow_color = .{0, 0, 0, 0.3};
		knob.style.shadow_blur = 4;
		if (sig.hovering || sig.dragging) && fmt_value != "" {
			tip := row("tip", .Draw_Background | .Floating_X | .Floating_Y | .Overlay);
			tip.semantic_size = .[ui.children(), ui.px(26)];
			tip.fixed_pos = .{w * t - 24, -32};
			tip.style.bg = T("--background-surface-highest");
			tip.style.radius = all4(6);
			{ ui.parent(tip); defer ui.pop_parent();
				spacer(.X, 8);
				label(fmt_value, .Semibold, 13, T("--text-strong"), 16);
				spacer(.X, 8);
			}
		}
	}
	return changed;
}

#scope_file

vs_init :: () {
	if vs.inited return;
	vs.inited = true;
	vs.input_volume = 100;
	vs.output_volume = 100;
	vs.auto_sens = true;
	vs.threshold_db = voice.VAD_DEFAULT_THRESHOLD;
	vs.echo, vs.noise, vs.agc = true, true, true;
	vs.meter_db = -127;
	vs.meter_shown = 0;
	vs.ptt_delay_ms = 20;
	voice.vad_init(*vs.meter_vad);
}

// ---------------------------------------------------------------------------
// Widgets

camera_test_section :: () {
	section_title(L("CAMERA"));
	device_dropdown(3, false, voice_w());
	spacer(.Y, 16);
	section_title(L("VIDEO QUALITY"));
	device_dropdown(4, false, voice_w());
	spacer(.Y, 16);
	section_title(L("BACKGROUND"));
	background_choice();
	spacer(.Y, 8);
	section_title(L("PREVIEW"));
	img := camera_test_image();
	pv := ui.box("campreview", .Draw_Background);
	pv.semantic_size = .[ui.px(voice_w()), ui.px(voice_w() * 9 / 16)];
	pv.style.radius = all4(8);
	pv.style.bg = T("--background-base-lowest");
	pv.layout_axis = .Y;
	pv.cross_align = .Center;
	if img.y {
		d := New(Tile_Draw,, temp);
		d.* = .{img, false};
		pv.custom_draw = tile_video_draw;
		pv.custom_user = d;
	}
	if camera_on() return;
	{ ui.parent(pv); defer ui.pop_parent();
		filler(.Y);
		on := vid.preview.capture != null;
		b := row("camtest", .Clickable | .Draw_Background | .Hot_Animation);
		b.semantic_size = .[ui.children(), ui.px(38)];
		b.style.radius = all4(8);
		b.style.bg = ifx on then T("--background-surface-highest") else T("--background-brand");
		b.style.bg_hot = with_alpha(b.style.bg, 0.85);
		if ui.signal(b).clicked camera_test_toggle();
		{ ui.parent(b); defer ui.pop_parent();
			spacer(.X, 16);
			label(ifx on then L("Stop Video") else L("Test Video"), .Semibold, 14, .{1, 1, 1, 1}, 18);
			spacer(.X, 16);
		}
		spacer(.Y, ifx on then 16.0 else 0);
		if !on filler(.Y);
	}
}

section_title :: (text: string) {
	label(text, .Bold, 12, T("--text-muted"), 16);
	spacer(.Y, 8);
}

device_dropdown :: (which: int, input: bool, w: float32) {
	devs := dd_devices(which);
	sel := dd_selected(which, devs);
	current := ifx which == 3 && vs.camera then vs.camera_name else L("Default");
	for d: devs { if sel != 0 && d.id == sel { current = d.name; } }
	hint := ifx current == L("Default") then default_name(which, devs) else "";
	box := row(ifx which == 4 then "camquality" else ifx which == 3 then "camdev" else ifx input then "indev" else "outdev", .Clickable | .Draw_Background | .Draw_Border);
	box.semantic_size = .[ui.px(w), ui.px(40)];
	box.style.bg = T("--background-base-lowest");
	if tok_has("--input-background") box.style.bg = T("--input-background");
	box.style.border = 1;
	box.style.border_color = T("--border-subtle");
	box.style.radius = all4(8);
	sig := ui.signal(box);
	if sig.clicked {
		vs.open_dropdown = ifx vs.open_dropdown == which then 0 else which;
		// listed only on a click: AVFoundation may ask for (or, without a usage string, kill us over) the camera
		if vs.open_dropdown == 3 && !platform.is_headless() video.cameras_refresh();
	}
	{ ui.parent(box); defer ui.pop_parent();
		spacer(.X, 12);
		t := label(current, .Medium, 16, T("--text-default"), 20);
		if hint != "" {
			spacer(.X, 6);
			t = label(hint, .Normal, 14, T("--text-muted"), 20);
		}
		t.flags |= .Clip;
		filler(.X);
		icon("chev", ifx vs.open_dropdown == which then "chevron-small-up" else "chevron-small-down", 20, T("--interactive-icon-default"));
		spacer(.X, 8);
	}
	if vs.open_dropdown == which vs.dd_anchor = box.rect;
}

// popup list under the dropdown (overlay, like the client's select menu)
// The dropdowns' entries: audio devices (1 input, 2 output), or the cameras (3) as ids 1..n with the
// camera's id as uid, or the camera's qualities (4) as ids 1..n.
dd_devices :: (which: int) -> []audio.Device_Info {
	if which == 4 {
		out := NewArray(CAMERA_QUALITIES.count, audio.Device_Info,, temp);
		for CAMERA_QUALITIES out[it_index] = .{id = cast(u32) it_index + 1, name = quality_name(it[0], it[1])};
		return out;
	}
	if which != 3 return vs_list_devices(which == 1);
	cams, _ := video.cameras();
	if platform.is_headless() { cams = NewArray(1, video.Camera_Device,, temp); cams[0] = .{"test", "Test Camera"}; }
	out := NewArray(cams.count, audio.Device_Info,, temp);
	for cams out[it_index] = .{id = cast(u32) it_index + 1, name = it.name, uid = it.id};
	return out;
}

dd_selected :: (which: int, devs: []audio.Device_Info) -> u32 {
	if which == 4 {
		for CAMERA_QUALITIES if it[0] == vs.camera_height && it[1] == vs.camera_fps return cast(u32) it_index + 1;
		return 0;
	}
	if which != 3 return audio.selected_device(which == 1);
	for devs if it.uid == vs.camera return it.id;
	return 0;
}

dd_select :: (which: int, d: audio.Device_Info) {
	if which == 4 {
		q: [2]int;
		if d.id q = CAMERA_QUALITIES[d.id - 1];
		if vs.camera_height == q[0] && vs.camera_fps == q[1] return;
		vs.camera_height, vs.camera_fps = q[0], q[1];
		camera_restart(true);
		return;
	}
	if which != 3 { audio.select_device(which == 1, d.id); return; }
	free(vs.camera);
	free(vs.camera_name);
	vs.camera, vs.camera_name = copy_string(d.uid), copy_string(d.name);
	if !platform.is_headless() camera_restart(false); // the test pattern stays
}

quality_name :: (height: int, fps: int) -> string { return tprint(L("%1p %2 FPS"), height, fps); }

device_list :: (which: int, devs: []audio.Device_Info, sel: u32, w: float32, at: ui.Vec2) {
	list := ui.box(ifx which == 4 then "camqlist" else ifx which == 3 then "camlist" else ifx which == 1 then "inlist" else "outlist", .Draw_Background | .Draw_Border | .Draw_Shadow | .Floating_X | .Floating_Y | .Overlay | .Clickable);
	list.semantic_size = .[ui.px(w), ui.children()];
	list.fixed_pos = at;
	list.layout_axis = .Y;
	list.style.bg = T("--background-surface-higher");
	list.style.border = 1;
	list.style.border_color = T("--border-subtle");
	list.style.radius = all4(8);
	list.style.shadow_color = .{0, 0, 0, 0.24};
	list.style.shadow_blur = 16;
	list.style.shadow_offset = .{0, 8};
	ui.signal(list);
	{ ui.parent(list); defer ui.pop_parent();
		opt :: (which: int, d: audio.Device_Info, selected: bool, hint := "") {
			name := d.name;
			it_ := row(name, .Clickable | .Draw_Background | .Hot_Animation);
			it_.semantic_size = .[ui.pct(1), ui.px(36)];
			it_.style.bg_hot = T("--background-mod-normal");
			{ ui.parent(it_); defer ui.pop_parent();
				spacer(.X, 12);
				label(name, ifx selected then .Semibold else .Medium, 15, ifx selected then T("--text-strong") else T("--text-default"), 20);
				if hint != "" {
					spacer(.X, 6);
					label(hint, .Normal, 14, T("--text-muted"), 20).flags |= .Clip;
				}
			}
			if ui.signal(it_).clicked {
				dd_select(which, d);
				vs.open_dropdown = 0;
			}
		}
		opt(which, .{name = L("Default")}, sel == 0, default_name(which, devs));
		for d: devs {
			ui.id_scope(cast(u64)(d.id) + 1); defer ui.pop_seed();
			// qualities above the official client's 720p30
			beyond := which == 4 && (CAMERA_QUALITIES[d.id - 1][0] > 720 || CAMERA_QUALITIES[d.id - 1][1] > 30);
			opt(which, d, d.id == sel, ifx beyond then L("More than the official client sends") else "");
		}
	}
}

// default_name: the device (or camera quality) "Default" resolves to right now, as a hint next to it.
default_name :: (which: int, devs: []audio.Device_Info) -> string {
	if which == 4 return quality_name(720, 30);
	for devs if it.is_default && it.id != 0 return it.name;
	return "";
}

tok_has :: (name: string) -> bool { return table_contains(*app.theme.tokens, name); }
mode_radio :: () {
	if voice_radio("mode_va", L("Voice Activity"), !vs.ptt_mode) vs.ptt_mode = false;
	if voice_radio("mode_ptt", L("Push to Talk"), vs.ptt_mode) vs.ptt_mode = true;
}

// The camera's background: none, blurred, or a picture (chosen when picked, or with Choose Picture).
background_choice :: () {
	pick :: () -> bool {
		app.ext_actions += 1;
		files := platform.open_file_dialog(false,, temp);
		if !files.count return false;
		free(vs.camera_image);
		vs.camera_image = copy_string(files[0]);
		return true;
	}
	was := vs.camera_bg;
	if voice_radio("bg_none", L("None"), vs.camera_bg == .None) vs.camera_bg = .None;
	if voice_radio("bg_blur", L("Blur"), vs.camera_bg == .Blur) vs.camera_bg = .Blur;
	if voice_radio("bg_image", L("Picture"), vs.camera_bg == .Image) && (vs.camera_image || pick()) vs.camera_bg = .Image;
	if vs.camera_bg == .Image {
		r := row("bg_file");
		r.semantic_size = .[ui.px(voice_w()), ui.children()];
		{ ui.parent(r); defer ui.pop_parent();
			spacer(.X, 44);
			b := row("bg_pick", .Clickable | .Draw_Background | .Hot_Animation);
			b.semantic_size = .[ui.children(), ui.px(32)];
			b.style.radius = all4(8);
			b.style.bg = T("--background-mod-strong");
			b.style.bg_hot = T("--background-mod-normal");
			if ui.signal(b).clicked && pick() was = .None; // a new picture: set it again
			{ ui.parent(b); defer ui.pop_parent();
				spacer(.X, 12);
				label(L("Choose Picture"), .Medium, 14, T("--text-strong"), 18);
				spacer(.X, 12);
			}
			spacer(.X, 12);
			label(path_filename(vs.camera_image), .Normal, 14, T("--text-muted"), 18);
		}
		spacer(.Y, 8);
	}
	if vs.camera_bg != was video.background_set(vs.camera_bg, vs.camera_image);
	err := video.background_error();
	if err != .None {
		label(ifx err == .Gpu then L("Your graphics card can't run background effects.") else L("That picture can't be opened."), .Normal, 14, T("--text-feedback-critical"), 18);
		spacer(.Y, 8);
	}
}

// A radio row of the page's width; true when clicked.
voice_radio :: (id: string, text: string, on: bool) -> bool {
	r := row(id, .Clickable | .Draw_Background | .Hot_Animation);
	r.semantic_size = .[ui.px(voice_w()), ui.px(44)];
	r.style.radius = all4(4);
	r.style.bg = ifx on then T("--background-mod-normal") else .{};
	r.style.bg_hot = T("--background-mod-subtle");
	clicked := ui.signal(r).clicked;
	{ ui.parent(r); defer ui.pop_parent();
		spacer(.X, 12);
		dot := ui.box("dot", .Draw_Border);
		dot.semantic_size = .[ui.px(20), ui.px(20)];
		dot.style.radius = all4(10);
		dot.style.border = 2;
		dot.style.border_color = ifx on then T("--background-brand") else T("--interactive-icon-default");
		if on {
			ui.parent(dot); defer ui.pop_parent();
			in_ := ui.box("in", .Draw_Background | .Floating_X | .Floating_Y);
			in_.semantic_size = .[ui.px(10), ui.px(10)];
			in_.fixed_pos = .{5, 5};
			in_.style.radius = all4(5);
			in_.style.bg = T("--background-brand");
		}
		spacer(.X, 12);
		label(text, .Medium, 16, T("--text-strong"), 20);
	}
	spacer(.Y, 8);
	return clicked;
}

keybind_row :: () {
	r := row("ptt");
	r.semantic_size = .[ui.px(voice_w()), ui.children()];
	r.cross_align = .Start;
	if voice_stacked() r.layout_axis = .Y;
	{ ui.parent(r); defer ui.pop_parent();
		c := ui.box("kb");
		c.semantic_size = .[ui.px(voice_half()), ui.children()];
		c.layout_axis = .Y;
		{ ui.parent(c); defer ui.pop_parent();
			section_title(L("SHORTCUT"));
			i := ptt_keybind(add = true); // Push to Talk mode has one, as in the client
			if i >= 0 shortcut_field(i, voice_half());
			spacer(.Y, 6);
			label(ifx kb.global == .On then L("A key with Ctrl, Alt, Shift or Cmd, a modifier alone, or a middle or side mouse button. Works in every app.") else L("A key with Ctrl, Alt, Shift or Cmd, a modifier alone, or a middle or side mouse button."), .Normal, 12, T("--text-muted"), 16).flags |= .Wrap_Text;
			global_input_notice();
		}
		spacer(ifx voice_stacked() then .Y else .X, 20);
		d := ui.box("delay");
		d.semantic_size = .[ui.px(voice_half()), ui.children()];
		d.layout_axis = .Y;
		{ ui.parent(d); defer ui.pop_parent();
			section_title(L("PUSH TO TALK RELEASE DELAY"));
			spacer(.Y, 8);
			slider("pttdelay", *vs.ptt_delay_ms, 0, 2000, voice_half(), tprint("%ms", formatFloat(vs.ptt_delay_ms, trailing_width = 0, zero_removal = .NO)));
		}
	}
}

// meter_bar: live mic level against the sensitivity threshold (green when the
// gate is open, like the client's input sensitivity meter).
meter_bar :: () {
	W := voice_w();
	bar := ui.box("meter", .Draw_Background);
	bar.semantic_size = .[ui.px(W), ui.px(8)];
	bar.style.bg = T("--background-mod-strong");
	bar.style.radius = all4(4);
	level := vs.meter_shown;
	if !app.settings_open level = 0;
	{ ui.parent(bar); defer ui.pop_parent();
		f := ui.box("lvl", .Draw_Background | .Floating_X | .Floating_Y);
		f.semantic_size = .[ui.px(max(W * level, 0.5)), ui.px(8)];
		f.style.radius = all4(4);
		f.style.bg = T("--text-feedback-warning");
		if vs.meter_open f.style.bg = T("--status-positive");
		if !vs.auto_sens {
			th := clamp((vs.threshold_db + 100) / 100, 0, 1);
			m := ui.box("th", .Draw_Background | .Floating_X | .Floating_Y);
			m.semantic_size = .[ui.px(2), ui.px(14)];
			m.fixed_pos = .{W * th - 1, -3};
			m.style.bg = T("--text-strong");
		}
	}
}

percent :: (v: float32) -> string { return tprint("%\%", formatFloat(v, trailing_width = 0, zero_removal = .NO)); }

transcribe_settings :: () {
	section_title(L("CALL TRANSCRIPTION"));
	if !stt.supported() {
		label(L("This computer's processor can't run the speech model (it needs AVX2)."), .Normal, 14, T("--text-muted"), 18);
		return;
	}
	toggle_row("tron", L("Transcribe Calls"), L("Speech becomes text on this computer. Nothing is sent anywhere."), *transcript.on);
	spacer(.Y, 8);
	toggle_row("trall", L("Transcribe Everyone"), L("Also people who turned off Allow my voice to be recorded."), *transcript.everyone);
	if transcript.active stt.configure_everyone(transcript.everyone);
	spacer(.Y, 16);
	label(L("Model"), .Medium, 14, T("--text-default"), 18);
	spacer(.Y, 4);
	label(L("Dictation, the microphone in the message box, uses it too."), .Normal, 14, T("--text-muted"), 18);
	spacer(.Y, 8);
	for * STT_MODELS {
		if voice_radio(tprint("trm_%", it.id), it.name, stt_model().id == it.id) && stt_model().id != it.id {
			free(transcript.model);
			transcript.model = copy_string(it.id);
		}
		spacer(.Y, 4);
	}
	spacer(.Y, 8);
	m := stt_model();
	if transcript.dl {
		label(tprint(L("Downloading… % of % MB"), atomic_load(*transcript.dl.done) / 1_000_000, (m.size + 500_000) / 1_000_000), .Normal, 14, T("--text-muted"), 18);
	} else if transcript.verify || transcript.check {
		label(L("Checking the model…"), .Normal, 14, T("--text-muted"), 18);
	} else if !transcript.present {
		if transcript.dl_failed label(L("The download failed."), .Normal, 14, T("--text-feedback-critical"), 18);
		if set_button(tprint(L("Download Model (% MB)##trdl"), (m.size + 500_000) / 1_000_000),.Primary, app.client != null, 32) stt_download_start();
	} else {
		label(L("Model downloaded."), .Normal, 14, T("--text-muted"), 18);
	}
	spacer(.Y, 8);
	l := label(L("Open Transcripts Folder"), .Normal, 14, T("--text-link"), 18);
	l.flags |= .Clickable;
	l.hover_cursor = .Pointer;
	if ui.signal(l).clicked {
		app.ext_actions += 1;
		if !platform.is_headless() {
			dir := app_data_dir("transcripts");
			make_directory_if_it_does_not_exist(dir, recursive = true);
			platform.open_path(dir);
		}
	}
}
