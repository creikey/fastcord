/// Push invalidation (FEDERATED.md 12): relays forward an identity's newest checkpoint to subscribers on leases,
/// and a resolver drops the cached resolutions that depend on it. A relay is untrusted: it can delay, drop or
/// replay a notice but cannot forge one, because the resolver checks every notice as a follower of the identity's
/// log. Security never depends on a notice arriving: a cached resolution also dies at its TTL.
#import "Basic";
#import "Math";
authority :: #import "authority";
witness :: #import "witness";

MAX_LEASE_MS :: 3600 * 1000;    // The longest a lease lasts; a subscriber renews before it ends.
MAX_SUBS_PER_ROOT :: 1024;
MAX_SUBS :: 16384;
MAX_ROOTS :: 4096;
MAX_PATH :: 8;                  // Links in a resolution's delegation path.

// ---- The relay. ----

Sub :: struct { root: [32]u8; id: u64; expiry: s64; }

// A Relay holds each identity's newest verified history (in a witness, which also refuses a fork) and who asked to
// hear about it. deliver sends one notice to a subscriber by whatever channel it came in on; it is best effort,
// and a relay never learns whether it arrived.
Relay :: struct {
    w: witness.Witness;
    subs: [..]Sub;
    user: *void;
    deliver: (user: *void, sub: u64, notice: []u8);
}

// relay_subscribe starts or renews a lease and returns when it ends (at most MAX_LEASE_MS from now). 0 when the
// relay is full.
relay_subscribe :: (r: *Relay, root: [32]u8, id: u64, ttl_ms: s64, now: s64) -> s64 {
    expiry := now + clamp(ttl_ms, 1, MAX_LEASE_MS);
    in_root := 0;
    for *s: r.subs if memcmp(s.root.data, root.data, 32) == 0 {
        if s.id == id { s.expiry = expiry; return expiry; }
        in_root += 1;
    }
    if in_root >= MAX_SUBS_PER_ROOT || r.subs.count >= MAX_SUBS return 0;
    array_add(*r.subs, .{root, id, expiry});
    return expiry;
}

relay_expire :: (r: *Relay, now: s64) {
    at := 0;
    for r.subs if it.expiry > now { r.subs[at] = it; at += 1; }
    r.subs.count = at;
}

// A notice is root (32) then the newest checkpoint as an update after the one before it.
make_notice :: (root: [32]u8, update: []u8) -> []u8 {
    out: [..]u8;
    out.allocator = temp;
    array_add(*out, ..root);
    array_add(*out, ..update);
    return out;
}

// relay_publish takes an identity's update(log, 0), checks it, and tells live subscribers if it moved the identity
// forward. A fork or a rollback is refused and tells nobody.
relay_publish :: (r: *Relay, root: [32]u8, update: []u8, now: s64) -> witness.Observation {
    if !witness.find(*r.w, root) && r.w.entries.count >= MAX_ROOTS return .Full;
    obs := witness.observe(*r.w, root, update);
    if obs != .New && obs != .Advanced && obs != .Overridden && obs != .Resolved return obs;
    log, ok := authority.load(root, witness.find(*r.w, root).update);
    if !ok return .Invalid;
    defer authority.free_log(*log);
    notice := make_notice(root, authority.update(*log, log.view.checkpoint.sequence - 1));
    relay_expire(r, now);
    for r.subs if memcmp(it.root.data, root.data, 32) == 0 r.deliver(r.user, it.id, notice);
    return obs;
}

// relay_catch_up is what a reconnecting subscriber that holds sequence `after` is missing, empty if nothing.
relay_catch_up :: (r: *Relay, root: [32]u8, after: u64) -> []u8 {
    e := witness.find(*r.w, root);
    if !e || e.forked return .[];
    log, ok := authority.load(root, e.update);
    if !ok return .[];
    defer authority.free_log(*log);
    if log.view.checkpoint.sequence <= after return .[];
    return authority.update(*log, after);
}

// ---- The subscriber's side. ----

Watch :: struct {
    root: [32]u8;
    f: authority.Follower;
}

// A Resolution is something worked out through a chain of identities, say a name delegated from one root to the
// next and then a server's address. It records the chain and the sequence each link was at, so it dies when any
// link's checkpoint advances, and at its TTL whatever happens.
Resolution :: struct {
    name: string;
    value: string;
    path: [..][32]u8;
    seqs: [..]u64;
    expires: s64;
    dirty: bool;
}

Resolver :: struct {
    watches: [..]*Watch;
    cache: [..]*Resolution;
    ttl_ms: s64;     // Zero means 5 minutes.
}

Notice_Result :: enum u8 {
    Advanced;   // The identity moved forward: resolutions through it are stale.
    Stale;      // Nothing newer than what is held: a replay or a late notice.
    Gap;        // Doesn't connect to what is held: fetch what was missed.
    Invalid;    // Not a valid notice for a watched identity, or it conflicts with the history held.
}

