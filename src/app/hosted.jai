// Self-hosted servers joined by an fc:// invite (Hosting 1): each gets its own client beside the Discord
// one. app.client is whichever connection the selected guild belongs to; app.discord stays Discord's.
// Joined invites persist in settings.json, and every start logs in again by key, so no server token is kept.

Hosted_Server :: struct {
	invite: string;    // The fc:// URL; inv points into it.
	inv: serve.Invite;
	name: string;      // The member name sent on the first join.
	title: string;     // The server's name when last connected, kept in settings.json for while it is down.
	thread: *Thread;   // The login, running until it finishes.
	token: string;     // Set by the login thread before it finishes, with status and error.
	status: int;       // The server's HTTP answer; 0 if it couldn't be reached.
	error: string;
	client: *dc.Client;
	joined: bool;      // A member already: restored from settings, or logged in once.
	retry_at: float64; // When a failed login of a joined server is tried again; 0 when none is due.
	key_root: string;  // The keypair (root, hex) chosen for this server in Settings > Keys; "" for the default.
	forget: bool;      // Remove Server: dropped, without contacting it, once a login in flight ends.
	fc2_seen: bool;    // This server did the fc/2 login: it is never logged in to without it. Kept in settings.json beside moved_seen.
	moved_seen: bool;  // This server has seen our suite 2 log: it is never sent a v1 login again (FEDERATED.md 16.9). Kept in settings.json.
	pin: [32]u8;       // The certificate hash to connect under: the invite's, or the one the server's record names (set by the login thread).
	bind: [32]u8;      // The key of the fc/2 session the login made (has_bind), which each connection proves before it uses the token.
	has_bind: bool;
	signer_next: *serve.Msg_Signer; // The renewed chain, made by a thread and swapped in by hosted_sign.
	renew: *Thread;    // The chain renewal running, if any.
	renew_after: float64;
	signer: *serve.Msg_Signer; // Signs what we post here (FEDERATED.md 16.10); null for a v1 key or an invite without a root.
	forked: bool;      // The server's record shows two histories: it stays blocked until its recovery key continues them (FEDERATED.md 7).
	lowered: bool;     // The server doesn't take suite 2 logins, so we log in with the old keys and warn (set by the login thread).
	backoff: float64;
	// What mirror_presence last told status_client, which a re-login replaces.
	status_sent: dc.Status;
	custom_sent: string;
	status_client: *dc.Client;
}

hosted: [..]*Hosted_Server;

// The server records this client follows (FEDERATED.md 6 and 7): each root's newest authority log, and the evidence when
// it showed two. Kept in settings.json (hosted_records, hosted_forks), so a rollback is refused after a restart.
hosted_recs: serve.Records;

hosted_records_restore :: (records: *Table(string, string), forks: *Table(string, string)) {
	for text, key: records.* {
		held: serve.Held;
		update, ok := base64_decode(text,, temp);
		root, rok := serve.root_from_hex(key);
		if !ok || !rok continue;
		held.root = root;
		held.update = cast([]u8) update;
		other := table_find_pointer(forks, key);
		if other {
			o, ook := base64_decode(other.*,, temp);
			if ook held.other = cast([]u8) o;
		}
		serve.records_import(*hosted_recs, held);
	}
}

hosted_records_snapshot :: () -> Table(string, string), Table(string, string) {
	records, forks: Table(string, string);
	records.allocator, forks.allocator = temp, temp;
	for serve.records_export(*hosted_recs) {
		key := keys.root_hex(it.root);
		table_set(*records, key, base64_encode(cast(string) it.update,, temp));
		if it.other.count table_set(*forks, key, base64_encode(cast(string) it.other,, temp));
	}
	return records, forks;
}

// Signed messages (FEDERATED.md 16.10). hosted_chains holds the chains seen, shared by every server (a chain names the
// server it is for); hosted_authors pins the root first seen for each author of each server, so the host can't hand
// a member's name another key later (kept for this run only).
hosted_chains: serve.Chain_Cache;
hosted_authors: Table(string, string);
hosted_chain_asked: Table(string, float64);
hosted_chain_threads: [..]*Thread;

Chain_Ask :: struct {
	host: string;
	port: int;
	pin: [32]u8;
	token: string;
	server: [32]u8;
	id: [16]u8;
}

hosted_of :: (c: *dc.Client) -> *Hosted_Server {
	for hosted if it.client == c return it;
	return null;
}

