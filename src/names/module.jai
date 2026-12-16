/// Delegated names (FEDERATED.md 4 and 5): an identity signs "label -> child root" with a scope, and a resolver walks
/// those grants down from a root the user trusts. Trust flows down only and only narrows; nothing here believes a
/// peer: every grant arrives with the issuer's authority log, and both are checked.
#import "Basic";
#import "Math";
#import "String";
crypto :: #import "crypto";
keys :: #import "keys";
suite2 :: #import "suite2";
authority :: #import "authority";
dht :: #import "dht";
relay :: #import "relay";

lib :: #library,no_dll "../../build/fc_vendor";
fc_name_fold :: (in: *u8, n: s64, out: *u8, cap: s64) -> s64 #foreign lib;
fc_name_skeleton :: (in: *u8, n: s64, out: *u8, cap: s64) -> s64 #foreign lib;
fc_name_check :: (s: *u8, n: s64) -> s32 #foreign lib;
fc_name_scripts :: (s: *u8, n: s64) -> s32 #foreign lib;

// Each kind of grant has its own context, which the signature covers: a naming delegation can't be read as an
// application permission, a storage ticket or a file link, whatever bytes follow. Device certificates are
// authority's own format with DEVICE_CONTEXT.
Grant_Kind :: enum u8 { Name :: 1; App_Permission :: 2; Storage :: 3; File :: 4; }

grant_context :: (kind: Grant_Kind) -> string {
    if kind == {
        case .Name; return "fastcord 2026-12-16 grant name v1";
        case .App_Permission; return "fastcord 2026-12-16 grant app permission v1";
        case .Storage; return "fastcord 2026-12-16 grant storage v1";
        case .File; return "fastcord 2026-12-16 grant file v1";
    }
    return "";
}

MAX_LABEL :: 63;          // Bytes of a folded label.
MAX_RAW_LABEL :: 252;     // Bytes of a label before folding.
MAX_DEPTH :: 8;           // Labels in a path, and links in a chain.
MAX_DELEGATION :: 9000;   // A BLINCS or SLH-DSA signed delegation is under 8,000 bytes.
MAX_PROOF_LOG :: 1024 * 1024;
SKEW_MS :: 5 * 60 * 1000;

REC_SERVER :: 1 << 0;     // The child is a server.
REC_COMMUNITY :: 1 << 1;  // A group of names: servers, channels, other communities.
REC_USER :: 1 << 2;
REC_SERVICE :: 1 << 3;    // Bridges, bots and the like.
REC_ALL :: 0xF;

// ---- Labels. ----

Label_Error :: enum u8 { None; Empty; Too_Long; Bad_Utf8; Bad_Character; Leading_Mark; }

// normalize_label makes a label's one stored form: NFKC_Casefold (compatibility composition, case folded, invisible
// code points dropped). A label with an unassigned code point, a control or format character, a space, a '/' or
// a leading combining mark is refused. The result is in temp, and normalizing it again changes nothing.
normalize_label :: (s: string) -> string, Label_Error {
    if !s.count return "", .Empty;
    if s.count > MAX_RAW_LABEL return "", .Too_Long;
    cur := s;
    for 0..2 {
        out := NewArray(1024, u8, false,, temp);
        n := fc_name_fold(cur.data, cur.count, out.data, out.count);
        if n < 0 return "", .Bad_Utf8;
        next := string.{n, out.data};
        if next == cur { cur = next; break; }
        cur = next;
        if it == 2 return "", .Bad_Character;
    }
    if !cur.count return "", .Empty;
    if cur.count > MAX_LABEL return "", .Too_Long;
    c := fc_name_check(cur.data, cur.count);
    if c == 1 return "", .Bad_Utf8;
    if c == 2 return "", .Bad_Character;
    if c == 3 return "", .Leading_Mark;
    return cur, .None;
}

// skeleton_of is what a label looks like to a reader (UTS #39): look-alike characters become one prototype,
// case and accents drop. Two labels with the same skeleton are confusable.
skeleton_of :: (label: string) -> string {
    out := NewArray(MAX_LABEL * 18 + 64, u8, false,, temp);
    n := fc_name_skeleton(label.data, label.count, out.data, out.count);
    if n < 0 return "";
    return string.{n, out.data};
}

