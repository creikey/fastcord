/// An opt-in public server listing on the DHT (TODO.md Federation 7, FEDERATED.md 27). A server that wants to be found
/// signs a listing (name, description, topic tags, a public invite) with its root's key and files it under its own key,
/// then adds a small proof-of-work pointer to it in a few shared buckets, one set of pointers per (topic, bucket).
/// Nothing here trusts a node or a pointer: a pointer only says "ask this root", and the listing it leads to must verify
/// end to end, from the root's authority log to the signature, and name the topic that led there.
#import "Basic";
#import "String";
crypto :: #import "crypto";
dht :: #import "dht";
suite2 :: #import "suite2";
authority :: #import "authority";

INDEX_TAG :: "lsi";    // The set of pointers in a bucket, under the bucket's key (dht.register_set).
RECORD_TAG :: "lsr";   // A server's signed listing, under its own root.
LISTING_CONTEXT :: "fastcord 2026-12-17 server listing v1";
INDEX_CONTEXT :: "fastcord 2026-12-17 server listing pointer v1";
BUCKET_CONTEXT :: "fastcord 2026-12-17 server listing bucket v1";

BUCKETS :: 4;                 // Sets per topic. A server's bucket is a hash of its root and the topic, so each set holds a share.
MAX_POINTERS :: 128;          // Per set. The heaviest proofs stay when it is full.
POINTER_BYTES :: 48;          // root (32), seq (u64, Unix seconds of the announce), nonce (u64).
DIFFICULTY :: 18;             // Leading zero bits of a pointer's proof, about a quarter of a million hashes: a moment for one server, a cost per fake.
POINTER_TTL_S :: 3 * 24 * 3600;
LISTING_TTL_S :: 3 * 24 * 3600;
REANNOUNCE_S :: 12 * 3600;    // A server announces again this often, so a pointer is never over for long.
SKEW_S :: 3600;
MAX_TAGS :: 4;
MAX_TAG :: 32;
MAX_NAME :: 64;
MAX_DESCRIPTION :: 300;
MAX_INVITE :: 200;
MAX_UPDATE :: 48 * 1024;      // The root's log, which proves its key: the whole value must fit a DHT record.
MAX_CANDIDATES :: 32;         // Servers a fetch looks at, heaviest pointers first.

// ---- The pointers. ----

// bucket_root is the key a bucket of a topic is filed under: the record's root of its set.
bucket_root :: (tag: string, bucket: int) -> [32]u8 {
    buf: [..]u8;
    buf.allocator = temp;
    array_add(*buf, xx bucket);
    array_add(*buf, ..cast([]u8) tag);
    return crypto.blake3_derive(BUCKET_CONTEXT, buf);
}

// bucket_of is the bucket a server of root files its pointer in, for a topic.
bucket_of :: (root: [32]u8, tag: string) -> int {
    buf: [..]u8;
    buf.allocator = temp;
    array_add(*buf, ..root);
    array_add(*buf, ..cast([]u8) tag);
    h := crypto.blake3(buf);
    return cast(int) h[0] % BUCKETS;
}

pointer_proof :: (bucket: [32]u8, entry: []u8) -> [32]u8 {
    buf: [..]u8;
    buf.allocator = temp;
    array_add(*buf, ..bucket);
    array_add(*buf, ..entry);
    return crypto.blake3_derive(INDEX_CONTEXT, buf);
}

// pointer_check is what a node (and a reader) can tell of a pointer alone: it carries enough work for this bucket and isn't
// from the future. It returns when the pointer ends (0: invalid) and its weight, the bits of work.
pointer_check :: (entry: []u8, bucket: [32]u8, now_ms: s64) -> expiry: s64, weight: int {
    if entry.count != POINTER_BYTES return 0, 0;
    seq := dht.entry_seq(entry);
    if seq > cast(u64) (now_ms / 1000 + SKEW_S) || seq > 1 << 40 return 0, 0;
    zeros := dht.leading_zeros(pointer_proof(bucket, entry));
    if zeros < DIFFICULTY return 0, 0;
    return (cast(s64) seq + POINTER_TTL_S) * 1000, zeros;
}

// make_pointer finds the nonce that makes root's pointer for bucket valid at announce time seq (Unix seconds).
make_pointer :: (bucket: [32]u8, root: [32]u8, seq: u64) -> [POINTER_BYTES]u8 {
    e: [POINTER_BYTES]u8;
    memcpy(e.data, root.data, 32);
    memcpy(e.data + 32, *seq, 8);
    nonce: u64;
    while true {
        memcpy(e.data + 40, *nonce, 8);
        if dht.leading_zeros(pointer_proof(bucket, e)) >= DIFFICULTY break;
        nonce += 1;
    }
    return e;
}

