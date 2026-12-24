// Dictation (fastcord-only): the composer's microphone button turns speech into text at the caret, on this
// computer (src/stt, with the model of Settings > Voice & Video). The words show as they are said, muted while
// they may still change. Typing goes on as usual meanwhile. Enter finishes the last words and sends; Escape,
// the button, another channel or a long silence stop and leave the text. In a call, the call hears silence.

DICTATION_SILENCE_S :: 30.0;
TAIL_MS :: 240; // still heard after a stop: people press it on their last syllable

Dictation :: struct {
	channel: dc.Snowflake; // whose composer it writes in; 0 = off
	thread: *Thread;       // listening
	mic: Mic_Source;
	quit: bool;            // atomic
	no_mic: bool;
	level: float32;        // atomic: the last frame's, in dB
	heard_at: float64;     // the last sound loud enough to be speech
	since: s64;            // utterances before this one are another dictation's
	live: ui.Live_Range;   // the utterance being written, and its id
	live_id: s64;
	mine: s64;             // the last utterance the user edited: its later words are dropped
	send: bool;            // Enter was pressed: send once the last words are in
	send_now: dc.Snowflake; // for this frame's composer in that channel
	asking: dc.Snowflake;  // the model dialog is open, for this channel
}

dictation: Dictation;

dictating :: (channel: dc.Snowflake) -> bool { return dictation.thread && dictation.channel == channel && !atomic_load(*dictation.quit); }

dictation_start :: (ch: *dc.Channel) {
	if take && take.thread { toast_show(L("Send or delete your other voice message first."), false); return; }
	if dictation.thread return; // the last one is still letting go of the microphone
	if !transcript.present && !platform.is_headless() { dictation.asking = ch.id; return; }
	fresh := dictation.channel != ch.id; // else the last words of the one before are still coming
	if fresh dictation_reset();
	dictation.channel = ch.id;
	dictation.send = false;
	dictation.heard_at = app.ui.time;
	m := stt_model();
	stt.configure(stt_model_path(m), m.kind, m.english_only, transcript.everyone, wake = platform.request_frame);
	first := stt.dictate_start();
	if fresh dictation.since = first;
	mic_open(*dictation.mic);
	atomic_store(*dictation.quit, false);
	dictation.thread = dc.spawn(*dictation, dictation_listen);
}

// Stops listening; the last words still land.
dictation_stop :: () { if dictation.thread atomic_store(*dictation.quit, true); }

// Per frame, before the UI: takes new words into the composer.
dictation_frame :: () {
	d := *dictation;
	d.send_now = 0;
	if d.asking && transcript.present && !platform.is_headless() {
		ch := dc.channel_get(store(), d.asking);
		d.asking = 0;
		if ch && ch.id == app.view.channel dictation_start(ch);
	}
	if !d.channel return;
	request_wake(platform.time_now() + 0.05); // the button's level, and the end of the last words
	if d.channel != app.view.channel { dictation_stop(); d.send = false; }
	ed := *chat_state(d.channel).editor;
	if d.live.seen || d.send {
		change := ui.live_follow(*d.live, ed);
		if change != .None {
			// What is said next goes to the new caret, and an unsent text the user changed waits for another Enter.
			if change == .Broken d.mine = d.live_id;
			if d.thread stt.dictate_cut();
			d.send = false;
		}
	}
	if d.thread {
		atomic_store(*d.mic.in_call, call_has_mic());
		if atomic_load(*d.level) > stt.SPEECH_DB d.heard_at = app.ui.time;
		if app.ui.time - d.heard_at > DICTATION_SILENCE_S && !atomic_load(*d.quit) {
			toast_show(L("Dictation stopped: it heard nothing for a while."), false);
			dictation_stop();
		}
		if stt.status() == .Failed { toast_show(L("The speech model didn't load."), false); dictation_stop(); }
		if thread_is_done(d.thread, 0) {
			thread_deinit(d.thread);
			free(d.thread);
			d.thread = null;
			stt.dictate_stop();
			if d.no_mic toast_show(L("Couldn't record from your microphone."), false);
		}
	}
	busy := d.thread || stt.dictate_busy();
	words: [..]stt.Dictated;
	words.allocator = temp;
	stt.dictate_take(*words);
	for words {
		if it.id >= d.since && it.id != d.mine {
			if it.id != d.live_id || !d.live.open {
				if !it.text { free(it.text); continue; }
				ui.live_begin(*d.live, ed);
				d.live_id = it.id;
			}
			ui.live_write(*d.live, ed, it.text);
			if it.final d.live.open = false;
			app.caret_reset_t = platform.time_now();
			if app.client && ui.editor_text(ed) dc.typing_keystroke(app.client, d.channel);
		}
		free(it.text);
	}
	if !busy {
		channel := ifx d.send then d.channel else 0;
		dictation_reset();
		d.send_now = channel;
	}
}

// Enter in ch's composer: true while words are still on their way, and the message goes once they are in.
dictation_holds_send :: (ch: *dc.Channel) -> bool {
	d := *dictation;
	if d.channel != ch.id return false;
	d.send = true;
	if !d.live.seen ui.live_see(*d.live, *chat_state(ch.id).editor);
	dictation_stop();
	return true;
}

// Escape: true when there was something to stop.
dictation_escape :: (ch: *dc.Channel) -> bool {
	d := *dictation;
	if d.channel != ch.id || (!dictating(ch.id) && !d.send) return false;
	d.send = false;
	dictation_stop();
	return true;
}

// The words that may still change, for text_field to draw muted.
dictation_draft :: (ed: *ui.Editor) -> a: int, b: int {
	d := *dictation;
	if !d.channel || !d.live.open || ed != *chat_state(d.channel).editor || d.live.b > ed.buf.count return 0, 0;
	return d.live.a, d.live.b;
}

