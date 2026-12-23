// Audio output (a mixer of sources) and microphone capture, at 48 kHz f32.
// CoreAudio on macOS (darwin.jai), WASAPI on Windows (windows.jai), ALSA on Linux (linux.jai).

SAMPLE_RATE :: 48000;
CHANNELS :: 2; // output is interleaved stereo f32
MAX_SOURCES :: 64;
SOURCE_SECONDS :: 1; // ring capacity per source
CAPTURE_SECONDS :: 2;
OUTPUT_IDLE_STOP_SECONDS :: 2;

// SPSC ring of f32 samples. Capacity is a power of two.
Ring :: struct {
	buf: []float32;
	mask: u64;
	r: u64; // atomic; total samples read
	w: u64; // atomic; total samples written
}

ring_init :: (r: *Ring, min_capacity: int) {
	c := 1;
	while c < min_capacity c <<= 1;
	r.* = .{buf = NewArray(c, float32), mask = cast(u64) (c - 1)};
}

ring_destroy :: (r: *Ring) {
	array_free(r.buf);
	r.* = .{};
}

ring_readable :: inline (r: *Ring) -> int { return cast(int) (atomic_load(*r.w) - atomic_load(*r.r)); }
ring_writable :: inline (r: *Ring) -> int { return r.buf.count - cast(int) (atomic_load(*r.w) - atomic_load(*r.r)); }

// Producer side.
ring_write :: (r: *Ring, data: []float32) -> int {
	n := min(data.count, ring_writable(r));
	w := atomic_load(*r.w);
	for 0..n-1 r.buf[(w + cast(u64) it) & r.mask] = data[it];
	atomic_store(*r.w, w + cast(u64) n);
	return n;
}

// Consumer side.
ring_read :: (r: *Ring, out: []float32) -> int {
	n := min(out.count, ring_readable(r));
	rd := atomic_load(*r.r);
	for 0..n-1 out[it] = r.buf[(rd + cast(u64) it) & r.mask];
	atomic_store(*r.r, rd + cast(u64) n);
	return n;
}

// 0 = invalid; index+1 into the slot table.
Source :: u32;

// Opens the default output device (lazily started on first write).
// Returns false if no device; sources still work and can be pulled with mix().
init :: () -> bool {
	if st.initialized return st.device_ok;
	init_null();
	st.device_ok = device_init();
	return st.device_ok;
}

// No device at all: for tests. Pull audio with mix().
init_null :: () {
	if st.initialized return;
	st.ctx = context; // for the device callbacks, which run on CoreAudio's threads
	// The caller's stack trace lives on its stack, which is gone once that thread exits: a callback that
	// followed it (debug info, on every call) would read freed memory.
	st.ctx.stack_trace = null;
	st.master_bits = f32_bits(1);
	for * st.slots ring_init(*it.ring, SAMPLE_RATE * CHANNELS * SOURCE_SECONDS);
	ring_init(*st.capture, SAMPLE_RATE * CAPTURE_SECONDS);
	ring_init(*st.render, SAMPLE_RATE / 4);
	ring_init(*st.tap, SAMPLE_RATE * CAPTURE_SECONDS);
	st.initialized = true;
}

shutdown :: () {
	if !st.initialized return;
	if st.capturing capture_stop();
	if st.device_ok {
		locks.lock(*st.device_mu);
		device_shutdown();
		locks.unlock(*st.device_mu);
		while true { // wait for the watchdog to notice
			locks.lock(*st.device_mu);
			live := st.watchdog_live;
			locks.unlock(*st.device_mu);
			if !live break;
			sleep_milliseconds(10);
		}
		if st.watchdog_started thread_deinit(*st.watchdog);
	}
	for * st.slots ring_destroy(*it.ring);
	ring_destroy(*st.capture);
	ring_destroy(*st.render);
	ring_destroy(*st.tap);
	st = .{};
}

// Seconds between a sample being mixed and it reaching the speaker (estimate).
output_latency :: () -> float64 { return st.latency; }

set_volume :: (v: float32) { atomic_store(*st.master_bits, f32_bits(max(v, 0))); }

