// LMS check (FEDERATED.md 16.5): jai build.jai - run src/tests/lms.jai, then build/lms.exe. RFC 8554's test cases 1 and 2
// (tests/data/lms), the wire sizes, the times, and the state file: a restart never reuses a leaf, however the writer
// died (every step of the durable write is failed in turn), and a copied, altered or used-up file ends its chain.
// Writes only under build/lms_test.
#import "Basic";
#import "File";
#import "File_Utilities";
#import "String";
crypto :: #import "crypto";
#if OS == .WINDOWS {
	msvcprt :: #library,system,no_dll,link_always "msvcprt";
	ws2_32 :: #library,system,link_always "ws2_32"; // BoringSSL's socket BIOs come in with the AEADs.
}

failed := 0;
check :: (ok: bool, what: string, loc := #caller_location) {
	if !ok { print("FAIL: % (line %)\n", what, loc.line_number); failed += 1; }
}
hex_value :: (c: u8) -> int {
	if c >= #char "0" && c <= #char "9" return c - #char "0";
	if c >= #char "a" && c <= #char "f" return c - #char "a" + 10;
	return -1;
}
from_hex :: (s: string) -> []u8 {
	out := NewArray(s.count / 2, u8, false);
	for 0..out.count - 1 out[it] = xx (hex_value(s[2 * it]) * 16 + hex_value(s[2 * it + 1]));
	return out;
}
ms :: (t0: Apollo_Time) -> float64 { return to_float64_seconds(current_time_monotonic() - t0) * 1000; }
same :: (a: []u8, b: []u8) -> bool { return crypto.constant_time_equal(a, b); }

DIR :: "build/lms_test";

test_rfc :: () {
	text, ok := read_entire_file("tests/data/lms/rfc8554.txt");
	check(ok, "read RFC 8554's test cases");
	for n: 1..2 {
		pub, msg, sig: []u8;
		for line: split(text, "\n") {
			f := split(trim(line), " ");
			if f.count != 3 || f[1] != tprint("%", n) continue;
			if f[0] == "pub" pub = from_hex(f[2]);
			if f[0] == "msg" msg = from_hex(f[2]);
			if f[0] == "sig" sig = from_hex(f[2]);
		}
		check(pub.count == 60 && msg.count > 100 && sig.count > 2000, tprint("test case % read", n));
		check(crypto.hss_verify(pub, msg, sig), tprint("RFC 8554 test case % verifies", n));
		bad := array_copy(sig);
		for at: int.[4, 8, 40, 100, 1000, sig.count - 40, sig.count - 1] {
			bad[at] ^= 1;
			check(!crypto.hss_verify(pub, msg, bad), tprint("test case %, byte % changed, is refused", n, at));
			bad[at] ^= 1;
		}
		other := array_copy(msg);
		other[0] ^= 1;
		check(!crypto.hss_verify(pub, other, sig), tprint("test case %, another message, is refused", n));
		check(!crypto.hss_verify(pub, msg, array_view(sig, 0, sig.count - 1)), tprint("test case %, a short signature, is refused", n));
	}
}