// hosted_sign is dc.hosted_signer: the "fc_sig" for a message or an edit we send to a server with a root, or "".
hosted_sign :: (c: *dc.Client, channel: dc.Snowflake, message: dc.Snowflake, nonce: dc.Snowflake, reply_to: dc.Snowflake, content: string) -> string {
	h := hosted_of(c);
	if !h || !h.inv.has_root return "";
	next :=atomic_swap(*h.signer_next, null);
	if next {
		serve.free_signer(h.signer);
		h.signer = next;
	}
	if h.renew && thread_is_done(h.renew) {
		thread_deinit(h.renew);
		free(h.renew);
		h.renew = null;
	}
	if !h.renew && !h.thread && h.client && platform.time_now() >= h.renew_after && serve.signer_renew_due(h.signer) {
		h.renew_after = platform.time_now() + 60; // A failed renewal is tried again in a minute, not on every send.
		h.renew = dc.spawn(h, hosted_renew);
	}
	if !h.signer return "";
	if message return serve.sign_edit(h.signer, message, content);
	return serve.sign_message(h.signer, channel, reply_to, nonce, content);
}

// hosted_verdict says whether a message from a server with a root carries a signature that holds, checking once and
// keeping the answer on the message. An unknown chain is fetched on a thread and the message stays Pending until it is here.
hosted_verdict :: (c: *dc.Client, m: *dc.Message) -> serve.Verdict {
	if m.fc_verdict != 0 && m.fc_verdict != cast(u8) serve.Verdict.Pending return xx m.fc_verdict;
	h := hosted_of(c);
	if !h || !h.inv.has_root return .Unchecked;
	v := hosted_check(h, m);
	m.fc_verdict = xx v;
	return v;
}

#scope_file

hosted_check :: (h: *Hosted_Server, m: *dc.Message) -> serve.Verdict {
	if !m.fc_chain return .No_Chain;
	id: [16]u8;
	author: [32]u8;
	sig, ok := base64_decode(m.fc_sig,, temp);
	if !ok || !serve.unhex(m.fc_chain, id) || !serve.unhex(m.fc_root, author) return .Bad;
	key := tprint("%/%", keys.root_hex(h.inv.root), m.author_id);
	pinned := table_find_pointer(*hosted_authors, key);
	if pinned {
		if pinned.* != m.fc_root return .Bad;
	} else {
		table_set(*hosted_authors, copy_string(key), copy_string(m.fc_root));
		trust_note_author(h.inv.root, tprint("%", m.author_id), author);
	}
	server := h.inv.root;
	bytes: []u8;
	if m.fc_edit bytes = serve.edit_bytes(server, m.id, m.content);
	else {
		n, nok := string_to_int(m.fc_n, T = u64);
		if !nok return .Bad;
		bytes = serve.message_bytes(server, m.channel_id, m.referenced_id, n, m.content);
	}
	v := serve.check_message(*hosted_chains, id, m.fc_q, cast([]u8) sig, bytes, author, serve.unix_ms() / 1000);
	if v == .Pending hosted_chain_request(h, id);
	return v;
}

hosted_chain_request :: (h: *Hosted_Server, id: [16]u8) {
	now := seconds_since_init();
	key := serve.hex(id);
	asked := table_find_pointer(*hosted_chain_asked, key);
	if asked && now - asked.* < 30 return;
	table_set(*hosted_chain_asked, copy_string(key), now);
	for < hosted_chain_threads if thread_is_done(hosted_chain_threads[it_index]) {
		thread_deinit(hosted_chain_threads[it_index]);
		free(hosted_chain_threads[it_index]);
		array_unordered_remove_by_index(*hosted_chain_threads, it_index);
	}
	// h.token is only set while a login is finishing: the connection's own copy is the one to use.
	if !h.client || !h.client.token return;
	push_allocator(context.default_allocator);
	ask := New(Chain_Ask);
	ask.host, ask.port, ask.pin, ask.token = copy_string(h.inv.host), h.inv.port, h.pin, copy_string(h.client.token);
	ask.server, ask.id = h.inv.root, id;
	array_add(*hosted_chain_threads, dc.spawn(ask, (a: *Chain_Ask) {
		serve.fetch_chain(a.host, a.port, a.pin, keys.root_hex(a.server), a.token, a.server, a.id, *hosted_chains);
		free(a.host);
		free(a.token);
		free(a);
		platform.request_frame();
	}));
}

