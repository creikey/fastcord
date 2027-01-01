// Recording a voice message from the composer (the official desktop client is rolling it out): the "+" menu's
// item records, the composer becomes a bar with the live waveform and time, Stop ends it for a listen, Send then
// uploads it as recording.ogg and posts it with IS_VOICE_MESSAGE. One recording at a time; the mic,
// the encoder and the file are the worker's, and the UI only polls.

VOICE_MESSAGE_NAME :: "recording.ogg"; // the official desktop client's
VOICE_MESSAGE_MAX_SECONDS :: 1199; // the official client stops at 1199.5
MIN_SAMPLES :: 24000; // and drops one under half a second
BITRATE :: 64000;
LEVELS_PER_SECOND :: 10; // Discord's waveform takes at most one point per 100 ms
WAVEFORM_POINTS :: 256;  // and 256 in all

Take_End :: enum u8 { None; Preview; Send; Discard; }

Voice_Take :: struct {
	channel: dc.Snowflake;
	mic: Mic_Source;
	limit: int;   // seconds: VOICE_MESSAGE_MAX_SECONDS, or what fits the upload limit
	thread: *Thread;
	quit: bool;   // atomic: stop recording
	discarding: bool; // the Delete dialog is open
	ending: Take_End; // what to do once the worker is done
	ready: bool;  // recorded: the fields below are the UI's
	// the worker's until it is done, except `count` and `samples`, which it publishes
	levels: [VOICE_MESSAGE_MAX_SECONDS * LEVELS_PER_SECOND]float32; // RMS
	count: s64;   // atomic: levels written
	samples: s64; // atomic
	max_bytes: s64;
	fake: bool;   // headless: three seconds of a made-up tone
	no_mic: bool;
	ogg: []u8;
	waveform: string; // base64
	player: *media.Player;
}

take: *Voice_Take;

// The official desktop client, which fastcord says it is, sends voice messages only on accounts in its rollout, and
// ours aren't checked against a capture, so one sent to Discord can mark the account. Each run asks once, before the first, for a typed phrase: a button alone is clicked unread.
RISK_PHRASE :: "i may get banned"; // the same in every language
risk: struct { accepted: bool; channel: dc.Snowflake; ed: ui.Editor; }; // channel: the open dialog's, 0 closed

// An encrypted message goes as a plain file, and a self-hosted server is no concern of Discord's.
risk_ask :: (ch: *dc.Channel) -> bool {
	if risk.accepted || on_hosted() || encrypting(ch) return false;
	risk.channel = ch.id;
	ui.editor_set_text(*risk.ed, "");
	return true;
}

voice_message_risk_modal :: () {
	if !risk.channel return;
	close, go := false, false;
	if !adm_modal_begin("vrisk", 440, L("This could get you banned")) {
		close = true;
	} else {
		spacer(.Y, 12);
		para("why", L("Discord's desktop app sends voice messages only on some accounts so far, and we haven't compared ours with a recording of its traffic. Sending one can show Discord that you use an unofficial client, and they may ban your account."), T("--text-default"));
		spacer(.Y, 16);
		para("how", tprint(L("To record anyway, type: %"), RISK_PHRASE), T("--text-strong"));
		spacer(.Y, 8);
		typed := false;
		{ r := row("inrow"); r.semantic_size = .[ui.pct(1), ui.px(40)]; ui.parent(r); defer ui.pop_parent();
			spacer(.X, 25);
			field := row("input", .Draw_Background | .Draw_Border | .Clickable);
			field.semantic_size = .[ui.fill(), ui.px(40)];
			field.style.bg = T("--input-background-default");
			field.style.border_color = T("--input-border-active");
			field.style.border = 1;
			field.style.radius = all4(8);
			field.hover_cursor = .IBeam;
			{ ui.parent(field); defer ui.pop_parent();
				spacer(.X, 12);
				res := text_field("field", *risk.ed, "", true, 16, 20, 10);
				typed = equal_nocase(trim(ui.editor_text(*risk.ed)), RISK_PHRASE);
				if res == .Submit go = typed;
				if res == .Escape close = true;
				spacer(.X, 12);
			}
			spacer(.X, 25);
		}
		spacer(.Y, 24);
		{ r := row("btns"); r.semantic_size = .[ui.pct(1), ui.px(40)]; ui.parent(r); defer ui.pop_parent();
			filler(.X);
			if adm_button("vcancel", L("Cancel"), .Secondary) close = true;
			spacer(.X, 8);
			if adm_button("vgo", L("Continue"), .Danger, typed) && typed go = true;
			spacer(.X, 25);
		}
		spacer(.Y, 24);
		adm_modal_end();
		if adm_escape() close = true;
	}
	if go {
		risk.accepted = true;
		ch := dc.channel_get(store(), risk.channel);
		if ch && !take && can_record(ch) record_start(ch);
	}
	if go || close risk.channel = 0;
}