Label_Flags :: enum_flags u8 {
    Mixed_Script;   // Letters of two scripts, say Latin and Cyrillic, in one label.
    Looks_Ascii;    // Not ASCII, but it looks like an ASCII label.
}

label_flags :: (label: string) -> Label_Flags {
    flags: Label_Flags;
    mask := fc_name_scripts(label.data, label.count);
    if mask > 0 && (mask & (mask - 1)) != 0 flags |= .Mixed_Script;
    if !is_ascii(label) {
        sk := skeleton_of(label);
        if sk.count && is_ascii(sk) flags |= .Looks_Ascii;
    }
    return flags;
}

is_ascii :: (s: string) -> bool {
    i := 0;
    while i < s.count { if s[i] >= 0x80 return false; i += 1; }
    return true;
}

// confusable says whether two different labels would read alike. Both are normalized first.
confusable :: (a: string, b: string) -> bool {
    na, ea := normalize_label(a);
    nb, eb := normalize_label(b);
    if ea != .None || eb != .None || na == nb return false;
    return skeleton_of(na) == skeleton_of(nb);
}

// ---- A delegation: "issuer / label -> child", with a scope. ----

// Format, frozen, little-endian:
//     version 1, kind (Grant_Kind.Name), issuer[32], signature algorithm (authority.Alg), label length (1 to 63),
//     label (normalized), child[32], flags (bit 0: the child may delegate further), depth (further levels below
//     the child, 0 when it may not delegate), record types (u32), seq (u64), issued (s64 ms), expiry (s64 ms),
//     then the signature over grant_context(.Name) followed by those bytes, as long as the algorithm says.
// A new grant for the same label has a higher seq and replaces the old one.
Delegation :: struct {
    issuer: [32]u8;
    sig_alg: authority.Alg;
    label: string;      // Points into the parsed bytes.
    child: [32]u8;
    delegable: bool;
    depth: u8;
    types: u32;
    seq: u64;
    issued: s64;
    expiry: s64;
}

Spec :: struct {
    label: string;
    child: [32]u8;
    delegable: bool;
    depth: u8;
    types: u32 = REC_ALL;
    seq: u64 = 1;
    issued: s64;
    expiry: s64;
}

Result :: enum u8 {
    Ok;
    Malformed;
    Wrong_Kind;
    Unknown_Algorithm;
    Wrong_Issuer;
    Wrong_Label;
    Bad_Signature;
    Not_Yet;
    Expired;
    Bad_Log;        // The issuer's log in the proof doesn't verify, or isn't the issuer's.
    Log_Expired;    // Its newest checkpoint has expired, so its keys are no longer vouched for.
    Behind;         // The log is older than one already seen: a rollback.
    Bad_Name;
    Too_Deep;
    Not_Found;
    Exceeds_Scope;  // A grant asks for more than the one above it gave.
    Wrong_Type;     // The chain doesn't allow the record type asked for.
    Repointed;      // The name leads somewhere other than the identity pinned for it.
    Over_Budget;    // A cap on nodes, proof bytes or time was hit.
}

delegation_body :: (issuer: [32]u8, alg: authority.Alg, kind: u8, s: Spec) -> []u8, int {
    n := s.label.count;
    body_n := 98 + n;
    out := NewArray(body_n + authority.signature_bytes(alg), u8, true);
    out[0], out[1] = 1, kind;
    memcpy(out.data + 2, issuer.data, 32);
    out[34], out[35] = xx alg, xx n;
    memcpy(out.data + 36, s.label.data, n);
    at := 36 + n;
    memcpy(out.data + at, s.child.data, 32);
    out[at + 32] = ifx s.delegable then cast(u8) 1 else 0;
    out[at + 33] = s.depth;
    memcpy(out.data + at + 34, *s.types, 4);
    memcpy(out.data + at + 38, *s.seq, 8);
    memcpy(out.data + at + 46, *s.issued, 8);
    memcpy(out.data + at + 54, *s.expiry, 8);
    return out, body_n;
}