// spans of text with [a, b) in color.
spans_tint :: (spans: []ui.Span, text: string, a: int, b: int, color: ui.Color) -> []ui.Span {
	out: [..]ui.Span;
	out.allocator = temp;
	for sp: spans {
		at := sp.text.data - text.data;
		if at < 0 || at + sp.text.count > text.count || at >= b || at + sp.text.count <= a { array_add(*out, sp); continue; }
		x := clamp(a - at, 0, sp.text.count);
		y := clamp(b - at, 0, sp.text.count);
		if sp.object != ui.Vec2.{} x, y = 0, sp.text.count;
		part :: (from: int, to: int, tinted: bool) #expand {
			if to <= from return;
			p := sp;
			p.text = slice(sp.text, from, to - from);
			if tinted p.color = color;
			array_add(*out, p);
		}
		part(0, x, false);
		part(x, y, true);
		part(y, sp.text.count, false);
	}
	return out;
}

// The composer's microphone button; its ring follows the voice.
dictation_button :: (ch: *dc.Channel) {
	if !stt.supported() return;
	on := dictating(ch.id);
	if on && call_has_mic() {
		label(L("The call can't hear you"), .Normal, 14, T("--text-muted"), COMPOSER_H);
		spacer(.X, 4);
	}
	b := ui.box("vmic", .Clickable);
	b.semantic_size = .[ui.px(40), ui.px(COMPOSER_H)];
	sig := ui.signal(b);
	if sig.hovering tooltip_below(ifx on then L("Stop Dictating (Enter sends)") else L("Dictate"), b.rect, above = true);
	ui.parent(b); defer ui.pop_parent();
	disc :: (id: string, r: float32, color: ui.Color) {
		c := ui.box(id, .Draw_Background | .Floating_X | .Floating_Y);
		c.semantic_size = .[ui.px(2 * r), ui.px(2 * r)];
		c.fixed_pos = .{20 - r, COMPOSER_H / 2 - r};
		c.style.radius = all4(r);
		c.style.bg = color;
	}
	pending := dictation.channel == ch.id && !on; // the last words are on their way
	if on disc("ring", 14 + 6 * clamp((atomic_load(*dictation.level) + 55) / 40, 0, 1), with_alpha(T("--background-brand"), 0.35));
	if on || pending disc("disc", 14, with_alpha(T("--background-brand"), ifx on then 1.0 else 0.5));
	size: float32 = ifx on || pending then 18.0 else 24.0;
	i := ui.box("i", .Floating_X | .Floating_Y);
	i.semantic_size = .[ui.px(size), ui.px(size)];
	i.fixed_pos = .{20 - size / 2, (COMPOSER_H - size) / 2};
	set_icon(i, "microphone", ifx on || pending then ui.Color.{1, 1, 1, 1} else ifx sig.hovering then T("--interactive-icon-hover") else T("--interactive-icon-default"));
	if !sig.clicked return;
	if on dictation_stop(); else dictation_start(ch);
}

// The first use downloads the model, and dictation starts once it's here.
dictation_model_modal :: () {
	if !dictation.asking return;
	if !adm_modal_begin("dictask", 440, L("Dictation")) { dictation.asking = 0; return; }
	m := stt_model();
	spacer(.Y, 12);
	para("why", L("Speak, and your words appear in the message box. This computer does the work: your voice isn't sent anywhere."), T("--text-default"));
	spacer(.Y, 12);
	size := (m.size + 500_000) / 1_000_000;
	loading := transcript.dl || transcript.verify || transcript.check;
	para("how", ifx transcript.dl then tprint(L("Downloading… % of % MB"), atomic_load(*transcript.dl.done) / 1_000_000, size)
		else ifx loading then L("Checking the model…")
		else ifx transcript.dl_failed then L("The download failed.")
		else tprint(L("It needs a speech model first, a one-time download of % MB. Settings > Voice & Video has another that knows more languages."), size), T("--text-muted"));
	spacer(.Y, 24);
	{ r := row("btns"); r.semantic_size = .[ui.pct(1), ui.px(40)]; ui.parent(r); defer ui.pop_parent();
		filler(.X);
		if adm_button("dcancel", L("Cancel"), .Secondary) dictation.asking = 0;
		spacer(.X, 8);
		if adm_button("dget", L("Download"), .Primary, !loading && app.client != null) && !loading stt_download_start();
		spacer(.X, 25);
	}
	spacer(.Y, 24);
	adm_modal_end();
	if adm_escape() dictation.asking = 0;
}

#scope_file

dictation_reset :: () {
	d := *dictation;
	ui.live_end(*d.live);
	d.channel, d.live_id, d.mine = 0, 0, 0;
	d.send, d.no_mic = false, false;
	d.level = -127;
}

dictation_listen :: (d: *Dictation) {
	defer { reset_temporary_storage(); mic_close(*d.mic); platform.request_frame(); }
	pcm: [voice.SAMPLES_PER_FRAME]float32;
	stop: Apollo_Time;
	while true {
		if atomic_load(*d.quit) {
			now := current_time_monotonic();
			if stop == .{} stop = now + milliseconds_to_apollo(TAIL_MS);
			if now >= stop || platform.is_headless() return;
		}
		if platform.is_headless() { sleep_milliseconds(1); continue; } // scripts bring the words (dictate)
		got := mic_read(*d.mic, pcm);
		if got == .Failed { d.no_mic = true; return; }
		if got == .None continue;
		power: float32;
		for pcm power += it * it;
		atomic_store(*d.level, 10 * log(power / pcm.count + 0.000000000001) / log(10.0));
		stt.dictate_feed(pcm);
	}
}
