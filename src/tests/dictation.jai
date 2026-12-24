// Dictation's words in a text the user edits meanwhile (ui.Live_Range), random edits against random drafts:
// jai build.jai - run src/tests/dictation.jai, then build/dictation [seconds] [seed].
// The words are capitals and the user's letters lower case, so what each side wrote can be told apart.
#import "Basic";
#import "Random";
#import "String";
#import "System";
ui :: #import "ui";

rnd :: (n: s64) -> s64 { return cast(s64) (random_get() % cast(u64) n); }

words :: (from: string, n: int) -> string {
	b: String_Builder;
	b.allocator = temp;
	for 1..n append(*b, from[rnd(from.count)]);
	return builder_to_string(*b,, temp);
}

clip_get :: () -> string { return words("ab ", 1 + rnd(5)); }
clip_set :: (s: string) {}

main :: () {
	args := get_command_line_arguments();
	seconds := ifx args.count > 1 then string_to_int(args[1]) else 10;
	seed := cast(u64) ifx args.count > 2 then string_to_int(args[2]) else to_nanoseconds(current_time_consensus());
	print("seed %\n", seed);
	random_seed(seed);
	runs, writes, moved, broken, sent: int;
	start := current_time_monotonic();
	while to_float64_seconds(current_time_monotonic() - start) < xx seconds {
		runs += 1;
		e: ui.Editor;
		r: ui.Live_Range;
		ui.editor_set_text(*e, words("ab ,.\n", rnd(12)));
		draft: string;
		for step: 1..60 {
			reset_temporary_storage();
			fail :: (what: string) #expand {
				print("FAIL %: seed % run % step %: \"%\" live [%, %) caret % mark % draft \"%\"\n", what, seed, runs, step, ui.editor_text(*e), r.a, r.b, e.caret, e.mark, draft);
				exit(1);
			}
			if rnd(3) {
				// A frame of the user's: a few keys, sometimes none.
				before := copy_string(ui.editor_text(*e),, temp);
				caret, mark := e.caret, e.mark;
				for 1..rnd(4) {
					ev := ui.Input_Event.{kind = .Key_Down};
					if rnd(12) == {
					case 0; ev.key = .Left;
					case 1; ev.key = .Right;
					case 2; ev.key = .Home;
					case 3; ev.key = .End;
					case 4; ev.key = .Backspace;
					case 5; ev.key = .Delete;
					case 6; ev.key = .Z; ev.mods = .Ctrl;
					case 7; ev.key = .V; ev.mods = .Ctrl;
					case 8; ev.key = .Left; ev.mods = .Shift;
					case; ev.kind = .Text; ev.text = words("aabb ,", 1);
					}
					ui.editor_event(*e, ev, null, clip_get, clip_set);
				}
				was_open := r.open;
				change := ui.live_follow(*r, *e);
				if r.seen != ui.editor_text(*e) fail("seen");
				if was_open {
					if change == .None && (before != ui.editor_text(*e) || caret != e.caret || mark != e.mark) fail("a change was missed");
					if r.open && slice(ui.editor_text(*e), r.a, r.b - r.a) != draft fail("the range lost its words");
					if change == .Moved moved += 1;
					if change == .Broken { broken += 1; if r.open fail("broken but open"); }
				}
				continue;
			}
			if !r.open {
				ui.live_begin(*r, *e);
				if r.a != r.b || e.caret != r.a fail("begin");
			}
			// The rest of the text stays as it was, and the caret with it.
			text := ui.editor_text(*e);
			head, tail := copy_string(slice(text, 0, r.a),, temp), copy_string(slice(text, r.b, text.count - r.b),, temp);
			from_end := ifx e.caret >= r.b then text.count - e.caret else -1;
			at := e.caret;
			says := words("XYZ ", rnd(9));
			ui.live_write(*r, *e, says);
			writes += 1;
			text = ui.editor_text(*e);
			draft = copy_string(slice(text, r.a, r.b - r.a));
			if slice(text, 0, r.a) != head || slice(text, r.b, text.count - r.b) != tail fail("the text around it changed");
			if draft != says && trim(draft) != trim(says) fail("other words");
			if from_end >= 0 && text.count - e.caret != from_end fail("caret after");
			if from_end < 0 && at <= r.a && e.caret != at fail("caret before");
			if ui.live_follow(*r, *e) != .None fail("its own write looked like an edit");
			if rnd(4) == 0 { r.open = false; sent += 1; }
		}
		ui.live_end(*r);
		ui.editor_destroy(*e);
	}
	print("ok: % runs, % writes, % finished, edits around the words %, in them %\n", runs, writes, sent, moved, broken);
}
