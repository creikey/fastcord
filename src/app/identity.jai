// The identity keypairs (src/keys) and their authority logs (src/authority): loaded, or the first one made,
// on a thread at startup, since SLH-DSA key generation and DPAPI are too slow for the UI thread. Changes
// (create, rename, rotate, export, import) run one at a time as key jobs on a thread.

Identity_State :: struct {
	list: [..]keys.Keypair; // The loader thread's until done is set, then the UI thread's.
	logs: [..]auth.Log;     // One per keypair, in the same order.
	v2: [..]*Suite2_State;  // One per keypair, in the same order. Heap: a request holds the keys' pointers, so they are never freed.
	problems: [..]keys.Problem; // Key files that exist but wouldn't open, and why. Never replaced by a new identity.
	save_error: string;     // Why a keypair made at startup couldn't be written to disk.
	log_error: string;      // Why an authority log couldn't be opened or saved.
	done: s32;
}
idk: Identity_State;
MAX_KEYS :: 32;

// An identity's suite 2 keys (src/suite2) in a Suite2 key job, which moves it to them (FEDERATED.md 16.2): a v1
// identity's recovery key signs the move into its log, so its root, name and verified peers stay. The job makes
// the keys, or opens them from their .key2 file (about 3 s), then writes the move to the log. The UI thread alone
// sets state; keys are the job's until it reads Ready.
Suite2_Status :: enum u8 { None; Working; Ready; Failed; }
Suite2_State :: struct {
	status: Suite2_Status;
	keys: suite2.Keys2;
	message: string; // Why it failed.
}

suite2_add :: () { array_add(*idk.v2, New(Suite2_State)); }

// identity_k2 is keypair i's suite 2 keys once they are ready, else null (a v1 identity until then).
identity_k2 :: (i: int) -> *suite2.Keys2 {
	if i < 0 || i >= idk.v2.count || idk.v2[i].status != .Ready return null;
	return *idk.v2[i].keys;
}

// The E2E client database. Headless runs get an in-memory one, so they never touch the disk. It lives
// beside the keys, not in <state>, which people delete to reset settings: losing it loses every encrypted
// DM. A test account's FASTCORD_STATE keeps its own.
e2e_db: *e2e.Db;

// Headless runs (keep false) never touch the keys on disk: they get a throwaway keypair, so hosted logins
// in tests still work.
identity_start :: (keep := true) {
	old := tprint("%/fastcord.db", app_state_dir());
	path := ifx env_var("FASTCORD_STATE") then old else tprint("%/fastcord.db", app_data_dir("e2e"));
	identity_on_disk = keep;
	e2e_db = e2e.start(ifx keep then path else ":memory:", platform.request_frame, moved_from = ifx keep && path != old then old else "");
	if !keep {
		dc.spawn(*idk, (s: *Identity_State) {
			array_add(*s.list, keys.generate("Test"));
			array_add(*s.logs, .{});
			suite2_add();
			atomic_swap(*s.done, 1);
			platform.request_frame();
		});
		return;
	}
	dc.spawn(*idk, identity_load);
}

// identity_load reads the keys folder. A new identity is made only when the folder holds no .key file at all:
// keys that exist but can't be opened (another Windows login, a damaged pair, a newer format) are reported in
// `problems` and left alone, since a new identity beside them would look like a fresh start and could hide
// the loss from the user.
identity_load :: (s: *Identity_State) {
	dir := app_data_dir("keys");
	list, made, saved := keys.start(dir, *s.problems);
	s.list = list;
	if made && !saved s.save_error = copy_string("The new key couldn't be written to disk. It works until you quit: retry saving it before you join a server.");
	// Room for MAX_KEYS up front: other threads read idk.list while a job adds to it, so it never reallocates.
	array_reserve(*s.list, MAX_KEYS);
	array_reserve(*s.logs, MAX_KEYS);
	array_reserve(*s.v2, MAX_KEYS);
	for s.list {
		suite2_add();
		log, err := auth.open_log(dir, it, key_now_ms());
		array_add(*s.logs, log);
		if err && !s.log_error s.log_error = copy_string(err);
	}
	atomic_swap(*s.done, 1);
	platform.request_frame();
}

