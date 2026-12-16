// The key directory in the app (TODO.md Federation 8, FEDERATED.md 16.3): our signed prekey bundle is filed on the DHT
// through each hosted server we're in (their nodes, since we're not one), and another person's is fetched through
// those servers to start an encrypted session with them while they're away. The servers are untrusted: a bundle is
// checked again here (keydir.check) against the root we asked for and the highest seq seen for it. Every network call
// runs on a thread; the signing runs on the e2e thread.

keydir :: #import "keydir";

DIR_PUBLISH_S :: 3 * 24 * 3600.0; // A record lives at most 7 days on the DHT.
DIR_RETRY_S :: 180.0;             // No answer to a single-use set by then: once more with the last-resort set.
DIR_USED_MAX :: 64;               // Set IDs kept per root.
FINGERPRINT_TAG :: "fastcord:";   // In About Me, followed by the root as 43 base64url characters.

Dir_Host :: struct { host: string; port: int; pin: [32]u8; sni: string; token: string; }

Dir_Job :: struct {
	thread: *Thread;
	put: bool;
	hosts: [..]Dir_Host;
	bundle: []u8;       // Put: what to file. Get: what came back, once verified.
	root: [32]u8;       // Get: whose bundle.
	floor: u64;         // Get: the highest seq seen for it.
	result: keydir.Result;
	stored: bool;       // Put: some host took it.
	dm, peer: dc.Snowflake;
	quiet: bool;
}

// Dir_Start: a session started from a fetched bundle that nothing has answered yet. A single-use set may have gone to
// someone else first (the DHT can't take it away), so after DIR_RETRY_S of silence we start again with set 0.
Dir_Start :: struct { dm, peer: dc.Snowflake; bundle: []u8; at: float64; retried, quiet: bool; }

Dir_Published :: struct { client: *dc.Client; at: float64; }

Directory_State :: struct {
	published: [..]Dir_Published;
	jobs: [..]*Dir_Job;
	starts: [..]Dir_Start;
	floors: Table(string, u64);       // root (hex) -> the highest bundle seq seen, so an older copy is refused.
	used: Table(string, [..]u64);     // root (hex) -> IDs of the sets we started sessions with.
	changed: bool;                    // Something persisted moved: settings_save.
}
dir: Directory_State;

directory_frame :: () {
	if !e2e_db || !identity_ready() return;
	// Our bundle, at each login of a hosted server and again every DIR_PUBLISH_S.
	for dir.published if !array_find(connections(), it.client) || platform.time_now() - it.at > DIR_PUBLISH_S remove it;
	for c: connections() if c.cfg.hosted.host && c.store.ready && c.token {
		published := false;
		for dir.published if it.client == c published = true;
		if published continue;
		i := identity_of_client(c);
		if i < 0 || !identity_k2(i) continue;
		array_add(*dir.published, .{c, platform.time_now()});
		r := e2e.request(.Directory, .{carrier = carrier_name(c)});
		r.me = e2e.identity_of(idk.list[i], identity_k2(i));
		r.me.lms = lms_home();
		e2e_submit(r);
	}
	for j: dir.jobs {
		if !thread_is_done(j.thread) continue;
		thread_deinit(j.thread);
		free(j.thread);
		directory_done(j);
		for j.hosts { free(it.host); free(it.sni); free(it.token); }
		array_free(j.hosts);
		free(j.bundle.data);
		free(j);
		remove j;
	}
	if dir.changed { dir.changed = false; settings_save(); }
	now := platform.time_now();
	for * s: dir.starts {
		if s.retried || now - s.at < DIR_RETRY_S continue;
		s.retried = true;
		b, ok := e2e.parse_bundle2(s.bundle, key_now_ms());
		if ok directory_accept(*b, 0, s.dm, s.peer, s.quiet);
		free(s.bundle.data);
		remove s;
	}
}

// directory_made: our Directory request came back; file the bundle through the connection it was made for.
directory_made :: (r: *e2e.Request) {
	c := carrier_client(r.conv.carrier);
	if r.result != .Ok || !c return;
	j := New(Dir_Job);
	j.put = true;
	j.bundle = array_copy(cast([]u8) r.packet,, context.default_allocator);
	directory_hosts(j, c);
	directory_spawn(j);
}

// directory_hosts: the servers a job may ask. A put goes through only, and a get through each of, the connections we
// have (only) the one named; with none given, all of them.
directory_hosts :: (j: *Dir_Job, only: *dc.Client = null) {
	for c: connections() {
		h := c.cfg.hosted;
		if !h.host || !c.token || (only && c != only) continue;
		array_add(*j.hosts, .{copy_string(h.host), h.port, h.pin, copy_string(h.server_id), copy_string(c.token)});
	}
}

directory_spawn :: (j: *Dir_Job) {
	if !j.hosts.count { free(j.bundle.data); array_free(j.hosts); free(j); return; }
	array_add(*dir.jobs, j);
	j.thread = dc.spawn(j, (j: *Dir_Job) {
		if j.put {
			for j.hosts if serve.keydir_put(it.host, it.port, it.pin, it.sni, it.token, j.bundle) j.stored = true;
		} else {
			j.result = .Not_Found;
			for j.hosts {
				b, bytes, res, _ := serve.keydir_get(it.host, it.port, it.pin, it.sni, it.token, j.root, j.floor);
				if res == .Ok {
					j.result = keydir.Result.Ok;
					j.bundle = array_copy(bytes,, context.default_allocator);
					break;
				}
				if res != keydir.Result.Not_Found j.result = res;
			}
		}
		platform.request_frame();
	});
}