test_sign :: () {
	install: [32]u8;
	chain: [16]u8;
	crypto.random_bytes(install);
	crypto.random_bytes(chain);
	path := tprint("%/a.lms", DIR);
	t0 := current_time_monotonic();
	l, pub, ok := crypto.lms_generate(path, install, chain);
	print("lms keygen: % ms\n", ms(t0));
	check(ok, "a key generates");
	if !ok return;
	check(crypto.LMS_SIGNATURE_BYTES == 1452 && crypto.LMS_PUBLIC_BYTES == 56, "sizes");
	msg := cast([]u8) "a message of a group";
	t0 = current_time_monotonic();
	sig, sok := crypto.lms_sign(l, msg);
	print("lms first sign: % ms\n", ms(t0));
	check(sok && crypto.lms_leaf(sig) == 0, "the first signature uses leaf 0");
	t0 = current_time_monotonic();
	for 0..99 crypto.lms_verify(pub, msg, sig);
	print("lms verify: % ms\n", ms(t0) / 100);
	check(crypto.lms_verify(pub, msg, sig), "it verifies");
	check(!crypto.lms_verify(pub, cast([]u8) "another", sig), "another message is refused");
	bad := array_copy(sig);
	for at: int.[0, 3, 4, 7, 8, 20, 39, 40, 500, 1127, 1128, 1131, 1132, 1200, 1451] {
		bad[at] ^= 0x10;
		check(!crypto.lms_verify(pub, msg, bad), tprint("byte % changed is refused", at));
		bad[at] ^= 0x10;
	}
	check(!crypto.lms_verify(pub, msg, array_view(sig, 0, 1451)), "short refused");
	wrong := array_copy(pub);
	for at: int.[3, 7, 8, 24, 55] {
		wrong[at] ^= 1;
		check(!crypto.lms_verify(wrong, msg, sig), tprint("key byte % changed is refused", at));
		wrong[at] ^= 1;
	}
	// Signing many: leaves count up, each verifies, and the writes are one per 16.
	crypto.lms_set_fault(0);
	steps0 := crypto.lms_steps();
	t0 = current_time_monotonic();
	last := 0;
	for 1..199 {
		s, sok2 := crypto.lms_sign(l, msg);
		check(sok2 && crypto.lms_leaf(s) == last + 1 && crypto.lms_verify(pub, msg, s), "leaves count up");
		last = crypto.lms_leaf(s);
	}
	print("lms sign (200): % ms each\n", ms(t0) / 199);
	steps := crypto.lms_steps() - steps0;
	print("lms durable-write steps for 199 more signatures: %\n", steps);

	// The state resumes at the reserved index: never before the last signature, at most 16 past it.
	crypto.lms_close(*l);
	t0 = current_time_monotonic();
	l2, err := crypto.lms_open(path, install, chain);
	print("lms open: % ms\n", ms(t0));
	check(err == .Ok, "the state opens again");
	next := crypto.lms_next(l2);
	check(next > last && next <= last + 16, tprint("resumes past the last leaf: % after %", next, last));
	s2, ok2 := crypto.lms_sign(l2, msg);
	check(ok2 && crypto.lms_leaf(s2) == next && crypto.lms_verify(pub, msg, s2), "and signs from there");
	crypto.lms_close(*l2);

	// Another installation, another chain, a damaged file: all refused.
	other: [32]u8 = install;
	other[5] ^= 1;
	_, err = crypto.lms_open(path, other, chain);
	check(err == .Other_Install, "another installation's ID ends the chain");
	otherc: [16]u8 = chain;
	otherc[0] ^= 1;
	_, err = crypto.lms_open(path, install, otherc);
	check(err == .Other_Chain, "another chain's ID ends the chain");
	_, err = crypto.lms_open(tprint("%/none.lms", DIR), install, chain);
	check(err == .Missing, "a missing file");
	raw, _ := read_entire_file(path);
	for at: int.[0, 9, 41, 57, 70, 130, 200, raw.count - 1] {
		bad_file := copy_string(raw);
		bad_file[at] ^= 0x01;
		write_entire_file(tprint("%/b.lms", DIR), bad_file);
		_, err = crypto.lms_open(tprint("%/b.lms", DIR), install, chain);
		check(err != .Ok, tprint("a state file with byte % changed is refused", at));
	}
	write_entire_file(tprint("%/b.lms", DIR), slice(raw, 0, raw.count - 1));
	_, err = crypto.lms_open(tprint("%/b.lms", DIR), install, chain);
	check(err != .Ok, "a truncated state file is refused");
	write_entire_file(tprint("%/b.lms", DIR), "");
	_, err = crypto.lms_open(tprint("%/b.lms", DIR), install, chain);
	check(err != .Ok, "an empty state file is refused");
}

// Signs until the tree is used up: 1,024 signatures, all distinct leaves, then no more, and the file says so.
test_exhaust :: () {
	install: [32]u8;
	chain: [16]u8;
	crypto.random_bytes(install);
	crypto.random_bytes(chain);
	path := tprint("%/c.lms", DIR);
	l, pub, ok := crypto.lms_generate(path, install, chain);
	check(ok, "a key generates");
	if !ok return;
	seen: [1024]bool;
	good := 0;
	for 0..1023 {
		s, sok := crypto.lms_sign(l, cast([]u8) "m");
		q := crypto.lms_leaf(s);
		if sok && q == it && !seen[q] && crypto.lms_verify(pub, cast([]u8) "m", s) { seen[q] = true; good += 1; }
	}
	check(good == 1024, tprint("1,024 distinct leaves signed: %", good));
	_, sok := crypto.lms_sign(l, cast([]u8) "m");
	check(!sok, "a used-up key signs no more");
	crypto.lms_close(*l);
	_, err := crypto.lms_open(path, install, chain);
	check(err == .Used_Up, "a used-up state file ends its chain");
}