key_now_ms :: () -> s64 { return to_milliseconds(current_time_consensus() - APOLLO_TIME_FOR_JAN_1_1970); }

// identity_reload tries again after a problem. UI thread, with the loader done and no key job running.
identity_reload :: () {
	if !atomic_load(*idk.done) || kj.thread return;
	for idk.list crypto.zero(*it);
	for idk.logs auth.free_log(*it);
	for idk.problems { free(it.file); free(it.reason); }
	free(idk.save_error);
	free(idk.log_error);
	array_reset(*idk.list);
	array_reset(*idk.logs);
	array_reset(*idk.v2); // The states stay allocated: a request in flight may hold their keys.
	array_reset(*idk.problems);
	idk.save_error, idk.log_error = .{}, .{};
	atomic_swap(*idk.done, 0);
	dc.spawn(*idk, identity_load);
}

// The default keypair (Settings > Keys): what joining a server uses unless that server was given another.
// root_hex of it, or "" for the first.
default_key: string;

identity_find :: (root_hex: string) -> int {
	if root_hex for idk.list if keys.root_hex(it.root) == root_hex return it_index;
	return -1;
}

// identity_for is the keypair a server logs in with: the one chosen for it, else the default, else the first.
identity_for :: (chosen: string) -> int {
	i := identity_find(chosen);
	if i < 0 i = identity_find(default_key);
	if i < 0 && idk.list.count i = 0;
	return i;
}

Key_Job_Kind :: enum u8 { Create; Rename; Rotate; Export; Import; Export_Recovery; Save; Devices; Suite2; }

// Device certificates (src/authority): each identity's certificate for this computer is made on first start and
// renewed before it expires, by a key job, checked again every DEVICE_CHECK_MS and after any change to the keys.
// Nothing reads it yet: it is what E2E 8's per-device keys will present.
DEVICE_CHECK_MS :: 6 * 3600 * 1000;
devices_next_ms: s64;
identity_on_disk: bool; // False in headless runs, which never write the keys folder.

Key_Job :: struct {
	thread: *Thread;
	kind: Key_Job_Kind;
	index: int;
	leaf: keys.Leaf;
	name, path, password: string; // Heap copies, freed with the job.
	ok: bool;
	message: string;              // What to tell the user, set by the thread.
	key: keys.Keypair;            // The result, when has_key.
	log: auth.Log;
	has_key, has_log: bool;
}
kj: Key_Job;

key_job_busy :: () -> bool { return kj.thread != null; }

key_job_start :: (kind: Key_Job_Kind, index := -1, name := "", path := "", password := "", leaf := keys.Leaf.Signing) {
	if kj.thread || !atomic_load(*idk.done) || ((kind == .Create || kind == .Import) && idk.list.count >= MAX_KEYS) return;
	kj =.{kind = kind, index = index, leaf = leaf, name = copy_string(name), path = copy_string(path), password = copy_string(password)};
	kj.thread = dc.spawn(*kj, key_job_run);
}

