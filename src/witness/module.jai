/// Witnesses (FEDERATED.md 7): remember the newest checkpoint of every identity seen, spot two histories that
/// both verify and neither extends the other, keep that proof and pass it on.
#import "Basic";
#import "Math";
authority :: #import "authority";
dht :: #import "dht";

FORK_TAG :: "fork/v1";
MAX_WATCHED :: 4096;           // Identities one witness follows.
MAX_UPDATE :: 1024 * 1024;     // An update a witness accepts. Evidence over dht.MAX_VALUE in all can still be gossiped, but not put on the DHT.

Observation :: enum u8 {
    New;         // First sight of this identity.
    Same;        // The update already held.
    Older;       // A prefix of what is held, or a history the held one replaced: nothing changes.
    Advanced;    // It extends what is held.
    Overridden;  // The recovery key signed a history that replaced the one held.
    Fork;        // It conflicts with what is held: two histories, now kept as evidence.
    Blocked;     // The identity has two histories and this update doesn't settle them.
    Resolved;    // The recovery key signed a continuation of both histories: the identity is whole again.
    Invalid;
    Full;
}

Entry :: struct {
    root: [32]u8;
    update: []u8;   // authority.update(log, 0) of the newest history held. Owned.
    forked: bool;
    other: []u8;    // When forked: the history that conflicts with `update`. Owned.
}

Witness :: struct {
    entries: [..]*Entry;
}

// Evidence is two update(log, 0) blobs for one identity that both verify from its genesis and conflict. It needs
// no signature of the witness's: anyone can check it.
Evidence :: struct {
    root: [32]u8;
    a: []u8;
    b: []u8;
}

find :: (w: *Witness, root: [32]u8) -> *Entry {
    for w.entries if memcmp(it.root.data, root.data, 32) == 0 return it;
    return null;
}

// forked says whether the witness holds two histories for root: the identity is blocked until resolved.
forked :: (w: *Witness, root: [32]u8) -> bool {
    e := find(w, root);
    return e && e.forked;
}

evidence_of :: (w: *Witness, root: [32]u8) -> Evidence, bool {
    e := find(w, root);
    if !e || !e.forked return .{}, false;
    return .{root, e.update, e.other}, true;
}

Relation :: enum u8 { Same; Extends; Prefix; Overrides; Superseded; Fork; }

hash_equal :: (a: []u8, b: []u8) -> bool {
    return memcmp(a.data, b.data, authority.CHECKPOINT_BYTES) == 0;
}

// overrides: does a follower holding `old` replace it with `new` as the recovery key's history from its anchor.
// The expiry check is off (now 0): equivocation outlives the checkpoints' expiry.
overrides :: (root: [32]u8, old: *authority.Log, new: *authority.Log) -> bool {
    f := authority.follow(root);
    if authority.accept(*f, authority.update(old, 0), 0) != .Ok return false;
    return authority.accept(*f, authority.update(new, f.anchor.checkpoint.sequence), 0) == .Overridden;
}

// relation says how history b stands to history a. Checkpoints are compared by their bytes, which commit to
// everything before them, so the first index where they differ is where the histories part. A history that
// parts company is only legitimate if the recovery key signed it from the anchor (a takeover): anything else is
// a fork, whichever has the higher sequence number.
relation :: (root: [32]u8, a: *authority.Log, b: *authority.Log) -> Relation {
    common := min(a.signed.count, b.signed.count);
    diverge := false;
    for 0..common - 1 if !hash_equal(a.signed[it], b.signed[it]) { diverge = true; break; }
    if !diverge {
        if b.signed.count > a.signed.count return .Extends;
        if b.signed.count < a.signed.count return .Prefix;
        return .Same;
    }
    if overrides(root, a, b) return .Overrides;
    if overrides(root, b, a) return .Superseded;
    return .Fork;
}

