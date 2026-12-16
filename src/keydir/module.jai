/// A key directory on the DHT (TODO.md Federation 8): a user's suite 2 prekey bundle, filed under their root so anyone
/// can start an encrypted session with them while they're offline. The bundle is src/e2e's (make_bundle2): the owner
/// signs it with the key their certificate vouches for, and that signature covers its seq and expiry, so a node can
/// check a stored copy alone and a stale one can't pass as newer.
#import "Basic";
crypto :: #import "crypto";
dht :: #import "dht";
e2e :: #import "e2e";

// The tag a bundle is filed under; the record's key is dht.record_key(root, TAG).
TAG :: "kb1";

bundle_verify :: (r: *dht.Record, now_ms: s64) -> s64 {
    b, ok := e2e.parse_bundle2(r.value, now_ms);
    if !ok || r.seq != b.seq || memcmp(b.root.data, r.root.data, 32) != 0 return 0;
    return b.expiry;
}

// register_tag lets this process's DHT nodes store and serve bundles. Call it once before they run.
register_tag :: () {
    dht.register_verifier(TAG, bundle_verify, dht.MAX_VALUE);
}

// publish stores a bundle (e2e.Request op Directory's packet) on the nodes nearest its key and returns how many took it:
// 0 for one that doesn't verify, or one older than what the nodes hold. Publish at each login, and again within the
// DHT's own TTL (dht.MAX_TTL_MS).
publish :: (n: *dht.Node, bundle: []u8) -> int {
    if bundle.count < 1 || bundle.count > dht.MAX_VALUE return 0;
    b, ok := e2e.parse_bundle2(bundle, dht.now_ms(n));
    if !ok return 0;
    rec := dht.Record.{b.root, TAG, b.seq, b.expiry, bundle};
    return dht.publish_record(n, *rec);
}

Result :: enum u8 {
    Ok;
    Not_Found;    // No node has a bundle for that root.
    Invalid;      // The best copy found doesn't verify.
    Rolled_Back;  // The best copy is older than the floor: a node serves a stale bundle, or the owner's clock went back.
}

// check is what a client does with a bundle it was handed by anyone, a node or a host it asked: the bundle must verify
// end to end, be the root's own, and not be older than floor (the highest seq already seen for this root, 0: none).
// The returned Bundle2 points into bytes.
check :: (bytes: []u8, root: [32]u8, floor: u64, now_ms: s64) -> e2e.Bundle2, Result {
    b, ok := e2e.parse_bundle2(bytes, now_ms);
    if !ok || memcmp(b.root.data, root.data, 32) != 0 return .{}, .Invalid;
    if b.seq < floor return .{}, .Rolled_Back;
    return b, .Ok;
}

// fetch looks the root's bundle up along three disjoint paths and checks it again here, since a node's word is not
// proof. floor is the highest seq already seen for this root (0: none), so a copy older than what we saw before is
// refused. The bundle's bytes are in temp; the returned Bundle2 points into them.
fetch :: (n: *dht.Node, root: [32]u8, floor: u64) -> e2e.Bundle2, []u8, Result {
    res := dht.find_record(n, root, TAG, 3);
    if !res.found return .{}, .[], .Not_Found;
    b, r := check(res.record.value, root, floor, dht.now_ms(n));
    if r == .Ok && b.seq != res.record.seq r = .Invalid;
    if r != .Ok return .{}, .[], r;
    return b, res.record.value, .Ok;
}