// key_job_run is the job thread. It reads idk.list and idk.logs, which only the UI thread changes, and it
// does that only after this thread is done.
key_job_run :: (j: *Key_Job) {
	defer platform.request_frame();
	dir := app_data_dir("keys");
	now := key_now_ms();
	if !lms_home_cache.ok lms_home_cache = e2e.lms_home_open(dir);
	fail :: (message: string) #expand { `j.message = copy_string(message); return; }
	if j.index >= idk.list.count && j.kind != .Create && j.kind != .Import && j.kind != .Save fail("That keypair is gone.");
	if j.kind == {
		case .Create;
			k := keys.generate(ifx j.name then j.name else "New key");
			if !keys.save(dir, k) { crypto.zero(*k); fail("The new keypair couldn't be written to disk."); }
			log, err := auth.open_log(dir, k, now);
			j.key, j.log, j.has_key, j.has_log = k, log, true, true;
			j.message = copy_string(ifx err then err else "Keypair made.");
			j.ok = !err;
		case .Rename;
			k := idk.list[j.index];
			k.name = copy_string(j.name);
			if !keys.save(dir, k) { free(k.name); fail("The new name couldn't be written to disk."); }
			j.key, j.has_key, j.ok = k, true, true;
			j.message = copy_string("Renamed.");
		case .Rotate;
			k := idk.list[j.index];
			if !k.has_recovery fail("Rotating needs the recovery key, which isn't on this computer. Import it first.");
			log, st := auth.read_log(dir, k.root);
			if st != .Ok fail("This keypair's authority log can't be read.");
			if !keys.archive(dir, k.root) { auth.free_log(*log); fail("The old keys couldn't be kept in the trash folder, so nothing was changed."); }
			if !auth.rotate(*k, *log, j.leaf, now + auth.LOG_LIFETIME) { auth.free_log(*log); fail("The rotation failed; nothing was changed."); }
			if !keys.save(dir, k) || !auth.save_log(dir, k.root, *log) {
				// The old file is archived in trash, but the folder now holds a rotated key with no matching log.
				j.key, j.log, j.has_key, j.has_log = k, log, true, true;
				fail("The rotation was made but couldn't be fully saved. The old keys are in the trash folder.");
			}
			j.key, j.log, j.has_key, j.has_log, j.ok = k, log, true, true, true;
			j.message = copy_string("Rotated.");
		case .Export;
			k := idk.list[j.index];
			if file_exists(j.path) fail("That file already exists.");
			extra := auth.update(*idk.logs[j.index], 0);
			data := keys.export_keypair(k, extra, j.password);
			defer array_free(data);
			if !keys.write_durable(j.path, data) fail("The file couldn't be written.");
			j.ok = true;
			j.message = copy_string("Exported. Keep the file and the passphrase safe: together they are the keys.");
		case .Import;
			data, rok := read_entire_file(j.path, log_errors = false);
			defer free(data);
			if !rok fail("That file couldn't be read.");
			k, extra, err := keys.import_keypair(cast([]u8) data, j.password);
			if err fail(err);
			if identity_find(keys.root_hex(k.root)) >= 0 { crypto.zero(*k); fail("You already have that keypair."); }
			if !keys.save(dir, k) { crypto.zero(*k); fail("The keypair couldn't be written to disk."); }
			log, lerr := auth.open_log(dir, k, now);
			if extra.count {
				// The exported log carries any rotations: it replaces the one a fresh open made.
				l2, lok := auth.load(k.root, extra);
				if lok { auth.free_log(*log); log = l2; auth.save_log(dir, k.root, *log); lerr = ""; }
			}
			j.key, j.log, j.has_key, j.has_log = k, log, true, true;
			j.ok = !lerr;
			j.message = copy_string(ifx lerr then lerr else "Imported.");
		case .Export_Recovery;
			k := idk.list[j.index];
			err := keys.remove_recovery(dir, *k, j.path, j.password);
			if err fail(err);
			j.key, j.has_key, j.ok = k, true, true;
			j.message = copy_string("The recovery key is in the file and no longer on this computer. Keep the file and the passphrase safe.");
		case .Devices;
			// No message: this runs on its own, and must not replace what the user is reading.
			j.ok = true;
			for idk.list {
				_, err := auth.open_device(dir, it, now, identity_k2(it_index));
				if err log_error("device certificate for %: %", keys.root_hex(it.root), err);
			}
		case .Suite2;
			// Nothing is deleted or replaced: the suite 1 keys stay as they are, the move is an entry appended to the log.
			st := idk.v2[j.index];
			k := idk.list[j.index];
			k2, found, problem := suite2.identity_load(dir, k.root);
			if problem fail(problem);
			if found {
				if !suite2.identity_open(*k2) fail("The suite 2 keys on this computer couldn't be opened.");
			} else {
				old, lst := auth.read_log(dir, k.root);
				if lst != .Ok fail("This keypair's authority log can't be read.");
				leaves, lok := auth.genesis_leaves(*old);
				auth.free_log(*old);
				err: string;
				if k.rotated {
					if !lok fail("This keypair's log doesn't hold its first keys.");
					k2, err = suite2.identity_rotate(k, *leaves);
				} else {
					k2, err = suite2.identity_rotate(k);
				}
				if err fail(err);
				if !suite2.identity_save(dir, k2) fail("The new keys couldn't be written to disk.");
			}
			log, lst := auth.read_log(dir, k.root);
			if lst != .Ok fail("This keypair's authority log can't be read.");
			err := auth.sync_log2(dir, *log, k, *k2, now);
			if err { auth.free_log(*log); fail(err); }
			st.keys = k2;
			j.key, j.log, j.has_key, j.has_log, j.ok = k, log, true, true, true;
			j.message = copy_string("Your keys are up to date.");
		case .Save;
			ok := true;
			for idk.list { ok &&= keys.save(dir, it); }
			j.ok = ok;
			j.message = copy_string(ifx ok then "Saved." else "The keys still couldn't be written to disk.");
	}
}