// Needs Send Voice Messages in a Discord server; serve has no such permission.
can_record :: (ch: *dc.Channel) -> bool {
	if !can_attach(ch) return false;
	g := dc.guild_get(store(), ch.guild_id);
	return !g || !g.roles.count || on_hosted() || dc.has_permission(dc.channel_permissions(store(), ch.id), dc.PERM_SEND_VOICE_MESSAGES);
}

// A recording or dictation has the microphone itself: a call waits for it to let go.
recording_mic :: () -> bool { return (take && take.thread && atomic_load(*take.mic.holding)) || (dictation.thread && atomic_load(*dictation.mic.holding)); }

// While this is true a call hears silence from us, whatever the mute button says.
recording_voice :: () -> bool { return (take && take.thread) || dictation.thread; }

// Back to the conversation the recording is for.
voice_message_return :: () {
	ch := ifx take then dc.channel_get(store(), take.channel);
	if ch select_channel(ch.guild_id, ch.id);
}

voice_message_modal_open :: () -> bool { return risk.channel != 0 || (take && take.discarding); }

voice_message_discard_modal :: () {
	if !take || !take.discarding return;
	if !adm_modal_begin("vdiscard", 440, L("Delete Voice Message")) { take.discarding = false; return; }
	spacer(.Y, 12);
	para("why", L("Delete this recording? You can't get it back."), T("--text-default"));
	spacer(.Y, 24);
	{ r := row("btns"); r.semantic_size = .[ui.pct(1), ui.px(40)]; ui.parent(r); defer ui.pop_parent();
		filler(.X);
		if adm_button("vkeep", L("Cancel"), .Secondary) take.discarding = false;
		spacer(.X, 8);
		if adm_button("vdelete", L("Delete"), .Danger) { take.discarding = false; record_stop(.Discard); }
		spacer(.X, 25);
	}
	spacer(.Y, 24);
	adm_modal_end();
	if adm_escape() take.discarding = false;
}

record_start :: (ch: *dc.Channel) {
	if take {
		toast_show(L("Send or delete your other voice message first."), false);
		if dc.channel_get(store(), take.channel) voice_message_return();
		else discard_ask(); // its conversation is gone, or on another account
		return;
	}
	if risk_ask(ch) return;
	ensure_audio();
	take = New(Voice_Take);
	take.channel = ch.id;
	take.max_bytes = channel_upload_limit(ch.id) - 64 * 1024; // Ogg's framing, and encryption's, on top of the packets
	take.limit = clamp(take.max_bytes / (BITRATE / 8) * 97 / 100, 1, VOICE_MESSAGE_MAX_SECONDS); // 3% for frames over the average
	dictation_stop();
	mic_open(*take.mic);
	take.fake = platform.is_headless();
	take.thread = dc.spawn(take, record_work);
}

// In a call, connecting to one, or still leaving one (voice_frame drops it next).
call_has_mic :: () -> bool { return app.voice_channel != 0 || voice_conn() != null; }

// Asks before deleting; a recording in progress stops first.
discard_ask :: () {
	take.discarding = true;
	if !take.ready record_stop(.Preview);
}

record_stop :: (ending: Take_End) {
	take.ending = ending;
	atomic_store(*take.quit, true);
}