// The crash test. A write has STEPS steps (create, write, flush, close, rename, flush the folder, as counted by the
// wrapper). For each step, and for the first, second and third write, that step fails, standing for the machine dying
// there: everything before it happened, nothing after. Then the process restarts (opens the file again) or, in the
// other mode, carries on with the same handle. Over all of it no leaf is ever signed twice.
test_crash :: () {
	install: [32]u8;
	chain: [16]u8;
	crypto.random_bytes(install);
	crypto.random_bytes(chain);
	// How many steps does one write take?
	probe := tprint("%/probe.lms", DIR);
	crypto.lms_set_fault(0);
	s0 := crypto.lms_steps();
	pl, _, pok := crypto.lms_generate(probe, install, chain);
	STEPS := crypto.lms_steps() - s0;
	check(pok && STEPS >= 5, tprint("a write takes % steps", STEPS));
	crypto.lms_close(*pl);

	runs := 0;
	for restart: 0..1 for write: 1..4 for step: 1..STEPS {
		path := tprint("%/crash.lms", DIR);
		file_delete(path);
		file_delete(tprint("%.tmp", path));
		crypto.lms_set_fault(0);
		l, pub, ok := crypto.lms_generate(path, install, chain);
		if !ok { check(false, "generate for the crash test"); return; }
		used: [1024]bool;
		signed := 0;
		fired := false;
		crypto.lms_set_fault((write - 1) * STEPS + step);
		for 0..199 {
			s, sok := crypto.lms_sign(l, cast([]u8) "m");
			if sok {
				q := crypto.lms_leaf(s);
				if q < 0 || q >= 1024 || used[q] { check(false, tprint("leaf % signed twice (restart %, write %, step %)", q, restart, write, step)); return; }
				used[q] = true;
				signed += 1;
				check(crypto.lms_verify(pub, cast([]u8) "m", s), "a signature verifies");
				continue;
			}
			// The signature was refused because a write failed: no signature exists. The writer is now healthy again.
			fired = true;
			crypto.lms_set_fault(0);
			if restart {
				crypto.lms_close(*l);
				err: crypto.Lms_Error;
				l, err = crypto.lms_open(path, install, chain);
				if err != .Ok { check(false, tprint("reopen after a crash at write %, step %: %", write, step, err)); return; }
			}
		}
		check(fired, tprint("the fault fired (write %, step %)", write, step));
		check(signed >= 150, tprint("signing carried on after the fault: %", signed));
		// One more restart at the end: still past everything signed.
		crypto.lms_close(*l);
		fin_err: crypto.Lms_Error;
		l, fin_err = crypto.lms_open(path, install, chain);
		err := fin_err;
		check(err == .Ok, "the final reopen");
		if err == .Ok {
			top := 0;
			for used if it top = it_index;
			check(crypto.lms_next(l) > top, "the file resumes past the highest leaf signed");
			crypto.lms_close(*l);
		}
		runs += 1;
	}
	crypto.lms_set_fault(0);
	print("lms crash runs: %, no leaf reused\n", runs);

	// A crash during the very first write of generate leaves no usable file or a whole one, never half of one.
	for step: 1..STEPS {
		path := tprint("%/first.lms", DIR);
		file_delete(path);
		file_delete(tprint("%.tmp", path));
		crypto.lms_set_fault(step);
		l, _, ok := crypto.lms_generate(path, install, chain);
		crypto.lms_set_fault(0);
		if ok { crypto.lms_close(*l); continue; }
		l2, err := crypto.lms_open(path, install, chain);
		check(err == .Missing || err == .Ok, tprint("a crash at step % of the first write leaves nothing or a whole file: %", step, err));
		if err == .Ok crypto.lms_close(*l2);
	}
}

main :: () {
	delete_directory(DIR);
	make_directory_if_it_does_not_exist(DIR, recursive = true);
	test_rfc();
	test_sign();
	test_exhaust();
	test_crash();
	print("lms: % failed\n", failed);
	exit(xx ifx failed then 1 else 0);
}