// identity_frame finishes a key job. UI thread, every frame.
identity_frame :: () {
	if !kj.thread && identity_on_disk && atomic_load(*idk.done) for idk.v2 if it.status == .None {
		it.status = .Working;
		key_job_start(.Suite2, it_index);
		break;
	}
	if !kj.thread && identity_on_disk && atomic_load(*idk.done) && idk.list.count && key_now_ms() >= devices_next_ms {
		devices_next_ms = key_now_ms() + DEVICE_CHECK_MS;
		key_job_start(.Devices);
	}
	if !kj.thread || !thread_is_done(kj.thread) return;
	thread_deinit(kj.thread);
	free(kj.thread);
	kj.thread = null;
	i := kj.index;
	if kj.has_key {
		if kj.kind == .Create || kj.kind == .Import {
			array_add(*idk.list, kj.key);
			array_add(*idk.logs, kj.log);
			suite2_add();
			kj.has_log = false;
		} else if i >= 0 && i < idk.list.count {
			old := idk.list[i];
			idk.list[i] = kj.key;
			if old.name.data != kj.key.name.data free(old.name);
			crypto.zero(*old);
		}
		if kj.has_log && i >= 0 && i < idk.logs.count {
			auth.free_log(*idk.logs[i]);
			idk.logs[i] = kj.log;
		}
	}
	if kj.kind == .Save && kj.ok { free(idk.save_error); idk.save_error = .{}; }
	if kj.kind == .Create || kj.kind == .Import || kj.kind == .Rotate devices_next_ms = 0;
	if kj.kind == .Suite2 && i >= 0 && i < idk.v2.count {
		st := idk.v2[i];
		st.status = ifx kj.ok then Suite2_Status.Ready else .Failed;
		free(st.message);
		st.message = .{};
		if !kj.ok st.message = copy_string(kj.message);
		devices_next_ms = 0; // A device key made with the new keys.
		if kj.ok for * ee.channels if !it.pending it.loaded = false; // Reload, to see which conversations wait for a new handshake.
	}
	if kj.kind == .Devices || (kj.kind == .Suite2 && kj.ok) {
		free(kj.message);
	} else {
		free(kp.message);
		kp.message, kp.message_ok = kj.message, kj.ok;
	}
	crypto.zero(cast([]u8) kj.password);
	free(kj.password);
	free(kj.name);
	free(kj.path);
	kj = .{};
}