grant_message :: (kind: Grant_Kind, body: []u8) -> []u8 {
    ctx := grant_context(kind);
    m := NewArray(ctx.count + body.count, u8, false,, temp);
    memcpy(m.data, ctx.data, ctx.count);
    memcpy(m.data + ctx.count, body.data, body.count);
    return m;
}

// issue signs a delegation with k's SLH-DSA signing key (hundreds of milliseconds), in context.allocator. Empty if
// the label doesn't normalize to itself or the scope is malformed.
issue :: (k: keys.Keypair, s: Spec) -> []u8 {
    return issue_in(k, s, 1, .Name);
}

// issue_in is issue with the kind byte and the signing context chosen apart; the tests use it to show that a
// grant signed for one purpose is refused for another.
issue_in :: (k: keys.Keypair, s: Spec, kind_byte: u8, context_kind: Grant_Kind) -> []u8 {
    if !spec_ok(s) return .[];
    out, body_n := delegation_body(k.root, .SLH_DSA_SHA2_128S, kind_byte, s);
    sig := crypto.slhdsa_sign(k.signing, grant_context(context_kind), array_view(out, 0, body_n),, temp);
    if sig.count != crypto.SLHDSA_SIGNATURE_BYTES { array_free(out); return .[]; }
    memcpy(out.data + body_n, sig.data, sig.count);
    return out;
}

// issue2 is issue for an identity with BLINCS keys (k2's tree must be filled: suite2.identity_open).
issue2 :: (k2: *suite2.Keys2, s: Spec) -> []u8 {
    if !spec_ok(s) return .[];
    out, body_n := delegation_body(k2.root, .BLINCS_128, 1, s);
    sig, ok := crypto.blincs_sign(k2.signing, k2.signing_pub, grant_message(.Name, array_view(out, 0, body_n)), k2.cache);
    if !ok { array_free(out); return .[]; }
    memcpy(out.data + body_n, sig.data, authority.BLINCS_SIG);
    return out;
}

spec_ok :: (s: Spec) -> bool {
    l, e := normalize_label(s.label);
    if e != .None || l != s.label return false;
    if s.depth > MAX_DEPTH || (!s.delegable && s.depth) return false;
    if !s.types || s.types & ~cast(u32) REC_ALL return false;
    return s.expiry > s.issued && s.seq >= 1;
}

// parse_delegation reads a delegation without checking its signature; body is the signed prefix. It accepts only
// what issue writes.
parse_delegation :: (data: []u8) -> Delegation, []u8, []u8, Result {
    d: Delegation;
    if data.count < 98 + 1 + 1 || data.count > MAX_DELEGATION || data[0] != 1 return d, .[], .[], .Malformed;
    if data[1] != xx Grant_Kind.Name return d, .[], .[], .Wrong_Kind;
    memcpy(d.issuer.data, data.data + 2, 32);
    d.sig_alg = xx data[34];
    if d.sig_alg != .SLH_DSA_SHA2_128S && d.sig_alg != .BLINCS_128 return d, .[], .[], .Unknown_Algorithm;
    n := cast(int) data[35];
    if n < 1 || n > MAX_LABEL return d, .[], .[], .Malformed;
    body_n := 98 + n;
    if data.count != body_n + authority.signature_bytes(d.sig_alg) return d, .[], .[], .Malformed;
    d.label = string.{n, data.data + 36};
    at := 36 + n;
    memcpy(d.child.data, data.data + at, 32);
    flags := data[at + 32];
    if flags & ~cast(u8) 1 return d, .[], .[], .Malformed;
    d.delegable = flags == 1;
    d.depth = data[at + 33];
    memcpy(*d.types, data.data + at + 34, 4);
    memcpy(*d.seq, data.data + at + 38, 8);
    memcpy(*d.issued, data.data + at + 46, 8);
    memcpy(*d.expiry, data.data + at + 54, 8);
    l, e := normalize_label(d.label);
    if e != .None || l != d.label return d, .[], .[], .Malformed;
    if d.depth > MAX_DEPTH || (!d.delegable && d.depth) || !d.types || d.types & ~cast(u32) REC_ALL return d, .[], .[], .Malformed;
    if d.expiry <= d.issued || d.seq < 1 return d, .[], .[], .Malformed;
    return d, array_view(data, 0, body_n), array_view(data, body_n, data.count - body_n), .Ok;
}