// Per frame, before the call and the settings page take the microphone.
voice_message_frame :: () {
	if !take return;
	if take.thread {
		// It goes on in other channels, in the settings, and across joining and leaving calls.
		atomic_store(*take.mic.in_call, call_has_mic());
		if !thread_is_done(take.thread, ifx take.fake && take.ending then cast(s32) -1 else 0) { app.ui.animating = true; return; }
		thread_deinit(take.thread);
		free(take.thread);
		take.thread = null;
		if take.no_mic toast_show(L("Couldn't record from your microphone."), false);
		if !take.ogg { take_free(); return; }
		take.ready = true;
		if !take.ending && !take.no_mic toast_show(L("That's the longest a voice message can be. It's ready to send."), true);
	}
	if take.ending == {
	case .Discard; take_free(); return;
	case .Send;    if take_send() return;
	}
	take.ending = .None;
	if take.player && media.player_is_playing(take.player) app.ui.animating = true;
}

// The composer's bar for ch's recording; false when it has none and the text area shows.
voice_message_bar :: (ch: *dc.Channel, focused: bool) -> bool {
	if !take || take.channel != ch.id return false;
	if focused for * e: app.ui.events {
		if e.consumed || e.kind != .Key_Down || e.mods != 0 continue;
		// Neither sends nor deletes a recording in progress: they stop it, for a listen first.
		if e.key == .Enter { e.consumed = true; record_stop(ifx take.ready then .Send else .Preview); }
		if e.key == .Escape { e.consumed = true; if take.ready discard_ask(); else record_stop(.Preview); }
	}
	bar := row("vbar");
	bar.semantic_size = .[ui.fill(), ui.px(COMPOSER_H)];
	ui.parent(bar); defer ui.pop_parent();
	spacer(.X, 8);
	if bar_icon("vtrash", "trash", L("Delete"), T("--text-feedback-critical")) discard_ask();
	spacer(.X, 4);
	seconds := cast(float64) atomic_load(*take.samples) / 48000;
	in_call := !take.ready && call_has_mic();
	bars := clamp(cast(int) (bar.rect.x1 - bar.rect.x0 - ifx in_call then 420 else 260) / 5, 12, 48); // what the rest leaves
	if take.ready {
		playing := take.player && media.player_is_playing(take.player);
		if bar_icon("vplay", ifx playing then "pause" else "play", ifx playing then L("Pause") else L("Play"), T("--interactive-icon-default")) {
			if take.player media.player_toggle(take.player);
			else take.player = media.player_open(media.source_from_memory(take.ogg), autoplay = true);
		}
		spacer(.X, 8);
		pos := ifx take.player then media.player_position(take.player) else 0.0;
		wave := base64_decode(take.waveform,, temp);
		ip := Inline_Player.{player = take.player};
		voice_waveform(wave, cast(float32) (pos / max(seconds, 0.001)), *ip, seconds, bars);
		spacer(.X, 12);
		label(tprint("%##vtime", fmt_clock(ifx pos > 0 then max(seconds - pos, 0) else seconds)), .Mono, 14, T("--text-muted"), 18);
	} else {
		if bar_icon("vstop", "stop", L("Stop"), T("--interactive-icon-default")) record_stop(.Preview);
		spacer(.X, 8);
		wave := NewArray(bars, u8,, temp); // the last few seconds, newest at the right
		n := atomic_load(*take.count);
		for * wave {
			i := n - bars + it_index;
			if i >= 0 it.* = cast(u8) (clamp((20 / log(10.0) * log(max(take.levels[i], 0.00001)) + 55) / 45, 0, 1) * 255);
		}
		voice_waveform(cast(string) wave, 1, null, 0, bars);
		spacer(.X, 12);
		left := take.limit - seconds;
		label(tprint("%##vtime", ifx left < 60 then tprint(L("% left"), fmt_clock(max(left, 0))) else fmt_clock(seconds)), .Mono, 14, T("--text-feedback-critical"), 18);
		if in_call {
			spacer(.X, 12);
			label(L("The call can't hear you"), .Normal, 14, T("--text-muted"), 18);
		}
	}
	filler(.X);
	if take.ready && adm_button("vsend", L("Send"), .Primary) record_stop(.Send);
	spacer(.X, 10);
	return true;
}

// The user's microphone, processed as a call's is: the call's copy of it while one has it, else our own.
Mic_Source :: struct {
	in_call: bool; // atomic: a call has the microphone, and hands its sound over (audio.tap_read)
	holding: bool; // atomic: we have the microphone itself
	tapping: bool; // the rest is the reading thread's
	waited: int;   // ms without a first sound from the call, which may still be connecting; -1 once it came
	gain: float32;
	denoise, agc: bool;
	proc: voice.Mic_Processing;
	limiter: audio.Limiter;
}

