// Voice message files: jai build.jai - run src/tests/voice_message.jai, then build/voice_message [out.ogg].
// What ogg_opus_write writes must come back from the demuxer packet for packet, and a recorded tone must
// decode at its length and pitch.
#import "Basic";
#import "File";
#import "Math";
#import "Random";
media :: #import "media";
opus :: #import "opus";

failed := 0;
check :: (ok: bool, what: string, args: ..Any) {
	if !ok { print("FAIL: %\n", tprint(what, ..args)); failed += 1; }
}

rnd :: (n: s64) -> s64 { return cast(s64) (random_get() % cast(u64) n); }

round_trip :: () {
	packets: [..]u8;
	sizes: [..]u16;
	packets.allocator = temp;
	sizes.allocator = temp;
	big := rnd(4) == 0;
	for 1..1 + rnd(400) {
		n := 1 + rnd(ifx big then 1275 else 200);
		if rnd(8) == 0 n = 255 * (1 + rnd(5)); // the lacing's edge: a zero segment ends it
		array_add(*sizes, xx n);
		array_add(*packets, 0x78); // CELT, 20 ms, one frame
		for 2..n array_add(*packets, xx (random_get() & 0xff));
	}
	total := sizes.count * 960 - media.OPUS_PRE_SKIP;
	samples := total - rnd(min(total, 960));
	file := media.ogg_opus_write(packets, sizes, samples, xx (random_get() & 0xffff_ffff));
	defer free(file.data);
	src := media.source_from_memory(file);
	d := media.demux_open(*src);
	if !d { check(false, "demux_open refused the file"); return; }
	defer media.demux_destroy(d);
	media.demux_scan_all(d);
	check(d.tracks.count == 1, "% tracks", d.tracks.count);
	if d.tracks.count != 1 return;
	t := *d.tracks[0];
	check(t.packets.count == sizes.count, "% packets of %", t.packets.count, sizes.count);
	check(t.duration == samples, "duration % of %", t.duration, samples);
	buf: [..]u8;
	defer array_free(buf);
	at := 0;
	for sizes {
		if it_index >= t.packets.count break;
		media.demux_read(d, t.packets[it_index], *buf);
		same := buf.count == it && memcmp(buf.data, packets.data + at, it) == 0;
		check(same, "packet % of % differs", it_index, sizes.count);
		if !same break;
		at += it;
	}
}

tone :: () -> []u8 {
	enc := opus.encoder_create(48000, 1, .VOIP);
	defer opus.encoder_destroy(enc);
	packets: [..]u8;
	sizes: [..]u16;
	SECONDS :: 3;
	for f: 0..SECONDS * 50 {
		pcm: [960]float32;
		if f < SECONDS * 50 for * pcm it.* = 0.5 * sin(cast(float32) (f * 960 + it_index) * 440 * TAU / 48000);
		out: [1275]u8;
		n := opus.encode(enc, pcm, out);
		array_add(*packets, ..array_view(out, 0, n));
		array_add(*sizes, xx n);
	}
	file := media.ogg_opus_write(packets, sizes, SECONDS * 48000, 1);
	src := media.source_from_memory(file);
	wave, seconds, ok := media.audio_waveform(*src, 30);
	check(ok && abs(seconds - SECONDS) < 0.03, "the tone decodes to % s", seconds);
	for wave if it_index > 0 && it_index < 29 check(it > 200, "a steady tone's level % is %", it_index, it);
	return file;
}

main :: () {
	args := get_command_line_arguments();
	seed := cast(u64) to_nanoseconds(current_time_monotonic());
	random_seed(seed);
	runs := 0;
	start := seconds_since_init();
	while seconds_since_init() - start < 10 && !failed {
		round_trip();
		reset_temporary_storage();
		runs += 1;
	}
	file := tone();
	if args.count > 1 write_entire_file(args[1], file.data, file.count);
	print("%: % round trips, seed %\n", ifx failed then "FAIL" else "ok", runs, seed);
	if failed exit(1);
}