is_recovery :: (l: *authority.Log) -> bool {
    return l.view.checkpoint.signer == .Recovery || l.view.checkpoint.signer == .Recovery2;
}

// resolves: u settles a fork when the recovery key signed its newest checkpoint and it continues or replaces
// both histories. Nothing else does, and a higher sequence number never does.
resolves :: (root: [32]u8, e: *Entry, u: *authority.Log) -> bool {
    if !is_recovery(u) return false;
    ok := true;
    blobs: [2][]u8;
    blobs[0], blobs[1] = e.update, e.other;
    for blob: blobs {
        l, loaded := authority.load(root, blob);
        if !loaded { ok = false; continue; }
        r := relation(root, *l, u);
        if r != .Extends && r != .Overrides ok = false;
        authority.free_log(*l);
    }
    return ok;
}

set_entry :: (e: *Entry, update: []u8) {
    array_free(e.update);
    array_free(e.other);
    e.update = array_copy(update);
    e.other = .[];
    e.forked = false;
}

// observe takes an identity's update(log, 0), as a host saw it or a peer gossiped it, and says what it
// changes. Each call checks every signature in it: milliseconds per checkpoint, so keep it off the UI thread.
observe :: (w: *Witness, root: [32]u8, update: []u8) -> Observation {
    if update.count > MAX_UPDATE return .Invalid;
    lu, ok := authority.load(root, update);
    if !ok return .Invalid;
    defer authority.free_log(*lu);
    e := find(w, root);
    if !e {
        if w.entries.count >= MAX_WATCHED return .Full;
        e = New(Entry);
        e.root = root;
        e.update = array_copy(update);
        array_add(*w.entries, e);
        return .New;
    }
    if e.forked {
        if !resolves(root, e, *lu) return .Blocked;
        set_entry(e, update);
        return .Resolved;
    }
    if e.update.count == update.count && memcmp(e.update.data, update.data, update.count) == 0 return .Same;
    la, loaded := authority.load(root, e.update);
    assert(loaded, "witness: a held update stopped loading");
    defer authority.free_log(*la);
    r := relation(root, *la, *lu);
    if r == {
        case .Same; return .Same;
        case .Prefix; return .Older;
        case .Superseded; return .Older;
        case .Extends; set_entry(e, update); return .Advanced;
        case .Overrides; set_entry(e, update); return .Overridden;
    }
    e.other = array_copy(update);
    e.forked = true;
    return .Fork;
}

// verify_evidence checks the proof itself: both histories verify under root and conflict.
verify_evidence :: (ev: Evidence) -> bool {
    if ev.a.count > MAX_UPDATE || ev.b.count > MAX_UPDATE return false;
    la, ok := authority.load(ev.root, ev.a);
    if !ok return false;
    defer authority.free_log(*la);
    lb, ok2 := authority.load(ev.root, ev.b);
    if !ok2 return false;
    defer authority.free_log(*lb);
    return relation(ev.root, *la, *lb) == .Fork;
}

// observe_evidence takes evidence from a peer and, if it holds, blocks the identity here too.
observe_evidence :: (w: *Witness, ev: Evidence) -> bool {
    if !verify_evidence(ev) return false;
    e := find(w, ev.root);
    if !e {
        if w.entries.count >= MAX_WATCHED return false;
        e = New(Entry);
        e.root = ev.root;
        array_add(*w.entries, e);
    }
    if e.forked return true;
    set_entry(e, ev.a);
    e.other = array_copy(ev.b);
    e.forked = true;
    return true;
}

// ---- Gossip: a witness hands its peers one blob per identity it holds, over any channel. ----