mic_reader: *Mic_Source; // atomic: one at a time

mic_open :: (m: *Mic_Source) {
	ensure_audio();
	m.* = .{in_call = call_has_mic(), gain = vs.input_volume / 100, denoise = vs.noise, agc = vs.agc};
}

// mic_read: the next 20 ms; .None after a short sleep when there is none yet.
mic_read :: (m: *Mic_Source, pcm: []float32) -> enum { None; Frame; Failed; } {
	if atomic_load(*mic_reader) != m && !compare_and_swap(*mic_reader, null, m) { sleep_milliseconds(5); return .None; }
	if atomic_load(*m.in_call) {
		if m.holding { audio.capture_stop(); atomic_store(*m.holding, false); } // voice_frame waits for this to connect
		if !m.tapping { audio.tap_start(); m.tapping = true; }
		if audio.tap_available() < pcm.count {
			if m.waited >= 10_000 return .Failed;
			sleep_milliseconds(5);
			if m.waited >= 0 m.waited += 5;
			return .None;
		}
		m.waited = -1;
		audio.tap_read(pcm);
		return .Frame;
	}
	if m.tapping { audio.tap_stop(); m.tapping = false; }
	if !m.holding {
		if teardown_busy() { sleep_milliseconds(5); return .None; } // a call just left still has the microphone
		// Claim it, then look again: a call that starts now sees the claim, or we see the call.
		atomic_store(*m.holding, true);
		if atomic_load(*m.in_call) { atomic_store(*m.holding, false); return .None; }
		if !audio.capture_start(false) { atomic_store(*m.holding, false); return .Failed; }
	}
	if audio.capture_available() < pcm.count { sleep_milliseconds(5); return .None; }
	m.waited = -1;
	audio.capture_read(pcm);
	voice.mic_process(*m.proc, pcm, false, m.denoise, m.agc);
	for * pcm it.* *= m.gain;
	audio.limit(*m.limiter, pcm, 1);
	return .Frame;
}

// On the reading thread, at its end.
mic_close :: (m: *Mic_Source) {
	if m.holding audio.capture_stop();
	if m.tapping audio.tap_stop();
	m.tapping = false;
	atomic_store(*m.holding, false);
	voice.mic_processing_free(*m.proc);
	compare_and_swap(*mic_reader, m, null);
}

// A dialog's wrapped paragraph.
para :: (id: string, text: string, color: ui.Color) {
	r := row(id);
	r.semantic_size = .[ui.pct(1), ui.children()];
	ui.parent(r); defer ui.pop_parent();
	spacer(.X, 25);
	b := ui.box("text", .Draw_Text | .Wrap_Text);
	b.semantic_size = .[ui.fill(), ui.text_size()];
	b.text = text;
	b.style.font = F(.Normal);
	b.style.font_size = 16;
	b.style.line_height = 20;
	b.style.text_color = color;
	spacer(.X, 25);
}

bar_icon :: (id: string, name: string, tip: string, color: ui.Color) -> bool {
	b := ui.box(id, .Clickable);
	b.semantic_size = .[ui.px(40), ui.px(COMPOSER_H)];
	b.layout_axis = .Y;
	b.cross_align = .Center;
	sig := ui.signal(b);
	ui.parent(b); defer ui.pop_parent();
	if sig.hovering tooltip_below(tip, b.rect, above = true);
	spacer(.Y, (COMPOSER_H - 24) / 2);
	icon("i", name, 24, ifx sig.hovering then T("--interactive-icon-hover") else color);
	return sig.clicked;
}

#scope_file

