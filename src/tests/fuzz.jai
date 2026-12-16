// Fuzzing: jai build.jai - fuzz <target> [seconds], or `all`, or 0 seconds to only replay. Replays every file
// in tests/fuzz/<target>/ (seeds and past crashes, kept as regression tests), then runs new inputs until the
// time is up: mutations for the parsers, and for the generator targets fresh choices as well, since a run
// repeating old inputs finds less than the same time spent on new ones.
//
// What counts as a failure, past a crash on a bounds check:
//   - An oracle: a round trip that changes the value, or a broken invariant (`oracle`, exit 4).
//   - An input that runs past HANG_S; a watchdog thread sees real infinite loops too (exit 3).
//   - One allocation past MAX_ALLOC, the shape of every "a length field reserved 4 GB" bug (exit 5).
//   - On one input in FENCE_ONE_IN, chosen by its hash so a replay does the same, the heap is the fence
//     allocator: each block ends at an inaccessible page and freed blocks stay inaccessible, so overruns past
//     a raw pointer, use after free and double frees stop the run. Jai has no address sanitizer.
//
// `fuzz mem <target> [seconds]` is the same program with Basic's Memory_Debugger on, slower: it names the
// allocation and first free of a double free, reports leaks at the end, and overwrites temp when it resets,
// so what was kept past a reset reads garbage. The fence still catches what the debugger can't see, which
// is anything done through a raw pointer.
//
// Each input is copied to the mapped file build/fuzz_inputs/<target>.last first, which outlives the process
// without a write per input (8 bytes of length, then the input), and build.jai saves it under
// tests/fuzz/<target>/ when the run dies. Generator targets read their input as a stream of choices, so the
// byte mutator, the crash files and tools/fuzz_min.py all work on them unchanged. Changing a generator
// changes what its old crash files mean: they stay valid inputs, but may no longer reach the same bug.
//
// A run ends by printing how many inputs each parser accepted. A parser at 0% is a target that only tests
// its first length check, whatever the run count says: give it a better seed or a generator.
//
// `scale` runs each text parser on repeated openers at two sizes and fails on superlinear time.
#import "Basic"()(MEMORY_DEBUGGER = MEM_DEBUG, TEMP_ALLOCATOR_OVERWRITE_MEMORY = MEM_DEBUG);
#import "File";
#import "File_Utilities";
#import "Hash_Table";
#import "Random";
#import "String";
#import "System";
#import "Thread";
#import "Atomics";
#import "Base64";
altsvc :: #import "quic_altsvc";
authority :: #import "authority";
crypto :: #import "crypto";
dc :: #import "discord";
dht :: #import "dht";
witness :: #import "witness";
relay :: #import "relay";
names :: #import "names";
listing :: #import "listing";
keydir :: #import "keydir";
DAVE :: #import "voice_dave";
e2e :: #import "e2e";
sqlite :: #import "sqlite";
etf :: #import "etf";
fc_text :: #import "fc_text";
http :: #import "http";
imagefmt :: #import "imagefmt";
keys :: #import "keys";
locks :: #import "locks";
lottie :: #import "lottie";
media :: #import "media";
mls :: #import "voice_mls";
netio :: #import "netio";
protobuf :: #import "protobuf";
serve :: #import "serve";
suite2 :: #import "suite2";
stt :: #import "stt";
ui :: #import "ui";
vault :: #import "vault";
vector :: #import "vector";
voice :: #import "voice";
#load "../app/markdown.jai";
#import "Math";
L :: (s: string) -> string { return s; } // Markdown's one tie to the app: translation.
#if OS == .WINDOWS msvcprt :: #library,system,no_dll,link_always "msvcprt";

HANG_S :: 3;
HANG_FENCE_S :: 30; // Its system calls on every allocation make a busy input take seconds, more under load.
MAX_ALLOC :: 1 << 30;
FENCE_ONE_IN :: 8;

Input :: enum {
	Bytes;
	Choices; // A generator's: half of the runs start from fresh random bytes.
	Json;    // Mutated as a tree, so most inputs pass the syntax and reach what reads the values.
}

Target :: struct {
	name: string;
	run: (data: []u8);
	seed: string;       // Built in, used when tests/fuzz/<name>/ is empty.
	fixtures := "";     // Better seeds: real files, separated by spaces.
	input := Input.Bytes;
}