// gossip_items is, per identity, "u" root update, or for a forked one "e" and its evidence. In temp.
gossip_items :: (w: *Witness) -> [][]u8 {
    out: [..][]u8;
    out.allocator = temp;
    for e: w.entries {
        b: [..]u8;
        b.allocator = temp;
        if e.forked { array_add(*b, #char "e"); array_add(*b, ..encode_evidence(.{e.root, e.update, e.other})); }
        else { array_add(*b, #char "u"); array_add(*b, ..e.root); array_add(*b, ..e.update); }
        array_add(*out, b);
    }
    return out;
}

// gossip_apply takes one item from a peer. Evidence returns Fork when it blocked the identity, Invalid when
// it didn't hold; an update returns what observe says.
gossip_apply :: (w: *Witness, item: []u8) -> Observation {
    if item.count < 2 return .Invalid;
    if item[0] == #char "e" {
        ev, ok := decode_evidence(array_view(item, 1, item.count - 1));
        if !ok || !observe_evidence(w, ev) return .Invalid;
        return .Fork;
    }
    if item[0] != #char "u" || item.count < 34 return .Invalid;
    root: [32]u8;
    memcpy(root.data, item.data + 1, 32);
    return observe(w, root, array_view(item, 33, item.count - 33));
}

encode_evidence :: (ev: Evidence) -> []u8 {
    out: [..]u8;
    out.allocator = temp;
    array_add(*out, ..ev.root);
    blobs: [2][]u8;
    blobs[0], blobs[1] = ev.a, ev.b;
    for blob: blobs {
        n := cast(u32) blob.count;
        for 0..3 array_add(*out, xx ((n >> (8 * it)) & 0xFF));
        array_add(*out, ..blob);
    }
    return out;
}

// decode_evidence reads exactly what encode_evidence writes; the slices point into data.
decode_evidence :: (data: []u8) -> Evidence, bool {
    ev: Evidence;
    if data.count < 32 + 8 return .{}, false;
    memcpy(ev.root.data, data.data, 32);
    at := 32;
    for 0..1 {
        if at + 4 > data.count return .{}, false;
        n := 0;
        for 0..3 n |= (cast(int) data[at + it]) << (8 * it);
        at += 4;
        if n < 1 || n > MAX_UPDATE || at + n > data.count return .{}, false;
        blob := array_view(data, at, n);
        if it == 0 ev.a = blob; else ev.b = blob;
        at += n;
    }
    return ev, at == data.count;
}

// ---- The DHT carries evidence so a witness that never met either history still learns of the fork. ----

fork_verify :: (r: *dht.Record, now_ms: s64) -> s64 {
    ev, ok := decode_evidence(r.value);
    if !ok || r.seq != 1 || memcmp(ev.root.data, r.root.data, 32) != 0 || !verify_evidence(ev) return 0;
    return r.expiry;
}

// register_fork_tag lets this process's DHT nodes store and serve evidence. Call it once before they run.
register_fork_tag :: () {
    dht.register_verifier(FORK_TAG, fork_verify, dht.MAX_VALUE);
}

publish_evidence :: (n: *dht.Node, ev: Evidence, expiry: s64) -> int {
    value := encode_evidence(ev);
    if value.count > dht.MAX_VALUE return 0;
    r := dht.Record.{ev.root, FORK_TAG, 1, expiry, value};
    return dht.publish_record(n, *r);
}

// check_root fetches root's checkpoint and any fork evidence from the DHT: a checkpoint that conflicts with what
// the witness holds becomes evidence and is published; evidence found there blocks the identity here. It returns
// whether the identity is forked afterwards.
check_root :: (w: *Witness, n: *dht.Node, root: [32]u8, evidence_expiry: s64) -> bool {
    res := dht.find_record(n, root, dht.CHECKPOINT_TAG, 3);
    if res.found && observe(w, root, res.record.value) == .Fork {
        ev, _ := evidence_of(w, root);
        publish_evidence(n, ev, evidence_expiry);
    }
    fr := dht.find_record(n, root, FORK_TAG, 3);
    if fr.found {
        ev, ok := decode_evidence(fr.record.value);
        if ok observe_evidence(w, ev);
    }
    return forked(w, root);
}