// register_tags lets this process's DHT nodes store and serve listings and their pointers. Call it once before they run.
register_tags :: () {
    dht.register_set(INDEX_TAG, POINTER_BYTES, MAX_POINTERS, pointer_check);
    dht.register_verifier(RECORD_TAG, record_verify, dht.MAX_VALUE);
}

// ---- The listing. ----

Spec :: struct {
    name: string;
    description: string;
    invite: string;       // A public invite to the server (an unlimited fc:// link), or "".
    tags: []string;       // Topics, 1 to MAX_TAGS, each a short lower-case word.
    members: u32;
    seq: u64;             // Unix seconds of this version; a new one has a higher seq.
}

Listing :: struct {
    root: [32]u8;
    using spec: Spec;
    expiry: s64;          // Unix ms.
    log_expiry: s64;
}

Result :: enum u8 { Ok; Malformed; Bad_Log; Log_Expired; Bad_Signature; Expired; Not_Yet; }

tag_text_ok :: (t: string) -> bool {
    if t.count < 1 || t.count > MAX_TAG return false;
    for 0..t.count - 1 if t[it] < #char "a" || t[it] > #char "z" {
        if t[it] < #char "0" || t[it] > #char "9" { if t[it] != #char "-" return false; }
    }
    return true;
}

// text_ok: valid UTF-8 shapes aside, no control bytes, so a listing can't smuggle a line break or an escape into a row.
text_ok :: (t: string, max: int) -> bool {
    if t.count > max return false;
    for 0..t.count - 1 if t[it] < 0x20 || t[it] == 0x7F return false;
    return true;
}

spec_ok :: (s: Spec) -> bool {
    if !s.name.count || !text_ok(s.name, MAX_NAME) || !text_ok(s.description, MAX_DESCRIPTION) || !text_ok(s.invite, MAX_INVITE) return false;
    if s.tags.count < 1 || s.tags.count > MAX_TAGS || s.seq < 1 return false;
    for t, i: s.tags {
        if !tag_text_ok(t) return false;
        for 0..i - 1 if s.tags[it] == t return false;
    }
    return true;
}

put_u16 :: (out: *[..]u8, v: int) { array_add(out, xx (v & 0xFF)); array_add(out, xx ((v >> 8) & 0xFF)); }
put_u32 :: (out: *[..]u8, v: int) { for 0..3 array_add(out, xx ((v >> (8 * it)) & 0xFF)); }
put_u64 :: (out: *[..]u8, v: u64) { for 0..7 array_add(out, xx ((v >> (8 * it)) & 0xFF)); }
put_str :: (out: *[..]u8, s: string, wide: bool) { if wide put_u16(out, s.count); else array_add(out, xx s.count); array_add(out, ..cast([]u8) s); }

// listing_body is the signed part: version, root, seq, end (Unix seconds), members, then name (u8 length), description and
// invite (u16 lengths), the tag count and the tags (u8 lengths).
listing_body :: (root: [32]u8, s: Spec) -> []u8 {
    out: [..]u8;
    out.allocator = temp;
    array_add(*out, 1);
    array_add(*out, ..root);
    put_u64(*out, s.seq);
    put_u64(*out, s.seq + LISTING_TTL_S);
    put_u32(*out, cast(int) s.members);
    put_str(*out, s.name, false);
    put_str(*out, s.description, true);
    put_str(*out, s.invite, true);
    array_add(*out, xx s.tags.count);
    for s.tags put_str(*out, it, false);
    return out;
}

Reader :: struct { b: []u8; at: int; bad: bool; }

take :: (r: *Reader, n: int) -> []u8 {
    if r.bad || n < 0 || r.at + n > r.b.count { r.bad = true; return .[]; }
    v := array_view(r.b, r.at, n);
    r.at += n;
    return v;
}
get_int :: (r: *Reader, n: int) -> u64 {
    v := take(r, n);
    out: u64;
    for v out |= (cast(u64) it) << (8 * it_index);
    return out;
}
get_str :: (r: *Reader, wide: bool) -> string {
    n := cast(int) get_int(r, ifx wide then 2 else 1);
    v := take(r, n);
    return string.{v.count, v.data};
}