DEFAULT_TTL_MS :: 5 * 60 * 1000;

watch_of :: (rs: *Resolver, root: [32]u8) -> *Watch {
    for rs.watches if memcmp(it.root.data, root.data, 32) == 0 return it;
    return null;
}

// watch makes sure root is followed; its follower starts empty and fills from the first notice or catch-up.
watch :: (rs: *Resolver, root: [32]u8) -> *Watch {
    w := watch_of(rs, root);
    if w return w;
    w = New(Watch);
    w.root = root;
    w.f = authority.follow(root);
    array_add(*rs.watches, w);
    return w;
}

sequence_of :: (w: *Watch) -> u64 { return w.f.current.checkpoint.sequence; }

// resolver_put caches a resolution made through the identities in path, valid for the TTL. The links are
// watched from here on. It records each link's sequence as of now, so call it right after resolving. until, when
// set, is when the earliest grant in the chain expires (Unix ms): the resolution dies then, TTL or not.
resolver_put :: (rs: *Resolver, name: string, value: string, path: [][32]u8, now: s64, until: s64 = 0) {
    resolver_drop(rs, name);
    res := New(Resolution);
    res.name = copy_string(name);
    res.value = copy_string(value);
    for path {
        if res.path.count >= MAX_PATH break;
        array_add(*res.path, it);
        array_add(*res.seqs, sequence_of(watch(rs, it)));
    }
    res.expires = now + ifx rs.ttl_ms then rs.ttl_ms else DEFAULT_TTL_MS;
    if until && until < res.expires res.expires = until;
    array_add(*rs.cache, res);
}

resolver_drop :: (rs: *Resolver, name: string) {
    for rs.cache if it.name == name {
        free(it.name.data);
        free(it.value.data);
        array_free(it.path);
        array_free(it.seqs);
        free(it);
        array_unordered_remove_by_index(*rs.cache, it_index);
        return;
    }
}

// resolver_get returns the cached value, or false when there is none, it passed its TTL, or a link advanced: the
// caller then resolves again.
resolver_get :: (rs: *Resolver, name: string, now: s64) -> string, bool {
    for res: rs.cache if res.name == name {
        if res.dirty || now >= res.expires return "", false;
        for link, i: res.path if sequence_of(watch_of(rs, link)) != res.seqs[i] return "", false;
        return res.value, true;
    }
    return "", false;
}

// resolver_notice checks a notice from a relay (or a catch-up) as a follower of the identity: only a history that
// extends the one held counts. A relay can't make a resolution stale with anything but a real advance.
resolver_notice :: (rs: *Resolver, notice: []u8, now: s64) -> Notice_Result {
    if notice.count < 33 return .Invalid;
    root: [32]u8;
    memcpy(root.data, notice.data, 32);
    w := watch_of(rs, root);
    if !w return .Invalid;
    f := w.f;
    before := sequence_of(w);
    r := authority.accept(*f, array_view(notice, 32, notice.count - 32), now);
    // A notice that doesn't chain onto what is held is a gap, a replay of something older, or a history that
    // conflicts with ours: the caller fetches what it missed, and a conflict stays unaccepted either way.
    if r == .Not_Extending || (r == .Malformed && sequence_of(w) == 0) return .Gap;
    if r != .Ok && r != .Expired && r != .Overridden return .Invalid;
    if f.current.checkpoint.sequence <= before && r != .Overridden return .Stale;
    w.f = f;
    for res: rs.cache for res.path if memcmp(it.data, root.data, 32) == 0 { res.dirty = true; break; }
    return .Advanced;
}

// resolver_deliver is resolver_notice plus the fetch a gap calls for: it asks the relay what it holds past the
// sequence the resolver has, and checks that the same way.
resolver_deliver :: (rs: *Resolver, r: *Relay, notice: []u8, now: s64) -> Notice_Result {
    res := resolver_notice(rs, notice, now);
    if res != .Gap return res;
    root: [32]u8;
    memcpy(root.data, notice.data, 32);
    update := relay_catch_up(r, root, sequence_of(watch_of(rs, root)));
    if !update.count return .Gap;
    return resolver_notice(rs, make_notice(root, update), now);
}

// resolver_reconnect renews the leases and fetches what was missed from one relay, for every identity watched
// (what a client does when its connection to a relay returns or it picks another relay). The count is how many
// advanced. fetch is the relay's catch-up, however the client reaches it.
resolver_reconnect :: (rs: *Resolver, r: *Relay, id: u64, now: s64) -> int {
    advanced := 0;
    for w: rs.watches {
        relay_subscribe(r, w.root, id, MAX_LEASE_MS, now);
        update := relay_catch_up(r, w.root, sequence_of(w));
        if !update.count continue;
        if resolver_notice(rs, make_notice(w.root, update), now) == .Advanced advanced += 1;
    }
    return advanced;
}