// take_send posts the recording; false when it can't go yet, which keeps it.
take_send :: () -> bool {
	ch := dc.channel_get(store(), take.channel);
	if !ch || !net_action() || !can_record(ch) || slowmode_left_ms(ch) > 0 return false;
	if encrypting(ch) {
		// An encrypted message has no field for a waveform yet: it goes as an audio file, from the composer's cards.
		if !stage_data(ch.id, VOICE_MESSAGE_NAME, "audio/ogg", take.ogg) return false;
		take.ogg = .[]; // the card's worker owns it now
		take_free();
		return true;
	}
	if risk_ask(ch) return false; // recorded while the conversation was encrypted
	if take.samples < MIN_SAMPLES { take_free(); return true; }
	file := dc.Draft_Attachment.{
		handle = dc.upload_draft(app.client, ch.id, VOICE_MESSAGE_NAME, "audio/ogg", take.ogg, origin = ""),
		filename = VOICE_MESSAGE_NAME, waveform = take.waveform, duration_secs = cast(float64) take.samples / 48000
	};
	opts := reply_options(ch);
	opts.attachments = .[file];
	opts.location = "voice_message";
	jump_to_present(ch.id);
	nonce := dc.send_message(app.client, ch.id, "", opts);
	if slowmode_secs(ch) table_set(*slow_until, ch.id, wall_ms() + slowmode_secs(ch) * 1000);
	attachment_sent(ch.id, nonce, file, take.ogg.count);
	take_free();
	return true;
}

take_free :: () {
	if take.player media.player_destroy(take.player);
	free(take.ogg.data);
	free(take.waveform);
	free(take);
	take = null;
}

record_work :: (t: *Voice_Take) {
	FRAME :: voice.SAMPLES_PER_FRAME;
	defer { reset_temporary_storage(); platform.request_frame(); }
	defer mic_close(*t.mic);
	enc, err := opus.encoder_create(48000, 1, .VOIP);
	if err != .None { t.no_mic = true; return; }
	defer opus.encoder_destroy(enc);
	opus.encoder_set_bitrate(enc, BITRATE);
	packets: [..]u8;
	sizes: [..]u16;
	defer { array_free(packets); array_free(sizes); }
	encode :: () #expand {
		out: [voice.MAX_OPUS_PACKET]u8;
		n, e := opus.encode(enc, pcm, out);
		if e == .None { array_add(*packets, ..array_view(out, 0, n)); array_add(*sizes, xx n); }
	}

	pcm: [FRAME]float32;
	total := 0;
	power: float32;
	while total < t.limit * 48000 && packets.count < t.max_bytes {
		if t.fake {
			if total == 3 * 48000 { while !atomic_load(*t.quit) sleep_milliseconds(1); break; }
			loud := 0.3 * sin(cast(float32) total / 48000 * PI / 3);
			for * pcm it.* = loud * sin(cast(float32) (total + it_index) * 440 * TAU / 48000);
		} else {
			got := mic_read(*t.mic, pcm);
			if got == .None { if atomic_load(*t.quit) break; continue; }
			if got == .Failed { t.no_mic = true; break; }
		}
		encode();
		for pcm power += it * it;
		total += FRAME;
		if total % (48000 / LEVELS_PER_SECOND) == 0 {
			i := t.count;
			t.levels[i] = sqrt(power / (48000 / LEVELS_PER_SECOND));
			power = 0;
			atomic_store(*t.count, i + 1);
		}
		atomic_store(*t.samples, total);
	}
	if !total || sizes.count * FRAME != total return;
	for * pcm it.* = 0;
	encode(); // the encoder's delay: its last OPUS_PRE_SKIP samples come out with one more frame
	if sizes.count * FRAME == total return;
	t.ogg = media.ogg_opus_write(packets, sizes, total, xx,trunc random_get());
	t.waveform = waveform_base64(array_view(t.levels, 0, t.count));
}

// waveform_base64: as the official client's: each level as a byte, -100 dB to 0 dB, and each point the mean of those
// it covers.
waveform_base64 :: (levels: []float32) -> string {
	n := clamp(levels.count, 1, WAVEFORM_POINTS);
	points: [WAVEFORM_POINTS]u8;
	start := 0;
	if levels.count for i: 0..n - 1 {
		end := ((i + 1) * levels.count * 2 + n) / (2 * n); // rounded
		sum := 0;
		for start..end - 1 {
			db := clamp(20 / log(10.0) * log(max(levels[it], 0.00001)), -100, 0);
			sum += cast(int) ((db + 100) * 2.55 + 0.5);
		}
		points[i] = cast(u8) ((sum * 2 + end - start) / (2 * (end - start)));
		start = end;
	}
	return base64_encode(cast(string) array_view(points, 0, n));
}

opus :: #import "opus";
