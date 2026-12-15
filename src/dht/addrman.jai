// The address manager (FEDERATED.md 10-11), after Bitcoin's: addresses a node has heard of but never reached
// live in the "fresh" table, addresses that answered live in "tried". Each address lands in a bucket chosen by a
// salted hash of its network group (and, in fresh, of the peer that told us), so a flood from one network
// operator can only ever touch a few buckets. A tried slot taken by another peer isn't overwritten: the newcomer
// waits in `pending` until maintain has pinged the occupant and found it gone (test before evict). Everything
// here assumes the node's mutex is held, except test_pending and the exporters, which take it themselves.
//
// There is no ASN source in the tree (it would need a bundled prefix-to-ASN table), so the group is the IPv4 /16
// or the IPv6 /32. An attacker with address space in many groups beats that; per-group caps only price the
// attack, as the proof of work on node IDs does, and neither stops a Sybil on its own.

ADDR_TRIED_BUCKETS :: 16;
ADDR_FRESH_BUCKETS :: 64;
ADDR_SLOTS :: 8;
ADDR_MAX_FAILS :: 3;
ADDR_PENDING :: 8;
ANCHORS :: 2;

Addr_Entry :: struct {
    used: bool;
    c: Contact;
    seen: s64;    // Unix ms of the last answer; 0 for an address never reached.
    fails: int;
}

Addr_Pending :: struct { slot: int; c: Contact; seen: s64; }

Addrman :: struct {
    salt: [32]u8;
    tried: [ADDR_TRIED_BUCKETS * ADDR_SLOTS]Addr_Entry;
    fresh: [ADDR_FRESH_BUCKETS * ADDR_SLOTS]Addr_Entry;
    pending: [ADDR_PENDING]Addr_Pending;
    pending_count: int;
    anchors: [ANCHORS]Contact;   // Loaded from a saved state; export_state replaces them with the freshest tried peers.
    anchor_count: int;
}

rand_u32 :: () -> u32 {
    v: u32;
    crypto.random_bytes(.{4, cast(*u8) *v});
    return v;
}

// group_of names the network an address belongs to: the IPv4 /16 or the IPv6 /32.
group_of :: (a: Addr) -> u64 {
    g := cast(u64) a.family;
    for 0..(ifx a.family == 6 then 3 else 1) g = g * 256 + a.ip[it];
    return g;
}

addr_hash :: (am: *Addrman, a: u64, b: u64, c: u64) -> u32 {
    buf: [56]u8;
    memcpy(buf.data, am.salt.data, 32);
    memcpy(buf.data + 32, *a, 8);
    memcpy(buf.data + 40, *b, 8);
    memcpy(buf.data + 48, *c, 8);
    h := crypto.blake3(buf);
    v: u32;
    memcpy(*v, h.data, 4);
    return v;
}

root_word :: (root: [32]u8) -> u64 { v: u64; memcpy(*v, root.data, 8); return v; }

tried_slot :: (am: *Addrman, c: Contact) -> int {
    bucket := addr_hash(am, group_of(c.addr), root_word(c.root) & 1, 1) % ADDR_TRIED_BUCKETS;
    return cast(int) bucket * ADDR_SLOTS + cast(int) (addr_hash(am, bucket, root_word(c.root), 2) % ADDR_SLOTS);
}

fresh_slot :: (am: *Addrman, c: Contact, source: Addr) -> int {
    spread := addr_hash(am, group_of(c.addr), 0, 3) % 8;
    bucket := addr_hash(am, group_of(source), spread, 4) % ADDR_FRESH_BUCKETS;
    return cast(int) bucket * ADDR_SLOTS + cast(int) (addr_hash(am, bucket, root_word(c.root), 5) % ADDR_SLOTS);
}

// addr_learn records an address heard from source and not yet reached. A taken slot is only overwritten by a
// newcomer when its occupant has failed or by chance (one in four), so a flood can't push out what we know.
addr_learn :: (n: *Node, c: Contact, source: Addr) {
    am := *n.addrman;
    if !valid_contact(n, c) return;
    t := *am.tried[tried_slot(am, c)];
    if t.used && same32(t.c.root, c.root) return;
    f := *am.fresh[fresh_slot(am, c, source)];
    if f.used && same32(f.c.root, c.root) return;
    if f.used && f.fails == 0 && rand_u32() % 4 != 0 return;
    f.* = .{true, c, 0, 0};
}

// addr_good records that c answered: it moves from fresh to tried, or waits in pending behind a tried occupant.
addr_good :: (n: *Node, c: Contact, now: s64) {
    am := *n.addrman;
    for *e: am.fresh if e.used && same32(e.c.root, c.root) e.used = false;
    slot := tried_slot(am, c);
    t := *am.tried[slot];
    if !t.used || same32(t.c.root, c.root) { t.* = .{true, c, now, 0}; return; }
    for 0..am.pending_count - 1 if same32(am.pending[it].c.root, c.root) { am.pending[it].seen = now; return; }
    if am.pending_count < ADDR_PENDING { am.pending[am.pending_count] = .{slot, c, now}; am.pending_count += 1; }
}