// verify_delegation checks a delegation's signature against the issuer's key in the state of its log.
verify_delegation :: (data: []u8, issuer: [32]u8, s: *authority.State, now_ms: s64) -> Delegation, Result {
    d, body, sig, r := parse_delegation(data);
    if r != .Ok return d, r;
    if memcmp(d.issuer.data, issuer.data, 32) != 0 return d, .Wrong_Issuer;
    if d.sig_alg == .BLINCS_128 {
        if !s.has2 || !crypto.blincs_verify(s.key2[0], grant_message(.Name, body), sig) return d, .Bad_Signature;
    } else if !crypto.slhdsa_verify(s.key[keys.Leaf.Signing], grant_context(.Name), body, sig) {
        return d, .Bad_Signature;
    }
    if d.issued > now_ms + SKEW_MS return d, .Not_Yet;
    if d.expiry <= now_ms return d, .Expired;
    return d, .Ok;
}

// ---- A grant on the wire: the delegation with its issuer's log, which is what proves the issuer's key. ----

// pack_proof is delegation length (u32), the delegation, update length (u32), then the issuer's authority
// update(log, 0).
pack_proof :: (delegation: []u8, update: []u8) -> []u8 {
    out: [..]u8;
    out.allocator = temp;
    put_len(*out, delegation.count);
    array_add(*out, ..delegation);
    put_len(*out, update.count);
    array_add(*out, ..update);
    return out;
}

put_len :: (out: *[..]u8, n: int) { for 0..3 array_add(out, xx ((n >> (8 * it)) & 0xFF)); }

unpack_proof ::(blob: []u8) -> []u8, []u8, bool {
    at := 0;
    parts: [2][]u8;
    for 0..1 {
        if at + 4 > blob.count return .[], .[], false;
        n := 0;
        for 0..3 n |= (cast(int) blob[at + it]) << (8 * it);
        at += 4;
        cap := ifx it == 0 then MAX_DELEGATION else MAX_PROOF_LOG;
        if n < 1 || n > cap || at + n > blob.count return .[], .[], false;
        parts[it] = array_view(blob, at, n);
        at += n;
    }
    return parts[0], parts[1], at == blob.count;
}

Checked :: struct {
    d: Delegation;
    log_seq: u64;
    log_expiry: s64;
}

// check_proof verifies a packed grant for issuer: the log is followed from nothing (so it must be a whole valid
// history, not expired, and at sequence floor or later), and the delegation must verify against its keys.
check_proof :: (blob: []u8, issuer: [32]u8, floor: u64, now_ms: s64) -> Checked, Result {
    c: Checked;
    delegation, update, ok := unpack_proof(blob);
    if !ok return c, .Malformed;
    f := authority.follow(issuer);
    ar := authority.accept(*f, update, now_ms);
    if ar == .Expired return c, .Log_Expired;
    if ar != .Ok return c, .Bad_Log;
    c.log_seq, c.log_expiry = f.current.checkpoint.sequence, f.current.checkpoint.expiry;
    if c.log_seq < floor return c, .Behind;
    d, r := verify_delegation(delegation, issuer, *f.current.state, now_ms);
    c.d = d;
    return c, r;
}

// ---- Resolution. ----

// A Scope is what an identity reached through a chain may do: the record types the chain allows, how many more
// levels it may delegate, and when the earliest link of the chain ends.
Scope :: struct {
    types: u32;
    depth: int;
    delegable: bool;
    expiry: s64;
}

anchor_scope :: () -> Scope { return .{REC_ALL, MAX_DEPTH, true, S64_MAX}; }

// narrows says whether a grant made by someone holding `above` stays inside it: that holder may delegate, and the
// grant adds no record type, no depth and no time.
narrows :: (above: Scope, d: Delegation) -> bool {
    if !above.delegable || above.depth < 1 return false;
    if d.types & ~above.types return false;
    if cast(int) d.depth > above.depth - 1 return false;
    return d.expiry <= above.expiry;
}

