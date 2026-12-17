// A hosted server's key and its owner's say in the server's history (TODO.md Hosting 5, FEDERATED.md 5): Server Info's
// "Rotate Server Key", and the prompt an owner who handed the server on gets to ratify that in the server's record.
// Both are an owner approval (authority.owner_message) signed with our identity's BLINCS key and filed with the server
// (serve root.jai, ROTATE_PATH: begin, then finish with the signature and our own log). Signing and the server's key
// generation take a while, so the whole exchange runs on a thread.

Root_Job :: struct {
    thread: *Thread;
    host: serve.Names_Host;
    server: [32]u8;
    identity: int;
    k2: *suite2.Keys2;
    ratify: bool;   // Move the record's owner on to the server's, else rotate its signing key.
    ok: bool;
    why: string;
}

Root_Key_State :: struct {
    job: *Root_Job;
    confirming: bool;
    message: string;    // Heap.
    message_ok: bool;
    for_ratify: bool;   // The message belongs to the ratify prompt, else to Server Info.
    done: [..][32]u8;   // Servers whose ratify prompt was answered this run.
}
rks: Root_Key_State;

root_key_start :: (h: *Hosted_Server, ratify: bool) {
    if rks.job return;
    free(rks.message);
    rks.message, rks.message_ok, rks.for_ratify = "", false, ratify;
    say :: (text: string) #expand { `rks.message = copy_string(text); }
    if !h.inv.has_root || !h.client || !h.client.token { say(L("This server has no root yet, or isn't connected.")); return; }
    i := identity_of_client(h.client);
    k2 := identity_k2(i);
    if i < 0 || !k2 { say(L("Your keys aren't ready: approving needs the new keys (Settings > Keys).")); return; }
    push_allocator(context.default_allocator);
    j := New(Root_Job);
    c := h.client.cfg.hosted;
    j.host = .{copy_string(c.host), c.port, c.pin, copy_string(c.server_id), copy_string(h.client.token)};
    j.server, j.identity, j.k2, j.ratify = h.inv.root, i, k2, ratify;
    rks.job = j;
    rks.message = copy_string(L("Working..."));
    j.thread = dc.spawn(j, root_key_run);
}

root_key_reason :: (status: int, body: string) -> string {
    if status == 0 return L("Couldn't reach the server.");
    v, err := etf.from_json(body,, temp);
    if err == .None && v.kind == .Map {
        m := etf.map_get(v.map, "message");
        if m.kind == .String && m.s.count return m.s;
    }
    return tprint(L("The server answered with an error (HTTP %)."), status);
}

root_key_run :: (j: *Root_Job) {
    h := j.host;
    fail :: (why: string) #expand { `j.why = copy_string(why); platform.request_frame(); }
    kind := ifx j.ratify then auth.Kind.Owner else auth.Kind.Rotate2Owned;
    status, body := serve.chain_request(h.host, h.port, h.pin, h.sni, "POST", serve.ROTATE_PATH, h.token, ifx j.ratify then "{\"owner\": true}" else "{\"recovery\": false}");
    if status != 200 { fail(root_key_reason(status, body)); return; }
    v, err := etf.from_json(body,, temp);
    mv: etf.Value;
    if err == .None && v.kind == .Map mv = etf.map_get(v.map, "message");
    if mv.kind != .String || mv.s.count % 2 != 0 || mv.s.count > 2 * 4096 { fail(L("The server's answer wasn't what was expected.")); return; }
    msg := NewArray(mv.s.count / 2, u8,, temp);
    if !serve.unhex(mv.s, msg) { fail(L("The server's answer wasn't what was expected.")); return; }
    // A server that isn't ours can ask for anything: sign only a message for this root and this kind of change.
    head := auth.OWNER_CONTEXT.count + 32 + 8;
    if msg.count <= head || memcmp(msg.data, auth.OWNER_CONTEXT.data, auth.OWNER_CONTEXT.count) != 0
        || memcmp(msg.data + auth.OWNER_CONTEXT.count, j.server.data, 32) != 0 || msg[head] != cast(u8) kind {
        fail(L("The server asked for an approval that isn't for this change. Nothing was signed."));
        return;
    }
    change := array_view(msg, head + 1);
    good := ifx j.ratify then change.count == 32 else change.count == 2 + crypto.BLINCS_PUBLIC_BYTES && change[0] == 0 && change[1] == cast(u8) auth.Alg.BLINCS_128;
    if !good { fail(L("The server asked for an approval that isn't for this change. Nothing was signed.")); return; }
    s, ok := crypto.blincs_sign(j.k2.signing, j.k2.signing_pub, msg, j.k2.cache);
    if !ok { fail(L("Couldn't sign the approval.")); return; }
    sig := NewArray(crypto.BLINCS_SIGNATURE_BYTES, u8,, temp);
    memcpy(sig.data, s.data, sig.count);
    log, st := auth.read_log(app_data_dir("keys"), idk.list[j.identity].root);
    defer auth.free_log(*log);
    if st != .Ok { fail(L("Your identity's history can't be read.")); return; }
    proof := auth.update(*log, 0);
    status, body = serve.chain_request(h.host, h.port, h.pin, h.sni, "POST", serve.ROTATE_PATH, h.token,
        tprint("{\"sig\": \"%\", \"proof\": \"%\"}", base64_encode(cast(string) sig,, temp), base64_encode(cast(string) proof,, temp)));
    if status != 200 { fail(root_key_reason(status, body)); return; }
    j.ok = true;
    platform.request_frame();
}