#scope_export

// on_forked_server: the selected server's record shows two histories, so nothing new is sent to it.
on_forked_server :: () -> bool {
	for hosted if app.client && it.client == app.client return it.forked;
	return false;
}

// hosted_join adds a server by invite and logs in on a thread. False, with the reason, on a bad invite
// or one already joined.
hosted_join :: (url: string, moved_seen := false, fc2_seen := false) -> bool, string {
	inv, ok := serve.parse_invite(url);
	if !ok return false, L("That isn't a valid fastcord invite.");
	for hosted if it.inv.id_hex == inv.id_hex return false, L("You're already in that server.");
	dc.hosted_signer = hosted_sign;
	if serve.version == "fastcord/dev" serve.version = copy_string(tprint("fastcord/%", FASTCORD_VERSION));
	h := New(Hosted_Server);
	h.invite = copy_string(url);
	h.moved_seen = moved_seen;
	h.fc2_seen = fc2_seen;
	h.inv = serve.parse_invite(h.invite);
	me := "";
	if app.discord && app.discord.store.ready me = dc.user_name(*app.discord.store, app.discord.store.me);
	h.name = copy_string(ifx me then me else "fastcord user");
	array_add(*hosted, h);
	hosted_start(h);
	return true, "";
}

// hosted_frame finishes logins and keeps every connection that isn't app.client polled.
hosted_frame :: () {
	identity_frame(); // The key jobs finish here, whether or not Settings > Keys is open.
	trust_frame();
	for h: hosted {
		if h.forget && (!h.thread || thread_is_done(h.thread)) {
			if h.thread {
				thread_deinit(h.thread);
				free(h.thread);
			}
			free(h.token);
			if h.client {
				if app.client == h.client {
					app.client = app.discord;
					go_home();
				}
				client_release(h.client);
			}
			hosted_free(h);
			remove h;
			continue;
		}
		if h.forget continue;
		if h.thread && thread_is_done(h.thread) {
			// Reaped without locks.join, which flags any join on the UI thread; this one can't wait.
			thread_deinit(h.thread);
			free(h.thread);
			h.thread = null;
			if h.inv.has_root { settings_save(); trust_note_server(h); } // The login may have advanced the server's record.
			if h.forked toast_show(tprint(L("% has two histories and stays blocked until its owner's recovery key signs a continuation."), ifx h.title then h.title else h.inv.host), false);
			if h.token {
				h.joined, h.backoff, h.retry_at = true, 0, 0;
				cfg := dc.Config.{token = h.token, wakeup = (_: *void) { platform.request_frame(); }};
				cfg.hosted = .{host = h.inv.host, port = h.inv.port, pin = ifx h.inv.has_root then h.pin else h.inv.pin, server_id = h.inv.id_hex, root = h.inv.root, has_root = h.inv.has_root, bind = h.bind, has_bind = h.has_bind};
				old := h.client;
				h.client = dc.client_create(cfg);
				dc.client_start(h.client);
				free(h.token);
				h.token = "";
				if old {
					if app.client == old app.client = h.client;
					client_release(old);
				}
			} else if !h.joined || h.status == 404 || h.status == 403 {
				// A first join that fails, a server that no longer knows us and whose invite is dead, or one
				// that banned us, is dropped, so settings.json doesn't keep it and a corrected invite can be pasted.
				toast_show(tprint(L("Couldn't join %: %"), h.inv.host, h.error), false);
				if h.client {
					if app.client == h.client {
						app.client = app.discord;
						go_home();
					}
					client_release(h.client);
				}
				hosted_free(h);
				remove h;
				continue;
			} else {
				// A server we're in that is down or refusing for now: try again later, saying so once.
				if !h.backoff toast_show(tprint(L("Couldn't reach %1: %2 Retrying."), ifx h.title then h.title else h.inv.host, tprint("%1%2", h.error, ifx ends_with(h.error, ".") then "" else ".")), false);
				// Still down after minutes of retries: a home server's address may have changed under its invite.
				if h.backoff == 160 toast_show(tprint(L("% still can't be reached. Its address may have changed: ask its owner for a new invite."), ifx h.title then h.title else h.inv.host), false);
				h.backoff = clamp(h.backoff * 2, 5, 300);
				h.retry_at = platform.time_now() + h.backoff;
			}
		}
		// The server ended this session (past its per-member cap, or by a kick): log in again by key, keeping
		// the old client on screen until the new one replaces it.
		if h.client && h.client.store.connection == .Auth_Failed && !h.thread && !h.retry_at hosted_start(h);
		if h.retry_at && !h.thread {
			if platform.time_now() >= h.retry_at {
				h.retry_at = 0;
				hosted_start(h);
			} else {
				request_wake(h.retry_at);
			}
		}
		if h.client && h.client.store.connection == .Ready && app.discord && app.discord.store.settings.status != .Offline {
			st := *app.discord.store.settings;
			custom := tprint("%\0%\0%", st.custom_status_text, st.custom_status_emoji, st.custom_status_emoji_id);
			if st.status != h.status_sent || custom != h.custom_sent || h.client != h.status_client {
				dc.mirror_presence(h.client, app.discord);
				free(h.custom_sent);
				h.status_sent, h.custom_sent, h.status_client = st.status, copy_string(custom), h.client;
			}
		}
		if h.client && h.client != app.client dc.client_poll(h.client);
		if h.client && h.client.store.ready && h.client.store.guild_order.count {
			g := dc.guild_get(*h.client.store, h.client.store.guild_order[0]);
			if g && g.name != h.title {
				free(h.title);
				h.title = copy_string(g.name);
				trust_note_server(h);
			}
			if g hosted_follow_address(h, g.fc_address);
		}
		// Leave Server ends in GUILD_DELETE for the server's one guild; forget the server with it, so the
		// next start doesn't rejoin through the saved invite.
		if h.client && h.client.store.ready && !h.client.store.guild_order.count {
			if app.client == h.client {
				app.client = app.discord;
				go_home();
			}
			client_release(h.client);
			hosted_free(h);
			remove h;
		}
	}
	if app.discord && app.discord != app.client dc.client_poll(app.discord);
}