// A Source fetches the packed grant (pack_proof) an issuer made for a label, in temp, or nothing.
Source :: struct {
    user: *void;
    fetch: (user: *void, issuer: [32]u8, label: string) -> []u8;
}

Limits :: struct {
    max_nodes: int;         // Grants fetched in one resolution; 0 means 32.
    max_proof_bytes: int;   // Bytes of grants and logs fetched; 0 means 512 KiB.
    budget_ms: s64;         // Wall time; 0 means 3 seconds.
}

// A Pin says that anchor's path leads to root, because the user saw it do so (or chose it): if the issuer later
// repoints the label, resolving reports Repointed instead of following. Pins live in the app's trust store.
Pin :: struct {
    anchor: [32]u8;
    path: string;   // Normalized labels joined by '/'. Owned.
    root: [32]u8;
}

Context :: struct {
    source: Source;
    limits: Limits;
    pins: [..]Pin;
    clock: () -> s64;       // Monotonic milliseconds; nil is the system's. The tests drive a virtual one.
    cache: *relay.Resolver; // When set: finished resolutions are cached there and a log older than one it follows is refused.
}

monotonic_ms :: () -> s64 { return to_milliseconds(current_time_monotonic()); }

pin :: (ctx: *Context, anchor: [32]u8, path: string, root: [32]u8) -> bool {
    p, r := normalize_path(path);
    if r != .Ok || !p.count return false;
    for *ctx.pins if memcmp(it.anchor.data, anchor.data, 32) == 0 && it.path == p { it.root = root; return true; }
    array_add(*ctx.pins, .{anchor, copy_string(p), root});
    return true;
}

pin_of :: (ctx: *Context, anchor: [32]u8, path: string) -> *Pin {
    for *ctx.pins if memcmp(it.anchor.data, anchor.data, 32) == 0 && it.path == path return it;
    return null;
}

// normalize_path folds every label of a '/'-separated path. The result is in temp.
normalize_path :: (path: string) -> string, Result {
    labels, r := split_path(path);
    if r != .Ok return "", r;
    return join_labels(labels, labels.count), .Ok;
}

split_path :: (path: string) -> [..]string, Result {
    labels: [..]string;
    labels.allocator = temp;
    if !path.count return labels, .Ok;
    start := 0;
    for 0..path.count {
        if it < path.count && path[it] != #char "/" continue;
        if labels.count >= MAX_DEPTH return labels, .Too_Deep;
        l, e := normalize_label(.{it - start, path.data + start});
        if e != .None return labels, .Bad_Name;
        array_add(*labels, l);
        start = it + 1;
    }
    return labels, .Ok;
}

join_labels :: (labels: []string, n: int) -> string {
    if n < 1 return "";
    b: String_Builder;
    b.allocator = temp;
    for 0..n - 1 {
        if it append(*b, "/");
        append(*b, labels[it]);
    }
    return builder_to_string(*b,, temp);
}

hex32 :: (b: [32]u8) -> string {
    digits := "0123456789abcdef";
    out := NewArray(64, u8, false,, temp);
    for 0..31 { out[2 * it] = digits[b[it] >> 4]; out[2 * it + 1] = digits[b[it] & 15]; }
    return string.{64, out.data};
}

Resolved :: struct {
    root: [32]u8;                           // Where the name leads.
    chain: [MAX_DEPTH + 1][32]u8;           // The anchor, each identity on the way, and root last.
    chain_count: int;
    seqs: [MAX_DEPTH]u64;                   // The seq of each grant.
    scope: Scope;                           // What root may be used for; its expiry is the chain's earliest.
    flags: Label_Flags;                     // Of any label on the path.
    nodes: int;
    proof_bytes: int;
}

Budget :: struct {
    nodes: int;
    bytes: int;
    start: s64;
}

limits_of :: (ctx: *Context) -> Limits {
    l := ctx.limits;
    if !l.max_nodes l.max_nodes = 32;
    if !l.max_proof_bytes l.max_proof_bytes = 512 * 1024;
    if !l.budget_ms l.budget_ms = 3000;
    return l;
}

clock_of :: (ctx: *Context) -> s64 { return ifx ctx.clock then ctx.clock() else monotonic_ms(); }