// prebuffer_frames: live voice needs slack between its 20 ms writer and the device's clock.
// Other sources keep immediate playback (0).
source_create :: (prebuffer_frames: int = 0) -> Source {
	// The UI thread (sounds, players) and each call's audio thread all take and free slots.
	locks.guard(*st.slots_mu);
	for * sl: st.slots {
		if sl.in_use continue;
		sl.in_use = true;
		atomic_store(*sl.played, 0);
		atomic_store(*sl.paused, 0);
		atomic_store(*sl.flush_req, 0);
		sl.prebuffer_frames = clamp(prebuffer_frames, 0, SAMPLE_RATE);
		sl.buffering = true;
		atomic_store(*sl.volume_bits, f32_bits(1));
		// Drop anything left from a previous user.
		atomic_store(*sl.ring.r, atomic_load(*sl.ring.w));
		atomic_store(*sl.active, 1);
		return cast(Source) (it_index + 1);
	}
	return 0;
}

source_destroy :: (s: Source) {
	locks.guard(*st.slots_mu);
	sl := slot(s);
	if !sl return;
	atomic_store(*sl.active, 0);
	sl.in_use = false;
	// Ring memory is owned by the slot table and reused; the mixer may still be
	// reading it this callback, which is harmless.
}

// Write interleaved stereo f32 @48 kHz. Returns frames written (never blocks).
source_write :: (s: Source, frames: []float32) -> int {
	sl := slot(s);
	if !sl return 0;
	atomic_store(*st.idle_frames, 0);
	n := ring_write(*sl.ring, array_view(frames, 0, frames.count / CHANNELS * CHANNELS)) / CHANNELS;
	if n > 0 && st.device_ok && !atomic_load(*st.running) start_output();
	return n;
}

source_queued_frames :: (s: Source) -> int {
	sl := slot(s);
	if !sl return 0;
	q := cast(int) atomic_load(*sl.ring.w) - cast(int) max(atomic_load(*sl.ring.r), atomic_load(*sl.flush_req));
	return max(q, 0) / CHANNELS;
}

// Frames this source has delivered to the device since create / last flush.
source_played_frames :: (s: Source) -> u64 {
	sl := slot(s);
	return ifx sl then atomic_load(*sl.played);
}

source_set_volume :: (s: Source, v: float32) {
	sl := slot(s);
	if sl atomic_store(*sl.volume_bits, f32_bits(max(v, 0)));
}

source_set_paused :: (s: Source, paused: bool) {
	sl := slot(s);
	if sl atomic_store(*sl.paused, cast(u32) paused);
}

// Discard everything queued so far (seek). Writes after this call are kept.
// Resets played_frames to 0 once the mixer applies it.
source_flush :: (s: Source) {
	sl := slot(s);
	if !sl return;
	atomic_store(*sl.flush_req, atomic_load(*sl.ring.w));
	// No consumer running: apply directly (we're the only thread touching r now).
	if !st.running apply_flush(sl);
}

// Monotonic stream positions (frames). read_pos advances as the device consumes
// (and jumps forward on flush); write_pos as the producer writes. A producer
// that remembers write_pos when it starts a new segment can compute exactly
// how much of that segment has been played: read_pos - mark.
source_read_pos :: (s: Source) -> u64 {
	sl := slot(s);
	return ifx sl then atomic_load(*sl.ring.r) / CHANNELS;
}

source_write_pos :: (s: Source) -> u64 {
	sl := slot(s);
	return ifx sl then atomic_load(*sl.ring.w) / CHANNELS;
}

// update: reopens a capture whose device changed its sample rate (another app's voice processing
// does that mid-call). Cheap when nothing changed; idle shutdown is automatic.
update :: () {
	if !atomic_exchange(*st.rate_changed, false) return;
	locks.guard(*st.device_mu);
	device_rate_changed();
}

// Peak limiter for boosted audio (volumes up to 400%): the gain drops at once to keep the loudest
// sample at the ceiling, then recovers over ~100 ms, so loud passages duck instead of clipping.
Limiter :: struct { gain: float32 = 1; }

// Cumulative rebuffer transitions (including ends of speech) and device errors for the voice debug trace.
stats :: () -> underruns: u64, xruns: u64 { return atomic_load(*st.underruns), atomic_load(*st.xruns); }

limit :: (l: *Limiter, buf: []float32, channels: int) {
	CEIL :: 0.98;
	RELEASE :: 1.0 / (0.1 * SAMPLE_RATE);
	for f: 0..buf.count / channels - 1 {
		frame := buf.data + f * channels;
		peak: float32;
		for 0..channels - 1 peak = max(peak, max(frame[it], -frame[it]));
		target := ifx peak > CEIL then CEIL / peak else 1;
		if target < l.gain l.gain = target;
		else l.gain += (target - l.gain) * RELEASE;
		if l.gain < 1 for 0..channels - 1 frame[it] *= l.gain;
	}
}