// root_key_frame collects a finished job. Called every frame by names_frame.
root_key_frame :: () {
    j := rks.job;
    if !j || !thread_is_done(j.thread) return;
    rks.job = null;
    thread_deinit(j.thread);
    free(j.thread);
    free(rks.message);
    rks.message_ok = j.ok;
    if j.ok {
        if j.ratify array_add(*rks.done, j.server);
        rks.message = copy_string(ifx j.ratify then L("Approved. The server's record now names its new owner.")
            else L("Done. The server has a new key. Members and invites are unaffected."));
        rks.confirming = false;
    } else {
        rks.message = copy_string(j.why);
    }
    free(j.host.host); free(j.host.sni); free(j.host.token);
    free(j.why);
    free(j);
    platform.request_frame();
}

root_key_hosted :: () -> *Hosted_Server {
    for hosted if app.client && it.client == app.client return it;
    return null;
}

// root_key_section is Server Info's "Server key" block, for the server's owner.
root_key_section :: () {
    h := root_key_hosted();
    if !h || !h.inv.has_root return;
    label(L("Server key"), .Semibold, 16, T("--text-strong"), 20);
    spacer(.Y, 8);
    set_para("rkhelp", L("The server signs its listing and its logins with a key. Rotating it makes a new one and records the change in the server's history, with your approval signed by your identity."), .Normal, 12, 16, T("--text-muted"));
    spacer(.Y, 8);
    busy := rks.job != null;
    i := identity_of_client(h.client);
    owner, named := serve.record_owner(*hosted_recs, h.inv.root);
    if named && i >= 0 && !same_root(owner, idk.list[i].root) {
        set_para("rkother", L("The server's record names a different owner, who must approve your ownership first."), .Normal, 14, 18, T("--text-feedback-critical"));
    } else if !rks.confirming {
        if set_button(L("Rotate Server Key##rkopen"), .Secondary, !busy) { rks.confirming = true; free(rks.message); rks.message = ""; }
    } else {
        set_para("rkask", L("Make a new key for this server? Nothing happens to members: the server keeps the same ID, invites keep working and nobody has to rejoin. It takes about half a minute, and your identity signs the approval."), .Normal, 14, 18, T("--text-default"));
        spacer(.Y, 8);
        r := row("rkbtns");
        r.semantic_size = .[ui.pct(1), ui.px(38)];
        r.style.child_gap = 8;
        { ui.parent(r); defer ui.pop_parent();
            if set_button(ifx busy then L("Rotating...##rkgo") else L("Rotate##rkgo"), .Primary, !busy) root_key_start(h, false);
            if set_button(L("Cancel##rkno"), .Secondary, !busy) rks.confirming = false;
        }
    }
    if rks.message && !rks.for_ratify {
        spacer(.Y, 8);
        set_para("rkmsg", rks.message, .Normal, 14, 18, ifx rks.message_ok then T("--text-feedback-positive") else T("--text-default"));
    }
}

// ratify_prompt: the owner a server's record names has handed the server on inside it, so they approve the record's change,
// or the record keeps naming them and refuses what its new owner does. Shown over everything until answered.
ratify_prompt :: () {
    if !on_hosted() return;
    g := dc.guild_get(store(), app.view.guild);
    if !g || g.owner_id == store().me || !atomic_load(*idk.done) return;
    h := root_key_hosted();
    if !h || !h.inv.has_root || !h.client return;
    i := identity_of_client(h.client);
    if i < 0 return;
    owner, named := serve.record_owner(*hosted_recs, h.inv.root);
    if !named || !same_root(owner, idk.list[i].root) return;
    for rks.done if same_root(it, h.inv.root) return;
    if modal_open() return;
    who := dc.user_get(store(), g.owner_id);
    if !adm_modal_begin("ratifyprompt", 460, L("Approve the New Owner")) {
        array_add(*rks.done, h.inv.root);
        return;
    }
    spacer(.Y, 8);
    r := row("body");
    r.semantic_size = .[ui.pct(1), ui.children()];
    { ui.parent(r); defer ui.pop_parent();
        spacer(.X, 25);
        set_para("t", tprint(L("%1 is now the owner of %2. The server's record still names you, so apps will refuse its changes, such as a new key, until you approve the new owner. Approving signs it with your identity."), ifx who then dc.display_name(who) else L("Someone"), g.name), .Normal, 16, 20, T("--text-default"));
        spacer(.X, 25);
    }
    if rks.message && rks.for_ratify {
        spacer(.Y, 12);
        r2 := row("msg");
        r2.semantic_size = .[ui.pct(1), ui.children()];
        { ui.parent(r2); defer ui.pop_parent();
            spacer(.X, 25);
            set_para("m", rks.message, .Normal, 14, 18, ifx rks.message_ok then T("--text-feedback-positive") else T("--text-feedback-critical"));
            spacer(.X, 25);
        }
    }
    spacer(.Y, 24);
    btns := row("btns");
    btns.semantic_size = .[ui.pct(1), ui.px(40)];
    btns.style.child_gap = 8;
    busy := rks.job != null;
    { ui.parent(btns); defer ui.pop_parent();
        spacer(.X, 25 - 8);
        if wide_button("later", L("Not Now"), .Secondary, !busy) array_add(*rks.done, h.inv.root);
        if wide_button("approve", ifx busy then L("Approving...") else L("Approve"), .Primary, !busy) root_key_start(h, true);
        spacer(.X, 25 - 8);
    }
    spacer(.Y, 24);
    adm_modal_end();
    if busy app.ui.animating = true;
}
