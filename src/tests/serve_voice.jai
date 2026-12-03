// Voice on a self-hosted server: jai build.jai - run src/tests/serve_voice.jai, then build/serve_voice. Two
// members on the real client join a voice channel over loopback and hear each other through serve's
// forwarding. Writes only under build/serve_voice_test.
#import "Basic";
#import "File";
#import "File_Utilities";
#import "Math";
#import "String";
#import "Atomics";
#import "Hash_Table";
discord :: #import "discord";
etf :: #import "etf";
http :: #import "http";
keys :: #import "keys";
netio :: #import "netio";
serve :: #import "serve";
tls :: #import "tls";
voice :: #import "voice";
#if OS == .WINDOWS msvcprt :: #library,system,no_dll,link_always "msvcprt";

DIR :: "build/serve_voice_test";

Member :: struct {
	cl: *discord.Client;
	conn: *voice.Conn;
	heard: s64;  // Atomic: 20 ms frames with sound from the other member.
	frames: s64; // Atomic: whole camera frames from the other member, as sent.
	phase: float64;
}

main :: () {
	failed := 0;
	check :: (ok: bool, what: string) #expand {
		if !ok { print("FAIL: %\n", what); `failed += 1; }
	}
	delete_directory(DIR);
	make_directory_if_it_does_not_exist(DIR, recursive = true);
	s, ok := serve.open(tprint("%/server.db", DIR));
	check(ok && serve.listen(s, 0), "open and listen");
	if failed exit(1);
	port := s.listener.port;
	hosted := discord.Hosted.{host = "127.0.0.1", port = port, pin = s.pin, server_id = serve.id_hex(s,, context.default_allocator)};

	login :: (code: string, name: string) -> string #expand {
		inv, _ := serve.parse_invite(serve.invite_url(`s, "127.0.0.1", `port, code));
		token := serve.member_login(inv, keys.generate(name), name);
		return token;
	}
	owner_token := login(serve.owner_invite(s), "Owner");
	member_token := login(serve.first_invite(s), "Member");
	check(owner_token != "" && member_token != "", "both join");

	// The owner makes a voice channel, named as typed.
	session := tls.connect(netio.tcp_stream(netio.dial_tcp("127.0.0.1", port)), .{alpn = .[serve.ALPN], server_name = hosted.server_id, pin = hosted.pin});
	h: http.H1_Conn;
	http.h1_init(*h, tls.stream(session));
	body := "{\"name\": \"Hang Out\", \"type\": 2}";
	req := http.Request.{method = "POST", path = tprint("/api/v9/guilds/%/channels", s.guild), authority = hosted.server_id, body = cast([]u8) body,
		headers = .[.{"authorization", owner_token}, .{"Content-Type", "application/json"}, .{"Content-Length", tprint("%", body.count)}]};
	resp := http.h1_round_trip(*h, req);
	made := etf.from_json(cast(string) resp.body);
	id_v, _ := etf.map_get(made.map, "id");
	name_v, _ := etf.map_get(made.map, "name");
	check(resp.status == 201 && name_v.s == "Hang Out", tprint("create a voice channel: % %", resp.status, cast(string) resp.body));
	channel := cast(discord.Snowflake) string_to_int(id_v.s, T = u64);
	guild := cast(discord.Snowflake) s.guild;

	a, b: Member;
	members := (*Member).[*a, *b];
	for members {
		it.cl = discord.client_create(.{token = ifx it == *a then owner_token else member_token, hosted = hosted});
		discord.client_start(it.cl);
	}
	pump :: () #expand {
		for `members discord.client_poll(it.cl);
		sleep_milliseconds(10);
	}
	for 1..1000 { if a.cl.store.ready && b.cl.store.ready break; pump(); }
	check(a.cl.store.ready && b.cl.store.ready, "both READY");
	for members discord.voice_join(it.cl, guild, channel);
	in_channel :: (m: *Member, user: discord.Snowflake) -> bool #expand {
		vs := table_find_pointer(*m.cl.store.voice_states, user);
		return vs && vs.channel_id == `channel;
	}
	for 1..500 { if in_channel(*a, b.cl.store.me) && in_channel(*b, a.cl.store.me) break; pump(); }
	check(in_channel(*a, b.cl.store.me) && in_channel(*b, a.cl.store.me), "each sees the other's voice state");

	// Each connects its voice with a tone for a microphone, as the app does once VOICE_SERVER_UPDATE is in.
	connect :: (m: *Member) #expand {
		info, _, got := discord.voice_server_info(m.cl);
		for 1..500 { if got break; pump(); info, _, got = discord.voice_server_info(m.cl); }
		`check(got, "VOICE_SERVER_UPDATE");
		if !got return;
		m.conn = voice.voice_connect(.{endpoint = info.endpoint, token = info.token, guild_or_channel_id = xx info.guild_or_channel_id,
			user_id = xx info.user_id, session_id = info.session_id, channel_id = xx info.channel_id}, .{
			no_audio_devices = true,
			hosted = .{host = `hosted.host, port = `hosted.port, server_id = `hosted.server_id, pin = `hosted.pin},
			callback_data = m,
			capture = (data: *void, out: []float32) -> int {
				m := cast(*Member) data;
				for * out { it.* = cast(float32) (0.2 * sin(m.phase)); m.phase += 2 * PI * 440 / 48000; }
				return out.count;
			},
			playback = (data: *void, user_id: u64, pcm: []float32) {
				energy: float32;
				for pcm energy += it * it;
				if energy > 1 atomic_add(*(cast(*Member) data).heard, 1);
			},
			video = (data: *void, user_id: u64, codec: voice.Video_Codec, au: []u8, keyframe: bool, rotation: int) {
				if codec == .H264 && keyframe && au.count > 4000 atomic_add(*(cast(*Member) data).frames, 1);
			}});
	}
	for members connect(it);
	if failed { serve.stop(s); exit(1); }
	for 1..1000 { if atomic_load(*a.heard) > 25 && atomic_load(*b.heard) > 25 break; pump(); }
	for members {
		st, code := voice.state(it.conn);
		check(st == .Connected, tprint("voice connected: % %", st, code));
	}
	check(atomic_load(*a.heard) > 25 && atomic_load(*b.heard) > 25, tprint("each hears the other: % %", a.heard, b.heard));
	speaking := voice.speaking_users(a.conn,, temp);
	check(array_find(speaking, xx b.cl.store.me), tprint("the owner sees the member speaking: %", speaking));
	stats := voice.get_stats(a.conn);
	check(stats.transport_failures == 0 && stats.e2ee_failures == 0 && stats.remote_users == 1, tprint("clean media: % failures, % E2EE failures, % users", stats.transport_failures, stats.e2ee_failures, stats.remote_users));
	// DAVE: serve delivered the MLS messages, so both are in one group and the audio was end-to-end encrypted.
	for members {
		e := voice.e2ee_status(it.conn,, temp);
		check(e.active && e.protocol_version == 1 && e.members == 2, tprint("end-to-end encrypted: % v% % members", e.active, e.protocol_version, e.members));
	}
	check(voice.privacy_code(a.conn,, temp) == voice.privacy_code(b.conn,, temp), "both show the same privacy code");

	// Camera: the owner turns it on; the member learns of it from op 12 and gets every frame, in H.264.
	check(voice.video_codec(a.conn) == .H264, tprint("the call's video codec: %", voice.video_codec(a.conn)));
	voice.set_video(a.conn, true);
	frame: [..]u8;
	for nal: ([2]u8).[.[0x67, 0x42], .[0x68, 0xCE], .[0x65, 0x88]] {
		array_add(*frame, 0, 0, 0, 1, nal[0], nal[1]);
		for 1..ifx nal[0] == 0x65 then 4000 else 8 array_add(*frame, cast(u8) (it * 7 + 3));
	}
	ts: u32;
	for 1..500 {
		if atomic_load(*b.frames) >= 5 break;
		voice.send_video(a.conn, .H264, frame, ts);
		ts += 3000;
		pump();
	}
	shown := voice.video_user_ids(b.conn,, temp);
	check(shown.count == 1 && shown[0] == xx a.cl.store.me, tprint("op 12 announces the owner's camera: %", shown));
	check(atomic_load(*b.frames) >= 5, tprint("the member gets the owner's camera frames: %", b.frames));
	voice.set_video(a.conn, false);
	for 1..300 { if !voice.video_user_ids(b.conn,, temp).count break; pump(); }
	check(!voice.video_user_ids(b.conn,, temp).count, "turning the camera off reaches the member");

	// Go Live: the owner streams on a second connection, which the app opens once STREAM_SERVER_UPDATE is in;
	// the member watches it on one of theirs. Frames reach the watcher, not the call, and the stream's sound
	// (soundshare) is stereo: a tone on the left only stays on the left.
	key := discord.stream_key(guild, channel, a.cl.store.me);
	Stream_End :: struct { frames: s64; phase: float64; left_only: s64; }
	stream_conn :: (m: *Member, end: *Stream_End) -> *voice.Conn #expand {
		info, _, got := discord.stream_server_info(m.cl, `key);
		for 1..500 { if got break; pump(); info, _, got = discord.stream_server_info(m.cl, `key); }
		`check(got, "STREAM_CREATE and STREAM_SERVER_UPDATE");
		if !got return null;
		return voice.voice_connect(.{endpoint = info.endpoint, token = info.token, guild_or_channel_id = xx info.guild_or_channel_id,
			user_id = xx info.user_id, session_id = info.session_id, channel_id = xx info.channel_id, stream = true}, .{
			no_audio_devices = true, callback_data = end,
			hosted = .{host = `hosted.host, port = `hosted.port, server_id = `hosted.server_id, pin = `hosted.pin},
			capture = ifx m == *`a then (data: *void, out: []float32) -> int {
				e := cast(*Stream_End) data;
				for i: 0..out.count / 2 - 1 { out[2 * i] = cast(float32) (0.2 * sin(e.phase)); out[2 * i + 1] = 0; e.phase += 2 * PI * 440 / 48000; }
				return out.count;
			},
			capture_stereo = m == *`a,
			playback = (data: *void, user_id: u64, pcm: []float32) {
				l, r: float32;
				for i: 0..pcm.count / 2 - 1 { l += pcm[2 * i] * pcm[2 * i]; r += pcm[2 * i + 1] * pcm[2 * i + 1]; }
				if l > 1 && r < l / 100 atomic_add(*(cast(*Stream_End) data).left_only, 1);
			},
			video = (data: *void, user_id: u64, codec: voice.Video_Codec, au: []u8, keyframe: bool, rotation: int) { if keyframe atomic_add(*(cast(*Stream_End) data).frames, 1); }});
	}
	discord.stream_create(a.cl, guild, channel);
	sent, watched: Stream_End;
	own := stream_conn(*a, *sent);
	streaming :: () -> bool #expand { vs := table_find_pointer(*`b.cl.store.voice_states, `a.cl.store.me); return vs && vs.self_stream; }
	for 1..300 { if streaming() break; pump(); }
	check(streaming(), "the member sees the owner is live");
	discord.stream_watch(b.cl, key);
	watch := stream_conn(*b, *watched);
	if own && watch {
		for 1..500 { if voice.state(own) == .Connected && voice.state(watch) == .Connected break; pump(); }
		voice.set_video(own, true);
		camera := atomic_load(*b.frames);
		for 1..500 {
			if atomic_load(*watched.frames) >= 5 && atomic_load(*watched.left_only) > 25 break;
			voice.send_video(own, .H264, frame, ts);
			ts += 3000;
			pump();
		}
		check(atomic_load(*watched.frames) >= 5 && atomic_load(*b.frames) == camera, tprint("the watcher gets the stream, apart from the call: % %", watched.frames, b.frames - camera));
		check(atomic_load(*watched.left_only) > 25, tprint("the stream's sound arrives in stereo: % left-only frames", watched.left_only));
		// The watcher stops: their stream connection is closed, and the stream goes on.
		discord.stream_delete(b.cl, key);
		for 1..500 { if voice.state(watch) == .Disconnected || voice.state(watch) == .Resuming break; pump(); }
		check(voice.state(watch) != .Connected && streaming(), "a watcher stops watching");
		voice.voice_disconnect(watch);
		discord.stream_delete(a.cl, key);
		for 1..300 { if !streaming() break; pump(); }
		check(!streaming(), "the owner ends the stream");
		voice.voice_disconnect(own);
	}

	// The member leaves: their voice state goes, and the owner's connection drops them.
	voice.voice_disconnect(b.conn);
	discord.voice_leave(b.cl);
	for 1..500 { if !in_channel(*a, b.cl.store.me) && voice.get_stats(a.conn).remote_users == 0 break; pump(); }
	check(!in_channel(*a, b.cl.store.me) && voice.get_stats(a.conn).remote_users == 0, "a leave reaches the others");
	for 1..500 { if voice.e2ee_status(a.conn,, temp).members == 1 break; pump(); }
	check(voice.e2ee_status(a.conn,, temp).members == 1, "the member's leaf leaves the group");

	// The member comes back: a new connection, added to the group again, heard again.
	discord.voice_join(b.cl, guild, channel);
	connect(*b);
	before := atomic_load(*a.heard);
	for 1..1000 { if atomic_load(*a.heard) > before + 25 && voice.e2ee_status(b.conn,, temp).members == 2 break; pump(); }
	check(atomic_load(*a.heard) > before + 25, "the member is heard again after rejoining");
	check(voice.e2ee_status(a.conn,, temp).members == 2 && voice.e2ee_status(b.conn,, temp).active, "and is back in the group");

	// The owner moderates: Server Mute stops the member's audio at serve, and shows in their voice state.
	rest :: (method: string, path: string, body := "") -> int, etf.Value #expand {
		`req.method, `req.path, `req.body = method, path, cast([]u8) body;
		`req.headers = .[.{"authorization", `owner_token}, .{"Content-Type", "application/json"}, .{"Content-Length", tprint("%", body.count)}];
		r := http.h1_round_trip(*`h, `req);
		v, _ := etf.from_json(cast(string) r.body,, temp);
		return r.status, v;
	}
	member := tprint("/api/v9/guilds/%/members/%", s.guild, b.cl.store.me);
	server_muted :: () -> bool #expand { vs := table_find_pointer(*`a.cl.store.voice_states, `b.cl.store.me); return vs && vs.mute; }
	status := rest("PATCH", member, "{\"mute\": true}");
	for 1..300 { if server_muted() break; pump(); }
	check(status == 204 && server_muted(), tprint("server mute: %", status));
	for 1..50 pump(); // what was in flight
	before = atomic_load(*a.heard);
	for 1..100 pump();
	check(atomic_load(*a.heard) == before, tprint("a server-muted member isn't heard: %", a.heard - before));
	status = rest("PATCH", member, "{\"mute\": false}");
	for 1..1000 { if atomic_load(*a.heard) > before + 25 break; pump(); }
	check(status == 204 && !server_muted() && atomic_load(*a.heard) > before + 25, "and heard again once unmuted");
	// Move To another voice channel: the member's voice state follows with a new VOICE_SERVER_UPDATE. Disconnect ends it.
	body = "{\"name\": \"Two\", \"type\": 2}";
	status, made = rest("POST", tprint("/api/v9/guilds/%/channels", s.guild), body);
	id_v, _ = etf.map_get(made.map, "id");
	two := cast(discord.Snowflake) string_to_int(id_v.s, T = u64);
	_, version := discord.voice_server_info(b.cl);
	status = rest("PATCH", member, tprint("{\"channel_id\": \"%\"}", two));
	moved :: () -> bool #expand { vs := table_find_pointer(*`b.cl.store.voice_states, `b.cl.store.me); return vs && vs.channel_id == `two; }
	for 1..300 { _, v := discord.voice_server_info(b.cl); if moved() && v != version break; pump(); }
	_, now_version := discord.voice_server_info(b.cl);
	check(status == 204 && moved() && now_version != version, tprint("move to another channel: %", status));
	status = rest("PATCH", member, "{\"channel_id\": null}");
	for 1..300 { if !table_find_pointer(*a.cl.store.voice_states, b.cl.store.me) break; pump(); }
	check(status == 204 && !table_find_pointer(*a.cl.store.voice_states, b.cl.store.me), tprint("disconnect: %", status));
	voice.voice_disconnect(b.conn);

	// A stage: the member joins the audience, raises a hand, can't make themselves a speaker, and accepts the
	// owner's invitation to speak.
	body = "{\"name\": \"Town Hall\", \"type\": 13}";
	status, made = rest("POST", tprint("/api/v9/guilds/%/channels", s.guild), body);
	id_v, _ = etf.map_get(made.map, "id");
	stage := cast(discord.Snowflake) string_to_int(id_v.s, T = u64);
	check(status == 201, tprint("create a stage: %", status));
	discord.voice_join(b.cl, guild, stage);
	stage_state :: () -> *discord.Voice_State #expand {
		vs := table_find_pointer(*`a.cl.store.voice_states, `b.cl.store.me);
		return ifx vs && vs.channel_id == `stage then vs else null;
	}
	for 1..300 { if stage_state() break; pump(); }
	check(stage_state() && stage_state().suppress && !stage_state().requested_to_speak, "the member joins the audience");
	discord.stage_request_to_speak(b.cl, guild, stage, true);
	for 1..300 { if stage_state() && stage_state().requested_to_speak break; pump(); }
	check(stage_state() && stage_state().requested_to_speak, "a raised hand reaches the owner");
	discord.stage_set_suppress(b.cl, guild, stage, b.cl.store.me, false);
	for 1..50 pump();
	check(stage_state() && stage_state().suppress, "the member can't make themselves a speaker");
	discord.stage_set_suppress(a.cl, guild, stage, b.cl.store.me, false);
	for 1..50 pump();
	check(stage_state() && stage_state().suppress && stage_state().requested_to_speak, "the owner's Invite to Speak is an invitation");
	discord.stage_set_suppress(b.cl, guild, stage, b.cl.store.me, false);
	for 1..300 { if stage_state() && !stage_state().suppress break; pump(); }
	check(stage_state() && !stage_state().suppress && !stage_state().requested_to_speak, "accepting makes them a speaker");
	discord.voice_leave(b.cl);

	// Events in the voice channel: started by hand, they end once everyone has left.
	event_status :: (id: string) -> int #expand {
		status, v := rest("GET", tprint("/api/v9/guilds/%/scheduled-events/%", `s.guild, id));
		if status != 200 return -status;
		f, _ := etf.map_get(v.map, "status");
		return f.i;
	}
	events := tprint("/api/v9/guilds/%/scheduled-events", s.guild);
	new_event := tprint("{\"name\": \"Hang\", \"privacy_level\": 2, \"scheduled_start_time\": \"2030-01-01T00:00:00.000Z\", \"entity_type\": 2, \"channel_id\": \"%\"}", channel);
	made_event: etf.Value;
	status, made_event = rest("POST", events, new_event);
	id_e, _ := etf.map_get(made_event.map, "id");
	kind_e, _ := etf.map_get(made_event.map, "entity_type");
	check(status == 200 && kind_e.i == 2, tprint("create an event in the voice channel: %", status));
	status = rest("PATCH", tprint("%/%", events, id_e.s), "{\"status\": 2}");
	check(status == 200 && event_status(id_e.s) == 2, "start it");
	discord.voice_leave(a.cl);
	for 1..300 { if event_status(id_e.s) == 3 break; pump(); }
	check(event_status(id_e.s) == 3, "the event ends once the channel is empty");

	// The owner's other device. Starting it sends READY's op 4 with no channel, which is that device's own
	// state: the call on this one goes on.
	discord.voice_join(a.cl, guild, channel);
	for 1..500 { if in_channel(*b, a.cl.store.me) break; pump(); }
	a2 := discord.client_create(.{token = owner_token, hosted = hosted});
	discord.client_start(a2);
	pump2 :: () #expand { discord.client_poll(`a2); `pump(); }
	for 1..1000 { if a2.store.ready break; pump2(); }
	for 1..50 pump2();
	check(a2.store.ready && in_channel(*b, a.cl.store.me), "another device starting doesn't end the call");
	// It takes the call, so the first device's ends, with nothing left there for a READY to ask for again...
	discord.voice_join(a2, guild, channel);
	for 1..500 { if a.cl.voice_taken break; pump2(); }
	check(a.cl.voice_taken && !a.cl.voice_self.channel_id && in_channel(*b, a.cl.store.me), "the other device takes the call");
	// ...and hangs up. Hours later the first device reconnects (no resume here: READY, and its op 4), and the
	// account isn't back in the call with nobody on it.
	discord.voice_leave(a2);
	for 1..500 { if !in_channel(*b, a.cl.store.me) break; pump2(); }
	check(!in_channel(*b, a.cl.store.me), "it hangs up");
	readies := a.cl.store.readies;
	discord.gateway_schedule_teardown(a.cl.gw, a.cl.gw.gen, 0);
	for 1..2000 { if a.cl.store.readies != readies break; pump2(); }
	for 1..50 pump2();
	check(a.cl.store.readies != readies && !in_channel(*b, a.cl.store.me), "reconnecting doesn't rejoin a call another device took");
	discord.client_destroy(a2);

	// Deleting the channel ends the owner's call, and takes its events with it.
	discord.voice_join(a.cl, guild, channel);
	for 1..500 { if in_channel(*a, a.cl.store.me) break; pump(); }
	status, made_event = rest("POST", events, new_event);
	id_e, _ = etf.map_get(made_event.map, "id");
	status = rest("DELETE", tprint("/api/v9/channels/%", channel));
	for 1..500 { if !in_channel(*a, a.cl.store.me) break; pump(); }
	check(status == 200 && !in_channel(*a, a.cl.store.me), tprint("deleting the channel ends its calls: %", status));
	check(event_status(id_e.s) == -404, "and deletes its events");

	voice.voice_disconnect(a.conn);
	for members discord.client_destroy(it.cl);
	http.h1_destroy(*h, true);
	serve.stop(s);
	if failed { print("% failed\n", failed); exit(1); }
	print("serve voice: ok\n");
}