// The mixer. Called on the device thread (or by tests with init_null).
// out: interleaved stereo f32, count = frames*2.
mix :: (out: []float32) {
	memset(out.data, 0, out.count * size_of(float32));
	frames := out.count / CHANNELS;
	any_data := false;
	master := bits_f32(atomic_load(*st.master_bits));
	for * sl: st.slots {
		if atomic_load(*sl.active) == 0 continue;
		if atomic_load(*sl.flush_req) != 0 apply_flush(sl);
		if atomic_load(*sl.paused) != 0 continue;
		vol := bits_f32(atomic_load(*sl.volume_bits)) * master;
		r := *sl.ring;
		available := ring_readable(r);
		if sl.buffering {
			if available < sl.prebuffer_frames * CHANNELS continue;
			sl.buffering = false;
		}
		n := min(available, frames * CHANNELS);
		if n < frames * CHANNELS && sl.prebuffer_frames > 0 {
			// A live writer stalled (or stopped). Refill before restarting, rather than
			// repeatedly alternating short pieces of voice and silence.
			sl.buffering = true;
			atomic_add(*st.underruns, 1);
		}
		if n == 0 continue;
		any_data = true;
		rd := atomic_load(*r.r);
		for 0..n-1 out[it] += r.buf[(rd + cast(u64) it) & r.mask] * vol;
		atomic_store(*r.r, rd + cast(u64) n);
		atomic_add(*sl.played, cast(u64) (n / CHANNELS));
	}
	limit(*st.limiter, out, CHANNELS);
	if st.render_on {
		mono: [512]float32;
		for f: 0..(frames - 1) / mono.count {
			n := min(frames - f * mono.count, mono.count);
			for 0..n-1 mono[it] = (out[(f * mono.count + it) * 2] + out[(f * mono.count + it) * 2 + 1]) * .5;
			ring_write(*st.render, .{n, mono.data});
		}
	}
	if any_data atomic_store(*st.idle_frames, 0);
	else atomic_add(*st.idle_frames, cast(u64) frames);
}

// Capture (mono f32 @48 kHz), with no OS voice processing: the voice module does echo cancellation,
// noise suppression and AGC itself. call: a call's capture, which also keeps the speaker mix for the
// echo canceller (render_read); the settings mic meter doesn't.
capture_start :: (call := true) -> bool {
	if !st.device_ok return false;
	if call {
		atomic_store(*st.render.r, atomic_load(*st.render.w));
		st.render_on = true;
	}
	if st.capturing return true;
	atomic_store(*st.capture.r, atomic_load(*st.capture.w));
	locks.lock(*st.device_mu);
	st.capturing = device_capture_start();
	locks.unlock(*st.device_mu);
	return st.capturing;
}

capture_stop :: () {
	st.render_on = false;
	if !st.capturing return;
	locks.lock(*st.device_mu);
	device_capture_stop();
	locks.unlock(*st.device_mu);
	st.capturing = false;
}

// render_read: the next mono frames of what the speakers played, for the echo canceller; zeros when the
// output is idle. The output runs on its own device's clock, so a backlog past 100 ms is dropped.
render_read :: (out: []float32) {
	r := *st.render;
	if ring_readable(r) > SAMPLE_RATE / 10 atomic_store(*r.r, atomic_load(*r.w) - SAMPLE_RATE / 50);
	n := ring_read(r, out);
	for n..out.count-1 out[it] = 0;
}

capture_available :: () -> int { return ring_readable(*st.capture); }

// Read captured mono samples. Use 480 (10 ms) / 960 (20 ms) frames for Opus.
capture_read :: (out: []float32) -> int { return ring_read(*st.capture, out); }

// The tap: a call owns the capture, so it copies the microphone here (processed) for a voice message being
// recorded. One reader and one call at a time.
tap_start :: () {
	atomic_store(*st.tap.r, atomic_load(*st.tap.w));
	atomic_store(*st.tap_on, true);
}
tap_stop :: () { atomic_store(*st.tap_on, false); }
tap_wanted :: () -> bool { return atomic_load(*st.tap_on); }
tap_write :: (pcm: []float32) { ring_write(*st.tap, pcm); }
tap_available :: () -> int { return ring_readable(*st.tap); }
tap_read :: (out: []float32) -> int { return ring_read(*st.tap, out); }