// directory_done finishes a job on the UI thread. A put needs nothing more. A get that found nothing falls back to
// a Hello the peer answers once they're online.
directory_done :: (j: *Dir_Job) {
	if j.put return;
	if j.result != .Ok {
		if j.dm send_hello(j.dm, j.quiet);
		return;
	}
	b, r := keydir.check(j.bundle, j.root, j.floor, key_now_ms());
	if r != .Ok {
		if j.dm send_hello(j.dm, j.quiet);
		return;
	}
	key := keys.root_hex(j.root);
	f := table_find_pointer(*dir.floors, key);
	if !f { table_set(*dir.floors, copy_string(key), 0); f = table_find_pointer(*dir.floors, key); }
	if b.seq > f.* { f.* = b.seq; dir.changed = true; }
	used := table_find_pointer(*dir.used, key);
	if !used { none: [..]u64; table_set(*dir.used, copy_string(key), none); used = table_find_pointer(*dir.used, key); }
	pick := e2e.bundle2_pick(*b, used.*);
	if pick {
		if used.count >= DIR_USED_MAX array_ordered_remove_by_index(used, 0);
		array_add(used, suite2.prekey_set_parse(b.sets[pick]).set_id);
		dir.changed = true;
	}
	if !directory_accept(*b, pick, j.dm, j.peer, j.quiet) {
		send_hello(j.dm, j.quiet);
		return;
	}
	array_add(*dir.starts, .{j.dm, j.peer, array_copy(j.bundle,, context.default_allocator), platform.time_now(), false, j.quiet});
}

// directory_accept starts the session: set i of the bundle is the Hello, answered as any Hello is.
directory_accept :: (b: *e2e.Bundle2, i: int, dm: dc.Snowflake, peer: dc.Snowflake, quiet: bool) -> bool {
	p: e2e.Packet;
	if !e2e.bundle2_hello(b, i, *p) return false;
	find_or_add(*ee.channels, dm).hello_asked = true;
	q := e2e.request(.Accept, conversation(dm, peer, fc_text.MAX_PACKET), packet = xx e2e.bytes(*p));
	q.me, q.quiet, q.silent = my_identity(), quiet, quiet;
	e2e_submit(q);
	return true;
}

// directory_start begins an encrypted session with peer through the bundle filed under root: fetched on a thread, then
// the Hello it holds is answered. False when no hosted server could be asked, so the caller sends a Hello instead.
// quiet: only a bottle's key, so encryption stays as it was.
directory_start :: (dm: dc.Snowflake, peer: dc.Snowflake, root: [32]u8, quiet := false) -> bool {
	if !identity_ready() return false;
	for dir.starts if it.dm == dm return true;
	for dir.jobs if !it.put && it.dm == dm return true;
	push_allocator(context.default_allocator);
	j := New(Dir_Job);
	j.root, j.dm, j.peer, j.quiet = root, dm, peer, quiet;
	f := table_find_pointer(*dir.floors, keys.root_hex(root));
	if f j.floor = f.*;
	directory_hosts(j);
	if !j.hosts.count { free(j); return false; }
	directory_spawn(j);
	return true;
}

// directory_heard: the peer sent something in the DM, so the set they were given worked.
directory_heard :: (dm: dc.Snowflake) {
	for dir.starts if it.dm == dm { free(it.bundle.data); remove it; }
}

// directory_root_of: the root a person put in their About Me as "fastcord:" and 43 base64url characters, if we've seen
// their profile. It is opt-in, since it shows everyone that the account uses fastcord. A wrong one only fails: the
// bundle filed under a root is signed by that root.
directory_root_of :: (user: dc.Snowflake) -> [32]u8, bool {
	u := dc.user_get(store(), user);
	if !u { none: [32]u8; return none, false; }
	root, ok := directory_fingerprint(u.bio);
	return root, ok;
}

directory_fingerprint :: (bio: string) -> [32]u8, bool {
	root: [32]u8;
	at := find_index_from_left(bio, FINGERPRINT_TAG);
	if at < 0 || bio.count - at - FINGERPRINT_TAG.count < 43 return root, false;
	text := copy_string(slice(bio, at + FINGERPRINT_TAG.count, 43),, temp);
	for * text {
		if it.* == #char "-" it.* = #char "+";
		else if it.* == #char "_" it.* = #char "/";
	}
	bytes, ok := base64_decode(tprint("%=", text),, temp);
	if !ok || bytes.count != 32 return root, false;
	memcpy(root.data, bytes.data, 32);
	return root, true;
}

// directory_line is what to put in About Me.
directory_line :: (root: [32]u8) -> string {
	text := base64_encode(xx root,, temp);
	text = slice(text, 0, 43);
	out := copy_string(text,, temp);
	for * out {
		if it.* == #char "+" it.* = #char "-";
		else if it.* == #char "/" it.* = #char "_";
	}
	return tprint("%1%2", FINGERPRINT_TAG, out);
}

directory_restore :: (floors: *Table(string, string), used: *Table(string, string)) {
	for v, k: floors.* table_set(*dir.floors, copy_string(k), cast(u64) string_to_int(v, T = s64));
	for v, k: used.* {
		list: [..]u64;
		for split(v, ",") if it then array_add(*list, cast(u64) string_to_int(it, T = s64));
		table_set(*dir.used, copy_string(k), list);
	}
}

directory_snapshot :: () -> Table(string, string), Table(string, string) {
	floors, used: Table(string, string);
	floors.allocator, used.allocator = temp, temp;
	for v, k: dir.floors table_set(*floors, k, tprint("%", cast(s64) v));
	for v, k: dir.used {
		b: String_Builder;
		for v append(*b, tprint("%1%2", ifx it_index then "," else "", cast(s64) it));
		table_set(*used, k, builder_to_string(*b,, temp));
	}
	return floors, used;
}