// parse_body reads what listing_body wrote, strictly: every field in range, nothing left over. Strings point into body.
parse_body :: (body: []u8) -> Listing, bool {
    l: Listing;
    r := Reader.{b = body};
    if get_int(*r, 1) != 1 return l, false;
    root := take(*r, 32);
    if r.bad return l, false;
    memcpy(l.root.data, root.data, 32);
    l.seq = get_int(*r, 8);
    end := get_int(*r, 8);
    l.members = cast(u32) get_int(*r, 4);
    l.name = get_str(*r, false);
    l.description = get_str(*r, true);
    l.invite = get_str(*r, true);
    n := cast(int) get_int(*r, 1);
    if r.bad || n < 1 || n > MAX_TAGS return l, false;
    tags: [..]string;
    tags.allocator = temp;
    for 0..n - 1 array_add(*tags, get_str(*r, false));
    l.tags = tags;
    if r.bad || r.at != body.count || end != l.seq + LISTING_TTL_S || !spec_ok(l.spec) return l, false;
    l.expiry = cast(s64) end * 1000;
    return l, true;
}

// make signs a listing for the server whose root keys are k2 (root = k2.root) and packs it with update (authority.update(log, 0)
// of the root's log, which proves the key). Empty when the spec is malformed or the whole won't fit a DHT record. The signature
// takes a moment (BLINCS).
make :: (k2: *suite2.Keys2, update: []u8, s: Spec) -> []u8 {
    if !spec_ok(s) || update.count < 1 || update.count > MAX_UPDATE return .[];
    body := listing_body(k2.root, s);
    msg := signed_message(body);
    sig, ok := crypto.blincs_sign(k2.signing, k2.signing_pub, msg, k2.cache);
    if !ok return .[];
    out: [..]u8;
    out.allocator = temp;
    put_u32(*out, body.count);
    array_add(*out, ..body);
    array_add(*out, ..sig);
    array_add(*out, ..update);
    if out.count > dht.MAX_VALUE return .[];
    return out;
}

signed_message :: (body: []u8) -> []u8 {
    out: [..]u8;
    out.allocator = temp;
    array_add(*out, ..cast([]u8) LISTING_CONTEXT);
    array_add(*out, ..body);
    return out;
}

// check_value is what anyone who is handed a listing (a node, a server asked to look, a pointer's target) does with it: follow
// the root's log from nothing, check the signature with the key it names, and the dates. root is the root the value must
// belong to. The listing's strings point into value.
check_value :: (value: []u8, root: [32]u8, now_ms: s64) -> Listing, Result {
    none: Listing;
    r := Reader.{b = value};
    n := cast(int) get_int(*r, 4);
    if r.bad || n < 1 || n > 4096 return none, .Malformed;
    body := take(*r, n);
    sig := take(*r, authority.BLINCS_SIG);
    if r.bad || value.count - r.at < 1 || value.count - r.at > MAX_UPDATE return none, .Malformed;
    update := array_view(value, r.at, value.count - r.at);
    l, ok := parse_body(body);
    if !ok || memcmp(l.root.data, root.data, 32) != 0 return none, .Malformed;
    f := authority.follow(root);
    ar := authority.accept(*f, update, now_ms);
    if ar == .Expired return none, .Log_Expired;
    if ar != .Ok return none, .Bad_Log;
    if !f.current.state.has2 || !crypto.blincs_verify(f.current.state.key2[0], signed_message(body), sig) return none, .Bad_Signature;
    if cast(s64) l.seq * 1000 > now_ms + SKEW_S * 1000 return none, .Not_Yet;
    if l.expiry <= now_ms return none, .Expired;
    l.log_expiry = f.current.checkpoint.expiry;
    if l.log_expiry <= now_ms return none, .Log_Expired;
    return l, .Ok;
}

record_verify :: (r: *dht.Record, now_ms: s64) -> s64 {
    l, res := check_value(r.value, r.root, now_ms);
    if res != .Ok || r.seq != l.seq return 0;
    return min(l.expiry, l.log_expiry);
}

// ---- Announcing and finding. ----

// announce files the signed listing (value, from make) under the server's root and a pointer to it in each topic's bucket, on the
// nodes nearest each key. It returns how many stores the nodes accepted in all. Mining a pointer takes a moment per topic.
announce :: (n: *dht.Node, root: [32]u8, value: []u8, s: Spec) -> int {
    p := prepare(n, root, value, s);
    acks := file_prepared(n, p);
    free_prepared(*p);
    return acks;
}

// A Prepared is an announcement ready to file: its records, every pointer's proof of work already mined. Its memory is the heap's,
// so it can pass from the thread that made it to the one that files it.
Prepared :: struct { records: [..]dht.Record; }