// Convert interleaved PCM with `ch` channels to stereo, appending to out.
to_stereo :: (out: *[..]float32, src: []float32, ch: int) {
	if ch == {
	case 1;
		for src array_add(out, it, it);
	case 2;
		array_add(out, ..src);
	case;
		for f: 0..src.count / max(ch, 1) - 1 array_add(out, src[f * ch], src[f * ch + 1]);
	}
}

#scope_module

#import "Basic";
#import "Atomics";
#import "Thread";
#import "String";
locks :: #import "locks";

#if OS == .MACOS #load "darwin.jai";
#if OS == .WINDOWS #load "windows.jai";
#if OS == .LINUX #load "linux.jai";
#if OS == .ANDROID #load "android.jai";

Slot :: struct {
	ring: Ring;
	in_use: bool; // main-thread bookkeeping
	active: u32; // atomic bool read by the mixer
	paused: u32; // atomic bool
	volume_bits: u32; // atomic f32
	played: u64; // atomic: frames consumed by the device since create/flush
	flush_req: u64; // atomic: writer's w position to drop up to (0 = none)
	prebuffer_frames: int; // immutable while active: 0 for media, 40 ms for live voice
	buffering: bool; // mixer only, apart from initialization before publishing active
}

State :: struct {
	initialized: bool;
	device_ok: bool;
	running: bool; // output unit started
	slots: [MAX_SOURCES]Slot;
	master_bits: u32; // atomic f32
	limiter: Limiter; // device thread
	idle_frames: u64; // atomic, frames mixed with no source data
	underruns: u64; // atomic: live sources that ran short and started rebuffering (includes ends of speech)
	xruns: u64; // atomic: the output device ran dry (ALSA)
	capture: Ring;
	capturing: bool;
	render: Ring; // the speaker mix, mono, while render_on
	render_on: bool; // a call is capturing
	tap: Ring; // the call's microphone, for the recorder
	tap_on: bool; // atomic
	rate_changed: bool; // atomic: set by the device's sample-rate listener, handled by update
	ctx: #Context;
	latency: float64;
	device_mu: locks.Mutex; // start/stop
	slots_mu: locks.Mutex;  // which slots are in use (source_create, source_destroy)
	watchdog: Thread;
	watchdog_started: bool; // watchdog was initialised (needs thread_deinit)
	watchdog_live: bool; // under device_mu
}

st: State;

f32_bits :: inline (f: float32) -> u32 { return (cast(*u32) *f).*; }
bits_f32 :: inline (b: u32) -> float32 { return (cast(*float32) *b).*; }

slot :: (s: Source) -> *Slot {
	if s == 0 || s > MAX_SOURCES return null;
	sl := *st.slots[s - 1];
	return ifx sl.in_use then sl;
}

apply_flush :: (sl: *Slot) {
	f := atomic_exchange(*sl.flush_req, 0);
	if f == 0 return;
	if atomic_load(*sl.ring.r) < f atomic_store(*sl.ring.r, f);
	atomic_store(*sl.played, 0);
	sl.buffering = true;
}

start_output :: () {
	locks.lock(*st.device_mu);
	defer locks.unlock(*st.device_mu);
	if st.running return;
	atomic_store(*st.idle_frames, 0);
	device_start();
	if st.running && !st.watchdog_live {
		if st.watchdog_started thread_deinit(*st.watchdog); // the previous one has returned
		thread_init(*st.watchdog, watchdog);
		thread_start(*st.watchdog);
		st.watchdog_started = true;
		st.watchdog_live = true;
	}
}

// Stops the output device after OUTPUT_IDLE_STOP_SECONDS without source data.
watchdog :: (t: *Thread) -> s64 {
	while true {
		sleep_milliseconds(500);
		locks.lock(*st.device_mu);
		idle := !st.capturing && atomic_load(*st.idle_frames) > OUTPUT_IDLE_STOP_SECONDS * SAMPLE_RATE;
		if idle device_stop();
		if !st.running {
			st.watchdog_live = false;
			locks.unlock(*st.device_mu);
			return 0;
		}
		locks.unlock(*st.device_mu);
	}
	return 0;
}