// fetch_link pulls and checks one grant, charging the budget.
fetch_link :: (ctx: *Context, b: *Budget, issuer: [32]u8, label: string, now_ms: s64) -> Delegation, Result {
    lim := limits_of(ctx);
    if b.nodes >= lim.max_nodes || clock_of(ctx) - b.start > lim.budget_ms return .{}, .Over_Budget;
    b.nodes += 1;
    blob := ctx.source.fetch(ctx.source.user, issuer, label);
    if !blob.count return .{}, .Not_Found;
    b.bytes += blob.count;
    if b.bytes > lim.max_proof_bytes return .{}, .Over_Budget;
    floor: u64;
    if ctx.cache { w := relay.watch_of(ctx.cache, issuer); if w floor = relay.sequence_of(w); }
    c, r := check_proof(blob, issuer, floor, now_ms);
    if r != .Ok return c.d, r;
    if c.d.label != label return c.d, .Wrong_Label;
    return c.d, .Ok;
}

// resolve follows path ('/'-separated labels, folded here) from anchor, an identity the caller trusts, through the
// grants each identity on the way made, and returns where it leads. Every grant must narrow the one above it, so
// the answer's scope is what the whole chain allows. The answer must allow want_types (REC_* bits). Result.Ok
// means everything verified; any other result still fills what was reached, but it must not be used.
resolve :: (ctx: *Context, anchor: [32]u8, path: string, want_types: u32, now_ms: s64) -> Resolved, Result {
    out: Resolved;
    out.root = anchor;
    out.chain[0] = anchor;
    out.chain_count = 1;
    out.scope = anchor_scope();
    labels, pr := split_path(path);
    if pr != .Ok return out, pr;

    key := tprint("%/%#%", hex32(anchor), join_labels(labels, labels.count), want_types);
    pinned_here := false;
    for ctx.pins if memcmp(it.anchor.data, anchor.data, 32) == 0 pinned_here = true;
    if ctx.cache && !pinned_here && labels.count {
        v, hit := relay.resolver_get(ctx.cache, key, now_ms);
        if hit && v.count == 64 {
            for 0..31 out.root[it] = cast(u8) (hex_val(v[2 * it]) * 16 + hex_val(v[2 * it + 1]));
            out.chain[1] = out.root;
            out.chain_count = 2;
            out.chain_count = 2;
            return out, .Ok;
        }
    }

    b := Budget.{start = clock_of(ctx)};
    cur := anchor;
    for label, i: labels {
        d, r := fetch_link(ctx, *b, cur, label, now_ms);
        out.nodes, out.proof_bytes = b.nodes, b.bytes;
        if r != .Ok return out, r;
        if !narrows(out.scope, d) return out, .Exceeds_Scope;
        out.scope = .{d.types, d.depth, d.delegable, min(d.expiry, out.scope.expiry)};
        out.seqs[i] = d.seq;
        out.flags |= label_flags(label);
        cur = d.child;
        out.root = cur;
        out.chain[i + 1] = cur;
        out.chain_count = i + 2;
        p := pin_of(ctx, anchor, join_labels(labels, i + 1));
        if p && memcmp(p.root.data, cur.data, 32) != 0 return out, .Repointed;
    }
    if out.scope.types & want_types != want_types return out, .Wrong_Type;
    if ctx.cache && labels.count {
        issuers: [..][32]u8;
        issuers.allocator = temp;
        for 0..out.chain_count - 2 array_add(*issuers, out.chain[it]);
        relay.resolver_put(ctx.cache, key, hex32(out.root), issuers, now_ms, out.scope.expiry);
    }
    return out, .Ok;
}

hex_val :: (c: u8) -> int {
    if c >= #char "0" && c <= #char "9" return c - #char "0";
    if c >= #char "a" && c <= #char "f" return c - #char "a" + 10;
    return 0;
}

Found_Name :: struct {
    path: string;   // In temp.
    root: [32]u8;
}