// hosted_follow_address rewrites a saved invite to the address the owner set (fc_address, "host:port"), so the
// server stays reachable after its home address changes. A member who reaches it on a private network keeps
// that address: their router may not loop the public one back.
hosted_follow_address :: (h: *Hosted_Server, address: string) {
	colon := find_index_from_right(address, #char ":");
	if colon <= 0 || private_host(h.inv.host) return;
	host := slice(address, 0, colon);
	if host.count > 2 && host[0] == #char "[" && host[host.count - 1] == #char "]" host = slice(host, 1, host.count - 2);
	port := string_to_int(advance(address, colon + 1));
	if !host || port <= 0 || port > 65535 || (host == h.inv.host && port == h.inv.port) return;
	url := ifx h.inv.has_root then serve.invite_url_root(h.inv.root, host, port, h.inv.code,, context.default_allocator) else serve.invite_url(h.inv.pin, host, port, h.inv.id_hex, h.inv.code,, context.default_allocator);
	inv, ok := serve.parse_invite(url);
	if !ok { free(url); return; }
	free(h.invite);
	h.invite, h.inv = url, inv;
}

// private_host: loopback, link-local and private-network addresses, which only reach a server nearby.
private_host :: (host: string) -> bool {
	if host == "localhost" || begins_with(host, "127.") || begins_with(host, "10.") || begins_with(host, "192.168.") || begins_with(host, "169.254.") return true;
	if begins_with(host, "172.") {
		second := string_to_int(slice(host, 4, 3));
		if second >= 16 && second <= 31 return true;
	}
	lower := to_lower_copy(host,, temp);
	v6 := contains(lower, ":");
	return v6 && (lower == "::1" || begins_with(lower, "fe80:") || begins_with(lower, "fc") || begins_with(lower, "fd")) || ends_with(lower, ".local") || ends_with(lower, ".lan");
}

hosted_invites :: () -> []string {
	out: [..]string;
	out.allocator = temp;
	for hosted if !it.forget array_add(*out, it.invite);
	return out;
}

// names: each server's last known name by server ID, drawn while it is down.
hosted_restore :: (invites: []string, names: *Table(string, string), moved: *Table(string, string) = null) {
	for invites {
		seen := ifx moved then table_find_pointer(moved, serve.parse_invite(it).id_hex) else null;
		if !hosted_join(it, seen != null, seen != null && seen.* == "2f") continue;
		h := hosted[hosted.count - 1];
		h.joined = true;
		title := table_find_pointer(names, h.inv.id_hex);
		if title h.title = copy_string(title.*);
	}
}

hosted_keys_restore :: (chosen: *Table(string, string)) {
	for hosted {
		root := table_find_pointer(chosen, it.inv.id_hex);
		if root it.key_root = copy_string(root.*);
	}
}

// hosted_moved_snapshot: the servers that have seen our moved log, by server ID.
hosted_moved_snapshot :: () -> Table(string, string) {
	out: Table(string, string);
	out.allocator = temp;
	for hosted if it.moved_seen && !it.forget table_set(*out, it.inv.id_hex, ifx it.fc2_seen then "2f" else "2");
	return out;
}

hosted_keys_snapshot :: () -> Table(string, string) {
	out: Table(string, string);
	out.allocator = temp;
	for hosted if it.key_root && !it.forget table_set(*out, it.inv.id_hex, it.key_root);
	return out;
}

// identity_of_client is the keypair c's account uses: the one chosen for a self-hosted server, else the default
// (Discord's accounts and servers with no choice). -1 while the keys are loading or there are none.
identity_of_client :: (c: *dc.Client) -> int {
	if !atomic_load(*idk.done) return -1;
	key := "";
	for hosted if c && it.client == c key = it.key_root;
	return identity_for(key);
}

hosted_names :: () -> Table(string, string) {
	out: Table(string, string);
	out.allocator = temp;
	for hosted if it.title && !it.forget table_set(*out, it.inv.id_hex, it.title);
	return out;
}

// The link Copy Link copies: discord.com's for Discord, and for a hosted server an fc:// link that keeps the
// invite's pin and address, then /channels/<server ID>/<channel>[/<message>]. gid 0 is a DM.
channel_link :: (gid: dc.Snowflake, cid: dc.Snowflake, mid: dc.Snowflake = 0) -> string {
	tail := ifx mid then tprint("/%/%", cid, mid) else tprint("/%", cid);
	c := hosted_client_of(gid);
	for hosted if c && it.client == c {
		authority := advance(it.invite, "fc://".count);
		authority.count = find_index_from_left(authority, #char "/");
		return tprint("fc://%/channels/%%", authority, it.inv.id_hex, tail);
	}
	return tprint("https://discord.com/channels/%%", ifx gid then tprint("%", gid) else "@me", tail);
}

// parse_fc_link reads an fc:// channel or message link: the joined server it names (null if none) and the
// channel and message. ok is false when url isn't one.
parse_fc_link :: (url: string) -> h: *Hosted_Server, cid: dc.Snowflake, mid: dc.Snowflake, ok: bool {
	if !begins_with(url, "fc://") return null, 0, 0, false;
	path := advance(url, "fc://".count);
	slash := find_index_from_left(path, #char "/");
	if slash < 0 return null, 0, 0, false;
	path = advance(path, slash);
	if !begins_with(path, "/channels/") return null, 0, 0, false;
	parts := split(trim_right(advance(path, "/channels/".count), "/"), "/",, temp);
	if parts.count < 2 || parts.count > 3 return null, 0, 0, false;
	cid, ok := string_to_int(parts[1], T = u64);
	if !ok return null, 0, 0, false;
	mid: u64;
	if parts.count == 3 {
		mid, ok = string_to_int(parts[2], T = u64);
		if !ok return null, 0, 0, false;
	}
	for hosted if it.inv.id_hex == to_lower_copy(parts[0],, temp) return it, cid, mid, true;
	return null, cid, mid, true;
}

// open_fc_link follows an fc:// channel or message link on a server already joined, switching to its
// connection. False when url isn't one; a server not joined gets a toast, since the link holds no invite.
open_fc_link :: (url: string) -> bool {
	h, cid, mid, ok := parse_fc_link(url);
	if !ok return false;
	if !h {
		toast_show(L("You aren't in that server. Ask a member for an invite."), false);
		return true;
	}
	if !h.client || !h.client.store.ready {
		toast_show(tprint(L("Not connected to % yet."), h.inv.host), false);
		return true;
	}
	keep := app.client;
	app.client = h.client;
	ch := dc.channel_get(store(), cid);
	if !ch {
		app.client = keep;
		toast_show(L("That channel isn't on this server anymore."), false);
		return true;
	}
	if mid jump_to_message(cid, mid);
	else select_channel(ch.guild_id, cid);
	return true;
}

// A custom emoji's image: from the joined server whose guild has it, else Discord's CDN.
emoji_url :: (id: dc.Snowflake, animated: bool, size := 48) -> string {
	for h: hosted if h.client for gid: h.client.store.guild_order {
		g := dc.guild_get(*h.client.store, gid);
		if g for g.emojis if it.id == id return tprint("https://%/emojis/%.webp?size=%", h.inv.id_hex, id, size);
	}
	return dc.custom_emoji_url(id, animated, size);
}

// A sticker's file: the selected hosted server's own, else Discord's.
sticker_file_url :: (id: dc.Snowflake, format_type: int, size := 160) -> string {
	if on_hosted() for hosted if it.client == app.client {
		return tprint("https://%/stickers/%.%?size=%", it.inv.id_hex, id, ifx format_type == 3 then "json" else ifx format_type == 4 then "gif" else "png", size);
	}
	return dc.sticker_url(id, format_type, size);
}

// hosted_invite_address: where the selected hosted server's invites send members: the owner's public address
// (its guild's fc_address, "host:port") when set, else the address this client reached it at.
hosted_invite_address :: () -> dc.Hosted {
	h := app.client.cfg.hosted;
	g := dc.guild_get(store(), app.view.guild);
	a := ifx g then g.fc_address else "";
	colon := find_index_from_right(a, #char ":");
	if colon <= 0 return h;
	port := string_to_int(advance(a, colon + 1));
	host := slice(a, 0, colon);
	if host.count > 2 && host[0] == #char "[" && host[host.count - 1] == #char "]" host = slice(host, 1, host.count - 2);
	if port <= 0 || port > 65535 || !host return h;
	h.host, h.port = copy_string(host,, temp), port;
	return h;
}

// Whether the selected connection is a self-hosted server, which has no DMs or friends yet.
on_hosted :: () -> bool { return app.client && app.client.cfg.hosted.host != ""; }

// Whether the selected server logged us in with v1 keys because it doesn't take suite 2 (FEDERATED.md 16.9).
on_lowered_server :: () -> bool {
	for hosted if app.client && it.client == app.client return it.lowered;
	return false;
}

// The client to load url through. A hosted client sends every request to its own server, so only URLs on
// that server (host = its ID, as serve writes them) go through it; Discord's CDN and assets go through Discord's,
// and while a hosted server is selected with no Discord login, nowhere (null): they load offline or not at all.
media_client :: (url: string) -> *dc.Client {
	if begins_with(url, E2E_URL) return null; // an opened encrypted file: only in memory
	host := url;
	if begins_with(host, "https://") host = advance(host, "https://".count);
	slash := find_index_from_left(host, #char "/");
	if slash >= 0 host.count = slash;
	for hosted if it.client && it.inv.id_hex == host return it.client;
	if app.client && app.client.cfg.hosted.host return app.discord;
	return app.client;
}

// A guild's icon: a hosted server serves its own, under its ID as host so media_client routes it there.
guild_icon_url :: (gid: dc.Snowflake, hash: string, size := 96, animate := false) -> string {
	if !hash return "";
	h := hosted_of(gid);
	if h return tprint("https://%/icons/%/%.png?size=%", h.inv.id_hex, gid, hash, size);
	return dc.guild_icon_url(gid, hash, size, animate);
}

// The hosted server that owns guild gid, if one does. IDs come from untrusted servers and may collide,
// by chance or on purpose: an ID Discord knows is Discord's, else the first server's that has it, so a
// server can't take over another connection's guild (its menus, history, icon). The rail shows only
// the owner's.
hosted_of :: (gid: dc.Snowflake) -> *Hosted_Server {
	if app.discord && dc.guild_get(*app.discord.store, gid) return null;
	for hosted if it.client && dc.guild_get(*it.client.store, gid) return it;
	return null;
}

hosted_client_of :: (gid: dc.Snowflake) -> *dc.Client {
	h := hosted_of(gid);
	return ifx h then h.client;
}

// use_guild_client points app.client at the connection gid belongs to, for a menu or modal opened on a
// guild that isn't selected; it returns the client to put back afterwards.
use_guild_client :: (gid: dc.Snowflake) -> *dc.Client {
	keep := app.client;
	c := client_of_guild(gid);
	if c app.client = c;
	return keep;
}

#scope_file

hosted_free :: (h: *Hosted_Server) {
	if h.renew {
		while !thread_is_done(h.renew) sleep_milliseconds(20);
		thread_deinit(h.renew);
		free(h.renew);
	}
	serve.free_signer(h.signer);
	serve.free_signer(h.signer_next);
	free(h.invite);
	free(h.name);
	free(h.title);
	free(h.error);
	free(h.custom_sent);
	free(h);
}

// hosted_new_chain makes a chain for h's server and files it there; null when it can't (seconds: off the UI thread).
hosted_new_chain :: (h: *Hosted_Server, k2: *suite2.Keys2, update: []u8, token: string) -> *serve.Msg_Signer {
	sg := serve.make_chain(lms_home(), k2, update, h.inv.root);
	if sg && serve.publish_chain(h.inv.host, h.inv.port, h.pin, keys.root_hex(h.inv.root), token, sg) return sg;
	serve.free_signer(sg);
	return null;
}

// hosted_renew runs on a thread: it builds the chain that replaces h.signer before that one is spent or expires
// (FEDERATED.md 16.5) and leaves it in signer_next, which hosted_sign swaps in, so the old signer is only ever freed by
// the thread that signs with it.
hosted_renew :: (h: *Hosted_Server) {
	i := identity_for(h.key_root);
	k2 := identity_k2(i);
	token := copy_string(h.client.token);
	defer free(token);
	if k2 && token {
		log, st := auth.read_log(app_data_dir("keys"), idk.list[i].root);
		if st == .Ok {
			sg := hosted_new_chain(h, k2, auth.update(*log, 0), token);
			if sg atomic_swap(*h.signer_next, sg);
		}
		auth.free_log(*log);
	}
	platform.request_frame();
}

hosted_start :: (h: *Hosted_Server) {
	free(h.error);
	h.error, h.status = "", 0;
	h.thread = dc.spawn(h, hosted_login);
}

hosted_login :: (h: *Hosted_Server) {
	while !atomic_load(*idk.done) sleep_milliseconds(50);
	// The records fastcord.db holds are in the witness before any server is asked: a login would otherwise accept a rollback.
	while e2e_db && !atomic_load(*trs.loaded) sleep_milliseconds(20);
	i := identity_for(h.key_root);
	if i >= 0 {
		// Log in first (FEDERATED.md 16.9): the move to suite 2 runs on in the background, and a server that has
		// never seen our moved log takes the v1 login meanwhile. One that has can't, so that login waits for the move.
		move_running :: (i: int) -> bool { return identity_on_disk && (idk.v2[i].status == .None || idk.v2[i].status == .Working); }
		while h.moved_seen && move_running(i) sleep_milliseconds(100);
		for attempt: 0..1 {
			k := idk.list[i];
			k2 := identity_k2(i);
			update, v1_update: []u8;
			if k.rotated || k2 {
				// Read from disk: a key job may be replacing idk.logs on the UI thread.
				log, st := auth.read_log(app_data_dir("keys"), k.root);
				if st == .Ok {
					update = auth.update(*log, 0);
					if k.rotated v1_update = auth.update_v1(*log); // An unrotated identity's v1 login sends a key proof.
				}
				auth.free_log(*log);
			}
			if (k.rotated || k2) && !update.count {
				h.error = copy_string(L("This identity's authority log can't be read. See Settings > Keys."));
				break;
			}
			token, status, message, info := serve.member_login(h.inv, k, h.name, ifx k2 then update else v1_update, k2, v1_update, h.moved_seen, *hosted_recs, h.fc2_seen);
			h.pin, h.forked = info.pin, info.forked;
			h.bind, h.has_bind = info.bind, info.has_bind;
			h.token, h.status, h.error = token, status, copy_string(message);
			if info.sent2 h.moved_seen = true;
			if info.fc2 h.fc2_seen = true;
			if status == 200 && k2 && h.inv.has_root && update.count {
				// A chain of LMS keys for this server, filed with it so others can check what we post (seconds: the key tree).
				sg := hosted_new_chain(h, k2, update, token);
				if sg {
					serve.free_signer(h.signer);
					h.signer = sg;
				}
			}
			if status == 200 h.lowered = !info.v2_server;
			// A v1 login refused by a server that takes suite 2: it may already hold our moved log, from another
			// device. Wait for our move and try once with the new keys.
			if status == 401 && attempt == 0 && info.v2_server && !info.sent2 && move_running(i) {
				while move_running(i) sleep_milliseconds(100);
				free(h.error);
				continue;
			}
			break;
		}
	} else if idk.problems.count {
		h.error = copy_string(L("Your keys can't be opened. See Settings > Keys."));
	} else {
		h.error = copy_string(L("There is no identity key."));
	}
	platform.request_frame();
}