// prepare does announce's work apart from the network: checking the value and mining a pointer per topic, which takes a moment
// each. It only reads the node's clock, so any thread may run it; the records are none if the value or the spec is bad.
prepare :: (n: *dht.Node, root: [32]u8, value: []u8, s: Spec) -> Prepared {
    p: Prepared;
    now := dht.now_ms(n);
    l, res := check_value(value, root, now);
    if res != .Ok || !spec_ok(s) return p;
    array_add(*p.records, .{root, RECORD_TAG, l.seq, min(l.expiry, l.log_expiry), array_copy(value)});
    for s.tags {
        b := bucket_of(root, it);
        br := bucket_root(it, b);
        e := make_pointer(br, root, s.seq);
        expiry, _ := pointer_check(e, br, now);
        pointer: []u8 = e;
        array_add(*p.records, .{br, INDEX_TAG, s.seq, expiry, array_copy(pointer)});
    }
    return p;
}

// file_prepared stores a prepared announcement on the nodes nearest each key, and returns how many stores they accepted in all. It is
// network traffic on the node, so the node's own thread does it.
file_prepared :: (n: *dht.Node, p: Prepared) -> int {
    acks := 0;
    for * p.records acks += dht.publish_record(n, it);
    return acks;
}

free_prepared :: (p: *Prepared) {
    for p.records array_free(it.value);
    array_free(p.records);
    p.* = .{};
}

Found :: struct {
    listing: Listing;
    value: []u8;      // The signed value, for a client that checks it again.
    weight: int;      // The bits of work behind its pointer.
}

// fetch looks a topic up: every bucket's set, then the listings of the servers the heaviest pointers name. Each listing is
// checked here and must name the topic and have been filed in the bucket it is in. Results, in temp, with the servers whose roots
// are in joined first (the ones you are already in), then by work, then by size.
fetch :: (n: *dht.Node, tag: string, joined: [][32]u8) -> []Found {
    now := dht.now_ms(n);
    Cand :: struct { root: [32]u8; weight: int; }
    cands: [..]Cand;
    cands.allocator = temp;
    for b: 0..BUCKETS - 1 {
        br := bucket_root(tag, b);
        res := dht.find_set(n, br, INDEX_TAG, 3);
        if !res.found || res.record.value.count % POINTER_BYTES != 0 continue;
        for 0..res.record.value.count / POINTER_BYTES - 1 {
            e := array_view(res.record.value, it * POINTER_BYTES, POINTER_BYTES);
            expiry, weight := pointer_check(e, br, now);
            if expiry <= now continue;
            c: Cand;
            memcpy(c.root.data, e.data, 32);
            if bucket_of(c.root, tag) != b continue;
            c.weight = weight;
            array_add(*cands, c);
        }
    }
    for i: 1..cands.count - 1 {
        x := cands[i];
        j := i;
        while j > 0 && cands[j - 1].weight < x.weight { cands[j] = cands[j - 1]; j -= 1; }
        cands[j] = x;
    }
    out: [..]Found;
    out.allocator = temp;
    for cands {
        if it_index >= MAX_CANDIDATES break;
        value := record_value(n, it.root);
        if !value.count continue;
        l, r := check_value(value, it.root, now);
        if r != .Ok || !has_tag(l, tag) continue;
        array_add(*out, .{l, value, it.weight});
    }
    rank(out, joined);
    return out;
}

// record_value is the signed listing of root as this node holds it or one lookup finds it, in temp.
record_value :: (n: *dht.Node, root: [32]u8) -> []u8 {
    local, have := dht.local_record(n, root, RECORD_TAG);
    res := dht.find_record(n, root, RECORD_TAG, 1);
    if res.found && (!have || res.record.seq > local.seq) return res.record.value;
    return ifx have then local.value else .[];
}

has_tag :: (l: Listing, tag: string) -> bool {
    for l.tags if it == tag return true;
    return false;
}

is_joined :: (root: [32]u8, joined: [][32]u8) -> bool {
    for joined if memcmp(it.data, root.data, 32) == 0 return true;
    return false;
}

// rank orders found: the servers you are in first, then by the work behind the pointer, then by members.
rank :: (found: []Found, joined: [][32]u8) {
    for i: 1..found.count - 1 {
        x := found[i];
        xj := is_joined(x.listing.root, joined);
        j := i;
        while j > 0 {
            p := found[j - 1];
            pj := is_joined(p.listing.root, joined);
            before := ifx xj != pj then xj else ifx x.weight != p.weight then x.weight > p.weight else x.listing.members > p.listing.members;
            if !before break;
            found[j] = p;
            j -= 1;
        }
        found[j] = x;
    }
}