addr_bad :: (n: *Node, c: Contact) {
    am := *n.addrman;
    for *e: am.tried if e.used && same32(e.c.root, c.root) { e.fails += 1; if e.fails >= ADDR_MAX_FAILS e.used = false; }
    for *e: am.fresh if e.used && same32(e.c.root, c.root) { e.fails += 1; if e.fails >= ADDR_MAX_FAILS e.used = false; }
}

addr_count :: (n: *Node) -> int, int {
    locks.guard(*n.mu);
    a, b := 0, 0;
    for n.addrman.tried if it.used a += 1;
    for n.addrman.fresh if it.used b += 1;
    return a, b;
}

// addr_select picks a random known address, from tried half the time, or from whichever table has any.
addr_select :: (n: *Node) -> Contact, bool {
    locks.guard(*n.mu);
    am := *n.addrman;
    use_tried := rand_u32() % 2 == 0;
    for 0..1 {
        base := ifx use_tried then am.tried.data else am.fresh.data;
        count := ifx use_tried then am.tried.count else am.fresh.count;
        start := cast(int) (rand_u32() % cast(u32) count);
        for 0..count - 1 {
            e := base + (start + it) % count;
            if e.used return e.c, true;
        }
        use_tried = !use_tried;
    }
    return .{}, false;
}

// test_pending pings the occupant of each tried slot a newcomer is waiting for. An occupant that answers stays
// (rpc has already refreshed it); one that doesn't gives the slot up.
test_pending :: (n: *Node) {
    list: [..]Addr_Pending;
    list.allocator = temp;
    {
        locks.guard(*n.mu);
        am := *n.addrman;
        for 0..am.pending_count - 1 array_add(*list, am.pending[it]);
        am.pending_count = 0;
    }
    for list {
        old: Contact;
        used: bool;
        {
            locks.guard(*n.mu);
            e := n.addrman.tried[it.slot];
            old, used = e.c, e.used;
        }
        if used {
            _, ok := ping(n, old);
            if ok continue;
        }
        locks.guard(*n.mu);
        n.addrman.tried[it.slot] = .{true, it.c, it.seen, 0};
    }
}

// ---- Saved state: lines "A|T|F root_hex nonce ip:port" (anchor, tried, fresh). A line without a letter is the
// older export_peers format and counts as fresh. ----

contact_line :: (b: *String_Builder, tag: string, c: Contact) {
    if c.addr.family != 4 return;
    print_to_builder(b, "% ", tag);
    for 0..31 print_to_builder(b, "%", formatInt(c.root[it], base = 16, minimum_digits = 2));
    print_to_builder(b, " % %.%.%.%:%\n", c.nonce, c.addr.ip[0], c.addr.ip[1], c.addr.ip[2], c.addr.ip[3], c.addr.port);
}

// export_state writes the address manager for the owner's state file. The anchors are the peers that answered
// most recently: a restarted node tries them before anything else, so an attacker who floods its fresh table
// while it is down still meets its last honest neighbours first.
export_state :: (n: *Node) -> string {
    b: String_Builder;
    locks.guard(*n.mu);
    am := *n.addrman;
    anchors: [ANCHORS]Addr_Entry;
    for e: am.tried if e.used {
        at := ANCHORS;
        while at > 0 && e.seen > anchors[at - 1].seen at -= 1;
        if at >= ANCHORS continue;
        j := ANCHORS - 1;
        while j > at { anchors[j] = anchors[j - 1]; j -= 1; }
        anchors[at] = e;
    }
    count := 0;
    for anchors if it.used { contact_line(*b, "A", it.c); count += 1; }
    for 0..am.anchor_count - 1 if count < ANCHORS { contact_line(*b, "A", am.anchors[it]); count += 1; }
    for am.tried if it.used contact_line(*b, "T", it.c);
    for am.fresh if it.used contact_line(*b, "F", it.c);
    return builder_to_string(*b,, temp);
}

// import_state loads what export_state wrote and returns the seeds to bootstrap from, anchors first. Nothing in
// it is believed: tried entries go in as fresh until they answer a ping.
import_state :: (n: *Node, text: string) -> []Contact {
    out: [..]Contact;
    out.allocator = temp;
    anchors: [..]Contact;
    anchors.allocator = temp;
    lines := split(text, "\n",, temp);
    for lines {
        if out.count + anchors.count >= 512 break;
        line := trim(it);
        kind := #char "F";
        if line.count > 2 && line[1] == #char " " && (line[0] == #char "A" || line[0] == #char "T" || line[0] == #char "F") {
            kind = line[0];
            line = slice(line, 2, line.count - 2);
        }
        c, ok := parse_seed(line);
        if !ok continue;
        if kind == #char "A" array_add(*anchors, c); else array_add(*out, c);
        locks.guard(*n.mu);
        addr_learn(n, c, c.addr);
    }
    {
        locks.guard(*n.mu);
        n.addrman.anchor_count = min(anchors.count, ANCHORS);
        for 0..n.addrman.anchor_count - 1 n.addrman.anchors[it] = anchors[it];
    }
    all: [..]Contact;
    all.allocator = temp;
    array_add(*all, ..anchors);
    array_add(*all, ..out);
    return all;
}