TARGETS :: Target.[
	.{"etf", run_etf, "\x83t\0\0\0\x02m\0\0\0\x02opa\x01m\0\0\0\x01dl\0\0\0\x01a\x05jj", "", .Bytes},
	.{"json", run_json, "{\"op\":1,\"d\":[1,2.5,\"x\",null,true,{\"a\":[[]]}]}", "tests/data/collectibles_categories.json", .Json},
	.{"lottie", run_lottie, "{\"w\":64,\"h\":64,\"fr\":30,\"ip\":0,\"op\":30,\"layers\":[{\"ty\":4,\"ks\":{},\"shapes\":[{\"ty\":\"gr\",\"it\":[{\"ty\":\"rc\",\"p\":{\"k\":[32,32]},\"s\":{\"k\":[20,20]}},{\"ty\":\"fl\",\"c\":{\"k\":[1,0,0,1]},\"o\":{\"k\":100}}]}]}]}", "", .Json},
	.{"demux", run_demux, "\0\0\0\x10ftypisom\0\0\0\0\0\0\0\x08moov", "tests/ui/media/clip.mp4 tests/data/aac_video.mp4 tests/data/moov_last.mp4 tests/data/vp8.ivf tests/data/av1.ivf tests/ui/media/dance.gif", .Bytes},
	.{"store", run_store, "", "", .Choices},
	.{"drag", run_drag, "", "", .Choices},
	.{"markdown", run_markdown, "", "", .Choices},
	.{"svg", run_svg, "<svg viewBox=\"0 0 24 24\"><g transform=\"rotate(45)\"><path fill=\"#f00\" d=\"M1 1L5 5C1 2 3 4 5 6z\"/><circle cx=\"3\" cy=\"3\" r=\"1\" opacity=\".5\"/></g></svg>", "tests/ui/emoji/media/15522480866a3e11.svg tests/ui/emoji/media/21f5a5ed99c27d76.svg tests/ui/emoji/media/8838f014a5d2ce59.svg", .Bytes},
	.{"image", run_image, "\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x01\0\0\0\x01\x08\x06\0\0\0", "tests/data/t_trns_gray.png tests/scenarios/assets/test.png tests/ui/attach/photo.jpg tests/ui/emoji/media/1546820603343016300.webp tests/ui/media/dance.gif", .Bytes},
	.{"protobuf", run_protobuf, "\x08\x01\x12\x03abc\x1a\x04\x08\x01\x10\x02\x21\x01\x02\x03\x04\x05\x06\x07\x08", "", .Bytes},
	.{"rtp", run_rtp, "\x90\x78\0\x01\0\0\0\x02\0\0\0\x03\xbe\xde\0\x01\x10\xaa\0\0payload", "", .Bytes},
	.{"dave", run_dave, "payload\0\x10\xfa\xfa", "", .Bytes},
	.{"mls", run_mls, "\0\x01\0\x01\0\x02\0\0", "", .Bytes},
	.{"e2e", run_e2e, "\x01\x02\x03\x04\x05\x06\x07\x08", "", .Bytes},
	.{"ui", run_ui, "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17", "", .Choices},
	.{"serve", run_serve, "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17", "", .Choices},
	.{"session", run_session, "\x00\x00\x01\x05\x02\x00\x02\x01\x09\x00\x03\x00\x02\x08\x00\x01\x05\x02\x02", "", .Choices},
	.{"fc_text", run_fc_text, "fc-AAECAwQFBgcICQ", "", .Bytes},
	.{"authority", run_authority, "\0\0\0\0", "", .Bytes},
	.{"altsvc", run_altsvc, "h3=\":443\"; ma=86400, h3-29=\"alt.example:8443\"; persist=1, clear", "", .Bytes},
	.{"http", run_http, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nSet-Cookie: a=b; Path=/\r\n\r\nhello", "", .Bytes},
	.{"http_request", run_http_request, "POST /a?b=c HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n{}", "", .Bytes},
	.{"ws", run_ws, "\x81\x05hello\x82\x7e\0\x02ab\x88\x02\x03\xe8", "", .Bytes},
	.{"url", run_url, "https://user@example.com:8443/a/b?c=d#e", "", .Bytes},
	.{"stt_text", run_stt_text, " And so, my fellow Americans [BLANK_AUDIO] (music)\tcaf\xC3\xA9 \xF0\x9F\x98\x80", "", .Bytes},
	.{"stt", run_stt, "\x05\x01\x00\x03\x02\x01\x01\x01\x04\x02\x02\x00\x00\x00\x00\x03\x01", "", .Choices},
	.{"scrypt", run_scrypt, "\x01\x0a\x01\x03\x01\x01\x08password\x04NaCl\x40", "", .Choices},
	.{"hpke", run_hpke, "\x00\x07fc test\x06item 7\x01\x20the item key, 32 bytes long ....\x00", "", .Choices},
	.{"vault", run_vault, "\x00\x05pass1\x01\x00\x02\x03\x03\x01\x02\x05\x03\x02\x01\x0f\x02\x0e\x07\x0f", "", .Choices},
	.{"blincs", run_blincs, "\x01", "", .Bytes},
	.{"prekey_set", run_prekey_set, "\x01", "", .Bytes},
	.{"suite2_packets", run_suite2_packets, "\x01", "", .Bytes},
	.{"triple_packets", run_triple_packets, "\x01", "", .Bytes},
	.{"lms", run_lms, "\x01", "", .Bytes},
	.{"import_keypair", run_import_keypair, "\x01", "", .Bytes},
	.{"import_recovery", run_import_recovery, "\x01", "", .Bytes},
	.{"verify_device_cert", run_verify_device_cert, "\x01", "", .Bytes},
	.{"read_log_file", run_read_log, "\x01", "", .Bytes},
	.{"dht", run_dht, "\x03\x01\0\0\0", "", .Bytes},
	.{"witness", run_witness, "u\0\0\0\0", "", .Bytes},
	.{"names", run_names, "\x02\0\0\x7f", "", .Bytes},
	.{"fingerprint", run_fingerprint, "\x01", "", .Bytes},
	.{"directory_bundle", run_directory_bundle, "\x01", "", .Bytes},
	.{"hosted_root", run_hosted_root, "\x01", "", .Bytes},
	.{"invite_name", run_invite_name, "\x01", "", .Bytes},
	.{"fc2_handshake", run_fc2_handshake, "\x01", "", .Bytes},
	.{"listing", run_listing, "\x01", "", .Bytes},
	.{"page", run_page, "<html><head><title>a &amp; b</title><meta property=\"og:title\" content='x'><meta name=description content=\"d\"></head>", "", .Bytes},
];

oracle :: (ok: bool, what: string, args: ..Any) {
	if ok return;
	print("fuzz oracle: ");
	print(what, ..args);
	print("\n");
	exit(4);
}

Hit :: struct { name: string; ok, all: s64; }
hits: [64]Hit;
hit_count: int;

// Notes whether a parser took the input, and passes the result on.
took :: (name: string, ok: bool) -> bool {
	for i: 0..hit_count - 1 if hits[i].name == name {
		hits[i].all += 1;
		if ok hits[i].ok += 1;
		return ok;
	}
	hits[hit_count] = .{name, xx ok, 1};
	hit_count += 1;
	return ok;
}

// ---- Parsers, mutated bytes ----

run_etf :: (data: []u8) {
	v, err := etf.decode(data,, temp);
	if !took("decode", err == .None) return;
	// A term that decoded encodes, and that encoding decodes to the same JSON.
	out, enc := etf.encode(v,, temp);
	if enc != .None return;
	v2, err2 := etf.decode(out,, temp);
	oracle(err2 == .None, "etf: decoding our own encoding failed: %", err2);
	oracle(json_of(v) == json_of(v2), "etf: a round trip changed the value:\n%\n%", json_of(v), json_of(v2));
}

run_json :: (data: []u8) {
	v, err := etf.from_json(cast(string) data,, temp);
	if !took("parse", err == .None) return;
	a := json_of(v);
	v2, err2 := etf.from_json(a,, temp);
	oracle(err2 == .None, "json: our own output doesn't parse: %", err2);
	oracle(a == json_of(v2), "json: printing isn't stable across a round trip");
}

json_of :: (v: etf.Value) -> string {
	sb: String_Builder;
	sb.allocator = temp;
	etf.to_json(v, *sb);
	return builder_to_string(*sb,, temp);
}

run_lottie :: (data: []u8) {
	anim := lottie.load(data);
	if !took("load", anim != null) return;
	p: lottie.Player;
	lottie.player_init(*p, 32, 32);
	lottie.render(*p, anim, 0);
	lottie.render(*p, anim, lottie.frame_at(anim, 0.5));
	lottie.player_destroy(*p);
	lottie.destroy(anim);
}

run_demux :: (data: []u8) {
	src := media.source_from_memory(data);
	d := media.demux_open(*src);
	if !took("open", d != null) return;
	media.demux_scan_all(d);
	buf: [..]u8;
	for * t: d.tracks for t.packets media.demux_read(d, it, *buf);
	array_free(buf);
	media.demux_destroy(d);
}

run_svg :: (data: []u8) {
	_, ok := vector.parse_svg(cast(string) data, temp);
	took("parse", ok);
}

run_image :: (data: []u8) {
	img, err := imagefmt.decode(data, temp, max_pixels = 1 << 20);
	if !took("decode", err == .None) return;
	oracle(img.width > 0 && img.height > 0, "image: % x %", img.width, img.height);
}

run_protobuf :: (data: []u8) {
	walk :: (b: []u8, depth: int) {
		if depth > 8 return;
		r := protobuf.Reader.{buf = b};
		while true {
			f, ok := protobuf.next(*r);
			if !ok break;
			if f.wire == .Len {
				walk(f.bytes, depth + 1);
				protobuf.packed_fixed64(f.bytes);
			}
		}
	}
	walk(data, 0);
	protobuf.find_path(data, 1, 2, 3);
	dc.decode_item_map(data);
	dc.decode_favorite_gif(data);
	// The settings path as a server sends it: base64 of a proto.
	s: dc.Store;
	dc.store_init(*s);
	b64 := base64_encode(cast(string) data);
	dc.apply_settings_proto(*s, b64, false);
	dc.apply_settings_proto(*s, b64, true);
	dc.frecency_remote_update(*s, b64, false);
	dc.frecency_remote_update(*s, b64, true);
	dc.store_destroy(*s);
}

run_rtp :: (data: []u8) {
	h, ok := voice.parse_rtp_header(data);
	if took("header", ok) oracle(h.aad_len <= data.count, "rtp: aad_len % of %", h.aad_len, data.count);
	_, ok = voice.parse_report(data);
	took("report", ok);
	_, _, _, ok = voice.parse_discovery(data, 2);
	took("discovery", ok);
}

run_dave :: (data: []u8) {
	_, ok := DAVE.parse_protocol_frame(data);
	took("frame", ok);
}

run_mls :: (data: []u8) {
	_, e1 := mls.parse_mls_message(data);
	took("message", e1 == .None);
	_, e2 := mls.parse_ratchet_tree(data);
	took("tree", e2 == .None);
}

run_e2e :: (data: []u8) {
	_, ok := e2e.parse_body(data);
	took("body", ok);
	_, ok = e2e.parse_hello(data);
	took("hello", ok);
	_, ok = e2e.parse_init(data);
	took("init", ok);
	_, ok = e2e.parse_header(data);
	took("header", ok);
	_, _, ok = e2e.parse_group(data);
	took("group", ok);
}

// Overlays the input on a known-good base: a pair of offset bytes and a value, repeated. An empty overlay is the base
// itself, so the accepting path stays reachable, and every other input is a few bytes of damage to it.
overlay :: (base: []u8, d: []u8) -> []u8 {
	out := array_copy(base,, temp);
	i := 0;
	while i + 2 < d.count {
		out[((cast(int) d[i] << 8) | d[i + 1]) % out.count] = d[i + 2];
		i += 3;
	}
	return out;
}

// BLINCS verification of untrusted signatures, messages and keys. The base is the known-answer file's vector 1, so
// verification takes seconds to set up nowhere: it is read once. The first byte picks what the rest changes.
blincs_base: struct { pk, msg, sig: []u8; };
run_blincs :: (data: []u8) {
	if !blincs_base.pk.count {
		text, ok := read_entire_file("vendor/blincs/blincs_v2_kat.json");
		oracle(ok, "blincs: the known-answer file is missing");
		hex :: (text: string, key: string, pos: *s64) -> []u8 {
			i := find_index_from_left(text, key, pos.*);
			start := i + key.count;
			end := start;
			while text[end] != #char "\"" end += 1;
			pos.* = end;
			out := NewArray((end - start) / 2, u8, false);
			val :: (c: u8) -> int { return ifx c <= #char "9" then c - #char "0" else c - #char "a" + 10; }
			for 0..out.count - 1 out[it] = xx (val(text[start + 2 * it]) * 16 + val(text[start + 2 * it + 1]));
			return out;
		}
		pos: s64;
		blincs_base.pk = hex(text, "\"pk\": \"", *pos);
		for 0..1 { blincs_base.msg = hex(text, "\"msg_hex\": \"", *pos); hex(text, "\"opt_rand\": \"", *pos); blincs_base.sig = hex(text, "\"sig_hex\": \"", *pos); }
	}
	if !data.count return;
	mode := data[0] % 4;
	rest := array_view(data, 1, data.count - 1);
	ok: bool;
	if mode == 0 ok = crypto.blincs_verify(blincs_base.pk, blincs_base.msg, rest);
	else if mode == 1 {
		sig := overlay(blincs_base.sig, rest);
		ok = crypto.blincs_verify(blincs_base.pk, blincs_base.msg, sig);
		oracle(ok == (memcmp(sig.data, blincs_base.sig.data, sig.count) == 0), "blincs: a changed signature verified, or the real one didn't");
	} else if mode == 2 {
		msg := overlay(blincs_base.msg, rest);
		ok = crypto.blincs_verify(blincs_base.pk, msg, blincs_base.sig);
		oracle(ok == (msg.count == blincs_base.msg.count && memcmp(msg.data, blincs_base.msg.data, msg.count) == 0), "blincs: a changed message verified");
	} else {
		pk := overlay(blincs_base.pk, rest);
		ok = crypto.blincs_verify(pk, blincs_base.msg, blincs_base.sig);
		oracle(ok == (memcmp(pk.data, blincs_base.pk.data, pk.count) == 0), "blincs: a changed key verified");
	}
	took(ifx mode == 0 then "raw" else ifx mode == 1 then "signature" else ifx mode == 2 then "message" else "key", ok);
}

// The signed prekey set's parser, and its verifier under a key that signed nothing (so it must always refuse).
// Mode 0 reads the input as the whole set; the others change a valid one, built once.
prekey_base: []u8;
run_prekey_set :: (data: []u8) {
	if !prekey_base.count {
		root: [32]u8;
		set, _ := suite2.prekey_set_generate(root, 1, 5000);
		body := suite2.prekey_set_body(*set);
		prekey_base = NewArray(suite2.SIGNED_PREKEY_SET_BYTES, u8, true);
		memcpy(prekey_base.data, body.data, body.count);
	}
	if !data.count return;
	b := ifx data[0] % 3 == 0 then array_view(data, 1, data.count - 1) else overlay(prekey_base, array_view(data, 1, data.count - 1));
	set, ok := suite2.prekey_set_parse(b);
	if took("parse", ok) {
		again := suite2.prekey_set_body(*set);
		oracle(memcmp(again.data, b.data, again.count) == 0, "prekey_set: a parsed set doesn't encode back to its bytes");
		oracle(set.expires >= 0 && crypto.mlkem1024_valid_public(set.mlkem), "prekey_set: a parsed set breaks its own rules");
	}
	key: [crypto.BLINCS_PUBLIC_BYTES]u8;
	_, vok := suite2.prekey_set_verify(b, key, 0);
	oracle(!vok, "prekey_set: a set verified under a key that signed nothing");
}

// Suite v2 handshake packets: a certificate, a Hello and an Init, each as a real one with bytes changed, or as raw
// bytes. A signed packet verifies only if it is byte for byte the original. One native identity is made once, which
// costs a few seconds of BLINCS key generation.
Suite2_Base :: struct {
	ready: bool;
	key: suite2.Keys2;
	hello, init, cert: []u8;
	bind: [32]u8;
	priv: suite2.Prekey_Private;
}
suite2_base: Suite2_Base;
// Called by run_one before the hang timer starts: BLINCS key generation takes seconds, past HANG_S.
suite2_packets_setup :: () {
	s := *suite2_base;
	if !s.ready {
		s.key = suite2.identity_generate();
		oracle(suite2.identity_open(*s.key), "suite2_packets: the identity doesn't open");
		me := e2e.identity_v2_of(*s.key);
		p: e2e.Packet;
		ok: bool;
		s.priv, ok = e2e.make_hello2(me, *p, e2e.unix_seconds() + 3600);
		oracle(ok, "suite2_packets: no Hello");
		s.hello = array_copy(e2e.bytes(*p));
		s.cert = array_copy(s.key.cert);
		// Alice answers her own Hello under another bind: the bad-root check would refuse, so a second identity answers.
		other := suite2.identity_generate();
		oracle(suite2.identity_open(*other), "suite2_packets: the second identity doesn't open");
		hello, hok := e2e.parse_hello2(s.hello, 0);
		oracle(hok, "suite2_packets: our own Hello doesn't parse");
		crypto.random_bytes(s.bind);
		init: e2e.Packet;
		_, ok = e2e.accept2(e2e.identity_v2_of(*other), *hello, s.bind, cast([]u8) "first", *init);
		oracle(ok, "suite2_packets: no Init");
		s.init = array_copy(e2e.bytes(*init));
		s.ready = true;
	}
}

run_suite2_packets :: (data: []u8) {
	s := *suite2_base;
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	which := data[0] % 6;
	base := ifx which < 2 then s.cert else ifx which < 4 then s.hello else s.init;
	b := ifx which % 2 == 0 then rest else overlay(base, rest);
	same_bytes := b.count == base.count && memcmp(b.data, base.data, b.count) == 0;
	if which < 2 {
		info, ok := suite2.cert_verify(b);
		if took("cert", ok) oracle(same_bytes || !crypto.constant_time_equal(info.signing_pub, s.key.signing_pub) || !crypto.constant_time_equal(info.root, s.key.root), "suite2_packets: a changed certificate speaks for the same key and root");
	} else if which < 4 {
		hello, ok := e2e.parse_hello2(b, 0);
		if took("hello", ok) oracle(same_bytes, "suite2_packets: a changed Hello verified");
	} else {
		hello, hok := e2e.parse_hello2(s.hello, 0);
		init, ok := e2e.parse_init2(b);
		if took("init parse", ok) && hok {
			me := e2e.identity_v2_of(*s.key);
			_, rok := e2e.receive_init2(me, *s.priv, *hello, *init, s.bind);
			if took("init receive", rok) oracle(same_bytes, "suite2_packets: a changed Init was received");
		}
	}
}

// Triple Ratchet packets (src/e2e/triple.jai): a version 6 Init as a real one with bytes changed, or raw (it must verify only if
// byte for byte the original), and a version 6 Msg body against a session that never saw one (parse_msg3's bounds, and decrypt3
// refusing, on a copy of the state).
Triple_Base :: struct {
	ready: bool;
	init: []u8;
	hello: e2e.Hello2;
	hello_bytes: []u8;
	bind: [32]u8;
	session: e2e.Session3;
}
triple_base: Triple_Base;
triple_setup :: () {
	suite2_packets_setup();
	t := *triple_base;
	if t.ready return;
	s := *suite2_base;
	ok: bool;
	t.hello_bytes = array_copy(s.hello);
	t.hello, ok = e2e.parse_hello2(t.hello_bytes, 0);
	oracle(ok, "triple_packets: our own Hello doesn't parse");
	other := suite2.identity_generate();
	oracle(suite2.identity_open(*other), "triple_packets: the second identity doesn't open");
	crypto.random_bytes(t.bind);
	init: e2e.Packet;
	t.session, ok = e2e.accept3(e2e.identity_v2_of(*other), *t.hello, t.bind, cast([]u8) "first", .{}, *init);
	oracle(ok && init.data[0] == e2e.VERSION3, "triple_packets: no version 6 Init");
	t.init = array_copy(e2e.bytes(*init));
	t.ready = true;
}

run_triple_packets :: (data: []u8) {
	t := *triple_base;
	s := *suite2_base;
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	which := data[0] % 4;
	if which < 2 {
		b := ifx which == 0 then rest else overlay(t.init, rest);
		same_bytes := b.count == t.init.count && memcmp(b.data, t.init.data, b.count) == 0;
		i, ok := e2e.parse_init2(b);
		if took("init parse", ok) {
			me := e2e.identity_v2_of(*s.key);
			_, rok := e2e.receive_init3(me, *s.priv, *t.hello, *i, t.bind, .{});
			if took("init receive", rok) oracle(same_bytes, "triple_packets: a changed version 6 Init was received");
		}
	} else {
		b := rest;
		h, q, hlen, ok := e2e.parse_msg3(b);
		if took("msg parse", ok) {
			oracle(hlen >= e2e.HEADER_BYTES + e2e.PQ_HEAD && hlen <= b.count - e2e.TAG_BYTES && q.idx < e2e.PQ_CHUNKS, "triple_packets: a parsed message breaks its own bounds");
			copy := t.session;
			pt := NewArray(b.count - hlen - e2e.TAG_BYTES, u8,, temp);
			skipped: [..]e2e.Skipped;
			skipped.allocator = temp;
			oracle(!e2e.decrypt3(*copy, b, pt, *skipped, null, null), "triple_packets: a random message opened");
		}
	}
}

// The LMS group-chain parsers (FEDERATED.md 16.5): the BLINCS-signed chain record a member gives us, a bare LMS
// signature, and a Group_Lms packet. One real chain, record and packet are made once (an LMS tree takes over a second).
Lms_Base :: struct {
	ready: bool;
	chain: e2e.Lms_Chain;
	body, packet: []u8;
	bind: [32]u8;
	message: []u8;
	sig: []u8;
}
lms_base: Lms_Base;

lms_setup :: () {
	suite2_packets_setup();
	s := *lms_base;
	if s.ready return;
	home := e2e.lms_home_open("build/fuzz_lms");
	oracle(home.ok, "lms: no home");
	crypto.random_bytes(s.chain.id);
	l, pub, ok := crypto.lms_generate(tprint("%/fuzz.lms", home.dir), home.install, s.chain.id);
	oracle(ok, "lms: no key");
	s.chain.pub = pub;
	crypto.random_bytes(s.chain.ck);
	s.chain.expiry = 2000000000;
	crypto.random_bytes(s.bind);
	record, rok := e2e.lms_chain_sign(e2e.identity_v2_of(*suite2_base.key), s.bind, *s.chain);
	oracle(rok, "lms: the record doesn't sign");
	s.body = array_copy(cast([]u8) e2e.lms_chain_body(s.chain, record));
	s.message = array_copy(cast([]u8) "a message of the chain");
	sig, sok := crypto.lms_sign(l, s.message);
	oracle(sok, "lms: no signature");
	s.sig = array_copy(sig);
	c := s.chain;
	p: e2e.Packet;
	p.limit = e2e.MAX_PACKET;
	pt := NewArray(40, u8,, temp);
	oracle(e2e.group_seal_lms(*c, l, s.bind, pt, *p), "lms: no packet");
	s.packet = array_copy(e2e.bytes(*p));
	crypto.lms_close(*l);
	s.ready = true;
}

run_lms :: (data: []u8) {
	s := *lms_base;
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	which := data[0] % 6;
	if which < 2 {
		base := s.body;
		b := ifx which == 0 then rest else overlay(base, rest);
		same_bytes := b.count == base.count && memcmp(b.data, base.data, b.count) == 0;
		c, ok := e2e.lms_chain_of(cast(string) b);
		if !took("record parse", ok) return;
		sig := array_view(b, e2e.SENDER_KEY_LMS_HEAD, crypto.BLINCS_SIGNATURE_BYTES);
		vok := e2e.lms_chain_verify(suite2_base.key.signing_pub, s.bind, *c, sig);
		if took("record verify", vok) oracle(crypto.constant_time_equal(c.pub, s.chain.pub) && c.expiry == s.chain.expiry && memcmp(c.id.data, s.chain.id.data, 16) == 0, "lms: a record with a changed ID, key or expiry verified");
	} else if which < 4 {
		msg := ifx which == 2 then s.message else overlay(s.message, rest);
		sig := ifx which == 2 then rest else overlay(s.sig, rest);
		vok := crypto.lms_verify(s.chain.pub, msg, sig);
		if took("signature verify", vok) oracle(msg.count == s.message.count && memcmp(msg.data, s.message.data, msg.count) == 0 && sig.count == s.sig.count && memcmp(sig.data, s.sig.data, sig.count) == 0, "lms: a changed message or signature verified");
	} else {
		base := s.packet;
		b := ifx data[0] % 12 < 6 then rest else overlay(base, rest);
		same_bytes := b.count == base.count && memcmp(b.data, base.data, b.count) == 0;
		_, _, _, pok := e2e.parse_group_lms(b);
		took("packet parse", pok);
		c := s.chain;
		vok := e2e.group_lms_verify(*c, b);
		if took("packet verify", vok) oracle(same_bytes, "lms: a changed packet verified");
	}
}

// Keys and authority files that arrive from outside: key exports, recovery exports, device certificates and the
// authority log file. One identity and its files are made once (a few seconds of SLH-DSA), before the hang timer.
// Exports use scrypt at log2 N = 4: the mutated headers are clamped so a changed cost can't make an input slow,
// and a real file's cost field is only ever bounded by scrypt's own 1 GiB refusal.
Identity_Base :: struct {
	ready: bool;
	k: keys.Keypair;
	recovery, cert: []u8;
	log_body: []u8;
	cert_at: s64;
}
identity_base: Identity_Base;

identity_setup :: () {
	s := *identity_base;
	if s.ready return;
	s.k = keys.generate("Fuzz");
	s.recovery = keys.export_recovery(s.k, "pw", 4);
	s.cert_at = 1000000;
	s.cert = authority.issue_device_cert(s.k, .ED25519, array_view(s.k.exchange_pub, 0, 32), authority.CAP_ALLOWED, s.cert_at);
	oracle(s.cert.count > 0, "identity: no certificate");
	log, ok := authority.create(s.k, 9000000000);
	oracle(ok, "identity: no log");
	authority.add(*log, authority.address_entry(4, "203.0.113.7:4433"));
	oracle(authority.sign(*log, s.k.signing, .Signing, 9000000000), "identity: no second checkpoint");
	s.log_body = array_copy(authority.update(*log, 0));
	s.ready = true;
}

// A copy of an export with its scrypt cost clamped, so a mutated header can't ask for a gigabyte.
clamp_export :: (b: []u8) -> []u8 {
	if b.count > keys.EXPORT_HEAD {
		if b[41] > 6 b[41] = 4;
		if b[42] > 8 b[42] = 8;
		if b[43] > 2 b[43] = 1;
	}
	return b;
}

run_import_keypair :: (data: []u8) {
	identity_setup();
	s := *identity_base;
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	mode := data[0] % 3;
	if mode == 0 {
		k, extra, err := keys.import_keypair(clamp_export(array_copy(rest,, temp)), "pw");
		if took("raw", !err) { keys.free_keypair(*k); array_free(extra); }
	} else if mode == 1 {
		// The extra bytes round trip, and a wrong passphrase gets nothing.
		file := keys.export_keypair(s.k, rest, "pw", 4);
		k, extra, err := keys.import_keypair(file, "pw");
		if took("round trip", !err) {
			oracle(memcmp(k.root.data, s.k.root.data, 32) == 0 && extra.count == rest.count && memcmp(extra.data, rest.data, rest.count) == 0, "import_keypair: the export came back changed");
			keys.free_keypair(*k);
			array_free(extra);
		} else oracle(false, "import_keypair: our own export didn't open: %", err);
		_, _, err = keys.import_keypair(file, "pw2");
		oracle(err != "", "import_keypair: a wrong passphrase opened the file");
		array_free(file);
	} else {
		file := keys.export_keypair(s.k, .[], "pw", 4);
		changed := overlay(file, rest);
		clamp_export(changed);
		same_bytes := memcmp(changed.data, file.data, file.count) == 0;
		k, extra, err := keys.import_keypair(changed, "pw");
		if took("changed", !err) { oracle(same_bytes, "import_keypair: a changed export opened"); keys.free_keypair(*k); array_free(extra); }
		array_free(file);
	}
}

run_import_recovery :: (data: []u8) {
	identity_setup();
	s := *identity_base;
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	mode := data[0] % 3;
	probe := s.k;
	crypto.zero(*probe.recovery);
	probe.has_recovery = false;
	other := probe;
	other.recovery_pub[0] ^= 1;
	if mode == 0 {
		err := keys.import_recovery(*probe, clamp_export(array_copy(rest,, temp)), "pw");
		took("raw", !err);
	} else if mode == 1 {
		// Another identity's key refuses the file, however the passphrase goes.
		err := keys.import_recovery(*other, s.recovery, "pw");
		oracle(err != "", "import_recovery: a file opened for an identity it isn't from");
		err = keys.import_recovery(*probe, s.recovery, "wrong");
		oracle(err != "" && !probe.has_recovery, "import_recovery: a wrong passphrase opened the file");
		err = keys.import_recovery(*probe, s.recovery, "pw");
		took("real", !err);
		oracle(!err && probe.has_recovery && memcmp(probe.recovery.data, s.k.recovery.data, 64) == 0, "import_recovery: the real file didn't give the key back");
	} else {
		changed := overlay(s.recovery, rest);
		clamp_export(changed);
		same_bytes := memcmp(changed.data, s.recovery.data, changed.count) == 0;
		err := keys.import_recovery(*probe, changed, "pw");
		if took("changed", !err) oracle(same_bytes, "import_recovery: a changed export opened");
	}
}

run_verify_device_cert :: (data: []u8) {
	identity_setup();
	s := *identity_base;
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	b := ifx data[0] % 2 == 0 then rest else overlay(s.cert, rest);
	same_bytes := b.count == s.cert.count && memcmp(b.data, s.cert.data, b.count) == 0;
	_, _, _, pr := authority.parse_device_cert(b);
	took("parse", pr == .Ok);
	now := s.cert_at + cast(s64) data[0] * 3600 * 1000;
	c, r := authority.verify_device_cert(b, s.k.root, s.k.signing_pub, now);
	if took("verify", r == .Ok) {
		oracle(same_bytes, "verify_device_cert: a changed certificate verified");
		oracle(c.capabilities & ~cast(u32) authority.CAP_ALLOWED == 0 && c.expiry - c.issued <= authority.DEVICE_MAX_LIFETIME && c.expiry > now, "verify_device_cert: a verified certificate breaks its own rules");
	}
}

// The authority log file. Mode 0: raw bytes as the file. Mode 1: the bytes framed as a valid file (magic and
// hash), so the update parser and checker see them. Mode 2: the real log with bytes changed and the hash fixed.
// The DHT's wire parser and request handler. The bases are one valid message of each type, a Store of a real
// signed checkpoint among them; byte 0 picks the base and how the rest changes it (raw bytes, or patches).
dht_base: [..][]u8;
dht_node: dht.Node;
dht_clock :: () -> s64 { return 1000000; }
dht_setup :: () {
	if dht_base.count return;
	identity_setup();
	s := *identity_base;
	dht.start(*dht_node, s.k.root, 0, .{family = 4, port = 4000}, .{}, 0);
	dht_node.clock = dht_clock;
	dht_node.limits.sender_burst, dht_node.limits.sender_items, dht_node.limits.sender_bytes = 0, 0, 0; // The fuzzer stores from one claimed sender at a frozen clock.
	from := dht.Contact.{s.k.root, 0, .{family = 4, port = 4001}};
	from.root[0] ^= 1;
	for t: 0..9 {
		m: dht.Message;
		m.from = from;
		m.target = s.k.root;
		m.kind = ifx t % 2 then .Chunk else .Record;
		m.contact_count = 2;
		m.contacts[0], m.contacts[1] = from, from;
		m.record = .{s.k.root, dht.CHECKPOINT_TAG, 2, 8000000000, s.log_body};
		m.chunk = s.log_body;
		m.has_value = true;
		m.type = .Ping;
		if t == 8 m.type = .Find_Node;
		if t == 9 m.type = .Pong;
		if t == 2 m.type = .Find_Value;
		if t == 3 m.type = .Store;
		if t == 4 m.type = .Value;
		if t == 5 m.type = .Nodes;
		if t == 6 m.type = .Store;
		if t == 7 m.type = .Stored;
		if m.type == .Store m.kind = ifx t == 3 then .Record else .Chunk;
		array_add(*dht_base, array_copy(dht.encode(*m)));
	}
}

run_dht :: (data: []u8) {
	dht_setup();
	if data.count < 2 return;
	base := dht_base[data[0] % dht_base.count];
	rest := array_view(data, 2, data.count - 2);
	b := ifx data[1] % 3 == 0 then rest else overlay(base, rest);
	m, ok := dht.parse(b);
	if took("parse", ok) {
		again := dht.encode(*m);
		oracle(again.count == b.count && memcmp(again.data, b.data, b.count) == 0, "dht: a parsed message doesn't encode back to its bytes");
	}
	resp := dht.handle(*dht_node, b);
	if took("handled", resp.count > 0) {
		r, rok := dht.parse(resp);
		oracle(rok && r.type == cast(dht.Type) (cast(u8) m.type | 0x80), "dht: the handler's answer doesn't parse as its request's response");
	}
}

// witness_resolver is a resolver that watches one fixed identity, so notices for it reach the follower.
witness_resolver: relay.Resolver;

run_witness :: (data: []u8) {
	if !witness_resolver.watches.count { z: [32]u8; relay.watch(*witness_resolver, z); }
	ev, ok := witness.decode_evidence(data);
	if took("evidence", ok) {
		again := witness.encode_evidence(ev);
		oracle(again.count == data.count && memcmp(again.data, data.data, data.count) == 0, "witness: decoded evidence doesn't encode back to its bytes");
	}
	w: witness.Witness;
	took("gossip", witness.gossip_apply(*w, data) != .Invalid);
	r := relay.resolver_notice(*witness_resolver, data, 1000);
	took("notice", r != .Invalid);
}

// A prekey directory bundle (e2e.parse_bundle2): raw bytes, or a real signed bundle with bytes changed, which must verify
// only when it is byte for byte the original. What parses must also yield a Hello that parses.
bundle_base: []u8;
directory_bundle_setup :: () {
	suite2_packets_setup();
	if bundle_base.count return;
	me := e2e.identity_v2_of(*suite2_base.key);
	sets: [..][]u8;
	sets.allocator = temp;
	for 0..1 {
		signed, priv, ok := e2e.make_signed_set(me, e2e.unix_seconds() + 3600);
		oracle(ok, "directory_bundle: no set");
		crypto.zero(*priv);
		array_add(*sets, signed);
	}
	bundle, ok := e2e.make_bundle2(me, 7, e2e.unix_seconds() * 1000 + 1800000, sets, e2e.MAX_HANDSHAKE);
	oracle(ok, "directory_bundle: no bundle");
	bundle_base = array_copy(bundle);
}

run_directory_bundle :: (data: []u8) {
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	b := ifx data[0] % 2 == 0 then rest else overlay(bundle_base, rest);
	same_bytes := b.count == bundle_base.count && memcmp(b.data, bundle_base.data, b.count) == 0;
	r, ok := e2e.parse_bundle2(b, e2e.unix_seconds() * 1000);
	if took("bundle", ok) {
		oracle(same_bytes, "directory_bundle: a changed bundle verified");
		oracle(r.count >= 1 && r.count <= e2e.BUNDLE_MAX_SETS && r.expiry > 0, "directory_bundle: a parsed bundle breaks its own rules");
		p: e2e.Packet;
		oracle(e2e.bundle2_hello(*r, 0, *p), "directory_bundle: no Hello from a verified bundle");
		_, hok := e2e.parse_hello2(e2e.bytes(*p), 0);
		oracle(hok, "directory_bundle: the Hello of a verified bundle doesn't parse");
	}
}

// The About Me line that names a root (keydir.fingerprint_root), read from a stranger's bio. Raw, or overlaid on a bio that
// holds a good line. Whatever it accepts must be a root whose own line is in the text.
fingerprint_base: []u8;

run_fingerprint :: (data: []u8) {
	if !data.count return;
	if !fingerprint_base.count {
		good: [32]u8;
		for 0..31 good[it] = xx (it * 7 + 3);
		fingerprint_base = array_copy(cast([]u8) tprint("a bio: % and more", keydir.fingerprint_line(good)),, context.default_allocator);
	}
	rest := array_view(data, 1, data.count - 1);
	b := ifx data[0] % 2 == 0 then rest else overlay(fingerprint_base, rest);
	root, ok := keydir.fingerprint_root(cast(string) b);
	if took("fingerprint", ok) {
		line := keydir.fingerprint_line(root);
		oracle(contains(cast(string) b, line), "fingerprint: an accepted root's own line isn't in the text");
		again, aok := keydir.fingerprint_root(line);
		oracle(aok && memcmp(again.data, root.data, 32) == 0, "fingerprint: a line doesn't read back as its root");
	}
}

// Delegated names (src/names). The first byte picks the parser: a label, a path, a delegation overlaid on a
// well-formed unsigned one (so the accepting path is reachable), or a packed grant with its log.
names_template: []u8;

run_names :: (data: []u8) {
	if !names_template.count {
		z: [32]u8;
		names_template = names.delegation_body(z, .BLINCS_128, 1, .{label = "community", delegable = true, depth = 2, types = names.REC_ALL, seq = 1, issued = 1000, expiry = 2000});
	}
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	mode := data[0] % 4;
	if mode == 0 {
		label, e := names.normalize_label(cast(string) rest);
		if took("label", e == .None) {
			again, e2 := names.normalize_label(label);
			oracle(e2 == .None && again == label && label.count <= names.MAX_LABEL, "names: a folded label folds to something else");
			for 0..label.count - 1 oracle(label[it] != #char "/", "names: a label holds a slash");
			names.label_flags(label);
		}
	} else if mode == 1 {
		p, r := names.normalize_path(cast(string) rest);
		if took("path", r == .Ok) {
			again, r2 := names.normalize_path(p);
			oracle(r2 == .Ok && again == p, "names: a folded path folds to something else");
		}
		if rest.count > 2 names.confusable(cast(string) array_view(rest, 0, rest.count / 2), cast(string) array_view(rest, rest.count / 2, rest.count - rest.count / 2));
	} else if mode == 2 {
		d, body, sig, r := names.parse_delegation(overlay(names_template, rest));
		if took("delegation", r == .Ok) {
			l, e := names.normalize_label(d.label);
			oracle(e == .None && l == d.label && d.depth <= names.MAX_DEPTH && (d.delegable || d.depth == 0) && d.expiry > d.issued, "names: a parsed delegation breaks its own rules");
			oracle(body.count + sig.count == names_template.count, "names: a parsed delegation has the wrong size");
		}
	} else {
		a, b, ok := names.unpack_proof(rest);
		if took("proof", ok) {
			again := names.pack_proof(a, b);
			oracle(again.count == rest.count && memcmp(again.data, rest.data, rest.count) == 0, "names: a packed grant doesn't pack back to its bytes");
		}
		z: [32]u8;
		_, r := names.check_proof(rest, z, 0, 1500);
		oracle(r != .Ok, "names: junk verified as a grant");
	}
}

// A hosted server's root invites and chain records (src/serve root.jai, signed.jai). The first byte picks the parser:
// an invite (raw, or overlaid on a well-formed one), a chain record overlaid on a well-formed unsigned one, or a message
// signature checked against a chain with a made-up key.
hosted_invite: string;
hosted_record: []u8;

// The anchor and name an invite carries (serve.invite_name), and the root form (serve.parse_invite_root): raw text, or a real
// named invite with bytes changed. What reads must write back to something that reads the same.
named_invite: string;

run_invite_name :: (data: []u8) {
	if !named_invite.count {
		root: [32]u8;
		anchor: [32]u8;
		for 0..31 { root[it] = xx (it + 1); anchor[it] = xx (it * 5 + 2); }
		named_invite = serve.invite_url_named(serve.invite_url_root(root, "127.0.0.1", 7000, "code123"), anchor, "alice/chat%x", context.default_allocator);
	}
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	text := cast(string) ifx data[0] % 2 == 0 then rest else overlay(cast([]u8) named_invite, rest);
	anchor, path, ok := serve.invite_name(text);
	if took("invite_name", ok) {
		oracle(path.count > 0, "invite_name: accepted an empty name");
		back, back_path, bok := serve.invite_name(serve.invite_url_named("fc://x/y?hint=h:1", anchor, path));
		oracle(bok && memcmp(back.data, anchor.data, 32) == 0 && back_path == path, "invite_name: a name doesn't read back as itself");
	}
	inv, rok := serve.parse_invite_root(text);
	if took("invite_root", rok) {
		oracle(inv.has_root && inv.port > 0 && inv.port < 65536 && inv.id_hex.count == 64 && inv.code.count <= 64, "invite_root: a parsed invite breaks its own rules");
	}
}

// Public server listings (src/listing, Federation 7). The first byte picks: a listing body (raw, or overlaid on a well-formed
// one), a whole value (body, signature, log update) overlaid on a well-formed one with a junk signature, a pointer overlaid on
// one that carries its work, or two sets of pointers merged.
listing_body: []u8;
listing_value: []u8;
listing_pointer: [listing.POINTER_BYTES]u8;
listing_bucket: [32]u8;

run_listing :: (data: []u8) {
	if !listing_body.count {
		listing.register_tags();
		z: [32]u8;
		spec: listing.Spec;
		spec.name, spec.description, spec.invite, spec.tags, spec.members, spec.seq = "Alpha", "A server about chess.", "fc://aa/code", .["chess", "go"], 12, 1000;
		listing_body = array_copy(listing.listing_body(z, spec),, context.default_allocator);
		v: [..]u8;
		v.allocator = context.default_allocator;
		for 0..3 array_add(*v, xx ((listing_body.count >> (8 * it)) & 0xff));
		array_add(*v, ..listing_body);
		for 0..authority.BLINCS_SIG - 1 array_add(*v, xx (it * 3));
		for 0..99 array_add(*v, xx it);
		listing_value = v;
		listing_bucket = listing.bucket_root("chess", 1);
		listing_pointer = listing.make_pointer(listing_bucket, z, 1000);
	}
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	mode := data[0] % 5;
	if mode == 0 || mode == 1 {
		body := ifx mode == 0 then rest else overlay(listing_body, rest);
		l, ok := listing.parse_body(body);
		if took("body", ok) {
			again := listing.listing_body(l.root, l.spec);
			oracle(again.count == body.count && memcmp(again.data, body.data, body.count) == 0, "listing: a parsed body doesn't encode back to its bytes");
			oracle(listing.spec_ok(l.spec), "listing: a parsed body breaks its own rules");
		}
	} else if mode == 2 {
		z: [32]u8;
		_, r := listing.check_value(overlay(listing_value, rest), z, 5000 * 1000);
		took("value", r == .Ok);
		took("value_body", r != .Malformed);
		_, r2 := listing.check_value(rest, z, 5000 * 1000);
		took("raw_value", r2 != .Malformed);
	} else if mode == 3 {
		e := overlay(listing_pointer, rest);
		expiry, weight := listing.pointer_check(e, listing_bucket, 2000 * 1000);
		if took("pointer", expiry != 0) oracle(weight >= listing.DIFFICULTY && expiry > 0, "listing: an accepted pointer has too little work");
	} else {
		st := dht.set_of(listing.INDEX_TAG);
		half := rest.count / 2;
		pointer := array_view(listing_pointer, 0, listing.POINTER_BYTES);
		a, b: [..]u8;
		a.allocator, b.allocator = temp, temp;
		array_add(*a, ..pointer);
		array_add(*a, ..overlay(pointer, array_view(rest, 0, half)));
		array_add(*b, ..overlay(pointer, array_view(rest, half, rest.count - half)));
		array_add(*b, ..pointer);
		m := dht.set_merge(st, listing_bucket, a, b, 2000 * 1000);
		oracle(m.count % st.entry_size == 0 && m.count <= st.entry_size * st.max_entries, "listing: a merged set breaks its size rules");
		again := dht.set_merge(st, listing_bucket, m, m, 2000 * 1000);
		oracle(again.count == m.count && memcmp(again.data, m.data, m.count) == 0, "listing: merging a set with itself changes it");
		took("merge", m.count > 0);
	}
}

run_hosted_root :: (data: []u8) {
	if !hosted_record.count {
		hosted_invite = tprint("fc://%/code123?hint=127.0.0.1:7000", hex_of(.[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32]));
		hosted_invite = copy_string(hosted_invite,, context.default_allocator);
		rec: [..]u8;
		rec.allocator = context.default_allocator;
		array_add(*rec, 1);
		for 0..serve.CHAIN_HEAD - 2 array_add(*rec, xx it);
		for 0..crypto.BLINCS_SIGNATURE_BYTES - 1 array_add(*rec, xx (it * 7));
		for 0..3 array_add(*rec, xx ifx it == 0 then 8 else 0);
		for 0..7 array_add(*rec, xx (it + 99));
		hosted_record = rec;
	}
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	mode := data[0] % 4;
	if mode == 0 || mode == 1 {
		text := ifx mode == 0 then cast(string) rest else cast(string) overlay(cast([]u8) hosted_invite, rest);
		inv, ok := serve.parse_invite(text);
		if took("invite", ok) && inv.has_root {
			oracle(inv.host && inv.port > 0 && inv.port < 65536 && inv.id_hex.count == 64, "hosted: a parsed root invite has no usable address");
			again := serve.invite_url_root(inv.root, inv.host, inv.port, inv.code);
			inv2, ok2 := serve.parse_invite(again);
			oracle(ok2 && inv2.has_root && memcmp(inv2.root.data, inv.root.data, 32) == 0 && inv2.port == inv.port && inv2.host == inv.host, "hosted: a root invite doesn't parse back to itself");
		}
	} else if mode == 2 {
		rec := overlay(hosted_record, rest);
		c, sig, log, ok := serve.parse_chain_record(rec);
		took("chain record", ok);
		z: [32]u8;
		_, good := serve.verify_chain_record(rec, z, 1000);
		oracle(!good, "hosted: junk verified as a chain record");
	} else {
		cc: serve.Chain_Cache;
		c: serve.Chain;
		for 0..c.id.count - 1 c.id[it] = xx it;
		for 0..c.pub.count - 1 c.pub[it] = xx (it * 3);
		c.expiry = 10000;
		serve.cache_add(*cc, c);
		sig: [..]u8;
		sig.allocator = temp;
		array_add(*sig, ..rest);
		while sig.count < crypto.LMS_SIGNATURE_BYTES array_add(*sig, 0);
		v := serve.check_message(*cc, c.id, cast(int) data[0] * 4, sig, rest, c.author, 1000);
		took("message", v != .Pending);
		oracle(v != .Verified, "hosted: junk verified as a signed message");
		array_free(cc.chains);
	}
}

hex_of :: (b: []u8) -> string { return serve.hex(b); }

// The fc/2 handshake's parsers (serve.hs1_parse, login_parse, bind_parse), which need no TLS session. The first byte picks one;
// the rest is raw text, or damage overlaid on a good body so the accepting path stays reachable.
fc2_bases: [3]string;
run_fc2_handshake :: (data: []u8) {
	if !data.count return;
	if !fc2_bases[0] {
		id: [32]u8;
		for 0..31 id[it] = xx (it + 1);
		h := hex_of(id);
		shares := base64_encode(cast(string) NewArray(suite2.SHARES_BYTES, u8,, temp));
		fc2_bases[0] = copy_string("{\"proto\": 2, \"client\": \"fastcord/1.2.3\"}",, context.default_allocator);
		fc2_bases[1] = copy_string(tprint("{\"proto\": 2, \"root\": \"%\", \"signing_pub\": \"%\", \"proof\": [\"%\", \"%\"], \"sig\": \"AAAA\", \"shares\": \"%\", \"name\": \"Zed\", \"code\": \"abc\", \"bind\": \"root\"}", h, h, h, h, shares),, context.default_allocator);
		fc2_bases[2] = copy_string(tprint("{\"mac\": \"%\"}", h),, context.default_allocator);
	}
	which := data[0] % 3;
	rest := array_view(data, 1, data.count - 1);
	body := cast(string) ifx data[0] / 3 % 2 == 0 then rest else overlay(cast([]u8) fc2_bases[which], rest);
	if which == 0 {
		r, ok := serve.hs1_parse(body);
		if took("hs1", ok) oracle(r.client.count <= 64, "fc2: a client name over 64 bytes was kept");
	} else if which == 1 {
		hs := data[0] / 6 % 2 == 0;
		r, ok := serve.login_parse(body, hs);
		took("login_json", r.json);
		if took("login", ok) {
			oracle(r.json, "fc2: a login parsed without being JSON");
			oracle(!r.suite2_login || r.update.count > 0, "fc2: a suite 2 login parsed with no log");
		}
	} else {
		_, _, ok := serve.bind_parse(hex_of(.[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32]), body);
		took("bind", ok);
		_, _, ok = serve.bind_parse(body, fc2_bases[2]);
		took("bind_token", ok);
	}
}

run_read_log :: (data: []u8) {
	identity_setup();
	s := *identity_base;
	if !data.count return;
	rest := array_view(data, 1, data.count - 1);
	mode := data[0] % 3;
	body: []u8;
	if mode == 1 body = rest;
	else if mode == 2 body = overlay(s.log_body, rest);
	file: []u8;
	if mode == 0 file = rest;
	else {
		file = NewArray(8 + body.count + 32, u8,, temp);
		memcpy(file.data, authority.LOG_MAGIC.data, 8);
		memcpy(file.data + 8, body.data, body.count);
		h := crypto.blake3(array_view(file, 0, 8 + body.count));
		memcpy(file.data + 8 + body.count, h.data, 32);
	}
	dir := "build/fuzz_inputs/authority_log";
	make_directory_if_it_does_not_exist(dir, recursive = true);
	name := tprint("%/%.log", dir, keys.root_hex(s.k.root));
	file_delete(tprint("%/copy/%.log", dir, keys.root_hex(s.k.root)));
	oracle(write_entire_file(name, file.data, file.count), "authority_log: can't write the scratch file");
	log, st := authority.read_log(dir, s.k.root);
	if took("read", st == .Ok) {
		again := authority.update(*log, 0);
		if mode != 0 oracle(again.count == body.count && memcmp(again.data, body.data, body.count) == 0, "authority_log: a loaded log doesn't encode back to its bytes");
		if mode == 2 oracle(body.count == s.log_body.count && memcmp(body.data, s.log_body.data, body.count) == 0, "authority_log: a changed log loaded");
		authority.free_log(*log);
	}
}

run_fc_text :: (data: []u8) {
	p, ok := fc_text.decode(cast(string) data);
	if !took("decode", ok) return;
	oracle(fc_text.encode(p) == cast(string) data, "fc_text: more than one text form of a packet");
}

run_authority :: (data: []u8) {
	c, ok := authority.decode_checkpoint(data);
	if took("checkpoint", ok) {
		b := authority.encode_checkpoint(c);
		oracle(memcmp(b.data, data.data, b.count) == 0, "authority: a checkpoint's round trip changed it");
	}
	root: [32]u8;
	_, ok = authority.load(root, data);
	took("log", ok);
	_, ok = keys.decode(data);
	took("key", ok);
}

run_altsvc :: (data: []u8) {
	took("parse", altsvc.parse(cast(string) data).count > 0);
}

// A stream that reads the input and swallows what's written, so a client's request goes nowhere and the
// parser sees the whole input. No pipe: a write to a closed one fails before anything is parsed.
Memory_Stream :: struct { rest: []u8; chunk: int; }
memory_stream :: (data: []u8, chunk: int) -> netio.Stream {
	m := New(Memory_Stream,, temp);
	m.* = .{data, chunk};
	read :: (p: *void, dst: []u8) -> int, netio.Error {
		m := cast(*Memory_Stream) p;
		if !m.rest.count return 0, .Closed;
		n := min(dst.count, m.rest.count);
		if m.chunk n = min(n, m.chunk);
		memcpy(dst.data, m.rest.data, n);
		m.rest.data += n;
		m.rest.count -= n;
		return n, .None;
	}
	write :: (p: *void, src: []u8) -> netio.Error { return .None; }
	close :: (p: *void) {}
	return .{data = m, read = read, write = write, close = close};
}

run_http :: (data: []u8) {
	a := memory_stream(data, ifx data.count && data[0] & 1 then 1 else 0);
	h: http.H1_Conn;
	http.h1_init(*h, a);
	req := http.Request.{method = "GET", path = "/", authority = "x"};
	resp, err := http.h1_round_trip(*h, req);
	took("response", err == .None);
	http.h1_destroy(*h);
}

run_http_request :: (data: []u8) {
	a := memory_stream(data, 0);
	h: http.H1_Conn;
	http.h1_init(*h, a);
	req, err := http.h1_read_request(*h);
	if took("request", err == .None) http.request_destroy(*req);
	http.h1_destroy(*h);
}

run_ws :: (data: []u8) {
	a := memory_stream(data, 0);
	c := http.ws_attach(a);
	msg: [..]u8;
	for 1..32 {
		_, err := http.ws_recv(c, *msg);
		if !took("message", err == .None) break;
	}
	array_free(msg);
	http.ws_destroy(c);
}

run_page :: (data: []u8) {
	serve.scan_page(cast(string) data);
}

run_url :: (data: []u8) {
	text := cast(string) data;
	_, ok := serve.parse_url(text);
	took("url", ok);
	_, ok = dc.parse_http_date(text);
	took("date", ok);
	_, ok = dc.parse_proxy_url(text);
	took("proxy", ok);
	_, ok = serve.parse_iso(text);
	took("iso", ok);
	_, ok = serve.parse_invite(text);
	took("invite", ok);
}

// A model's text, as clean_text leaves it: idempotent (so valid UTF-8, since a bad byte would be replaced
// again), no control bytes, no leading, trailing or doubled spaces.
run_stt_text :: (data: []u8) {
	out := stt.clean_text(cast(string) data);
	took("clean", out.count > 0);
	oracle(stt.clean_text(out) == out, "stt: clean_text isn't idempotent on \"%\"", out);
	for i: 0..out.count-1 {
		c := out[i];
		oracle(c >= 0x20 && c != 0x7F, "stt: control byte % left", c);
		oracle(c != #char " " || (i > 0 && i < out.count - 1 && out[i - 1] != #char " "), "stt: stray space in \"%\"", out);
	}
}

// Speakers' frames into the segmenter: loud, quiet, silent and odd lengths, odd channel counts, more
// speakers than it keeps, recording on and off, and stopping and starting. No model is loaded, so the
// worker only cuts and drops; the backlog must stay under its cap and every line be one it can make.
run_stt :: (data: []u8) {
	g := Gen.{b = data};
	stt.configure("", .Whisper, true, pick(*g, 2) == 0);
	stt.set_active(true);
	frame: [5760 * 3]float32;
	while !done(*g) {
		k := pick(*g, 16);
		if k == 0 { stt.set_active(pick(*g, 2) == 0); continue; }
		if k == 1 { stt.configure_everyone(pick(*g, 2) == 0); continue; }
		channels := pick(*g, 4);
		n := ifx pick(*g, 4) then 960 else pick(*g, 5761);
		level := float32.[0, 0.0001, 0.01, 0.5, 1][pick(*g, 5)];
		for i: 0..n * max(channels, 1) - 1 frame[i] = ifx i & 1 then level else -level;
		took("frame", channels == 1 || channels == 2);
		stt.feed(cast(u64) pick(*g, 80), array_view(frame, 0, n * max(channels, 1)), channels, pick(*g, 3) != 0);
		_, backlog := stt.status();
		oracle(backlog >= 0 && backlog <= stt.MAX_BACKLOG_MS + stt.MAX_UTTERANCE_MS, "stt: backlog % ms", backlog);
	}
	stt.set_active(false);
	lines: [..]stt.Line;
	lines.allocator = temp;
	stt.take(*lines);
	for lines {
		oracle(!it.text, "stt: text with no model loaded");
		oracle(it.not_recordable || it.dropped_ms > 0, "stt: an empty line");
	}
}

// ---- The vault's primitives: scrypt and X-Wing HPKE ----

// scrypt's parameters come from a file the vault reads, so every shape is tried. A shape the wrapper
// should refuse must be refused, one it should take must work (the wrapper's memory sum against
// BoringSSL's own), and the result must match an independent ROMix below, at every output length.
run_scrypt :: (data: []u8) {
	g := Gen.{b = data};
	n := ifx pick(*g, 4) then 1 << pick(*g, ifx pick(*g, 2) then 12 else 33) else pick(*g, 70000);
	r := ifx pick(*g, 4) then 1 + pick(*g, 8) else pick(*g, 70);
	p := ifx pick(*g, 4) then 1 + pick(*g, 3) else pick(*g, 70);
	password := gen_bytes(*g, pick(*g, 80));
	salt := gen_bytes(*g, pick(*g, 40));
	out := NewArray(pick(*g, 200), u8,, temp);
	valid := n >= 2 && n <= 1 << 30 && !(n & (n - 1)) && r >= 1 && r <= 64 && p >= 1 && p <= 64 && !(r < 4 && n >= 1 << (16 * r)) && 128 * r * (n + p + 2) <= crypto.SCRYPT_MAX_MEM;
	if !took("valid", valid) {
		oracle(!crypto.scrypt(password, salt, n, r, p, out), "scrypt: took n=% r=% p=%", n, r, p);
		return;
	}
	if n * r * p > 1 << 18 return;  // Too slow to run per input.
	oracle(crypto.scrypt(password, salt, n, r, p, out), "scrypt: refused n=% r=% p=%", n, r, p);
	if !took("differential", n * r * p <= 1 << 13) return;
	want := NewArray(out.count, u8,, temp);
	scrypt_reference(password, salt, n, r, p, want);
	oracle(crypto.constant_time_equal(out, want), "scrypt: differs from the reference at n=% r=% p=% len=%", n, r, p, out.count);
	if out.count {
		short := NewArray(pick(*g, out.count), u8,, temp);
		oracle(crypto.scrypt(password, salt, n, r, p, short) && crypto.constant_time_equal(short, array_view(out, 0, short.count)), "scrypt: a shorter output isn't a prefix");
	}
}

hpke_keys: [2]struct { priv: [crypto.XWING_PRIVATE_BYTES]u8; pub: [crypto.XWING_PUBLIC_BYTES]u8; };
hpke_ready: bool;

// Every message seals and opens back, two seals of one message differ (a fresh encapsulation each), and
// whatever an attacker can change makes open fail: any bit, the length, the key, info, ad, or a splice of
// two messages' parts. Keys and garbage from the input never open anything and never crash.
run_hpke :: (data: []u8) {
	if !hpke_ready for * hpke_keys it.priv, it.pub = crypto.xwing_generate();
	hpke_ready = true;
	g := Gen.{b = data};
	while !done(*g) {
		k := pick(*g, 2);
		info := cast(string) gen_bytes(*g, pick(*g, 40));
		ad := gen_bytes(*g, pick(*g, 64));
		plain := gen_bytes(*g, ifx pick(*g, 8) then pick(*g, 300) else pick(*g, 70000));
		sealed := crypto.hpke_seal(hpke_keys[k].pub, info, ad, plain,, temp);
		oracle(sealed.count == plain.count + crypto.HPKE_OVERHEAD, "hpke: sealed % bytes into %", plain.count, sealed.count);
		opened, ok := crypto.hpke_open(hpke_keys[k].priv, info, ad, sealed,, temp);
		oracle(ok && crypto.constant_time_equal(opened, plain), "hpke: round trip of % bytes", plain.count);
		attack := pick(*g, 10);
		bad := array_copy(sealed,, temp);
		bad_info, bad_ad, bad_priv := info, ad, hpke_keys[k].priv;
		if attack == {
			case 0;
				i := pick(*g, bad.count);
				bad[i] ^= cast(u8) (1 << pick(*g, 8));
			case 1;
				bad.count = pick(*g, bad.count);
			case 2;
				bad = cast([]u8) join(cast(string) bad, cast(string) gen_bytes(*g, 1 + pick(*g, 40)),, temp);
			case 3;
				bad_priv = hpke_keys[1 - k].priv;
			case 4;
				memcpy(bad_priv.data, gen_bytes(*g, crypto.XWING_PRIVATE_BYTES).data, crypto.XWING_PRIVATE_BYTES);
				if crypto.constant_time_equal(bad_priv, hpke_keys[k].priv) continue;
			case 5;
				bad_info = join(info, cast(string) gen_bytes(*g, 1 + pick(*g, 8)),, temp);
				if info.count && pick(*g, 2) bad_info = slice(info, 0, pick(*g, info.count));
			case 6;
				bad_ad = cast([]u8) join(cast(string) ad, cast(string) gen_bytes(*g, 1 + pick(*g, 8)),, temp);
				if ad.count && pick(*g, 2) bad_ad = array_view(ad, 0, pick(*g, ad.count));
			case 7;
				// The same message sealed again: its encapsulation must differ, and won't open the first ciphertext.
				again := crypto.hpke_seal(hpke_keys[k].pub, info, ad, plain,, temp);
				oracle(!crypto.constant_time_equal(array_view(again, 0, 1120), array_view(sealed, 0, 1120)), "hpke: two seals share an encapsulation");
				memcpy(bad.data, again.data, 1120);
			case 8;
				// The public key with a bit changed (random bytes are never a valid ML-KEM key), or one of
				// the wrong length: refused, or sealed to a key that the original's private key can't open.
				pub: []u8;
				if pick(*g, 4) {
					pub = array_copy(hpke_keys[k].pub,, temp);
					pub[pick(*g, pub.count)] ^= cast(u8) (1 << pick(*g, 8));
				} else {
					pub = gen_bytes(*g, pick(*g, 2000));
				}
				s := crypto.hpke_seal(pub, info, ad, plain,, temp);
				if pub.count != crypto.XWING_PUBLIC_BYTES oracle(!s.count, "hpke: sealed to a % byte key", pub.count);
				else took("changed key seals", s.count > 0);
				if !s.count continue;
				bad = s;
			case 9;
				bad = gen_bytes(*g, pick(*g, 3000));
		}
		_, ok = crypto.hpke_open(bad_priv, bad_info, bad_ad, bad,, temp);
		oracle(!ok, "hpke: attack % opened", attack);
	}
}

// ---- The vault: items sealed to a public key, records boxed under item keys, a database that lies ----

vault_db: *e2e.Db;

Fz_Vault :: struct {
	v: vault.Vault;        // As made, with its true public key.
	password: string;
	params, wrapped: []u8; // Its slot as made.
}

Fz_Item :: struct {
	id: [16]u8;
	key: [32]u8;
	key_known: bool;   // A call's last write zeroes its key before the fuzzer sees it; its head gives it back.
	kind: u8;
	vault_i := -1;     // Until the item exists.
	now_vault, now_kind: int; // What its row says now.
	head: []u8;
	head_sealed: []u8;
	head_good: bool;   // False when sealed to a public key that wasn't the vault's.
	plain: [..][]u8;   // Each record as written, by seq.
	sealed: [..][]u8;  // Its sealed bytes as written, by seq.
	open: bool;
	item: vault.Item;  // While open.
	call: *vault.Call; // A call written through the app's jobs.
}

// Items and records are written through both the plain calls and the app's Write jobs while the database
// is edited under them: bytes flipped, rows swapped, moved, renumbered and deleted, public keys and slots
// replaced. The check reads the database back and asks the model one thing per row: are the bytes there
// now exactly what was written there? Those must open to exactly what was written, everything else must
// fail, and a failure or gap makes the item incomplete. unlock must tell a wrong password from a replaced
// public key, and a write must fail exactly when a row it needs is taken. The field codec round-trips.
run_vault :: (data: []u8) {
	if !vault_db {
		started := atomic_swap(*input_started, 0);
		defer atomic_swap(*input_started, started);
		push_allocator(context.default_allocator);
		vault_db = New(e2e.Db);
		vault_db.path = copy_string(":memory:");
		ok := e2e.open(vault_db);
		oracle(ok, "vault: can't open a database: %", vault_db.error);
	}
	db := vault_db.sql;
	for string.["vault", "key_slots", "vault_items", "vault_records"] sqlite.exec(db, tprint("DELETE FROM %;", it));
	g := Gen.{b = data};
	vs: [..]Fz_Vault;
	vs.allocator = temp;
	xs: [..]Fz_Item;
	xs.allocator = temp;
	while !done(*g) {
		op := pick(*g, 16);
		if op == {
			case 0;
				if vs.count == 3 continue;
				f := array_add(*vs);
				f.password = cast(string) gen_bytes(*g, pick(*g, 24));
				ok: bool;
				f.v, ok = vault.create(db, f.password, 1 + pick(*g, 4));
				oracle(ok, "vault: create failed");
				_, f.params, f.wrapped = fz_vault_now(db, f.v.id);
				oracle(f.params.count == keys.SLOT_PARAMS_BYTES && f.wrapped.count == keys.BOX_OVERHEAD + 32, "vault: a slot of % and % bytes", f.params.count, f.wrapped.count);
			case 1; #through;
			case 2;
				// An item through the plain calls, or a call through the app's jobs.
				v, found := vault.newest(db);
				vi := fz_vault_index(vs, v);
				oracle(found == (vs.count > 0) && (!found || vi >= 0), "vault: newest found % of % vaults", found, vs.count);
				x := array_add(*xs);
				x.open = true;
				if op == 2 {
					head := vault.Head.{fz_text(*g), fz_text(*g), fz_text(*g), fz_s64(*g)};
					x.call = vault.call_start(head);
					x.head = vault.encode_head(head,, temp);
					x.kind = vault.ITEM_TRANSCRIPT;
					continue;
				}
				x.open = found;
				if !found continue;
				x.kind = cast(u8) pick(*g, 256);
				x.head = gen_bytes(*g, pick(*g, 200));
				ok: bool;
				x.item, ok = vault.item_begin(db, v, x.kind, x.head);
				oracle(ok, "vault: item_begin failed");
				fz_item_made(db, vs, x, v, x.item.id, x.item.key, true);
			case 3;
				// An open item's next record, or a call's next lines (and sometimes its end).
				x := fz_pick(*g, xs, open = true);
				if !x continue;
				if !x.call {
					rec := ifx pick(*g, 2) then vault.encode_line(fz_line(*g),, temp) else gen_bytes(*g, pick(*g, 300));
					before := x.item.seq;
					taken := fz_taken(db, x.id, before, 1);
					ok := vault.item_append(db, *x.item, rec);
					oracle(ok == !taken, "vault: item_append got % with its row taken %", ok, taken);
					if ok { array_add(*x.plain, rec); fz_sealed_since(db, x, before); }
					continue;
				}
				lines: [..]vault.Line;
				lines.allocator = temp;
				for 1..pick(*g, 4) array_add(*lines, fz_line(*g));
				end_ms := ifx pick(*g, 3) == 0 then fz_s64(*g) | 1 else 0;
				c := x.call;
				was_begun, before := c.begun, c.item.seq;
				taken := was_begun && fz_taken(db, c.item.id, before, lines.count + cast(int) (end_ms != 0));
				v, any := vault.newest(db);
				w := vault.write(c, lines, end_ms);
				w.run(vault_db, w);
				if !was_begun && !lines.count oracle(w.ok && !c.begun, "vault: a call wrote % with nothing said", w.ok);
				else if !was_begun oracle(w.ok == any && c.begun == any, "vault: a call's first write got % with % vaults", w.ok, vs.count);
				else oracle(w.ok == !taken, "vault: a write got % with a row taken %", w.ok, taken);
				oracle(c.failed == !w.ok, "vault: a failed write left the call going");
				if w.ok && c.begun {
					if !was_begun fz_item_made(db, vs, x, v, c.item.id, c.item.key, !end_ms);
					for lines array_add(*x.plain, vault.encode_line(it,, temp));
					if end_ms array_add(*x.plain, vault.encode_line(.{kind = .End, at_ms = end_ms},, temp));
					fz_sealed_since(db, x, before);
				}
				vault.free_write(w);
				if !c.failed && !end_ms continue;
				vault.call_free(c);
				x.call = null;
				x.open = false;
			case 4;
				x := fz_pick(*g, xs, open = true);
				if !x || x.call continue;
				vault.item_close(*x.item);
				x.open = false;

			// The attacks: records, then heads, then vaults and slots.
			case 5;
				item, seq := fz_record_at(db, *g);
				if !item.count continue;
				b := fz_mangle(*g, fz_sealed_now(db, item, seq));
				sqlite.run(db, "UPDATE vault_records SET sealed = ? WHERE item = ? AND seq = ?;", b, item, seq);
			case 6;
				// Two records trade places.
				a, sa := fz_record_at(db, *g);
				b, sb := fz_record_at(db, *g);
				if !a.count continue;
				ba, bb := fz_sealed_now(db, a, sa), fz_sealed_now(db, b, sb);
				sqlite.run(db, "UPDATE vault_records SET sealed = ? WHERE item = ? AND seq = ?;", bb, a, sa);
				sqlite.run(db, "UPDATE vault_records SET sealed = ? WHERE item = ? AND seq = ?;", ba, b, sb);
			case 7;
				// A record renumbered, or moved to another item, where the row is free.
				item, seq := fz_record_at(db, *g);
				if !item.count continue;
				to := item;
				o := fz_pick(*g, xs);
				if pick(*g, 2) && o && o.vault_i >= 0 to = array_copy(o.id,, temp);
				sqlite.run(db, "UPDATE OR IGNORE vault_records SET item = ?, seq = ? WHERE item = ? AND seq = ?;", to, pick(*g, 12), item, seq);
			case 8;
				item, seq := fz_record_at(db, *g);
				if item.count sqlite.run(db, "DELETE FROM vault_records WHERE item = ? AND seq = ?;", item, seq);
			case 9;
				x := fz_pick(*g, xs);
				if !x || x.vault_i < 0 continue;
				id: []u8 = x.id;
				b := fz_mangle(*g, fz_head_now(db, x.id));
				sqlite.run(db, "UPDATE vault_items SET head = ? WHERE id = ?;", b, id);
			case 10;
				// Two heads trade places.
				a, b := fz_pick(*g, xs), fz_pick(*g, xs);
				if !a || a.vault_i < 0 || b.vault_i < 0 continue;
				ha, hb := fz_head_now(db, a.id), fz_head_now(db, b.id);
				ia, ib: []u8 = a.id, b.id;
				sqlite.run(db, "UPDATE vault_items SET head = ? WHERE id = ?;", hb, ia);
				sqlite.run(db, "UPDATE vault_items SET head = ? WHERE id = ?;", ha, ib);
			case 11;
				// An item's kind changed, or the item moved to another vault.
				x := fz_pick(*g, xs);
				if !x || x.vault_i < 0 continue;
				id: []u8 = x.id;
				if pick(*g, 2) {
					x.now_kind = pick(*g, 300);
					sqlite.run(db, "UPDATE vault_items SET kind = ? WHERE id = ?;", x.now_kind, id);
				} else {
					x.now_vault = pick(*g, vs.count);
					to: []u8 = vs[x.now_vault].v.id;
					sqlite.run(db, "UPDATE vault_items SET vault = ? WHERE id = ?;", to, id);
				}
			case 12;
				// A vault's public key replaced with another's, or its own put back, so new items go to that key.
				if !vs.count continue;
				a, b := *vs[pick(*g, vs.count)], *vs[pick(*g, vs.count)];
				id, pub: []u8 = a.v.id, b.v.pub;
				sqlite.run(db, "UPDATE vault SET pub = ? WHERE id = ?;", pub, id);
			case 13;
				// A slot's version, salt or wrapped key changed, or put back. Never its cost, which could take seconds.
				if !vs.count continue;
				f := *vs[pick(*g, vs.count)];
				params, wrapped := array_copy(f.params,, temp), array_copy(f.wrapped,, temp);
				i := pick(*g, 17 + wrapped.count);
				if i < 17 params[ifx i then 3 + i else 0] ^= cast(u8) (1 << pick(*g, 8));
				else wrapped[i - 17] ^= cast(u8) (1 << pick(*g, 8));
				if pick(*g, 4) == 0 params, wrapped = f.params, f.wrapped;
				store := cast([]u8) join("vault ", to_string(f.v.id.data, 16),, temp);
				sqlite.run(db, "UPDATE key_slots SET params = ?, wrapped = ? WHERE store = ?;", params, wrapped, store);
			case 14;
				fz_codec(*g);
			case 15;
				fz_vault_check(db, vs, xs);
		}
	}
	fz_vault_check(db, vs, xs);
	for xs if it.call vault.call_free(it.call);
}

fz_vault_check :: (db: *sqlite.DB, vs: []Fz_Vault, xs: []Fz_Item) {
	for f, fi: vs {
		pub_now, params_now, wrapped_now := fz_vault_now(db, f.v.id);
		oracle(pub_now.count == crypto.XWING_PUBLIC_BYTES, "vault: a public key of % bytes", pub_now.count);
		slot_good := crypto.constant_time_equal(params_now, f.params) && crypto.constant_time_equal(wrapped_now, f.wrapped);
		pub_good := crypto.constant_time_equal(pub_now, f.v.pub);
		v := f.v;
		memcpy(v.pub.data, pub_now.data, pub_now.count);
		want := ifx !slot_good then vault.Unlock_Result.Wrong_Password else ifx pub_good then .Ok else .Changed;
		seed, got := vault.unlock(db, v, f.password);
		defer crypto.zero(*seed);
		oracle(got == want, "vault: unlock got %, want %", got, want);
		took("unlock", got == .Ok);
		_, wrong := vault.unlock(db, v, join(f.password, "!",, temp));
		oracle(wrong == .Wrong_Password, "vault: a wrong password got %", wrong);
		if got != .Ok continue;
		listed, ok := vault.items(db, f.v,, temp);
		oracle(ok, "vault: items failed");
		n := 0;
		for xs if it.vault_i >= 0 && it.now_vault == fi && it.now_kind <= 255 n += 1;
		oracle(listed.count == n, "vault: % items listed, % in the vault", listed.count, n);
		for row: listed {
			x := fz_item_of(xs, row.id);
			oracle(x && x.now_vault == fi && row.kind == x.now_kind, "vault: a listed item isn't this vault's");
			key, head, opened := vault.item_open(db, f.v, seed, row,, temp);
			want := x.head_good && x.vault_i == fi && x.now_kind == x.kind && crypto.constant_time_equal(fz_head_now(db, x.id), x.head_sealed);
			oracle(opened == want, "vault: a head opened %, want %", opened, want);
			if !took("head", opened) continue;
			oracle(crypto.constant_time_equal(head, x.head), "vault: a head opened to other bytes");
			if x.key_known oracle(crypto.constant_time_equal(key, x.key), "vault: a head opened to another key");
			x.key, x.key_known = key, true;
		}
	}
	for * x: xs {
		if x.vault_i < 0 || !x.key_known continue;
		got, complete := vault.records(db, x.id, x.key,, temp);
		all := true;
		for r: got {
			want := r.seq >= 0 && r.seq < x.sealed.count && crypto.constant_time_equal(fz_sealed_now(db, x.id, r.seq), x.sealed[r.seq]);
			oracle(r.ok == want, "vault: record % opened %, want %", r.seq, r.ok, want);
			if r.ok oracle(crypto.constant_time_equal(r.plain, x.plain[r.seq]), "vault: record % opened to other bytes", r.seq);
			all &&= r.ok && r.seq == it_index;
		}
		oracle(complete == all, "vault: complete is %, want %", complete, all);
		took("complete", complete && got.count == x.plain.count);
	}
}

// fz_codec: a Line round-trips, with unknown fields spliced in anywhere; random bytes never crash the
// readers, and whatever fields() takes is exactly its own framing.
fz_codec :: (g: *Gen) {
	l := fz_line(g);
	b := vault.encode_line(l,, temp);
	fs, ok := vault.fields(b);
	oracle(ok, "vault: an encoded line won't split");
	more: [..]u8;
	more.allocator = temp;
	for fs {
		while pick(g, 3) == 1 vault.field(*more, cast(u8) (8 + pick(g, 248)), gen_bytes(g, pick(g, 20)));
		vault.field(*more, it.tag, it.value);
	}
	for i: 0..1 {
		got, dok := vault.decode_line(ifx i then cast([]u8) more else b);
		oracle(dok && fz_line_eq(got, l), "vault: a line didn't round-trip");
	}
	junk := ifx pick(g, 2) then gen_bytes(g, pick(g, 200)) else array_view(b, 0, pick(g, b.count + 1));
	jf, jok := vault.fields(junk);
	if took("fields", jok) {
		again: [..]u8;
		again.allocator = temp;
		for jf vault.field(*again, it.tag, it.value);
		oracle(crypto.constant_time_equal(again, junk), "vault: fields() isn't its own framing");
	}
	jl, lok := vault.decode_line(junk);
	if took("decode_line", lok) {
		jl2, lok2 := vault.decode_line(vault.encode_line(jl,, temp));
		oracle(lok2 && fz_line_eq(jl, jl2), "vault: a decoded line doesn't re-encode to itself");
	}
	h := vault.Head.{fz_text(g), fz_text(g), fz_text(g), fz_s64(g)};
	h2, hok := vault.decode_head(vault.encode_head(h,, temp));
	oracle(hok && h2.title == h.title && h2.place == h.place && h2.model == h.model && h2.started_ms == h.started_ms, "vault: a head didn't round-trip");
	vault.decode_head(junk);
}

fz_line :: (g: *Gen) -> vault.Line {
	l: vault.Line;
	l.kind = cast(vault.Line_Kind) (1 + pick(g, 4));
	l.at_ms, l.end_ms, l.speaker, l.dropped_ms = fz_s64(g), fz_s64(g), cast,no_check(u64) fz_s64(g), fz_s64(g);
	l.who, l.text = fz_text(g), fz_text(g);
	return l;
}

fz_line_eq :: (a: vault.Line, b: vault.Line) -> bool {
	return a.kind == b.kind && a.at_ms == b.at_ms && a.end_ms == b.end_ms && a.speaker == b.speaker && a.who == b.who && a.text == b.text && a.dropped_ms == b.dropped_ms;
}

// Mostly small numbers and zero, which encode drops, and sometimes any 64 bits.
fz_s64 :: (g: *Gen) -> s64 {
	if pick(g, 4) return pick(g, 3) * pick(g, 256);
	v: s64;
	for 0..7 v = (v << 8) | byte(g);
	return v;
}

fz_text :: (g: *Gen) -> string { return cast(string) gen_bytes(g, ifx pick(g, 8) then pick(g, 30) else pick(g, 3000)); }

fz_mangle :: (g: *Gen, b: []u8) -> []u8 {
	out := array_copy(b,, temp);
	k := pick(g, 8);
	if k == 0 return array_view(out, 0, pick(g, out.count + 1));
	if k == 1 return cast([]u8) join(cast(string) out, cast(string) gen_bytes(g, 1 + pick(g, 40)),, temp);
	if k == 2 return gen_bytes(g, pick(g, 2000));
	if out.count out[pick(g, out.count)] ^= cast(u8) (1 << pick(g, 8));
	return out;
}

fz_pick :: (g: *Gen, xs: []Fz_Item, open := false) -> *Fz_Item {
	if !xs.count return null;
	x := *xs[pick(g, xs.count)];
	if open && !x.open return null;
	return x;
}

fz_item_of :: (xs: []Fz_Item, id: [16]u8) -> *Fz_Item {
	for * xs if it.vault_i >= 0 && memcmp(it.id.data, id.data, 16) == 0 return it;
	return null;
}

fz_vault_index :: (vs: []Fz_Vault, v: vault.Vault) -> int {
	for vs if memcmp(it.v.id.data, v.id.data, 16) == 0 return it_index;
	return -1;
}

// fz_item_made: an item now exists in the database, sealed to v's public key as it was read then.
fz_item_made :: (db: *sqlite.DB, vs: []Fz_Vault, x: *Fz_Item, v: vault.Vault, id: [16]u8, key: [32]u8, key_known: bool) {
	vi := fz_vault_index(vs, v);
	oracle(vi >= 0, "vault: an item went to an unknown vault");
	x.id, x.key, x.key_known = id, key, key_known;
	x.vault_i, x.now_vault, x.now_kind = vi, vi, x.kind;
	x.head_good = crypto.constant_time_equal(v.pub, vs[vi].v.pub);
	x.head_sealed = fz_head_now(db, id);
	oracle(x.head_sealed.count == x.head.count + 32 + crypto.HPKE_OVERHEAD, "vault: a head of % bytes", x.head_sealed.count);
}

fz_sealed_since :: (db: *sqlite.DB, x: *Fz_Item, before: s64) {
	oracle(x.sealed.count == before, "vault: an item's seq is % after % records", before, x.sealed.count);
	for seq: before..x.plain.count - 1 {
		s := fz_sealed_now(db, x.id, seq);
		oracle(s.count == x.plain[seq].count + keys.BOX_OVERHEAD, "vault: a record of % bytes sealed into %", x.plain[seq].count, s.count);
		array_add(*x.sealed, s);
	}
}

fz_taken :: (db: *sqlite.DB, id: [16]u8, from: s64, n: int) -> bool {
	st := sqlite.prepare(db, "SELECT 1 FROM vault_records WHERE item = ? AND seq >= ? AND seq < ?;");
	defer sqlite.finalize(st);
	item: []u8 = id;
	sqlite.bind_all(st, item, from, from + n);
	return sqlite.step(st) == .Row;
}

fz_record_at :: (db: *sqlite.DB, g: *Gen) -> item: []u8, seq: s64 {
	n := query_count(db, "SELECT COUNT(*) FROM vault_records;");
	if !n return .[], 0;
	st := sqlite.prepare(db, "SELECT item, seq FROM vault_records ORDER BY item, seq LIMIT 1 OFFSET ?;");
	defer sqlite.finalize(st);
	sqlite.bind_all(st, pick(g, n));
	if sqlite.step(st) != .Row return .[], 0;
	return array_copy(sqlite.col_blob(st, 0),, temp), sqlite.col_int(st, 1);
}

fz_sealed_now :: (db: *sqlite.DB, item: []u8, seq: s64) -> []u8 {
	st := sqlite.prepare(db, "SELECT sealed FROM vault_records WHERE item = ? AND seq = ?;");
	defer sqlite.finalize(st);
	sqlite.bind_all(st, item, seq);
	if sqlite.step(st) != .Row return .[];
	return array_copy(sqlite.col_blob(st, 0),, temp);
}

fz_head_now :: (db: *sqlite.DB, id: [16]u8) -> []u8 {
	st := sqlite.prepare(db, "SELECT head FROM vault_items WHERE id = ?;");
	defer sqlite.finalize(st);
	item: []u8 = id;
	sqlite.bind_all(st, item);
	if sqlite.step(st) != .Row return .[];
	return array_copy(sqlite.col_blob(st, 0),, temp);
}

fz_vault_now :: (db: *sqlite.DB, id: [16]u8) -> pub: []u8, params: []u8, wrapped: []u8 {
	pub, params, wrapped: []u8;
	vid: []u8 = id;
	st := sqlite.prepare(db, "SELECT pub FROM vault WHERE id = ?;");
	sqlite.bind_all(st, vid);
	if sqlite.step(st) == .Row pub = array_copy(sqlite.col_blob(st, 0),, temp);
	sqlite.finalize(st);
	st = sqlite.prepare(db, "SELECT params, wrapped FROM key_slots WHERE store = ?;");
	store := cast([]u8) join("vault ", to_string(id.data, 16),, temp);
	sqlite.bind_all(st, store);
	if sqlite.step(st) == .Row params, wrapped = array_copy(sqlite.col_blob(st, 0),, temp), array_copy(sqlite.col_blob(st, 1),, temp);
	sqlite.finalize(st);
	return pub, params, wrapped;
}

query_count :: (db: *sqlite.DB, sql: string) -> int {
	st := sqlite.prepare(db, sql);
	defer sqlite.finalize(st);
	return ifx sqlite.step(st) == .Row then sqlite.col_int(st, 0) else 0;
}

gen_bytes :: (g: *Gen, n: int) -> []u8 {
	b := NewArray(n, u8, false,, temp);
	for * b it.* = xx byte(g);
	return b;
}

// The pure-Jai scrypt DAVE used before BoringSSL's: its ROMix and Salsa20/8 are independent of
// BoringSSL's, so run_scrypt diffs against it. PBKDF2 is BoringSSL's in both.
scrypt_reference :: (password: []u8, salt: []u8, n: int, r: int, p: int, dst: []u8) {
	rotl :: inline (a: u32, k: u32) -> u32 { return (a << k) | (a >> (32 - k)); }
	quarter :: inline (x: *[16]u32, a: int, b: int, c: int, d: int) {
		x.*[b] ^= rotl(x.*[a] + x.*[d], 7);
		x.*[c] ^= rotl(x.*[b] + x.*[a], 9);
		x.*[d] ^= rotl(x.*[c] + x.*[b], 13);
		x.*[a] ^= rotl(x.*[d] + x.*[c], 18);
	}
	salsa20_8 :: (b: *[16]u32) {
		x := b.*;
		for 1..4 {
			quarter(*x, 0, 4, 8, 12);
			quarter(*x, 5, 9, 13, 1);
			quarter(*x, 10, 14, 2, 6);
			quarter(*x, 15, 3, 7, 11);
			quarter(*x, 0, 1, 2, 3);
			quarter(*x, 5, 6, 7, 4);
			quarter(*x, 10, 11, 8, 9);
			quarter(*x, 15, 12, 13, 14);
		}
		for i: 0..15 b.*[i] += x[i];
	}
	// block_mix: b, y hold 32*r words; even blocks go to the first half of y, odd to the second.
	block_mix :: (b: []u32, y: []u32, r: int) {
		x: [16]u32;
		memcpy(x.data, b.data + (2 * r - 1) * 16, 64);
		for i: 0..2 * r - 1 {
			for j: 0..15 x[j] ^= b[i * 16 + j];
			salsa20_8(*x);
			dst := ifx i % 2 == 0 then (i / 2) * 16 else (r + i / 2) * 16;
			memcpy(y.data + dst, x.data, 64);
		}
	}

	blen := 128 * r;
	b := NewArray(p * blen, u8,, temp);
	crypto.pbkdf2_sha256(password, salt, 1, b);
	words := 32 * r;
	v := NewArray(n * words, u32, false,, temp);
	x := NewArray(words, u32, false,, temp);
	y := NewArray(words, u32, false,, temp);
	for k: 0..p-1 {
		blk := array_view(b, k * blen, blen);
		for i: 0..words-1 x[i] = (cast(u32) blk[4*i]) | ((cast(u32) blk[4*i+1]) << 8) | ((cast(u32) blk[4*i+2]) << 16) | ((cast(u32) blk[4*i+3]) << 24);
		for i: 0..n-1 {
			memcpy(v.data + i * words, x.data, words * 4);
			block_mix(x, y, r);
			x, y = y, x;
		}
		for 1..n {
			j := (cast(int) x[(2 * r - 1) * 16]) & (n - 1);
			for t: 0..words-1 x[t] ^= v[j * words + t];
			block_mix(x, y, r);
			x, y = y, x;
		}
		for i: 0..words-1 {
			blk[4*i]   = cast(u8) x[i];
			blk[4*i+1] = cast(u8) (x[i] >> 8);
			blk[4*i+2] = cast(u8) (x[i] >> 16);
			blk[4*i+3] = cast(u8) (x[i] >> 24);
		}
	}
	crypto.pbkdf2_sha256(password, b, 1, dst);
}

// ---- Generators: the input is a stream of choices ----

Gen :: struct {
	b: []u8;
	at: int;
}

// Past the end every choice is 0, so any input is a complete run.
byte :: (g: *Gen) -> int {
	if g.at >= g.b.count return 0;
	g.at += 1;
	return g.b[g.at - 1];
}
done :: (g: *Gen) -> bool { return g.at >= g.b.count; }
pick :: (g: *Gen, n: int) -> int {
	if n <= 256 return byte(g) % n;
	return (byte(g) << 8 | byte(g)) % n;
}
pick_of :: (g: *Gen, a: []string) -> string { return a[pick(g, a.count)]; }

// ---- E2E sessions: two real clients, and a carrier that lies ----

SESSION_DIR :: "build/fuzz_e2e";
SESSION_CARRIER :: "mock";
SESSION_CONV :: "conv";
SESSION_PARTIES :: string.["alice", "bob"];

session_ids: [2]e2e.Identity;
session_files: [2]string; // Both databases with a session already open, since a Hello's signature costs milliseconds to seconds.

session_path :: (who: int) -> string { return tprint("%/%.db", SESSION_DIR, SESSION_PARTIES[who]); }

session_open :: (who: int) -> *e2e.Db {
	d := New(e2e.Db);
	d.path = copy_string(session_path(who));
	ok := e2e.open(d);
	oracle(ok, "session: can't open %: %", d.path, d.error);
	return d;
}

session_close :: (d: *e2e.Db) {
	sqlite.exec(d.sql, "PRAGMA wal_checkpoint(TRUNCATE);");
	sqlite.close(d.sql);
	crypto.aead_destroy(*d.seal);
	free(d.path);
	free(d);
}

session_ask :: (d: *e2e.Db, who: int, op: e2e.Op, packet := "", from := -1, at := "", id := SESSION_CONV, text := "", silent := false, content := e2e.Content.Text, target := "") -> *e2e.Request {
	r := e2e.request(op, .{SESSION_CARRIER, id, SESSION_PARTIES[who], SESSION_PARTIES[1 - who], e2e.MAX_PACKET}, text, packet);
	r.me, r.silent, r.content = session_ids[who], silent, content;
	r.target = copy_string(target);
	r.from = copy_string(SESSION_PARTIES[ifx from >= 0 then from else 1 - who]);
	r.delivery = copy_string(at);
	e2e.run_request(d, r);
	return r;
}

session_fixture :: () {
	if session_files[0] return;
	started := atomic_swap(*input_started, 0);
	defer atomic_swap(*input_started, started);
	push_allocator(context.default_allocator);
	delete_directory(SESSION_DIR);
	make_directory_if_it_does_not_exist(SESSION_DIR, recursive = true);
	session_ids[0] = e2e.identity_of(keys.generate("A"));
	session_ids[1] = e2e.identity_of(keys.generate("B"));
	a, b := session_open(0), session_open(1);
	hello := session_ask(b, 1, .Hello);
	oracle(hello.result == .Ok, "session: hello %", hello.result);
	init := session_ask(a, 0, .Accept, hello.packet);
	oracle(init.result == .Ok, "session: accept %", init.result);
	opened := session_ask(b, 1, .Receive, init.packet, at = "init");
	oracle(opened.result == .Ok, "session: init %", opened.result);
	session_close(a);
	session_close(b);
	for 0..1 session_files[it] = read_entire_file(session_path(it));
}

Session_Packet :: struct {
	packet, at, plain, word: string;
	author: int;
	silent, opened, echoed, spent: bool; // spent: its delivery ID was given to an attack.
}

run_session :: (data: []u8) {
	session_fixture();
	for 0..1 {
		path := session_path(it);
		file_delete(tprint("%-wal", path));
		file_delete(tprint("%-shm", path));
		write_entire_file(path, session_files[it]);
	}
	dbs := (*e2e.Db).[session_open(0), session_open(1)];
	defer for dbs session_close(it);

	sent: [..]Session_Packet;
	sent.allocator = temp;
	g := Gen.{b = data};
	deliveries := 0;
	next_at :: () -> string #expand {
		deliveries += 1;
		return tprint("d%", deliveries);
	}
	// What the carrier makes of a packet may fail any way but one: no lie opens.
	refused :: (r: *e2e.Request, what: string) {
		oracle(r.result != .Ok && r.result != .Hello, "session: % gave % (%)", what, r.result, r.out_text);
		e2e.free_request(r);
	}

	for step: 0..63 {
		if done(*g) break;
		action := pick(*g, 11);
		who := pick(*g, 2);
		// Every action but a send needs a packet.
		if action > 1 && !sent.count action = 0;
		if action == {
			case 0; #through;
			case 1;
				word := tprint("zq%q", sent.count);
				filler := NewArray(pick(*g, 200), u8,, temp);
				for * filler it.* = xx (#char "a" + byte(*g) % 26); // Bodies must be UTF-8.
				text := tprint("% %", word, cast(string) filler);
				silent := pick(*g, 4) == 0;
				r := session_ask(dbs[who], who, .Send, text = text, silent = silent);
				if r.result == .Ok array_add(*sent, .{packet = copy_string(r.packet,, temp), at = next_at(), plain = text, word = word, author = who, silent = silent});
				else oracle(r.result == .Too_Long, "session: send gave %", r.result);
				e2e.free_request(r);
			case 2;
				p := *sent[pick(*g, sent.count)];
				if p.spent continue;
				to := 1 - p.author;
				r := session_ask(dbs[to], to, .Receive, p.packet, at = p.at);
				oracle(r.result == .Ok && r.out_text == p.plain, "session: packet % gave % (%)", p.word, r.result, r.out_text);
				oracle(r.silent == p.silent, "session: packet % lost its silent flag", p.word);
				p.opened = true;
				e2e.free_request(r);
			case 3;
				p := sent[pick(*g, sent.count)];
				forged := copy_string(p.packet,, temp);
				for 0..pick(*g, 4) {
					i := pick(*g, forged.count);
					forged[i] ^= xx (1 + pick(*g, 255));
				}
				if forged == p.packet continue;
				to := 1 - p.author;
				refused(session_ask(dbs[to], to, .Receive, forged, at = next_at()), "a forgery");
			case 4;
				p := sent[pick(*g, sent.count)];
				cut := p.packet;
				cut.count = pick(*g, cut.count);
				to := 1 - p.author;
				refused(session_ask(dbs[to], to, .Receive, cut, at = next_at()), "a cut packet");
				grown := tprint("%\0", p.packet);
				refused(session_ask(dbs[to], to, .Receive, grown, at = next_at()), "a grown packet");
			case 5;
				p := *sent[pick(*g, sent.count)];
				if p.spent continue;
				if p.opened {
					to := 1 - p.author;
					r := session_ask(dbs[to], to, .Receive, p.packet, at = next_at());
					oracle(r.result == .Repeated, "session: replay of % gave %", p.word, r.result);
					e2e.free_request(r);
				} else if !p.echoed {
					r := session_ask(dbs[p.author], p.author, .Receive, p.packet, from = p.author, at = p.at);
					oracle(r.result == .Ok && r.out_text == p.plain, "session: echo of % gave %", p.word, r.result);
					p.echoed = true;
					e2e.free_request(r);
				}
			case 6;
				p := sent[pick(*g, sent.count)];
				to := 1 - p.author;
				if p.opened || p.spent continue;
				// The same bytes, said to come from elsewhere: the receiver itself, or another conversation.
				if pick(*g, 2) refused(session_ask(dbs[to], to, .Receive, p.packet, from = to, at = next_at()), "a packet claimed as our own");
				else refused(session_ask(dbs[to], to, .Receive, p.packet, at = next_at(), id = "elsewhere"), "a packet moved to another conversation");
			case 7;
				junk := NewArray(2 + pick(*g, 600), u8,, temp);
				for * junk it.* = xx byte(*g);
				junk[0] = e2e.VERSION;
				junk[1] = xx (pick(*g, 8));
				refused(session_ask(dbs[who], who, .Receive, cast(string) junk, at = next_at()), "a made-up packet");
			case 8;
				session_close(dbs[who]);
				dbs[who] = session_open(who);
			case 9;
				p := sent[pick(*g, sent.count)];
				if p.spent continue;
				to := 1 - p.author;
				r := session_ask(dbs[to], to, .Search, text = p.word);
				oracle(r.hits.count == ifx p.opened then 1 else 0, "session: search for % found % (opened %)", p.word, r.hits.count, p.opened);
				e2e.free_request(r);
			case 10;
				// The peer and the carrier together go after a message the victim wrote. The peer's own
				// database believes it wrote that delivery, so its client lets the Edit or Delete out.
				p := *sent[pick(*g, sent.count)];
				if p.opened || p.spent continue;
				victim, attacker := p.author, 1 - p.author;
				if !p.echoed {
					r := session_ask(dbs[victim], victim, .Receive, p.packet, from = victim, at = p.at);
					oracle(r.result == .Ok, "session: echo of % gave %", p.word, r.result);
					p.echoed = true;
					e2e.free_request(r);
				}
				p.spent = true;
				bait := session_ask(dbs[attacker], attacker, .Send, text = "bait");
				e2e.free_request(session_ask(dbs[attacker], attacker, .Receive, bait.packet, from = attacker, at = p.at));
				e2e.free_request(bait);
				delete := pick(*g, 2) == 1;
				hit := session_ask(dbs[attacker], attacker, .Send, text = ifx delete then "" else "zqtakenq", content = ifx delete then .Delete else .Edit, target = p.at);
				oracle(hit.result == .Ok, "session: attack send gave %", hit.result);
				at := ifx pick(*g, 2) then p.at else next_at();
				e2e.free_request(session_ask(dbs[victim], victim, .Receive, hit.packet, at = at));
				e2e.free_request(hit);
				r := session_ask(dbs[victim], victim, .Search, text = p.word);
				oracle(r.hits.count == 1, "session: the peer's % (delivered at %) took the victim's % at %", ifx delete then "Delete" else "Edit", at, p.word, p.at);
				e2e.free_request(r);
		}
	}
	// Nothing the carrier did may have cost a real message: all that's left still opens.
	for * sent if !it.opened && !it.spent {
		to := 1 - it.author;
		r := session_ask(dbs[to], to, .Receive, it.packet, at = it.at);
		oracle(r.result == .Ok && r.out_text == it.plain, "session: at the end, packet % gave %", it.word, r.result);
		e2e.free_request(r);
	}
}

// ---- Serve: a hostile member's requests and gateway ops, with no socket ----
//
// One connection, driven through conn_requests by a stream that makes each request as the server reads
// it, so a later request can name the IDs an earlier reply handed out. No listener runs, so neither does
// the unfurler, the one thing here that dials out; the login is left out since it needs a TLS session.

SERVE_DIR :: "build/fuzz_serve";
SERVE_USERS :: 3; // The owner, a member, and one more to act on.
SERVE_METHODS :: string.["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"];
SERVE_GATEWAY_OPS :: int.[1, 2, 3, 4, 6, 18, 19, 20, 37, 40];
SERVE_VOICE_OPS :: int.[0, 1, 3, 5, 12, 13, 18, 19, 21, 22, 23, 24, 25, 27, 28, 29, 30, 31];
SERVE_SOURCES :: string.["module", "dave", "dms", "expressions", "host", "polls", "roles", "settings", "soundboard", "unfurl", "voice", "webhook_formats"];
MAX_SERVE_IDS :: 256;

serve_table :: (paths: bool) -> []string {
	out: [..]string;
	for SERVE_SOURCES {
		rest := read_entire_file(tprint("src/serve/%.jai", it));
		while true {
			at := find_index_from_left(rest, #char "\"");
			if at < 0 break;
			advance(*rest, at + 1);
			close := find_index_from_left(rest, #char "\"");
			if close < 0 break;
			text := slice(rest, 0, close);
			advance(*rest, close + 1);
			if !text || text.count > 70 continue;
			ok := true;
			for text {
				c := it;
				name := (c >= #char "a" && c <= #char "z") || c == #char "_";
				if paths ok &&= name || (c >= #char "0" && c <= #char "9") || c == #char "/" || c == #char "%" || c == #char "-" || c == #char "@";
				else ok &&= name;
			}
			if !ok || (paths && text[0] != #char "/") || (!paths && text.count < 2) continue;
			seen := false;
			for out if it == text seen = true;
			if !seen array_add(*out, text);
		}
	}
	return out;
}
SERVE_PATHS :: #run serve_table(true);
SERVE_KEYS :: #run serve_table(false);

serve_file: string;
serve_guild: s64;
serve_tokens: [SERVE_USERS]string;

Serve_Stream :: struct {
	g: Gen;
	guild: s64;
	ids: [MAX_SERVE_IDS]s64;
	id_count: int;
	buf: [..]u8;
	at: int;
	ws: int; // 0: HTTP. 1: a gateway. 2: a voice gateway, which reads JSON.
	identified: bool;
	token: string;
}

serve_id :: (m: *Serve_Stream) -> s64 {
	choice := pick(*m.g, m.id_count + 3);
	if choice < m.id_count return m.ids[choice];
	return s64.[m.guild, 0, 1 << 62][choice - m.id_count];
}

serve_value :: (m: *Serve_Stream, depth := 0) -> etf.Value {
	g := *m.g;
	if pick(g, ifx depth < 4 then 12 else 9) == {
		case 0; return .{};
		case 1; return etf.vbool(pick(g, 2) == 1);
		case 2; return etf.vint(pick(g, 8));
		case 3; return etf.vint(s64.[-1, 0x7fff_ffff, 1 << 53, 0x7fff_ffff_ffff_ffff][pick(g, 4)]);
		case 4; return etf.vstring(tprint("%", serve_id(m)));
		case 5; return etf.vint(serve_id(m));
		case 6; return etf.vstring(pick_of(g, SERVE_KEYS));
		case 7; return etf.vstring(string.["", " ", "a", "\xff\xfe", "http://127.0.0.1/", "../../x", "<@1>", "\0"][pick(g, 8)]);
		case 8;
			long := NewArray(1 << pick(g, 17), u8,, temp);
			memset(long.data, #char "x", long.count);
			return etf.vstring(cast(string) long);
		case 9; #through;
		case 10;
			out: [..]etf.Value;
			out.allocator = temp;
			for 1..pick(g, 5) array_add(*out, serve_value(m, depth + 1));
			return etf.Value.{kind = .List, list = out};
	}
	return serve_map(m, depth);
}

serve_map :: (m: *Serve_Stream, depth := 0) -> etf.Value {
	b := etf.map_builder(,, temp);
	for 1..pick(*m.g, 8) etf.map_put(*b, pick_of(*m.g, SERVE_KEYS), serve_value(m, depth + 1));
	return etf.vmap(etf.map_done(*b));
}

serve_path :: (m: *Serve_Stream) -> string {
	g := *m.g;
	path := pick_of(g, SERVE_PATHS);
	sb: String_Builder;
	sb.allocator = temp;
	put_id :: (at: int) #expand {
		guild := at >= 7 && slice(path, at - 7, 7) == "guilds/";
		print_to_builder(*sb, "%", ifx guild then m.guild else serve_id(m));
	}
	for 0..path.count - 1 {
		if path[it] == #char "%" {
			put_id(it);
			continue;
		}
		if it > 0 && path[it - 1] == #char "%" && path[it] >= #char "0" && path[it] <= #char "9" continue;
		append(*sb, path[it]);
	}
	// A bare prefix wants an ID and most often one of the routes' tails after it.
	if ends_with(path, "/") {
		put_id(path.count);
		if pick(g, 3) {
			tail := pick_of(g, SERVE_PATHS);
			if find_index_from_left(tail, #char "%") < 0 append(*sb, tail);
			if ends_with(tail, "/") || pick(g, 3) == 0 print_to_builder(*sb, "%", serve_id(m));
		}
	}
	if pick(g, 3) == 0 print_to_builder(*sb, "?%=%&%=%", pick_of(g, SERVE_KEYS), serve_id(m), pick_of(g, SERVE_KEYS), pick(g, 200));
	return builder_to_string(*sb,, temp);
}

// A masked client frame; the mask is all zeros, so the payload goes as it is.
serve_frame :: (m: *Serve_Stream, opcode: u8, payload: []u8) {
	array_add(*m.buf, 0x80 | opcode);
	n := payload.count;
	if n < 126 array_add(*m.buf, cast(u8) (0x80 | n));
	else if n < 65536 {
		array_add(*m.buf, 0x80 | 126, cast(u8) (n >> 8), cast(u8) (n & 255));
	} else {
		array_add(*m.buf, 0x80 | 127, 0, 0, 0, 0);
		for i: 0..3 array_add(*m.buf, cast(u8) ((n >> (24 - 8 * i)) & 255));
	}
	for 0..3 array_add(*m.buf, 0);
	array_add(*m.buf, ..payload);
}

serve_payload :: (m: *Serve_Stream, op: int, d: etf.Value) {
	b := etf.map_builder(4,, temp);
	etf.map_put(*b, "op", etf.vint(op));
	etf.map_put(*b, "d", d);
	v := etf.vmap(etf.map_done(*b));
	if m.ws == 2 {
		serve_frame(m, 1, cast([]u8) json_of(v));
	} else {
		bytes, err := etf.encode(v,, temp);
		if err == .None serve_frame(m, 2, bytes);
	}
}

// serve_next puts the next request or frame in m.buf; false when the choices are spent.
serve_next :: (m: *Serve_Stream) -> bool {
	m.buf.count, m.at = 0, 0;
	g := *m.g;
	if done(g) return false;
	if m.ws {
		if !m.identified && m.ws == 1 {
			m.identified = true;
			d := etf.map_builder(,, temp);
			etf.map_put(*d, "token", etf.vstring(m.token));
			serve_payload(m, 2, etf.vmap(etf.map_done(*d)));
			return true;
		}
		op := ifx m.ws == 2 then SERVE_VOICE_OPS[pick(g, SERVE_VOICE_OPS.count)] else SERVE_GATEWAY_OPS[pick(g, SERVE_GATEWAY_OPS.count)];
		serve_payload(m, op, ifx pick(g, 4) then serve_map(m) else serve_value(m));
		return true;
	}
	token := serve_tokens[max(pick(g, SERVE_USERS + 2) - 2, 0)]; // Mostly the owner, whom no permission stops.
	if pick(g, 12) == 0 {
		m.ws = 1 + pick(g, 2);
		m.token = token;
		path := ifx m.ws == 2 then "/?v=9" else "/?v=9&encoding=etf";
		array_add(*m.buf, ..cast([]u8) tprint("GET % HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", path));
		return true;
	}
	method := pick_of(g, SERVE_METHODS);
	path := serve_path(m);
	body := ifx method == "GET" || method == "HEAD" then "" else json_of(serve_map(m));
	array_add(*m.buf, ..cast([]u8) tprint("% % HTTP/1.1\r\nHost: x\r\nAuthorization: %\r\nContent-Type: application/json\r\nContent-Length: %\r\n\r\n%", method, path, token, body.count, body));
	return true;
}

serve_read :: (p: *void, dst: []u8) -> int, netio.Error {
	m := cast(*Serve_Stream) p;
	if m.at >= m.buf.count && !serve_next(m) return 0, .Closed;
	n := min(dst.count, m.buf.count - m.at);
	memcpy(dst.data, m.buf.data + m.at, n);
	m.at += n;
	return n, .None;
}

// While HTTP is all that's running, this is the only thread here: a gateway's writer never sees it pass m.ws.
serve_write :: (p: *void, src: []u8) -> netio.Error {
	m := cast(*Serve_Stream) p;
	if m.ws return .None;
	text := cast(string) src;
	if begins_with(text, "HTTP/1.1 ") && text.count > 10 {
		oracle(text[9] != #char "5", "serve: % after %", slice(text, 0, 12), cast(string) m.buf);
		took("reply", text[9] == #char "2");
	}
	while true {
		at := find_index_from_left(text, "\"id\":\"");
		if at < 0 break;
		advance(*text, at + 6);
		n: s64;
		i := 0;
		while i < text.count && i < 19 && text[i] >= #char "0" && text[i] <= #char "9" {
			n = n * 10 + text[i] - #char "0";
			i += 1;
		}
		if !i continue;
		seen := false;
		for 0..m.id_count - 1 if m.ids[it] == n seen = true;
		if !seen && m.id_count < MAX_SERVE_IDS {
			m.ids[m.id_count] = n;
			m.id_count += 1;
		}
	}
	return .None;
}

serve_fixture :: () {
	if serve_file return;
	started := atomic_swap(*input_started, 0);
	defer atomic_swap(*input_started, started);
	push_allocator(context.default_allocator);
	delete_directory(SERVE_DIR);
	make_directory_if_it_does_not_exist(SERVE_DIR, recursive = true);
	path := tprint("%/server.db", SERVE_DIR);
	s, ok, why := serve.open(path);
	oracle(ok, "serve: can't open: %", why);
	serve_guild = s.guild;
	for 0..SERVE_USERS - 1 {
		id := it + 1000;
		t: [32]u8;
		t[0] = xx (it + 1);
		root: [32]u8;
		root[1] = xx (it + 1);
		name := tprint("user%", it);
		ok = sqlite.run(s.db, "INSERT INTO users(id, root, signing_pub, name, joined_name) VALUES(?, ?, ?, ?, ?4);", id, cast([]u8) root, cast([]u8) root, name);
		h := crypto.blake3(t);
		ok = ok && sqlite.run(s.db, "INSERT INTO sessions(token_hash, user) VALUES(?, ?);", cast([]u8) h, id);
		oracle(ok, "serve: fixture: %", sqlite.errmsg(s.db));
		serve_tokens[it] = serve.hex(t);
	}
	sqlite.run(s.db, "INSERT OR REPLACE INTO meta(k, v) VALUES('owner', '1000');");
	serve.stop(s);
	serve_file = read_entire_file(path);
}

run_serve :: (data: []u8) {
	serve_fixture();
	path := tprint("%/server.db", SERVE_DIR);
	file_delete(tprint("%-wal", path));
	file_delete(tprint("%-shm", path));
	write_entire_file(path, serve_file);
	s, ok, why := serve.open(path);
	oracle(ok, "serve: can't open: %", why);

	m := New(Serve_Stream);
	defer { array_free(m.buf); free(m); }
	// The connection resets temp between requests, and the input may live there.
	m.g.b, m.guild = array_copy(data), s.guild;
	defer array_free(m.g.b);
	for 1000..1000 + SERVE_USERS - 1 { m.ids[m.id_count] = it; m.id_count += 1; }
	st := sqlite.prepare(s.db, "SELECT id FROM channels;");
	while sqlite.step(st) == .Row && m.id_count < 16 { m.ids[m.id_count] = sqlite.col_int(st, 0); m.id_count += 1; }
	sqlite.finalize(st);

	c := New(Conn_Of_Serve);
	defer free(c);
	tcp: netio.Tcp;
	tcp.peer[10], tcp.peer[11], tcp.peer[12] = 0xff, 0xff, 127; // Loopback has no rate limits.
	c.server, c.tcp, c.accepted = s, *tcp, current_time_monotonic();
	c.s = .{data = m, read = serve_read, write = serve_write, close = (p: *void) {}};
	atomic_swap(*c.authed, true);
	array_add(*s.conns, c);
	serve.conn_requests(c, null, false);
	s.conns.count = 0;
	serve.stop(s);
}
Conn_Of_Serve :: serve.Conn;

// ---- The store: sequences of gateway events ----

Key :: struct { name: string; kind: u8; }

STORE_SOURCES :: string.["store", "soundboard", "polls", "inbox", "stickers", "expressions", "relationships_extra"];

// Every event and field the client reads, taken from its source when this program compiles, so a new
// event or field is fuzzed without anyone listing it here.
KEYS :: #run key_table();
EVENTS :: #run event_table();

key_table :: () -> []Key {
	out: [..]Key;
	for STORE_SOURCES {
		s := read_entire_file(tprint("src/discord/%.jai", it));
		for accessor: string.["fstr", "fsnow", "fint", "fbool", "fmap", "flist", "vget"] {
			rest := s;
			needle := tprint("%(", accessor);
			while true {
				at := find_index_from_left(rest, needle);
				if at < 0 break;
				advance(*rest, at + needle.count);
				close := find_index_from_left(rest, #char ")");
				if close < 0 || close > 80 continue;
				inner := slice(rest, 0, close);
				quote := find_index_from_left(inner, #char "\"");
				if quote < 0 || inner[inner.count - 1] != #char "\"" || quote == inner.count - 1 continue;
				key := slice(inner, quote + 1, inner.count - quote - 2);
				if !key continue;
				seen := false;
				for out if it.name == key seen = true;
				if !seen array_add(*out, .{key, accessor[1]});
			}
		}
	}
	return out;
}

event_table :: () -> []string {
	out: [..]string;
	for STORE_SOURCES {
		for line: split(read_entire_file(tprint("src/discord/%.jai", it)), "\n") {
			at := find_index_from_left(line, "case \"");
			if at < 0 continue;
			rest := slice(line, at + 6, line.count);
			end := find_index_from_left(rest, #char "\"");
			if end < 4 continue;
			name := slice(rest, 0, end);
			upper := true;
			for name if !(it == #char "_" || (it >= #char "A" && it <= #char "Z") || (it >= #char "0" && it <= #char "9")) upper = false;
			if upper array_add_if_unique(*out, name);
		}
	}
	return out;
}

// Few ids, so that events land on the same guilds, channels, users and messages.
IDS :: string.["1", "2", "3", "4", "5", "1000000000000000001"];
ODD_IDS :: string.["0", "-1", "18446744073709551615", "18446744073709551616", "abc", "", "9999999999999999999999"];
TEXTS :: string.["", "a", "x y", "<@1>", "\xff\xfe", "\xf0\x9f\x98\x80", "https://cdn.discordapp.com/attachments/1/2/a.png", "AAAA", "2026-11-02T00:00:00.000000+00:00", "a_b", "#", "\0"];
INTS :: s64.[0, 1, 2, 3, 4, 6, 10, 46, 255, 65536, -1, 0x7FFF_FFFF, 0x8000_0000, 0x7FFF_FFFF_FFFF_FFFF, -0x7FFF_FFFF_FFFF_FFFF];

gen_real_ids: []string; // `ui`: the fixture's, so that events land on what's on screen.

gen_id :: (g: *Gen) -> etf.Value {
	r := pick(g, 16);
	if gen_real_ids.count && r < 12 return etf.vstring(pick_of(g, gen_real_ids));
	if r == 15 return etf.vstring(pick_of(g, ODD_IDS));
	if r == 14 return etf.vint(pick(g, 6) + 1);
	return etf.vstring(IDS[r % IDS.count]);
}

// kind is the second letter of the accessor that reads the field: fStr, fSnow, fInt, fBool, fMap, fList, vGet.
gen_value :: (g: *Gen, kind: u8, depth: int) -> etf.Value {
	if pick(g, 16) == 0 return etf.Value.{}; // Null, or a missing field read as one.
	k := kind;
	if pick(g, 12) == 0 k = "tsnimlg"[pick(g, 7)]; // The wrong type for this field.
	if k == {
		case #char "s"; #through;
		case #char "t";
			if k == #char "s" && kind == #char "s" && pick(g, 2) return gen_id(g);
			if pick(g, 6) == 0 {
				// Long enough to reach whatever a length cap guards.
				s := talloc_string(pick(g, 5000));
				memset(s.data, #char "a", s.count);
				return etf.vstring(s);
			}
			return etf.vstring(pick_of(g, TEXTS));
		case #char "i"; #through;
		case #char "n"; return etf.vint(INTS[pick(g, INTS.count)]);
		case #char "b"; return etf.vbool(pick(g, 2) == 0);
		case #char "l";
			if depth <= 0 return etf.vlist(.[]);
			n := pick(g, 6);
			out := NewArray(n, etf.Value,, temp);
			// A list holds one shape, as Discord's do.
			shape := "mmmsmt"[pick(g, 6)];
			for * out it.* = gen_value(g, shape, depth - 1);
			return etf.vlist(out);
		case #char "g"; #through;
		case #char "m";
			if depth <= 0 return etf.Value.{};
			return gen_map(g, depth - 1);
	}
	return etf.Value.{};
}

gen_map :: (g: *Gen, depth: int) -> etf.Value {
	m := etf.map_builder(,, temp);
	for 1..pick(g, 12) {
		k := KEYS[pick(g, KEYS.count)];
		etf.map_put(*m, k.name, gen_value(g, k.kind, depth));
	}
	// Most objects are named by an id, and most refer to a channel or guild.
	if pick(g, 8) etf.map_put(*m, "id", gen_id(g));
	if pick(g, 4) etf.map_put(*m, "channel_id", gen_id(g));
	if pick(g, 2) etf.map_put(*m, "guild_id", gen_id(g));
	if pick(g, 4) == 0 etf.map_put(*m, "message_id", gen_id(g));
	return etf.vmap(etf.map_done(*m));
}

check_store :: (s: *dc.Store) {
	for * l, cid: s.messages {
		for 1..l.messages.count - 1 {
			oracle(l.messages[it - 1].id < l.messages[it].id, "store: channel %'s messages out of order at %: % then %", cid, it, l.messages[it - 1].id, l.messages[it].id);
		}
	}
	for * g: s.guilds {
		for g.channels oracle(table_find_pointer(*s.channels, it) != null, "store: guild % lists channel %, which isn't stored", g.id, it);
	}
	for s.private_channels oracle(table_find_pointer(*s.channels, it) != null, "store: private channel % isn't stored", it);
}

// ---- UI drags: a release reports how far the mouse moved since its own press ----

// The picture-in-picture player tells a click (return to the call) from a drag (move it) by the
// release's drag_delta, which once read zero and so turned every drag into a click.
run_drag :: (data: []u8) {
	g := Gen.{b = data};
	state: ui.State;
	ui.init(*state, .{});
	defer ui.shutdown(*state);
	AT :: ui.Vec2.{100, 100};
	SIZE :: ui.Vec2.{320, 180};
	active, left_down := false;
	press: ui.Vec2;
	events: [..]ui.Input_Event;
	defer array_free(events);
	n := 0;
	while !done(*g) && n < 64 {
		n += 1;
		events.count = 0;
		for 1..pick(*g, 5) {
			// Near the box's edges, to the pixel, with half-pixel steps for the threshold.
			pos := ui.Vec2.{AT.x - 8 + pick(*g, 340) + pick(*g, 2) * 0.5, AT.y - 8 + pick(*g, 200) + pick(*g, 2) * 0.5};
			kind := ui.Input_Event_Kind.[.Mouse_Move, .Mouse_Move, .Mouse_Down, .Mouse_Up][pick(*g, 4)];
			button := ifx pick(*g, 6) == 0 then ui.Mouse_Button.Right else .Left;
			// A held button is never pressed again, nor a free one released.
			if button == .Left && kind != .Mouse_Move {
				kind = ifx left_down then .Mouse_Up else .Mouse_Down;
				left_down = !left_down;
			}
			if replaying print("% % % %\n", kind, button, pos.x, pos.y);
			array_add(*events, .{kind = kind, pos = pos, button = button, click_count = 1});
		}
		ui.begin(.{800, 600}, 1.0 / 60, n / 60.0, events);
		hovering := state.hot != 0;
		released := false;
		delta: ui.Vec2;
		for events {
			if it.button != .Left continue;
			if it.kind == .Mouse_Down && hovering { active = true; press = it.pos; }
			if it.kind == .Mouse_Up && active { active = false; released = true; delta = it.pos - press; }
		}
		b := ui.box("pip", .Clickable | .Click_On_Release | .Floating_X | .Floating_Y | .Overlay);
		b.semantic_size = .[ui.px(SIZE.x), ui.px(SIZE.y)];
		b.fixed_pos = AT;
		sig := ui.signal(b);
		oracle(sig.released == released, "drag: released %, want %", sig.released, released);
		if released oracle(sig.drag_delta == delta, "drag: release delta %, want %", sig.drag_delta, delta);
		oracle(sig.dragging == active, "drag: dragging %, want %", sig.dragging, active);
		if active && !released oracle(sig.drag_delta == state.mouse - press, "drag: delta %, want %", sig.drag_delta, state.mouse - press);
		ui.end();
		if !state.mouse_down[ui.Mouse_Button.Left] active = false;
	}
}

run_store :: (data: []u8) {
	g := Gen.{b = data};
	s: dc.Store;
	dc.store_init(*s);
	now: s64 = 1000;
	n := 0;
	while !done(*g) && n < 64 {
		n += 1;
		now += 1;
		r := pick(*g, 32);
		if r == 0 {
			if replaying print("(reconnect)\n");
			dc.store_reset_session(*s);
		}
		else if r == 1 dc.store_expire_typing(*s, now + pick(*g, 20000));
		else if r == 2 {
			list := gen_value(*g, #char "l", 3);
			dc.store_apply_messages(*s, cast(dc.Snowflake) (pick(*g, 5) + 1), list, pick(*g, 60), pick(*g, 2) == 0);
		} else {
			// READY often comes first, or nothing has anywhere to land.
			name := ifx n == 1 && pick(*g, 4) then "READY" else EVENTS[pick(*g, EVENTS.count)];
			depth := ifx name == "READY" || name == "GUILD_CREATE" then 5 else 3;
			event := gen_map(*g, depth);
			if replaying print("% %\n", name, json_of(event));
			dc.store_apply_dispatch(*s, name, event, now);
		}
		check_store(*s);
	}
	dc.store_destroy(*s);
}

// ---- The UI: a hostile store on screen, and a user clicking through it ----

#if UI_TARGET fapp :: #import "app";

ui_fixtures: [..]string;

UI_KEYS :: string.["a", "k", "escape", "enter", "tab", "up", "down", "backspace", "shift", "ctrl", "alt", "f23", "keypad_7", "print_screen", "insert", "menu", "pause"];
UI_MODS :: string.["", "ctrl", "shift", "alt", "cmd", "ctrl shift"];

run_ui :: (data: []u8) {
	#if UI_TARGET {
		if !ui_fixtures.count {
			started := atomic_swap(*input_started, 0);
			defer atomic_swap(*input_started, started);
			push_allocator(context.default_allocator);
			netio.no_network = true;
			fapp.fuzz_ui_start("build/fuzz_ui_state");
			for file_list("tests/ui") if ends_with(it, ".jsonl") array_add(*ui_fixtures, read_entire_file(it));
		}
		// Frames reset temp, and the input may live there.
		input := array_copy(data);
		defer array_free(input);
		g := Gen.{b = input};
		ids := fapp.fuzz_ui_reset(ui_fixtures[pick(*g, ui_fixtures.count)]);
		kept := NewArray(ids.count, string);
		defer { for kept free(it); array_free(kept); }
		for ids kept[it_index] = copy_string(it);
		gen_real_ids = kept;
		fapp.fuzz_ui_open(pick(*g, 256));
		fapp.fuzz_ui_frame();
		now: s64 = 1700000000;
		n := 0;
		while !done(*g) && n < 48 {
			n += 1;
			now += 1;
			r := pick(*g, 17);
			if r < 7 {
				name := EVENTS[pick(*g, EVENTS.count)];
				event := gen_map(*g, 3);
				if replaying print("% %\n", name, json_of(event));
				fapp.fuzz_ui_event(name, event, now);
				fapp.fuzz_ui_frame();
			} else {
				x, y := pick(*g, 64) * 20, pick(*g, 36) * 20;
				line: string;
				if r == {
					case 7; #through;
					case 8; #through;
					case 9; line = tprint("click % %", x, y);
					case 10; line = tprint("rclick % %", x, y);
					case 11; line = tprint("move % %", x, y);
					case 12; line = tprint("scroll 0 %", pick(*g, 4000) - 2000);
					case 13; line = "go_home";
					case 14; fapp.fuzz_ui_open(pick(*g, 256));
					case 15; line = "resize 800 600";
					case 16; line = tprint("key % %", pick_of(*g, UI_KEYS), pick_of(*g, UI_MODS));
				}
				if replaying print("%\n", line);
				if line fapp.fuzz_ui_command(line);
				fapp.fuzz_ui_frame();
			}
			check_store(fapp.fuzz_ui_store());
		}
	} else {
		print("fuzz: `ui` needs its own binary: jai build.jai - fuzz ui\n");
		exit(2);
	}
}

// ---- Markdown: combinations of its syntax ----

MD_PIECES :: string.["*", "**", "***", "_", "__", "~~", "||", "`", "``", "```", "```js\n", "\n", "\n\n", "> ", ">>> ", "# ", "## ", "### ", "-# ", "- ", "* ", "1. ",
	"\\", "<@1>", "<@!1>", "<@&2>", "<#3>", "<a:x:1>", "<:x:1>", "<t:1:R>", "<t:", "<id:customize>", "@everyone", "@here", "[", "]", "(", ")", "](", "[a](https://a.b)", "[a](<https://a.b>)",
	"https://a.b/c_d", "http://", "<https://a.b>", "<", ">", "&lt;", ":smile:", " ", "a", "word", "\t", "\xf0\x9f\x98\x80", "\xff", "\xe2\x80\x8d", "\r\n"];

run_markdown :: (data: []u8) {
	g := Gen.{b = data};
	sb: String_Builder;
	sb.allocator = temp;
	while !done(*g) {
		piece := pick_of(*g, MD_PIECES);
		for 0..(ifx pick(*g, 8) == 0 then pick(*g, 16) else 0) append(*sb, piece);
	}
	text := builder_to_string(*sb,, temp);
	md_parse(text);
	md_inline(text);
	md_code_lines(text);
	for 0..min(text.count, 8) md_in_code_block(text, it);
}

// ---- Superlinear time ----

SCALE_MD :: string.["*", "**", "_", "__", "~~", "||", "`", "``", "[", "[a](", "](", "(", "<", "<@", "<t:", "<:a:", "\\", "> ", "```", "```\n", "\n", "http://a.b/(", "*_", "~~||", "[`", " "];
SCALE_JSON :: string.["[", "{\"a\":", "\"", "\\", "1", "-", "[[],", "{\"a\":1,"];
SCALE_SVG :: string.["<g>", "<", "<a b=\"", "&", "<!--", "<path d=\"M", "1 ", "<?", "<![CDATA["];
SCALE_ALTSVC :: string.["h3=\":1\",", "\"", ",", ";", "a=", "\\"];
SCALE_PAGE :: string.["<", "<meta ", "<meta a=\"", "<title>", "&", "&amp;", "<!--", "<meta property=", "'", "\""];

scale_one :: (name: string, pattern: string, f: (text: string), quiet := false) -> bool {
	time_of :: (f: (text: string), pattern: string, n: int) -> float64 {
		sb: String_Builder;
		for 1..n / pattern.count append(*sb, pattern);
		text := builder_to_string(*sb);
		defer free(text);
		best: float64 = 1000000000;
		for 1..3 {
			reset_temporary_storage();
			t := seconds_since_init();
			f(text);
			best = min(best, seconds_since_init() - t);
		}
		return best;
	}
	a := time_of(f, pattern, 16 << 10);
	b := time_of(f, pattern, 64 << 10);
	// Linear is 4x. Under a millisecond at the larger size is noise.
	if b < 0.001 || b < a * 8 return true;
	if !quiet print("fuzz scale: % on repeated \"%\": % ms at 16 KiB, % ms at 64 KiB\n", name, pattern, a * 1000, b * 1000);
	return false;
}

scale_sink: int;

run_scale :: () -> bool {
	ok := true;
	// A check that has never failed proves nothing: this scan from every 8th byte must be caught.
	quadratic :: (t: string) {
		for i: 0..t.count / 8 - 1 for j: i * 8..t.count - 1 scale_sink += t[j];
	}
	if scale_one("self-test", "ab", quadratic, quiet = true) {
		print("fuzz scale: a quadratic scan passed, so the check is broken\n");
		ok = false;
	}
	for SCALE_MD if !scale_one("markdown", it, (t: string) { md_parse(t); md_inline(t); }) ok = false;
	for SCALE_JSON if !scale_one("json", it, (t: string) { etf.from_json(t,, temp); }) ok = false;
	for SCALE_SVG if !scale_one("svg", it, (t: string) { vector.parse_svg(t, temp); }) ok = false;
	for SCALE_ALTSVC if !scale_one("altsvc", it, (t: string) { altsvc.parse(t); }) ok = false;
	for SCALE_PAGE if !scale_one("page", it, (t: string) { serve.scan_page(t); }) ok = false;
	return ok;
}

// ---- The fence allocator ----

PAGE :: 4096;
QUARANTINE :: 4096;

Fence_Head :: struct {
	magic: u64;
	size: s64;   // The caller's.
	mapped: s64; // Head page, data pages and guard page.
	next, prev: *Fence_Head;
	freed: bool;
}
FENCE_MAGIC :: 0xFE7CE_0000_C0DE;

fence_mu: locks.Mutex;
fence_live: *Fence_Head;
fence_ring: [QUARANTINE]*Fence_Head;
fence_at: int;

#if OS == .WINDOWS {
	kernel32 :: #system_library "kernel32";
	VirtualAlloc :: (addr: *void, size: u64, type: u32, protect: u32) -> *void #foreign kernel32;
	VirtualFree :: (addr: *void, size: u64, type: u32) -> s32 #foreign kernel32;
	VirtualProtect :: (addr: *void, size: u64, protect: u32, old: *u32) -> s32 #foreign kernel32;
	CreateFileA :: (name: *u8, access: u32, share: u32, security: *void, disposition: u32, flags: u32, template: *void) -> *void #foreign kernel32;
	CreateFileMappingA :: (file: *void, security: *void, protect: u32, high: u32, low: u32, name: *u8) -> *void #foreign kernel32;
	MapViewOfFile :: (mapping: *void, access: u32, high: u32, low: u32, n: u64) -> *void #foreign kernel32;
	map_file :: (path: string, n: s64) -> *u8 {
		file := CreateFileA(temp_c_string(path), 0xC000_0000, 3, null, 2, 0x80, null); // Read and write, created afresh.
		mapping := CreateFileMappingA(file, null, 0x04, 0, xx n, null);
		return ifx mapping then MapViewOfFile(mapping, 0xF001F, 0, 0, 0) else null;
	}
	map_pages :: (n: s64) -> *u8 { return VirtualAlloc(null, xx n, 0x3000, 0x04); }
	unmap_pages :: (p: *void, n: s64) { VirtualFree(p, 0, 0x8000); }
	block_pages :: (p: *void, n: s64) { old: u32; VirtualProtect(p, xx n, 0x01, *old); }
} else {
	#import "POSIX";
	map_file :: (path: string, n: s64) -> *u8 {
		fd := open(temp_c_string(path), O_RDWR | O_CREAT | O_TRUNC, 0x1A4);
		if fd < 0 || ftruncate(fd, n) != 0 return null;
		p := mmap(null, xx n, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		return ifx p == MAP_FAILED then null else p;
	}
	map_pages :: (n: s64) -> *u8 {
		p := mmap(null, xx n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		return ifx p == MAP_FAILED then null else p;
	}
	unmap_pages :: (p: *void, n: s64) { munmap(p, xx n); }
	block_pages :: (p: *void, n: s64) { mprotect(p, xx n, PROT_NONE); }
}

too_big :: (size: s64) {
	if size <= MAX_ALLOC return;
	print("fuzz alloc: one allocation of % bytes\n", size);
	exit(5);
}

fence_head :: (p: *void) -> *Fence_Head {
	page := cast(u64) p & ~cast(u64) (PAGE - 1);
	h := cast(*Fence_Head) (page - PAGE);
	if h.magic != FENCE_MAGIC {
		print("fuzz fence: free or resize of %, which this allocator never returned\n", p);
		if context.stack_trace print_stack_trace(context.stack_trace);
		exit(5);
	}
	return h;
}

fence_alloc :: (size: s64) -> *void {
	too_big(size);
	rounded := (max(size, 1) + 15) & ~15; // A zero-byte block (an empty file read) would otherwise start on the guard page, and its free would look foreign. Callers expect 16-byte alignment, so an overrun under that goes unseen.
	data_pages := max((rounded + PAGE - 1) & ~(PAGE - 1), PAGE);
	mapped := PAGE + data_pages + PAGE;
	base := map_pages(mapped);
	if !base { print("fuzz fence: out of memory mapping % bytes\n", mapped); exit(5); }
	block_pages(base + mapped - PAGE, PAGE);
	h := cast(*Fence_Head) base;
	h.* = .{magic = FENCE_MAGIC, size = size, mapped = mapped, next = fence_live};
	if fence_live fence_live.prev = h;
	fence_live = h;
	return base + mapped - PAGE - rounded;
}

fence_free :: (p: *void) {
	h := fence_head(p);
	if h.freed {
		print("fuzz fence: double free of %\n", p);
		exit(5);
	}
	h.freed = true;
	if h.prev h.prev.next = h.next; else fence_live = h.next;
	if h.next h.next.prev = h.prev;
	block_pages((cast(*u8) h) + PAGE, h.mapped - PAGE);
	old := fence_ring[fence_at];
	if old unmap_pages(old, old.mapped);
	fence_ring[fence_at] = h;
	fence_at = (fence_at + 1) % QUARANTINE;
}

fence_proc :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, allocator_data: *void) -> *void {
	if mode == {
		case .ALLOCATE;
			locks.guard(*fence_mu);
			return fence_alloc(size);
		case .RESIZE;
			locks.guard(*fence_mu);
			p := fence_alloc(size);
			if old_memory {
				h := fence_head(old_memory);
				memcpy(p, old_memory, min(min(size, old_size), h.size));
				fence_free(old_memory);
			}
			return p;
		case .FREE;
			if old_memory { locks.guard(*fence_mu); fence_free(old_memory); }
			return null;
		case .CAPS;
			if old_memory { name := cast(*string) old_memory; name.* = "fuzz fence"; }
			return null;
	}
	return null;
}

// Whatever an input left behind goes with it, so a leak on an error path doesn't exhaust the address space.
fence_reset :: () {
	locks.guard(*fence_mu);
	while fence_live {
		p := fence_live;
		fence_live = p.next;
		unmap_pages(p, p.mapped);
	}
}

// The heap for inputs off the fence: only the size tripwire.
plain_proc :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, allocator_data: *void) -> *void {
	if mode == .ALLOCATE || mode == .RESIZE too_big(size);
	a := context.default_allocator;
	return a.proc(mode, size, old_size, old_memory, a.data);
}

// ---- Coverage ----
//
// build.jai's cover() makes every block of src/ bump context.fuzz_cov, on any thread that inherits this
// context. An input that hits a block, or hits it a new order of magnitude of times, joins the corpus:
// that is what lets runs build on each other instead of each starting over from the seeds.

#add_context fuzz_cov: *u8;

CORPUS_DIR :: "build/fuzz_corpus";
MAX_CORPUS :: 1 << 16;

cov_blocks: int;
cov_map: *u8;
cov_seen: *u8;
COV_BUCKET :: #run () -> [256]u8 {
	out: [256]u8;
	for 1..255 {
		out[it] = xx ifx it == 1 then 1 else ifx it == 2 then 2 else ifx it == 3 then 4
			else ifx it < 8 then 8 else ifx it < 16 then 16 else ifx it < 32 then 32 else ifx it < 128 then 64 else 128;
	}
	return out;
}();

cov_init :: () {
	path := tprint("%.blocks", path_strip_extension(get_path_of_running_executable())); // A soak runs a copy.
	text, ok := read_entire_file(path);
	if !ok { print("fuzz: no %\n", path); exit(2); }
	for cast([]u8) text if it == #char "\n" cov_blocks += 1;
	free(text);
	cov_map = alloc(cov_blocks + 8);
	cov_seen = alloc(cov_blocks + 8);
	memset(cov_map, 0, cov_blocks + 8);
	memset(cov_seen, 0, cov_blocks + 8);
	context.fuzz_cov = cov_map;
}

// cov_new takes what the last input hit into cov_seen; true when any of it is new.
cov_new :: () -> bool #no_abc {
	found := false;
	for i: 0..cov_blocks - 1 {
		hit := cov_map[i];
		if !hit continue;
		bit := COV_BUCKET[hit];
		if bit & ~cov_seen[i] {
			cov_seen[i] |= bit;
			found = true;
		}
	}
	return found;
}

cov_reached :: () -> int {
	n := 0;
	for i: 0..cov_blocks - 1 if cov_seen[i] n += 1;
	return n;
}

// tools/fuzz_report.py reads these to show what no target reaches.
cov_save :: (target: string) {
	make_directory_if_it_does_not_exist("build/fuzz_cov", recursive = true);
	write_entire_file(tprint("build/fuzz_cov/%.bin", target), cov_seen, cov_blocks);
}

// ---- Running ----

MAX_INPUT :: 32 << 20;
MAX_GROWN :: 64 << 10; // What mutation may grow an input to.

input_started: s64; // Milliseconds, 0 between inputs. The watchdog thread reads it.
hang_limit_s := HANG_S;
last_path: string;
last_map: *u8;
replaying: bool; // `one` shows what a generator made of its input, which is how to read a failure.

now_ms :: () -> s64 { return to_milliseconds(current_time_monotonic()); }

watchdog :: (thread: *Thread) -> s64 {
	while true {
		sleep_milliseconds(100);
		t := atomic_read(*input_started);
		if t && now_ms() - t > hang_limit_s * 1000 {
			print("fuzz hang: an input ran past % s, saved as %\n", hang_limit_s, last_path);
			exit(3);
		}
	}
	return 0;
}

hash_of :: (b: []u8) -> u64 {
	h: u64 = 0xcbf2_9ce4_8422_2325;
	for b { h ^= it; h *= 0x100_0000_01b3; }
	return h;
}

run_one :: (target: Target, input: []u8) {
	n := min(input.count, MAX_INPUT);
	(cast(*s64) last_map).* = n;
	memcpy(last_map + 8, input.data, n);
	// With the debugger on, every allocation must reach the heap it tracks: skip the fence.
	// A gateway's writer thread would race the fence, which takes no lock.
	fence := !MEM_DEBUG && hash_of(input) % FENCE_ONE_IN == 0 && target.name != "serve" && target.name != "dht" && target.name != "ui";
	hang_limit_s = ifx fence || target.name == "ui" then HANG_FENCE_S else HANG_S;
	if target.name == "suite2_packets" suite2_packets_setup();
	else if target.name == "triple_packets" triple_setup();
	else if target.name == "directory_bundle" directory_bundle_setup();
	else if target.name == "lms" lms_setup();
	else if target.name == "import_keypair" || target.name == "import_recovery" || target.name == "verify_device_cert" || target.name == "read_log_file" identity_setup();
	else if target.name == "dht" dht_setup();
	memset(cov_map, 0, cov_blocks);
	atomic_swap(*input_started, now_ms());
	{
		push_allocator(ifx fence then Allocator.{fence_proc, null} else .{plain_proc, null});
		target.run(input);
	}
	atomic_swap(*input_started, 0);
	if fence fence_reset();
}

// Seeds that only code can make: real encodings, and blobs of the exact length a parser wants, so that a
// mutation gets past the length check to the fields. A signature or hash still stops it past that; the
// layers behind one need a target of their own that holds real keys.
add_built_seeds :: (name: string, seeds: *[..][]u8) {
	add :: (s: string) #expand { array_add(`seeds, cast([]u8) s); }
	sized :: (n: int, head: ..u8) -> []u8 #expand {
		b := NewArray(n, u8);
		memcpy(b.data, head.data, head.count);
		array_add(`seeds, b);
		return b;
	}
	if name == {
		case "etf"; #through;
		case "json";
			// Real gateway traffic, with the shapes and sizes Discord sends.
			text := read_entire_file("tests/data/gw_a.jsonl");
			kept := 0;
			for line: split(text, "\n") {
				if line.count > 8192 || kept >= 32 continue;
				v, err := etf.from_json(line);
				if err != .None continue;
				kept += 1;
				if name == "json" add(line);
				else {
					b, e := etf.encode(v);
					if e == .None array_add(seeds, b);
				}
			}
		case "rtp";
			b := sized(voice.DISCOVERY_LEN);
			voice.build_discovery_response(b, 7, "203.0.113.5", 50000);
			r := NewArray(256, u8);
			n := voice.build_report(r, 1, true, 2, 3, 4, 5, voice.Report_Block.[.{}]);
			r.count = n;
			array_add(seeds, r);
		case "e2e";
			sized(e2e.HELLO_BYTES, e2e.VERSION, xx e2e.Kind.Hello);
			sized(e2e.INIT_PREFIX_BYTES + e2e.HEADER_BYTES + e2e.TAG_BYTES + 1, e2e.VERSION, xx e2e.Kind.Init);
			b := e2e.Body.{content = .Text, text = "hi"};
			array_add(seeds, e2e.encode_body(b));
		case "url";
			add("http://[::1]/");
			add("Wed, 21 Oct 2026 07:28:00 GMT");
			add("socks5://user:pw@127.0.0.1:1080");
			add("2026-11-02T00:00:00.000000+00:00");
			add("fastcord://invite/abc");
		case "authority";
			sized(authority.CHECKPOINT_BYTES);
			u := sized(2 + authority.CHECKPOINT_BYTES + crypto.SLHDSA_SIGNATURE_BYTES + 2, 1);
			k := sized(8 + 2 + 64 + 32 + 32 + 64 + 32 + 32 + 32, #char "f", #char "c", #char "k", #char "e", #char "y", #char "v", #char "1", #char "\n");
		case "http";
			add("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n");
			add("HTTP/1.1 301 Moved\r\nLocation: /x\r\nConnection: close\r\n\r\nbody until close");
			add("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n");
	}
}

json_grown: int;

// Parses the input and changes a few values in the tree: extreme numbers, other types, repeated items.
mutate_json :: (src: []u8) -> []u8, bool {
	root, err := etf.from_json(cast(string) src,, temp);
	if err != .None return .[], false;
	walk :: (v: *etf.Value, depth: int) {
		ODD :: etf.Value.[.{}, .{kind = .Bool, b = true}, .{kind = .Int, i = 0}, .{kind = .Int, i = -1}, .{kind = .Int, i = 0x7FFF_FFFF_FFFF_FFFF}, .{kind = .Int, i = 1000000000}, .{kind = .Float, f = 1000000000000000}, .{kind = .String}, .{kind = .List}, .{kind = .Map}];
		if random_get() % 24 == 0 { v.* = ODD[random_get() % ODD.count]; return; }
		if depth > 32 return;
		if v.kind == .List && v.list.count {
			if random_get() % 16 == 0 && json_grown < 64 << 10 {
				// Many of one item: the shape of counts nobody capped. Nested repeats multiply, so bound them.
				n := v.list.count * (cast(int) (random_get() % 16) + 2);
				json_grown += n;
				out := NewArray(n, etf.Value,, temp);
				for * out it.* = v.list[it_index % v.list.count];
				v.list = out;
			}
			for * v.list walk(it, depth + 1);
		} else if v.kind == .Map {
			if v.map.count && random_get() % 16 == 0 {
				v.map[random_get() % cast(u64) v.map.count] = v.map[v.map.count - 1];
				v.map.count -= 1;
			}
			for * v.map walk(*it.value, depth + 1);
		}
	}
	json_grown = 0;
	walk(*root, 0);
	// Repeated items share their children, so a repeat inside one multiplies past what json_grown counted.
	nodes :: (v: etf.Value, budget: *int, depth: int) {
		budget.* -= 1;
		if budget.* <= 0 || depth > 64 return;
		if v.kind == .List for v.list nodes(it, budget, depth + 1);
		if v.kind == .Map for v.map nodes(it.value, budget, depth + 1);
	}
	budget := 256 << 10;
	nodes(root, *budget, 0);
	if budget <= 0 return .[], false;
	return cast([]u8) json_of(root), true;
}

// pick_seed favours what coverage found last: that's where the unexplored code is.
pick_seed :: (seeds: [][]u8) -> []u8 {
	n := cast(u64) seeds.count;
	if random_get() % 2 return seeds[seeds.count - 1 - cast(int) (random_get() % min(n, 32))];
	return seeds[random_get() % n];
}

mutate :: (seeds: [][]u8) -> []u8 {
	src := pick_seed(seeds);
	out: [..]u8;
	out.allocator = temp;
	array_add(*out, ..src);
	INTERESTING :: u8.[0, 1, 0x7F, 0x80, 0xFF, #char "[", #char "{", #char "\"", #char "-", #char "9"];
	for 0..cast(int) (random_get() % 4) {
		if !out.count { array_add(*out, xx random_get()); continue; }
		at := cast(int) (random_get() % cast(u64) out.count);
		if random_get() % 7 == {
		case 6; // A sequence goes on past its end with another's, so runs grow deeper than either.
			other := pick_seed(seeds);
			if out.count + other.count <= MAX_GROWN array_add(*out, ..other);
		case 0; out[at] ^= cast(u8) (1 << (random_get() % 8));
		case 1; out[at] = INTERESTING[random_get() % INTERESTING.count];
		case 2; out[at] = xx random_get();
		case 3; // Delete a run.
			n := min(cast(int) (random_get() % 16) + 1, out.count - at);
			for at..out.count - n - 1 out[it] = out[it + n];
			out.count -= n;
		case 4; // Repeat a run.
			n := min(cast(int) (random_get() % 16) + 1, out.count - at);
			piece := array_copy(array_view(out, at, n),, temp);
			for 1..cast(int) (random_get() % 8) + 1 array_add(*out, ..piece);
		case 5; // Splice in part of another seed.
			other := seeds[random_get() % cast(u64) seeds.count];
			if !other.count continue;
			from := cast(int) (random_get() % cast(u64) other.count);
			array_add(*out, ..array_view(other, from, min(256, other.count - from)));
		}
	}
	return out;
}

fresh :: () -> []u8 {
	out := NewArray(cast(int) (random_get() % 1024) + 16, u8, false,, temp);
	for * out it.* = xx random_get();
	return out;
}

main :: () {
	args := get_command_line_arguments();
	name := ifx args.count > 1 then args[1] else "";
	netio.no_network = true;
	if name == "list" { for TARGETS if it.name != "ui" print("%\n", it.name); return; }
	if name == "scale" { if !run_scale() exit(6); return; }
	ti := -1;
	for TARGETS if it.name == name ti = it_index;
	if ti < 0 { print("fuzz: unknown target %\n", name); exit(2); }
	target := TARGETS[ti];
	make_directory_if_it_does_not_exist("build/fuzz_inputs", recursive = true);
	cov_init();
	last_path = sprint("build/fuzz_inputs/%.last", target.name);
	last_map = map_file(last_path, MAX_INPUT + 8);
	if !last_map { print("fuzz: can't map %\n", last_path); exit(2); }
	wd: Thread;
	thread_init(*wd, watchdog);
	thread_start(*wd);
	// `one <file>` runs one input and nothing else, for tools/fuzz_min.py.
	if args.count > 3 && args[2] == "one" {
		data, ok := read_entire_file(args[3]);
		if !ok exit(2);
		replaying = true;
		run_one(target, cast([]u8) data);
		exit(0);
	}
	seconds := ifx args.count > 2 then string_to_int(args[2]) else 30;
	seeds: [..][]u8;
	dir := tprint("tests/fuzz/%", target.name);
	for ifx file_exists(dir) then file_list(dir) else .[] {
		data, ok := read_entire_file(it);
		if !ok continue;
		reset_temporary_storage();
		run_one(target, cast([]u8) data);
		cov_new();
		array_add(*seeds, cast([]u8) data);
	}
	replayed := seeds.count;
	// What earlier runs found; they stop at nothing here, since a bad entry would have stopped them.
	corpus_dir := sprint("%/%", CORPUS_DIR, target.name);
	make_directory_if_it_does_not_exist(corpus_dir, recursive = true);
	for file_list(corpus_dir) {
		data, ok := read_entire_file(it);
		if !ok continue;
		reset_temporary_storage();
		run_one(target, cast([]u8) data);
		if cov_new() array_add(*seeds, cast([]u8) data);
		else free(data);
	}
	corpus := seeds.count - replayed;
	for split(target.fixtures, " ") {
		if !it continue;
		data, ok := read_entire_file(it);
		if ok array_add(*seeds, cast([]u8) data);
	}
	add_built_seeds(target.name, *seeds);
	if target.seed array_add(*seeds, cast([]u8) target.seed);
	if !seeds array_add(*seeds, .[]);
	random_seed(cast(u64) to_milliseconds(current_time_consensus()));
	start := seconds_since_init();
	runs := 0;
	while seconds_since_init() - start < xx seconds {
		reset_temporary_storage();
		input: []u8;
		if target.input == .Choices && random_get() % 2 == 0 input = fresh();
		else if target.input == .Json && random_get() % 4 {
			ok: bool;
			input, ok = mutate_json(seeds[random_get() % cast(u64) seeds.count]);
			if !ok input = mutate(seeds);
		} else input = mutate(seeds);
		run_one(target, input);
		runs += 1;
		if cov_new() && seeds.count < MAX_CORPUS {
			kept := array_copy(input);
			array_add(*seeds, kept);
			write_entire_file(tprint("%/%.bin", corpus_dir, formatInt(hash_of(kept), base = 16)), kept.data, kept.count);
		}
	}
	cov_save(target.name);
	#if MEM_DEBUG report_memory_leaks();
	print("fuzz %: % files replayed, % runs, no failure; % blocks reached of %, corpus % -> %\n", target.name, replayed, runs, cov_reached(), cov_blocks, corpus, seeds.count - replayed);
	for i: 0..hit_count - 1 print("  % took % of % (% in 1000)\n", hits[i].name, hits[i].ok, hits[i].all, hits[i].ok * 1000 / hits[i].all);
	exit(0); // The watchdog never returns.
}