// explore finds the names under anchor that use any of the candidate labels, breadth first, and so what the
// user could call a given identity. Cycles, and a graph where several parents reach one child, are fine: an
// identity is expanded once, and the nodes, bytes and time caps bound the rest. A grant that doesn't narrow the
// one above it is skipped, not followed.
explore :: (ctx: *Context, anchor: [32]u8, candidates: []string, now_ms: s64) -> []Found_Name, Result {
    found: [..]Found_Name;
    found.allocator = temp;
    Entry :: struct { root: [32]u8; path: string; scope: Scope; levels: int; }
    queue: [..]Entry;
    queue.allocator = temp;
    seen: [..][32]u8;
    seen.allocator = temp;
    labels: [..]string;
    labels.allocator = temp;
    for candidates { l, e := normalize_label(it); if e == .None array_add(*labels, l); }
    array_add(*queue, .{anchor, "", anchor_scope(), 0});
    array_add(*seen, anchor);
    b := Budget.{start = clock_of(ctx)};
    head := 0;
    while head < queue.count {
        e := queue[head];
        head += 1;
        if e.levels >= MAX_DEPTH continue;
        for label: labels {
            d, r := fetch_link(ctx, *b, e.root, label, now_ms);
            if r == .Over_Budget return found, r;
            if r != .Ok || !narrows(e.scope, d) continue;
            path := ifx e.path.count then tprint("%/%", e.path, label) else label;
            array_add(*found, .{path, d.child});
            already := false;
            for seen if memcmp(it.data, d.child.data, 32) == 0 already = true;
            if already continue;
            array_add(*seen, d.child);
            array_add(*queue, .{d.child, path, .{d.types, d.depth, d.delegable, min(d.expiry, e.scope.expiry)}, e.levels + 1});
        }
    }
    return found, .Ok;
}

// name_for is the first name explore finds for root under anchor, "" if none.
name_for :: (ctx: *Context, anchor: [32]u8, root: [32]u8, candidates: []string, now_ms: s64) -> string {
    found, _ := explore(ctx, anchor, candidates, now_ms);
    for found if memcmp(it.root.data, root.data, 32) == 0 return it.path;
    return "";
}

// ---- The DHT carries grants under the issuer's root and a tag naming the label. ----

TAG_PREFIX :: "nm1/";

// tag_of is "nm1/" and 24 hex digits of the label's hash, so one record is one grant and the label isn't a
// filename on a node.
tag_of :: (label: string) -> string {
    h := crypto.blake3(.{label.count, label.data});
    digits := "0123456789abcdef";
    out := NewArray(TAG_PREFIX.count + 24, u8, false,, temp);
    memcpy(out.data, TAG_PREFIX.data, TAG_PREFIX.count);
    for 0..11 { out[TAG_PREFIX.count + 2 * it] = digits[h[it] >> 4]; out[TAG_PREFIX.count + 2 * it + 1] = digits[h[it] & 15]; }
    return string.{out.count, out.data};
}

name_verify :: (r: *dht.Record, now_ms: s64) -> s64 {
    c, res := check_proof(r.value, r.root, 0, now_ms);
    if res != .Ok || r.seq != c.d.seq || r.tag != tag_of(c.d.label) return 0;
    return min(c.d.expiry, c.log_expiry);
}

// register_tag lets this process's DHT nodes store and serve grants. Call it once before they run.
register_tag :: () {
    dht.register_verifier(tprint("%*", TAG_PREFIX), name_verify, dht.MAX_VALUE);
}

// publish stores a grant and its issuer's log (authority.update(log, 0)) on the nodes nearest the record. A log
// that makes the pair outgrow dht.MAX_VALUE can't be published yet.
publish :: (n: *dht.Node, delegation: []u8, update: []u8) -> int {
    d, _, _, r := parse_delegation(delegation);
    if r != .Ok return 0;
    value := pack_proof(delegation, update);
    if value.count > dht.MAX_VALUE return 0;
    rec := dht.Record.{d.issuer, tag_of(d.label), d.seq, d.expiry, value};
    return dht.publish_record(n, *rec);
}

dht_fetch :: (user: *void, issuer: [32]u8, label: string) -> []u8 {
    res := dht.find_record(cast(*dht.Node) user, issuer, tag_of(label), 3);
    return ifx res.found then res.record.value else .[];
}

dht_source :: (n: *dht.Node) -> Source { return .{n, dht_fetch}; }
