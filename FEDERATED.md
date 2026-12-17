# Architecture Brief: A Self-Certifying, Federated, Post-Quantum Network

**Status:** Conceptual architecture, October 28, 2026  
**Purpose:** Preserve the design discussion and provide an engineering agent with the context necessary to develop, critique, formalize, and eventually implement the system.

## 1. Fundamental Vision

Build a new decentralized networking, naming, identity, and trust architecture that eliminates dependence on conventional X.509 certificate authorities and centralized DNS governance.

The system should provide:

1. **Self-certifying addresses** that cryptographically identify their destination.
2. **Post-quantum authentication** using hash-based signatures (BLINCS-128) and an ephemeral three-way hybrid key exchange (X25519, ML-KEM-1024, HQC-256), as section 16 specifies.
3. **Hierarchical but rootless naming**, where identities can have arbitrarily many ancestors and descendants.
4. **Downward-only trust propagation**, with no implicit trust of ancestors.
5. **Locally controlled trust anchors**, including anchors distributed with the client and anchors acquired through invites.
6. **Full cryptographic auditability** of changes to namespaces and identities.
7. **Merkle Mountain Range histories** committed to by authorized signing keys.
8. **Federated infrastructure** with decentralized discovery using a DHT.
9. **Push-based cache invalidation**, supplemented by TTL-based expiration.
10. **Sybil and eclipse resistance** using diversified routing, peer management, and economic rate-limiting.
11. **Independent bootstrap and recovery mechanisms** that avoid circular infrastructure dependencies.
12. **Identity recovery and key rotation** without unnecessarily breaking long-lived identities.

The design should be permissionless, federated, user-sovereign, and implementable without a global blockchain.

The project originated in the design of a fully self-hosted Discord replacement, but the naming and networking architecture is potentially general-purpose.

### Guiding philosophy

Separate five concepts that conventional systems frequently conflate:

- **Identity:** Which cryptographic principal is this?
- **Authority:** What is that principal authorized to control?
- **Naming:** How do users refer to that principal?
- **Location:** Where can that principal currently be contacted?
- **Discovery:** How can clients find the relevant records?

Each concept should be independently auditable and replaceable.

The networking infrastructure must not become an implicit source of naming or authentication authority.

---

## 2. Fundamental Address Format

The desired address format is conceptually:

`IP:port:protocol_magic:merkle_root_of_PQ_public_keys`

The components are:

| Component | Purpose |
|---|---|
| IP | Current network location |
| Port | Transport endpoint |
| Protocol magic | Identifies the intended protocol/network |
| Merkle root | Cryptographic commitment to the destination's post-quantum identity keys |

The address must be self-certifying.

When connecting, the remote endpoint must prove that it controls keys authorized under the committed identity.

The client must not require a certificate authority to establish authenticity.

### Why a Merkle root instead of a raw public key?

A Merkle commitment can support:

- Multiple authorized public keys.
- Different signing and recovery roles.
- Threshold authorization policies.
- Membership proofs for individual keys.
- A compact identifier committing to a larger key manifest.

The precise manifest representation remains to be designed.

### Critical design issue: identity stability

If the address contains the Merkle root of the *current* public keys, rotating those keys necessarily changes the root.

Therefore, a recommended refinement is:

**Make the address commit to a stable genesis identity manifest, not the mutable set of current operational keys.**

The genesis manifest can specify authorized recovery policies and mechanisms for updating the active key set.

The identity commitment remains stable while operational keys change.

A possible conceptual model:

- Stable identity: Merkle root of genesis identity manifest.
- Current authorization: Versioned, signed key-policy records.
- Current location: Versioned, signed endpoint records.
- Historical state: Append-only MMR.
- Current state: Authenticated state commitment.

If the genesis commitment itself must change, that is an **identity migration**, not an ordinary operational-key rotation.

A compromised genesis recovery authority cannot be repaired through cryptography alone without introducing some independently established recovery authority.

### Transport requirements

The transport handshake should authenticate the committed identity and bind:

- Protocol magic.
- Protocol version.
- Identity commitment.
- Negotiated cryptographic algorithms.
- Ephemeral key-exchange transcript.
- Intended endpoint role.

This prevents cross-protocol confusion and identity misbinding.

The textual address needs an unambiguous encoding, particularly for IPv6.

The system should also eventually support multiple endpoints per identity, including IPv4, IPv6, and alternative transports.

**Important:** This address authenticates the endpoint but cannot authenticate the provenance of the address itself. If an attacker substitutes an entirely different address in an invite, the substituted endpoint may still authenticate successfully.

---

## 3. The Trust Model

The system uses locally selected trust anchors rather than a globally mandatory trust root.

### 3.1 Trust On First Use

When a client encounters a server outside its existing trusted namespaces, it can establish a new local trust anchor.

For example:

1. A user receives a server invitation.
2. The invitation includes an IP, port, protocol magic, and identity commitment.
3. The client connects.
4. The server cryptographically proves possession of an authorized identity key.
5. The client pins the identity commitment.
6. Subsequent connections must authenticate against the pinned identity or its authorized key transitions.

Strictly speaking, when an invitation already contains the identity commitment, this is **key pinning**, not ordinary TOFU.

The first-use security assumption shifts to the integrity of the invitation.

If the first contact supplies the key rather than an authenticated invitation, it is conventional TOFU.

### 3.2 Make TOFU indistinguishable from ordinary usage

The desired user experience is that encountering an unfamiliar server works naturally.

There should not be a need to understand certificate authorities, TLS, or complex trust-management procedures.

A client application can ship with a default collection of trust anchors.

These behave similarly to a conventional operating-system or browser root store, except:

- The application controls its own trust configuration.
- The user can inspect every anchor.
- The user can add and remove anchors.
- Anchors need not have universal authority.
- Trust is scoped to individual namespaces or identities.
- New independently trusted identities can be introduced through invites.
- Trust decisions can be exported, imported, and audited.

A bundled anchor is technically software-distributor trust, rather than cryptographic TOFU. The interface can nevertheless unify both mechanisms in one local trust store.

**The objective is not to eliminate all initial trust assumptions. It is to make them explicit, scoped, inspectable, and user-controlled.**

### 3.3 Downward-only trust propagation

This is a central design rule.

If a user trusts identity `A`, and `A` signs a valid delegation to `B`, the client may accept `B` as authorized within the delegated namespace.

If `B` delegates to `C`, trust can propagate to `C`.

Conceptually:

`A → B → C → D → ...`

Trust propagates downward through valid delegations, subject to their constraints.

It does **not** propagate upward.

If the user independently trusts `C`, this does not imply trust in `B` or `A`.

The distinction matters because ancestors may possess authority to rename or redirect descendants within their namespaces.

A user who directly pins `C` must not silently surrender that pinned identity to an untrusted ancestor.

### 3.4 Authorization is not universal trust

Accepting a signed delegation means accepting the delegated claim within its authorized scope.

It does not mean:

- Trusting the delegate's software.
- Trusting the delegate with private data.
- Trusting all claims made by the delegate.
- Granting permissions outside the delegated namespace.
- Allowing the delegate to override independently pinned identities.

Trust must be interpreted as scoped cryptographic authority, not general interpersonal trust.

---

## 4. Rootless, Infinitely Extensible Naming

The namespace is hierarchical but does not require a universally privileged root.

An identity can exist before having a parent.

A parent can adopt an existing identity by issuing a signed delegation.

An identity can acquire new parents after it has already accumulated descendants.

The namespace can therefore grow both downward and upward.

### 4.1 Child creation

Suppose identity `B` exists independently.

Identity `A` can publish a signed delegation:

`A / community → B`

A client trusting `A` can resolve `community` to `B`.

`B` retains its independent cryptographic identity.

### 4.2 Adding a parent later

Suppose:

`B / chat → C`

Later, `A` adopts `B`.

Now clients trusting `A` can resolve:

`A / community / chat → C`

Neither `B` nor `C` must change identity.

Their histories remain intact.

### 4.3 Multiple parents

The same identity can be delegated to by multiple parents.

For example:

`A / forum → C`

`B / community → C`

Both paths can identify the same cryptographic principal.

This supports:

- Aliases.
- Organizations.
- Federation.
- Cross-namespace references.
- Organizational restructuring.
- Discovery through different trust networks.

It also means the topology is fundamentally a **directed graph**, not necessarily a tree.

### 4.4 Cycles

The system need not prohibit cyclic delegation globally.

However, recursive resolution must detect cycles.

Resolvers should maintain visited identity/path states and enforce explicit limits on:

- Traversal depth.
- Number of visited nodes.
- Total proof size.
- Processing time.
- Concurrent lookups.

**Unlimited namespace extensibility does not imply unlimited work for a single resolution.**

### 4.5 Name uniqueness

There is no guarantee that human-readable names are globally unique.

Different parents may define identical labels.

Names are therefore relative to trust anchors.

A globally unambiguous reference includes the identity commitment or an equivalent cryptographically anchored namespace reference.

Human-friendly aliases can be maintained locally.

There is no requirement for a blockchain, auction, registrar, or central allocation authority to decide who owns an arbitrary name globally.

### 4.6 Name normalization

The implementation needs deterministic name encoding and normalization rules.

Unicode confusables, visually similar names, case normalization, and ambiguous path encodings require explicit treatment.

Cryptographic correctness does not prevent deceptive human-readable names.

---

## 5. Scoped Delegation and Capabilities

A useful extension is to make delegations more expressive than simple parent-child assignments.

A parent could authorize a child to manage:

- One particular name.
- An entire namespace subtree.
- A restricted class of records.
- Additional child delegations.
- A limited validity period.
- Specific service protocols.

A delegation record could conceptually contain:

| Field | Meaning |
|---|---|
| Parent identity | Authority issuing the delegation |
| Child label | Name assigned within parent namespace |
| Child identity | Cryptographic identity being delegated to |
| Permissions | Authorized record types and operations |
| Subdelegation policy | Whether and how authority may be delegated further |
| Validity | Effective and expiration conditions |
| Sequence/version | Ordering within the parent's history |
| Signature | Authorization by the parent |

Delegations must be signed by the actual authority granting them.

A child cannot grant itself a trusted parent.

An outsider can claim to be somebody's parent, but this has no effect on that parent's namespace without the parent's authorized signature.

### Capability rules

Every grant of authority in the system, whether a delegation, device certificate, invite, session, file link or storage ticket, follows the same rules:

- **Attenuation only.** A grant passed on never carries more scope or a later expiry than the grant it came from. Verifiers check the whole chain, not just the last link.
- **Bound to a key.** Where the holder has a key, the grant names it and each use proves possession, so a copied grant alone opens nothing. Bare bearer secrets are the exception, used only where no key exists yet.
- **Expiry instead of revocation.** There are no revoke records (section 26.4), so anything that must be killable is short-lived and renewed by its issuer. A lost device or a leaked link dies at expiry.
- **Least authority.** Hold a grant only while something needs it. For example, a client drops an invite code once it has joined.
- **Domain separation.** Each grant type has its own domain tag, so a naming delegation can never be read as an application permission, a device certificate or a storage ticket (Invariant 14).

### Directly pinned identities

A locally pinned identity is authoritative for its own identity.

Its parent might be authorized to change a *name mapping*, but should not thereby gain the ability to rewrite the child's cryptographic identity history.

This separation is essential for safe reparenting and recovery.

---

## 6. Merkle Mountain Range Histories

A central architectural choice is to maintain auditable histories using **Merkle Mountain Ranges (MMRs)**.

The intention is that namespace modifications should not merely overwrite old records.

Instead, updates are appended to an authenticated history.

### 6.1 What gets logged?

Potential entries include:

- Creation of identities.
- Delegation creation.
- Delegation modification.
- Delegation revocation.
- Endpoint additions and removals.
- Operational-key rotation.
- Recovery-policy changes.
- Identity migration.
- Service metadata changes.
- Other authority-bearing record modifications.

Every entry should have an unambiguous canonical representation.

### 6.2 Signed checkpoints

Each namespace authority periodically or immediately publishes a signed checkpoint committing to its history.

Conceptual checkpoint:

| Field | Meaning |
|---|---|
| Identity | Namespace authority |
| Sequence | Monotonic checkpoint version |
| MMR size | Number of committed history entries |
| MMR root | Commitment to historical entries |
| Current-state root | Commitment to present namespace state |
| Previous checkpoint | Link to an earlier checkpoint |
| Validity metadata | Expiration and timing information |
| Signatures | Authorization under the identity's current signing policy |

The MMR supports efficient inclusion proofs and consistency proofs between append-only checkpoints.

A client can establish that a new checkpoint extends an earlier history.

### 6.3 Merkle root versus Merkle Mountain Range

The system uses Merkle commitments for different purposes.

**Identity Merkle commitment:**
Identifies the genesis key manifest and its associated identity.

**Historical MMR:**
Commits to append-only changes over time.

**Authenticated current-state map:**
Commits to currently valid records.

These structures should not be conflated.

### 6.4 Authenticated current state

An MMR efficiently proves that an event occurred in an append-only history.

It is less suitable for proving that a particular name currently resolves to one value, or that no such name exists.

Therefore, pair the MMR with an authenticated dictionary, such as a sparse Merkle tree or another suitable authenticated map.

A checkpoint commits to both:

1. The complete historical state transition log.
2. The current materialized state.

The current-state root must be derived deterministically from the history, with enough authenticated information for clients or auditors to verify that relationship.

A current-state proof alone does not prove that the map was correctly derived.

---

## 7. Transparency, Witnessing, and Equivocation

A self-signed append-only log does **not** automatically guarantee one universal, tamper-proof history.

This is an essential limitation.

An authority with access to the signing keys can publish two incompatible histories to different observers.

Both can have valid signatures.

This is called **equivocation**.

### 7.1 Witnesses

Use independent witnesses to observe signed checkpoints.

Witnesses retain checkpoint history and can issue attestations stating which checkpoints they observed.

Clients may select witness policies based on:

- Independent network operators.
- Geographic and ASN diversity.
- Explicitly trusted witness keys.
- Minimum witness quorum.
- Independent gossip paths.

This should be decentralized and configurable.

No mandatory global witness authority is needed.

### 7.2 Checkpoint gossip

Clients, federation servers, and DHT nodes can exchange signed checkpoints.

If two incompatible checkpoints are observed for the same identity and historical position, the client obtains cryptographic evidence of equivocation.

The system should preserve and propagate that evidence.

### 7.3 Limits of transparency

Witnessing improves detection, but not everything can be guaranteed.

A newly connected client may still encounter a split view if it cannot reach independent witnesses.

Signatures do not prove truthful timestamps.

An MMR commitment does not guarantee that the underlying historical data remains available.

An authority might withhold updates before they become widely witnessed.

Therefore, the design needs explicit assumptions concerning:

- Freshness.
- Availability.
- Witness independence.
- Historical retention.
- Recovery from conflicting histories.

**Target property:** Undetected rewriting and equivocation should become increasingly difficult as independent clients and witnesses observe the history.

It cannot be made categorically impossible in a fully asynchronous, permissionless network without additional assumptions.

---

## 8. DHT-Based Discovery

Use a Distributed Hash Table for decentralized discovery and distribution.

Kademlia is the leading candidate for the routing architecture.

The DHT should help clients locate:

- Peer endpoints.
- Signed mutable namespace heads.
- Signed endpoint records.
- Current MMR checkpoints.
- Immutable history fragments.
- Historical checkpoint proofs.
- Replicas and federation servers.
- Users' prekey bundles, signed by their roots, so a session can start while its owner is offline (TODO.md Federation 8).

### 8.1 Fundamental separation

**The DHT is responsible for finding data, not deciding whether it is authoritative.**

A DHT node can return malicious, outdated, incomplete, or contradictory data.

Clients must independently verify:

- Cryptographic signatures.
- Identity commitments.
- Delegation paths.
- Policy constraints.
- Checkpoint consistency.
- Freshness requirements.

DHT responses should be treated as untrusted transport data.

### 8.2 Mutable records

An identity can publish a signed mutable record describing its latest known checkpoint.

Conceptually:

`identity_commitment → signed_latest_checkpoint`

The checkpoint can reference immutable records by content hash.

The mapping should include a monotonically increasing version or sequence number.

This limits ordinary replay and rollback when a client has already observed a newer version.

However, a brand-new client cannot infer the globally latest version from signatures alone.

Witnesses, independent retrieval, and freshness limits help address this.

### 8.3 Immutable history

Historical entries or chunks can be content-addressed.

DHT nodes can distribute these chunks independently of the authority that created them.

This makes history replication inexpensive to verify.

Broadly replicate compact checkpoints.

Replicate full histories according to explicit storage policies.

Do not require every DHT node to retain every historical byte forever.

---

## 9. DHT Nodes Use the Same Networking Layer

The DHT should dogfood the same self-certifying transport used by applications.

DHT node addresses use:

`IP:port:protocol_magic:identity_commitment`

Connections authenticate the peer's committed identity.

There is no separate certificate hierarchy for infrastructure nodes.

The DHT runs over QUIC, on the vendored ngtcp2 (`src/dht`, ALPN `fc-dht/1`), not on a hand-written UDP protocol. QUIC is stock and already fuzzed. It brings congestion control, loss recovery and anti-amplification limits that a Kademlia node would otherwise reimplement badly. It is also friendly to NAT, since one UDP port carries every peer. A node's TLS certificate is its own self-signed one, and nothing trusts it. The first time a node meets a peer it fetches the peer's authority log and accepts the connection only if the log verifies under the peer's root and its current state names the certificate's hash. That ties the connection to the root without a CA.

### 9.1 Avoid circular dependencies

A DHT node must not require a successful DHT lookup before establishing its first peer connection.

Bootstrapping should use independently obtained peer addresses.

Potential sources:

- Peer addresses bundled with the application.
- Previously successful peers cached on disk.
- Manually supplied addresses.
- Peer addresses obtained from invitations.
- Addresses exchanged over already-established connections.
- Independently distributed recovery/bootstrap manifests.

Once connected, the node can discover additional peers through the DHT.

### 9.2 Facebook-style failure concern

The design was motivated partly by infrastructure failures in which one distributed system becomes dependent on another unavailable system.

The important invariant is:

**Failure of the naming system must not make the naming system's own transport impossible to bootstrap.**

Persist peer endpoints and authenticated identities locally.

Keep bootstrap mechanisms independent of recursive name resolution.

### 9.3 Underlying network dependence

Avoiding DNS circularity does not eliminate dependence on IP routing.

BGP failures, ISP outages, NAT restrictions, or physical network partitions remain possible.

Multiple independent bootstrap sources, dual-stack support, and network diversity improve resilience.

The DHT cannot repair a disconnected underlying internet.

---

## 10. Sybil and Eclipse Resistance

The system must assume that attackers can cheaply generate arbitrarily many cryptographic identities.

Public-key identities are not naturally scarce.

This creates two separate problems:

1. **Routing capture:** Attacker identities surround or isolate an honest node.
2. **Resource exhaustion:** Attacker identities publish enough records to overwhelm distributed storage.

These require different defenses.

### 10.1 Kademlia routing

Use a Kademlia-style DHT with cryptographically derived node identifiers.

Node identifiers should be bound to the corresponding authenticated peer identities.

Routing tables organize peers according to XOR distance.

The design should examine identity grinding attacks, where attackers search for keys producing favorable locations in the identifier space.

### 10.2 ASN diversity

Use Autonomous System Number diversity in routing tables.

Limit the concentration of peers controlled by the same ASN.

Apply diversity rules to individual routing buckets as well as aggregate connections.

Also consider:

- IPv4 prefix diversity.
- IPv6 prefix diversity.
- Independent network providers.
- Connection age.
- Peer reachability.
- Historical reliability.

ASN diversity is a heuristic, not a cryptographic guarantee.

### 10.3 Proof-of-work for DHT participation

Require a modest, verifiable computational cost for admission as a DHT routing/storage node.

A candidate node identity may need a proof tied to:

- Its public key.
- Network identity.
- Protocol version.
- An epoch or challenge.
- A nonce.

This increases the cost of producing many routing identities.

It should not require ordinary chat users or domain owners to mine merely to possess identities.

Proof-of-work does not eliminate Sybil attacks, but makes large-scale identity grinding more expensive.

The admission mechanism must not unintentionally privilege specialized hardware or enable easy proof reuse.

### 10.4 Bitcoin-inspired peer management

Adopt ideas from Bitcoin's peer-management architecture.

**Separate verified and unverified peers.**

Newly advertised addresses should not automatically displace established connections.

**Persist known-good peers.**

The application should survive restarts with a cache of authenticated, previously reachable endpoints.

**Anchor outbound connections.**

Maintain a limited set of stable, independently selected peers across restarts.

**Test before eviction.**

Avoid accepting a flood of attacker-controlled peers at the expense of healthy existing connections.

**Use randomized, locally unpredictable peer selection.**

Prevent attackers from easily predicting every peer-selection decision.

### 10.5 Independent retrieval

Use multiple independent lookup paths for important records.

Query peers from different routing regions and network operators.

Compare signed checkpoints.

A single malicious DHT neighborhood should not determine the client's complete view of an identity.

### 10.6 Routing versus storage security

ASN diversity, connection anchoring, and identity proof-of-work primarily protect routing and peer selection.

They do not necessarily prevent an attacker from creating millions of perfectly valid signed child records.

Storage defenses are also required.

---

## 11. DHT Storage Economics and Resource Limits

The naming architecture permits unlimited logical creation of children.

That does not imply an obligation for every DHT node to store unlimited data.

Attackers can generate arbitrary identities, delegations, and MMR histories.

Signatures demonstrate authorization, not entitlement to network resources.

### Recommended defenses

**Bounded record sizes:** Apply explicit limits to individual records, proofs, and checkpoint representations.

**Expiration:** Require records to have finite advertised storage lifetimes.

**Quotas:** Enforce storage and bandwidth budgets.

**Admission costs:** Consider proof-of-work, resource pricing, or other bounded-cost mechanisms for expensive publication.

**Chunking:** Store large historical data as independently retrievable immutable chunks.

**Checkpoint prioritization:** Prefer distributing small, recent, authenticated summaries over unlimited archival copies.

**Garbage collection:** Evict expired or low-priority data according to documented policies.

**Rate limiting:** Restrict publication and update rates, including repeated invalidation events.

**Replication diversity:** Replicate valuable data across independently selected peers rather than simply concentrating it near one routing neighborhood.

### Important limitation

Per-public-key quotas alone are ineffective because attackers can create new keys.

Parent-based quotas alone are also insufficient if attackers can generate new parents.

The protocol needs a resource-allocation policy that accounts for the fundamental absence of scarce identities.

One proposal is **storage tickets**. A node grants signed quota tickets ("may store N bytes until T") to identities with a delegation chain from an anchor the node trusts. Holders can split a ticket among their children, attenuating it under the capability rules in section 5. Publishers without a ticket pay proof of work. This prices anonymous publication instead of forbidding it.

It may be impossible to simultaneously guarantee unrestricted anonymous publication, free unlimited storage, and robust protection against resource exhaustion.

The design must make this tradeoff explicit.

---

## 12. TTL + Purge: Decentralized Cache Invalidation

The desired caching model is not merely conventional TTL expiration.

It should combine:

**TTL + authenticated push-based purge notifications.**

TTL bounds how long stale data may be reused.

Purge notifications attempt to invalidate stale data immediately when changes occur.

### 12.1 The subscriber-list problem

If an authority changes a record, how does it know which caches currently hold that record?

A global subscriber list would create centralization, scalability, and privacy problems.

Therefore, do not require one global subscriber registry.

### 12.2 Distributed subscription trees

Use distributed notification relays.

Each relay tracks only its immediate subscribers.

Conceptually:

`Authority → Relay → Relay → Cache → Client`

The authority does not need to know every downstream client.

Caches do not need to register directly with the original publisher.

Subscriptions are renewable and expire automatically when abandoned.

### 12.3 Discovery of notification relays

Use the DHT to find notification relays associated with an identity or record.

A cache retrieving a record can also discover suitable relays and subscribe to future updates.

Prefer network-diverse relays and redundant subscriptions for important names.

Popular namespaces can distribute notification traffic across multiple relay trees or shards.

### 12.4 Authenticated notifications

A notification should carry, or refer to:

- The affected identity or namespace.
- The new signed checkpoint.
- The checkpoint sequence number.
- Evidence needed to verify the transition.
- The affected record or dependency scope.

Relays do not need to be trusted.

Clients verify the authority signatures and history consistency independently.

A relay cannot forge an authorized update.

It can, however, delay, suppress, replay, or refuse to forward notifications.

### 12.5 Dependency invalidation

A cached descendant depends on its entire delegation path.

Suppose:

`A → B → C`

A client cached a resolution for `C`.

If `A` changes the delegation to `B`, the cached resolution might no longer be valid under `A`.

Therefore, caching needs dependency tracking.

A cache entry should record the relevant delegation authorities and versions.

Changes affecting any required dependency invalidate or trigger revalidation of the derived result.

A reverse-dependency index can make this efficient.

Subtree or namespace-prefix invalidation may help avoid tracking every descendant separately.

### 12.6 Missed notifications

A client might be offline.

A relay might crash.

An adversary might suppress updates.

Therefore, the system also needs:

- TTL-based expiration.
- Subscription leases.
- Sequence-number tracking.
- Reconnection synchronization.
- Checkpoint comparison.
- Periodic refresh where necessary.

On reconnect, a client provides the last observed checkpoint and requests any missed changes.

MMR consistency proofs help verify continuation.

### 12.7 Limits of immediate revocation

Instantaneous global purge cannot be guaranteed under network partitions or malicious relay censorship.

The achievable guarantee is closer to:

**Best-effort immediate invalidation, with cryptographically authenticated updates and bounded offline staleness under stated network and clock assumptions.**

Security-sensitive records may require fresh verification rather than relying on a cached TTL alone.

### 12.8 Subscription privacy

Subscription metadata can reveal which namespaces users follow.

Possible mitigations include:

- Relay indirection.
- Aggregated subscriptions.
- Prefix-level subscriptions.
- Proxying.
- Optional privacy-preserving retrieval mechanisms.

This is a separate threat model from cryptographic authenticity.

---

## 13. Key Rotation, Revocation, and Recovery

The system should support changes to endpoint addresses and cryptographic keys without unnecessary loss of identity continuity.

These operations must be distinguished.

### 13.1 Endpoint rotation

An authority changes its IP address or port.

It publishes a new signed endpoint record.

The signed checkpoint advances.

The DHT distributes the new record.

Notification relays send invalidation events.

Clients reconnect using the new endpoint and verify the same stable identity.

This is the simplest case.

### 13.2 Operational-key rotation

An authority changes active signing or communication keys.

The genesis identity commitment remains stable.

A previously authorized key policy or recovery policy authorizes the transition.

Clients verify the transition and update their active-key records.

### 13.3 Compromised operational key

An attacker may use an exfiltrated operational key to publish apparently authorized records.

Recovery requires an independently protected authority with sufficient power to revoke that key.

This could use:

- Offline recovery keys.
- Multiple independent recovery keys.
- Threshold authorization.
- Recovery policies committed to by the genesis identity.

Recovery must not depend exclusively on a key that the attacker already possesses.

### 13.4 Parent-directed child replacement

A parent may update its own delegation from one child identity to another.

That changes the meaning of the name within the parent's namespace.

It does not automatically change an independently pinned child identity.

This distinction prevents untrusted ancestors from hijacking directly trusted identities.

### 13.5 Recovery-policy changes

Changing recovery policies is particularly sensitive.

A routine operational key should not automatically be able to replace the higher-privilege recovery authority.

Consider separate authorization requirements for changing recovery policy.

### 13.6 Irrecoverable compromise

If every authority capable of authorizing recovery is compromised, the system cannot cryptographically distinguish the rightful owner from the attacker.

Recovery then requires a new identity and an out-of-band reestablishment of trust.

Do not silently promise recovery that the cryptographic design cannot guarantee.

### 13.7 Starting policy: rotate records only

The first version has no revoke records, only rotate records, and only the recovery key may sign one. See section 26.

---

## 14. Proof-Carrying Invitations and Resolution

An especially useful extension is to make invitations carry enough cryptographic information to authenticate a destination before relying on the DHT.

An invitation could include:

- Destination address.
- Stable identity commitment.
- Optional human-readable namespace path.
- Signed delegation chain.
- Relevant key-policy records.
- Latest known signed checkpoint.
- MMR consistency information.
- Optional witness attestations.
- Expiration or freshness metadata.

This could support immediate onboarding with minimal lookup dependency.

### Client behavior

When opening an invitation:

1. Parse and validate the canonical address.
2. Determine whether the identity is already trusted.
3. If the invitation includes a delegation path from a trusted anchor, verify it.
4. Otherwise, establish a new locally pinned identity according to the application's first-use policy.
5. Authenticate the destination's key possession.
6. Verify applicable policy constraints.
7. Connect.
8. Synchronize newer signed records and checkpoints when available.

The interface should reveal whether an identity is:

- Directly pinned.
- Derived from a trusted delegation.
- Newly encountered.
- Recovered or rotated under an existing identity policy.
- Associated with conflicting historical evidence.

These distinctions should remain inspectable without making ordinary navigation cumbersome.

A proof-carrying invitation improves independence from infrastructure but does not guarantee that the invitation contains the latest state.

---

## 15. Federation Architecture

The system should support independent self-hosted servers without giving any server universal authority.

Separate the following roles:

### Namespace authority

Controls authorized namespace state and signs updates.

### Service host

Runs an application service, such as chat.

### DHT peer

Participates in distributed lookup and record replication.

### Notification relay

Distributes updates and purge notifications.

### Witness

Observes and attests to signed histories.

### Archival replica

Retains historical data for audits and recovery.

One physical server may implement several roles.

Different organizations may operate them independently.

The security model should not require all roles to be colocated.

A namespace could move between service hosts while preserving its identity.

A service host could be discoverable through several independent namespace paths.

A malicious storage replica should not be able to alter valid signed records.

However, storage or network operators can still attack availability.

The architecture needs an explicit distinction between authoritative writers and non-authoritative replicas.

Multiple simultaneous authorized writers require a separately defined concurrency and conflict-resolution policy; an MMR alone does not provide this.

---

## 16. Post-Quantum Cryptographic Design

**Decided December 5, 2026 (suite v2).** Treat elliptic curves, RSA and finite-field discrete logs as already broken, and lattices as soon to be. No layer's secrecy may rest on one family of problems. Authenticity rests on one hash-based signature scheme, BLINCS-128.

| Purpose | Primitive | Standard |
|---|---|---|
| Every signature: identity, recovery, devices, prekeys, checkpoints, delegations, group messages, logins | BLINCS-128 | None yet: experimental, see 16.1 |
| Key exchange, every part ephemeral | X25519 + ML-KEM-1024 + HQC-5 (HQC-256). Not the Y-Wing draft (draft-morrison-ywing), whose third part is Classic McEliece with 1 MB public keys, too big for single-use prekeys | RFC 7748 (curve in SP 800-186); FIPS 203; NIST's 2025 HQC selection (FIPS 207 unpublished as of October 2026) |
| Combining the three secrets | HKDF-SHA-512 over all three secrets and the transcript hash | SP 800-56C rev 2 two-step KDF; composite KEM as in SP 800-227 |
| Transcript and KDF hashing | SHA-512 | FIPS 180-4 |
| Authenticated encryption | ChaCha20-Poly1305 (unchanged), each key used for one message | RFC 8439; not NIST-approved, but constant-time in plain software, and AES-256-GCM would add no security (kept December 15, 2026) |
| Merkle structures, identity roots | BLAKE3 (unchanged) | None: kept because the identity format is frozen and BLINCS itself rests on BLAKE3 |
| Pairwise messaging | Double Ratchet + SPQR, plus a periodic full re-handshake (16.4) | Signal's specifications |
| Group messaging | Sender keys, each chain signed with BLINCS-128 (16.5) | Signal's design |

Prefer NIST-standardised primitives, but NIST approval is not required: an IETF RFC or another published, widely reviewed specification is acceptable when it serves better, as for ChaCha20-Poly1305, BLAKE3, HQC (FIPS 207 still pending) and BLINCS-128. Use each primitive only in its specified mode and parameter set, through a vendored, constant-time implementation with known-answer tests (AGENTS.md's vendoring rules). No custom primitives, no tweaked parameters, no algorithm negotiation: the suite is fixed, and a packet naming any other suite is refused, so nothing can be downgraded.

### 16.1 BLINCS-128

BLINCS is a stateless hash-based signature scheme built on BLAKE3, by Servil Software Factory (https://servil-software-factory.github.io/blincs-paper/). BLINCS-128 is its normative profile, SLINCS-128[BLAKE3], with a 128-bit security target and at most 10^9 signatures per key. A 144-bit sibling was in the first drafts and is gone from the repository (status below).

| | BLINCS-128 | SLH-DSA-SHA2-128s (suite v1) |
|---|---|---|
| Public key | 48 B | 32 B |
| Signature | 6,656 B | 7,856 B |
| Sign | about 2 ms (authors), 125 to 480 ms (C reference, measured) | hundreds of ms |
| Verify | about 18 µs (authors), 0.4 to 0.7 ms (C reference, measured) | about 1 ms |

The authors' figures are their own, on one server CPU, from the first drafts; the measured ones are below. Measure on a phone before freezing anything.

Measured December 16, 2026 on the development laptop (x86-64, Windows, MSVC `/O2`), with the vendored C reference,
which is portable code with no SIMD. The machine was shared and capped at 70% CPU at below-normal priority, so
treat these as upper bounds; each is the range of two runs of `src/tests/suite2.jai`. Phones are still unmeasured.

| Operation | Size | Time |
|---|---|---|
| BLINCS key generation (builds the 524,288 B layer-2 tree) | 48 B key, 64 B seed | 2.6 to 6.2 s |
| BLINCS sign, tree cached | 6,656 B signature | 125 to 480 ms |
| BLINCS sign, tree rebuilt each time | | 3.3 to 7.6 s |
| BLINCS verify | | 0.41 to 0.70 ms |
| HQC-256 key generation | 7,237 B key, 32 B seed | 25 to 32 ms |
| HQC-256 encapsulate | 14,421 B ciphertext | 48 to 99 ms |
| HQC-256 decapsulate | | 113 to 161 ms |
| ML-KEM-1024 generate, encapsulate, decapsulate | 1,568 B key, 1,568 B ciphertext | 0.3 to 1.0 ms each |
| Whole exchange, start (X25519, ML-KEM-1024, HQC-256 encapsulations) | 16,021 B of shares | 47 to 182 ms |
| Whole exchange, finish (three decapsulations) | | 100 to 162 ms |
| Signed prekey set | 8,886 B body + 6,656 B signature = 15,542 B | sign 107 to 182 ms, verify 0.7 to 1.3 ms |

Signing and verifying are 20 to 200 times slower than the authors' figures (about 2 ms and 18 µs), so a signature
on every group message needs their optimised implementation (the Rust `signet`, or an AVX2 or NEON port of the C), not
this reference. A BLINCS key must keep its tree cached while it signs; rebuilding it per signature is not usable.

Why it replaces SLH-DSA: signing is cheap enough to sign every group message and every hosted message, which SLH-DSA's signing time ruled out, and it aims higher than SLH-DSA's 128-bit set with a smaller signature than its 192-bit set. Like SLH-DSA, it assumes nothing beyond its hash function.

**Status at this decision:** published December 4, 2026. The v2.0 specification that defines it (then as BLINCS-144) is in an unmerged pull request. The authors call it experimental and unstandardized, its proofs await independent review, and it has no third-party cryptanalysis yet. Its only implementations are the authors' own (a C11 reference and the Rust `signet`).

**Status on December 14, 2026:** the v2.0 pull request merged on December 5 and renumbered the suites: the 144-bit set is now algorithm 0x5C with 8,912 B signatures, while the project's homepage describes a 6,656 B variant. Its reviews so far are AI models', not independent cryptographers'. A December 5 commit (`54845365`) reports a practical forgery, about 2^43 compressions, after "reuse", most likely of signing randomness. Open issue #121 claims reduced-round attacks on its BLAKE3 core.

**Status on December 16, 2026 (what is vendored):** the December 14 description no longer matches the authors' repositories. Their December 10 to 14 rewrite (revision 2026-12-10-r2, `servil-software-factory/blincs-paper` commit `6402297f`) specifies one profile, BLINCS = SLINCS-128[BLAKE3]: 48 B public key, 6,656 B signature, 10^9 signatures per key, with a C11 reference and known answers. SLINCS-144 (8,348 B) and SLINCS-160 are "informative siblings" whose wire encodings are outside the specification, with no code, and there is no 0x5C or 8,912 B variant any more. The vendored scheme is therefore the 128-bit profile, and every size and time in this section that said BLINCS-144 now means it. If the authors ship a 144-bit sibling, it would be a new algorithm identifier.

The rewrite also answers the repeated-randomness requirement: signing is hedged. The per-signature salt comes from the secret key, 32 fresh random bytes and the message, and the specification says unforgeability holds if those bytes repeat. `src/tests/suite2.jai` checks that two messages signed with identical randomness both verify, with different salts.

**Decided December 15, 2026:** BLINCS alone, with no SLH-DSA composite. **Decided December 15, 2026 (later that day):** BLINCS-128, as BLINCS-144 has no upstream reference; swap by algorithm identifier if 144 returns.

Therefore:

- Pin one specification revision and its known-answer test hashes. Any later change to the scheme is a new algorithm identifier, never a silent update.
- Signing must stay safe if the random number generator repeats or fails: pin a revision whose signer derives its randomness from the key and message (deterministic or hedged), and test that before freezing.
- Vendor the C11 reference unmodified in `vendor/blincs/` with the usual README. Fuzz the verifier, since it parses untrusted signatures.
- Every signed record names its algorithm, so a replacement can be rotated in under the same roots (13.2).
- Keep SLH-DSA's verifier forever: suite v1 records and packets stay readable.

### 16.2 Identities

The stable identity is still a root: the BLAKE3 Merkle commitment to a genesis manifest (section 2).

- A suite v2 manifest holds a BLINCS-128 signing key, a BLINCS-128 recovery key and the policy leaf. It holds no exchange key: every exchange key is ephemeral and signed by BLINCS (16.3).
- Device keys are BLINCS-128 keys certified by the signing key (section 5), so a device signs without holding the identity's own key.
- An existing suite v1 identity (SLH-DSA-SHA2-128s signing and recovery keys and an X25519 exchange key, shipped since v0.6) keeps its root. Its SLH-DSA recovery key signs one Rotate record that moves signing and recovery to new BLINCS-128 keys, and each new key also signs it, proving possession. Peers show "keys rotated", not the root-changed warning. If the recovery key was exported off the device, the move waits until the user brings it back.
- After the move nothing new is signed with SLH-DSA, and the v1 X25519 key only opens sessions that already exist. No old key is deleted: they still verify what they signed (AGENTS.md).

**Rotation destroys nothing.** After any rotation (Settings > Keys, a suite 1 identity moving to suite 2, a new device key), everything the user could read before stays readable: stored plaintexts, sessions with their ratchet state and skipped keys, old exchange keys and the prekey privates a session still names are kept, never deleted or overwritten. Replaced key files are archived (`keys.archive`, `trash/`) and nothing purges them. A log only grows. To keep talking, the rotated identity starts a new handshake with each peer; the old session is read, not written to, and a conversation that waits for the peer's answer is shown as waiting. No screen offers a choice that destroys messages.

### 16.3 Session establishment

This replaces PQXDH. A **prekey set** is one ephemeral share of each kind: an X25519 public key, an ML-KEM-1024 encapsulation key and an HQC-256 public key. Its owner's BLINCS key (the identity's, or a certified device's) signs it over the suite identifier, the owner's root, the set's ID and its expiry.

Starting a session, from Alice to Bob:

1. Alice gets one of Bob's signed sets: from his Hello on Discord, a hosted server's bundle, or the key directory (Federation 8). She checks the signature, the expiry and every share (below).
2. She makes her own X25519 share, and encapsulates to Bob's ML-KEM-1024 and HQC-256 keys.
3. The transcript is the suite identifier, both roots and key IDs, the conversation binding (carrier, conversation and parties, as in packet version 4), Bob's whole set, and Alice's shares and ciphertexts.
4. Alice signs the transcript with BLINCS and derives `SK = HKDF-SHA-512(salt = zeros, IKM = ss_x25519 || ss_mlkem || ss_hqc, info = "fc e2e v2 session" || SHA-512(transcript))`.
5. Bob checks her signature before using `SK`, then deletes that set's private keys.

Share checks: an X25519 result must not be all zero; ML-KEM-1024 keys pass FIPS 203's input checks; HQC keys and ciphertexts have exactly the standard lengths.

Sets are single-use. A bundle also keeps one last-resort set for when the single-use ones run out; it rotates at least weekly, as Signal's signed prekey does.

What this gives:

- Secrecy holds while any one of the three exchanges holds. HQC is the only one resting on codes rather than lattices or curves.
- No finite-field Diffie-Hellman (FFDHE8192 was dropped on December 15, 2026): Shor's algorithm breaks it as it breaks X25519, and classically X25519 already covers it, so it added about 1 KB per share and slow exponentiations for no gain.
- Authenticity rests on BLINCS alone.
- The handshake is no longer deniable. PQXDH authenticated with Diffie-Hellman, which either side could have forged; a BLINCS signature proves to anyone that Alice started a session with Bob. Message contents stay deniable, being authenticated by keys both sides hold.

Costs: a signed set is 8,886 B of shares and header plus a 6,656 B signature, 15,542 B, about 16 KB with the key and its proof (suite v1's Hello is 9,298 B). Alice's reply is about 16 KB of shares and ciphertexts plus her signature, about 23 KB. Both travel as attachments on Discord. The exchange runs on the database thread, never the UI thread.

### 16.4 Ratcheting

- Chains use HMAC-SHA-512 and HKDF-SHA-512. Each message key encrypts one message with ChaCha20-Poly1305.
- Continuous key agreement: the Double Ratchet's X25519 step plus SPQR, Signal's Sparse Post-Quantum Ratchet (TODO E2E 6), with ML-KEM-1024.
- A full re-handshake every 7 days or 1,000 messages, whichever comes first: a fresh signed exchange as in 16.3, mixed into the root key. Without it, healing after a device compromise would rest on curves and lattices only.

As built (December 2026, `src/e2e/triple.jai`, packet version 6):

- **Who:** a new suite 2 session between two clients that both read version 6. A Hello advertises it in the top bit of its prekey set ID (random and signed, so a client from before it ignores the bit and its Hello stays valid). A client answers an advertising Hello with a version 6 Init and any other with the version 5 Init, so old peers keep working with a Double Ratchet session. Existing sessions are not upgraded.
- **Messages:** `session[16] header[40] pq ciphertext tag[16]`. The key is HKDF-SHA-512 of the Double Ratchet's message key and the SPQR chain's, both from HMAC-SHA-512 chains; the AD covers both headers. Skipped keys of both ratchets are kept for reordering.
- **SPQR:** one epoch is an ML-KEM-1024 exchange, the roles swap each epoch, and each epoch's secret is chained through a root with HKDF-SHA-512. The first epoch's secret comes from the handshake's spare 32 bytes, so the first message already has a PQ key. The 1,568 B key and 1,568 B ciphertext cross in 25 chunks of 64 B, one per message, round-robin.
- **Differences from the Braid spec:** no incremental ML-KEM (the vendored one has no split encapsulation), no erasure code (loss slows an epoch, and an attacker who drops chunks can stall one), and no separate MAC (every chunk is authenticated by the message it rides in).
- **Re-handshake:** at 7 days or 1,000 messages Load reports it due and the app posts a Hello. The answer is a version 6 Init that names the old session and its current SPQR epoch (signed with the Init, so it can't be changed), whose epoch secret is mixed into the new session's keys. Every old session stays in the database and still reads; the newest session sends.

### 16.5 Group messaging

Sender keys stay, after Signal's design. Each message is signed with LMS (decided 2026-12-16, replacing the interim per-message Ed25519): a hash-based signature, so group authenticity rests on hashes alone, like BLINCS.

- **Scheme:** LMS_SHA256_M32_H10 with LMOTS_SHA256_N32_W8 (RFC 8554; NIST SP 800-208). Signature 1,452 B, public key 56 B, 1,024 signatures per tree. Signing and verifying take about a millisecond.
- **Chain record:** when a sender starts a chain, BLINCS-128 signs, once: the conversation binding, the chain ID, the signature scheme byte, the LMS public key and the chain's expiry. It rides in the gift inside each pairwise session (`Sender_Key_Signed`), as the chain key does today.
- **Versioning:** the scheme byte names the per-message signature: 1 = Ed25519 (chains made before this change; verified forever, never made again), 2 = LMS as above. A receiver accepts only the scheme its chain record names; an unknown byte is refused. There is no negotiation. A later scheme is a new byte and a new chain, never a change to an existing one.
- **Rotate often:** a sender starts a new chain (new chain key, new tree) at whichever comes first: 1,024 signatures, 24 hours since the chain began (the signed expiry), any membership change, or any doubt about its state (below). The next tree is built in the background before it is needed (from 75% used or 20 hours old), since building one takes seconds.
- **The counter is on disk before the signature exists.** Reusing an LMS leaf lets anyone who sees both signatures forge, so a leaf index `q` is never used twice, even across crashes and power loss:
  - Each chain's private state (seed, identifier `I`, `reserved_end`) lives in its own file under `keys/lms/`, never in `fastcord.db`, and is never exported, synced or backed up by fastcord.
  - Leaves are reserved in blocks of 16. Before signing with `q`, if `q >= reserved_end`, fastcord writes `reserved_end = q + 16` atomically and durably (write a temporary file, flush it to disk, rename it over the old one with write-through, flush the folder) and signs only after that returns. Signing then advances `q` in memory.
  - On start, a chain resumes at its stored `reserved_end`, skipping at most 15 unused leaves. A state file that can't be read, or whose `reserved_end` would run past the tree, ends that chain; it is never reset.
  - Each state file names this installation's random ID (kept in `keys/`, never exported). A mismatch means the file was copied or restored, and the chain is ended unused.
  - The 24-hour expiry bounds what a restored disk image could reuse.
  - Receivers keep the highest `q` seen per chain. A second, different message under an index already seen is evidence of reuse: the chain is dropped, the conversation shows a warning, and the sender is asked for a new chain.
- **Implementation:** a vendored, reviewed LMS library with RFC 8554's test vectors, whose signing API persists the reserved state through a caller-supplied function before it returns a signature (for example Cisco's `hash-sigs`, which does exactly this). The state-file write is fastcord's own, tested by killing the writer at every step.

As built (December 2026):

- **Library:** Cisco `hash-sigs` at a pinned commit (`vendor/hash-sigs/README.md`), SHA-256 from BoringSSL, one HSS level. `vendor/hash-sigs/fc_lms.c` strips HSS's framing, so the wire forms are plain RFC 8554 LMS (the public key's type bytes and the signature's length are checked on verify). Its autoreserve is 15, so hash-sigs calls our update function with `q + 16` before it signs the first leaf at or past the reserved end, and a failed write fails the signature. The last leaf overwrites the stored key with `0xff` before it signs.
- **State file** (`keys/lms/<chain id hex>.lms`): `FCLMS\1\0\0`, installation ID (32 B), chain ID (16 B), key length and the private key (up to 64 B, whose first 8 bytes are the next leaf), the aux data that speeds up loading, and a SHA-256 of all of it. A file that is missing, altered, another installation's, another chain's or used up never opens (`Lms_Error`), and nothing resets it. Written as: temporary file, flush, close, rename with write-through, flush the folder (best effort on Windows; `F_FULLFSYNC` on macOS). `src/tests/lms.jai` fails each of those steps in turn, with and without a restart, and checks that no leaf is ever signed twice.
- **Open handles:** a chain's handle stays open between sends (eight at most, least recently used closed first), since opening resumes at `reserved_end` and so would burn up to 15 leaves per message. An evicted or restarted chain skips ahead, never back. A chain whose state fails to open, whose signature or position write fails, or whose DB row fails to commit after signing ends at once (state 2) and the next send starts a new one.
- **Wire:** `Sender_Key_Lms` (content 10): chain ID, `n`, chain key, scheme byte 2, LMS public key, expiry (u64 LE Unix seconds), then the BLINCS signature, 6,773 bytes. `Group_Lms` (kind 6): version, kind, chain ID, `n`, ciphertext, tag, LMS signature over a context and everything before it. Old `Sender_Key`, `Sender_Key_Signed` and `Group` packets are unchanged and still open. `Chain_Request` (content 11) asks a member for a new chain; the recipient ends its own chains older than 60 seconds, so a member can't make us build trees at will. The tables are new (`lms_chains`, `lms_seen`), so nothing existing changes shape.
- **Who gets an LMS chain:** a sender with suite 2 keys and an installation home, when every member it has a session with has a suite 2 one. A suite 1 member can verify neither BLINCS nor LMS, so a group with one keeps the Ed25519 chain until that member moves to suite 2.
- **Receivers:** a message is dropped when its signature fails or its chain's signed expiry (plus an hour) has passed by the carrier's timestamp. Each leaf seen is stored with a hash of its packet; a different packet under a seen leaf drops the chain (`Result.Chain_Reused`) and the app asks the sender for a new one.
- **Measured** (this laptop, Windows, optimised build): key generation 1.1 to 1.6 s, first signature 6 to 10 ms, later signatures 4.5 to 5.5 ms, verification 0.5 ms, opening a state file 15 ms. 199 signatures made 12 durable writes (72 steps). A group send of a short message through the whole e2e path, with an open and a new chain every 1,024 messages: 33 ms per send and open.

Hosted channel messages (Hosting 5) can use the same per-device LMS chains.

Established MLS constructions should still be studied before replacing sender keys with an MLS-like protocol.

### 16.6 Transport

TLS 1.3 stays as the outer layer for hosted servers and the DHT. It is stock, and nothing trusts it. Inside it, both sides run 16.3's exchange interactively under ALPN `fc/2`: the server signs with its root's key or a device key it certifies, and the client with its device key. The transcript also binds the TLS exporter, the ALPN and the server's root. Traffic keys come from that exchange, and records are ChaCha20-Poly1305 inside TLS.

This makes the TLS certificate's classical signature irrelevant, closing Hosting 5's live-impersonation gap. The client's handshake signature is the login. A session token is bound to that inner session, so a copied token opens nothing on another connection.

As built (December 2026, MVP; `serve` `module.jai`, `src/tests/serve_fc2.jai`):

- **ALPN:** the server prefers `fc/2`, then `fc/1`, then `http/1.1`. A client with suite 2 keys that joins by a root invite offers `fc/2, fc/1`; an old server picks `fc/1` from that list and the login is the v1 one of 16.9, with its warning. An old client offers `fc/1` only. `GET /api/v9/fc/suites` also says `proto` (this build's number, 2), `min_proto` (the oldest it serves), `server` (`fastcord/<version>`) and `fc2`; a login says its `proto` (none means 1). A client that sees a `min_proto` above its own, or a server that sees a client below its floor (426), says "Update fastcord to join it" in words.
- **Exchange** (two POSTs on the `fc/2` connection, used once each): `hs/1` answers a fresh set (16.3's X25519, ML-KEM-1024 and HQC-256 shares) signed with the BLINCS-128 key the server's root record names, good for 2 minutes. The client checks the signature against the key in the record it already follows, and that the set names the root it expects. `hs/2` carries the member's login fields, their shares, and a BLINCS signature over the transcript: this connection's TLS exporter (labelled `EXPORTER-fastcord-fc2`, context the server's root), `fc/2`, the server's root, the member's root and key, the signed set and the shares, each framed with a length. The session key is 16.3's combiner over that transcript. The server answers the token and an HMAC of `fc2 server finished` under a key derived from the session key, which the client checks: it proves the server held the set's private halves.
- **Token binding:** the server keeps `HKDF(SK, "fc2 token")` with the session (`sessions.bind`, schema 3). A token from this exchange opens nothing on a connection until that connection posts `HMAC(token key, "fc2 bind" || exporter("EXPORTER-fastcord-bind", server root))` to `/api/v9/fc/bind` with the token (three wrong tries end the connection), and it never works on `fc/1`. The member's client does this on every connection it opens (REST, gateway, and the chain and directory calls). A v1 token stays a bearer token.
- **First contact (2026-12-17):** a server with a root writes a `Floor` entry of 2 in its authority log ("speaks fc/2": it only rises, any key may raise it; at its first start with this build). A client with suite 2 keys that fetched the record through a root invite reads the floor from the record it verified and refuses to log in below it: a connection that ends in fc/1 or a v1 login is refused with a downgrade message, even if the client never logged in to that server before (`member_login`, tested in `src/tests/serve_fc2.jai`). A client with no suite 2 keys yet still logs in with the v1 method, since 16.9 has it log in first. Left open: a server whose record is from before the floor was written (an older build, or a stale record served on first contact that hasn't expired) shows none, so a man in the middle who can also serve such a record and hold that certificate's key can still choose v1; once the client holds a newer record the witness refuses the older one.
- **Not yet:** servers without a root have no key to sign with; the handshake isn't repeated on a long-lived connection.

### 16.7 Domain separation and serialization

All signed records, hashes, and transcript commitments need unambiguous domain separation.

Use canonical serialization.

Specify algorithm identifiers, record versions, and protocol identifiers.

Do not assume that substituting BLAKE3 or another primitive into an established protocol preserves its security analysis.

### 16.8 Hash security

BLAKE3 provides 256-bit hash outputs, but post-quantum security margins must be considered separately for collision and preimage resistance.

The system should explicitly document the required security levels for different commitments.

### 16.9 Compatibility

- Every earlier packet version stays readable: suite v1's PQXDH sessions, SLH-DSA-signed Hellos and Ed25519-signed group chains (AGENTS.md).
- A suite v2 client never starts a suite v1 session. An existing v1 session keeps working and moves to v2 at its first re-handshake (16.4).
- A peer still on a v1-only release gets no new encrypted session until they update, and the DM says so.
- Logging in to a hosted server (decided 2026-12-16):
  - Log in first. The move to suite 2 runs in the background at startup and a login never waits for it. Until it has finished the app logs in with the v1 method, which a server accepts for an identity whose log hasn't moved; later logins use BLINCS-128 through the moved log.
  - The server says what it takes: `GET /api/v9/fc/suites` answers `{"login": [1, 2]}`. A server that predates it answers anything else, and that means "v1 only". The client never guesses from a refusal.
  - An old server gets the v1 login (the old key stays valid there; a rotated identity sends its log cut before the move, `authority.update_v1`), and the app shows one quiet row under the server's name: "Lowered-security v1 server: ask its owner to update." It stays as long as the server stays on v1, with no toast or popup, and goes away once the server takes suite 2.
  - No downgrade by a server. Once a server has seen our moved log (a suite 2 login request was sent to it) the app remembers that per server in `settings.json` (`hosted_moved`) and never sends it a v1 login again. If such a server stops listing suite 2, the login is refused with a downgrade message, not retried with v1. A login to it needs the new keys, so it waits for the move.
  - A server that takes suite 2 and refuses the first-launch v1 login (it already holds our moved log from another device) gets one retry with the new keys once the move is done.
  - Tested in `src/tests/serve_dms.jai` (login before the move, fallback to an old-style server with and without the cut log, refusal after a suite 2 login).

### 16.10 Hosted servers with a root (Hosting 5, as built December 2026)

`src/serve/root.jai` and `signed.jai`.

- **The root:** a server file holds a suite 2 identity (`meta` `root_keys`, plus `root_cur` for keys after a rotation) and its authority log (`root_log`). The log names the TLS certificate hash (Certificate) and the host and port (Address). `GET /api/v9/fc/record` serves it. The server renews the checkpoint before it lapses.
- **Invites:** `fc://<root, 64 hex>/<code>?hint=<host:port>`. An invite from before (`fc://<cert hash>@...`) still joins and pins the hash. A root invite is short on purpose, since a record is over 7 KB and Discord caps a message at 2,000 characters; the earlier plan of carrying the record in the invite is dropped.
- **Joining:** the client dials the hint without a pin, fetches the record, and checks it against the root it was given. The record is self-verifying, so the unpinned fetch gains an attacker nothing but a refusal; the login connection is then pinned to the certificate hash the newest record names. A new certificate needs a new log entry, not a new invite. The TLS server name is the root, which the server accepts beside its ID.
- **Login:** the challenge binds the root (32 bytes) in place of the server ID when the request says `"bind": "root"`.
- **Rollback and forks:** the client keeps one `witness.Witness` per process, saved in `settings.json` (`hosted_records`, `hosted_forks`). An older record is refused. Two histories that both verify show "This server has two histories" and block login until a recovery-signed continuation arrives (7). Gossip between clients is not built; a client sees a fork only if it is shown both.
- **Rotating the root (decided 2026-12-17):** a server whose log names an owner rotates its keys only with the owner's identity signature, and clients check that signature themselves.
  - **The log:** two entry kinds, additive (every earlier log reads as it did; `src/authority`). `Owner` holds the owner's identity root. The first one is the recovery key's word alone (a member who owns the server is named at the server's first start with that owner, in a recovery-signed checkpoint); changing it or clearing it (a root of zeros) takes the current owner's approval. `Rotate2Owned` is `Rotate2` plus that approval, and once the log names an owner a plain `Rotate2` is refused by everyone who follows the log. A server with no owner in its log keeps recovery-only rotation.
  - **The approval:** the owner's signature over `owner_message`: the context, the server's root, the sequence of the checkpoint it lands in, the kind of entry and its body (for a rotation the leaf, algorithm and new key). It is bound to one checkpoint, so it isn't a standing permission. With it goes the owner's own authority log as proof of which key signs, so an owner who moved to suite 2, rotated or recovered their identity still signs; the entry holds at most 48,000 bytes of it (an entry's length is a u16), which a log of a few years fits. A proof log may not itself carry owner entries, so there is no nesting.
  - **Who checks:** `authority.apply` runs the check, so the server software, a follower, the witness and a listing all refuse a rotation without it. A thief with only the server file holds the recovery key but not the owner's identity key, so they can sign a checkpoint that clients refuse (tested with a hand-forged one in `src/tests/serve_root.jai` and `authority.jai`).
  - **The route:** `POST /api/v9/fc/root/rotate` begins (`{}`, `{"recovery": true}`, or `{"owner": true}` for an owner change) and returns the message; `{"sig", "proof"}` (base64) finishes. The server's own owner may call it, and so may the member the record names, which is how a former owner ratifies a transfer.
  - **Transfers:** an ownership transfer inside the server (`owner-transfer`, `-owner:<key>`) changes who the server's owner is but not the record. Until the record's owner approves a `{"owner": true}` change, the record's owner is the only one whose approval rotates the root.
  - **Remaining tradeoffs:** (1) An owner who lost every key to their identity, recovery key included, can never approve anything: the root can't rotate or change hands, and re-owning on the file (`set_owner_key`) changes the server's members but not what clients accept. The way out is a new root: a new server identity and new invites, members rejoin. There is no timed disown, since a log has no trusted clock and a timer a file holder could start is a timer a thief could start. An owner who only lost their everyday key recovers their identity with its recovery key and signs with the new key. (2) The approval proof shows the owner's key as of the proof log handed over; a client can't tell that a newer log of the owner rotated it away, so a stolen owner key still approves, as for any identity. (3) A client whose first look at the record is a forked history from before the owner was named is shown no owner; forks are caught when a client sees both histories (gossip between clients isn't built). (4) A fastcord from before this change can't read a log with an `Owner` or `Floor` entry, so it can't join such a server until it updates.
- **Signed messages:** each member publishes an LMS chain per server, a record of chain ID, LMS public key, expiry, author root and server root signed once with BLINCS-128 and carrying the author's log (`PUT /api/v9/fc/chains`; the host checks the author root is the session user's). A message carries `fc_sig {chain, q, sig}` over `server root, channel, reply, nonce, content`; an edit is signed over `server root, message, content`. A client fetches a chain once, verifies the log and the record, caches it, and then checks each message with one LMS verify. The host can't forge, alter or move a message, but can replay an identical one in the same place or drop messages. A suite 1 author can't sign, so the host's copy shows unverified; so do messages sent by an older client. Attachments, embeds and stickers are not signed. Chosen over a BLINCS signature per message (6.6 KB each) for the same reason as 16.5.

---

## 17. The Original Self-Hosted Chat Application

The broader project originated as a custom Discord replacement.

The intended characteristics were:

- Fully self-hosted servers.
- Federated discovery and connectivity.
- End-to-end encrypted messaging.
- Persistent messages and reactions.
- Minimal external runtime dependencies.
- A strongly auditable networking and identity foundation.

### Database architecture

The original proposal specified:

- SQLite as the server state database.
- Vendored SQLite amalgamation (`sqlite.c`).
- One logical SQLite database per server.
- WAL mode.
- `synchronous=FULL`.
- Immediate durable commits for messages, reactions, and other important state changes.

The intention is to avoid complex distributed database dependencies.

A practical clarification: SQLite WAL mode can create separate WAL and shared-memory sidecar files while the database operates. Therefore, the architecture is one logical SQLite database, not necessarily literally one physical filesystem file at every instant.

Transaction boundaries, acknowledgement semantics, checkpointing, backup, and crash recovery need explicit design.

### Application data versus public identity history

The namespace MMR should not automatically contain every chat message.

Separate:

**Public authority history:** Delegations, identity changes, endpoints, policies, and associated audit metadata.

**Application state:** Encrypted messages, reactions, room state, attachments, and user data.

These may require different storage, retention, privacy, and replication policies.

In particular, permanently publishing sensitive message histories to a public DHT could conflict with end-to-end encryption metadata privacy and deletion requirements.

### Additional unresolved chat questions

- Message ordering and conflict resolution.
- Multi-device identities.
- Server and room membership.
- Group-key updates.
- Encrypted history synchronization.
- Offline delivery.
- Moderation under end-to-end encryption.
- Backup and recovery.
- Federation between independently administered chat servers.

The naming network should provide reusable primitives without unnecessarily dictating these application policies.

---

## 18. Operational Scenarios

### Scenario A: First contact with a server

A user opens an invitation containing a self-certifying address.

The client verifies the endpoint's identity.

If the identity is already known through a valid delegation chain, the client uses that chain.

Otherwise, it pins the new identity according to its first-use policy.

The user can subsequently inspect the identity and its history.

### Scenario B: A trusted server creates a child

The server generates or adopts a child identity.

It appends a signed delegation to its authority history.

The new checkpoint is published.

DHT nodes distribute the updated record.

Notification relays invalidate affected caches.

Clients trusting the parent can resolve the child.

### Scenario C: A child receives a new parent

An existing identity has its own descendants and historical records.

A new parent signs a delegation to that identity.

Clients trusting the new parent can reach the existing descendant graph.

Existing direct trust in the child remains unchanged.

### Scenario D: A server changes IP addresses

The authority signs an endpoint update.

The new record is appended to the MMR history.

The current-state commitment advances.

The latest signed checkpoint propagates through the DHT and notification relays.

Clients update cached endpoints and reconnect.

The server's cryptographic identity remains the same.

### Scenario E: An operational signing key is compromised

The attacker attempts to issue malicious records.

An independently protected recovery authority signs a revocation and replacement policy.

Clients verify the recovery authorization and reject further use of the compromised operational key according to the protocol's defined transition rules.

Witnesses and checkpoint gossip help identify conflicting histories.

Previously observed checkpoints help prevent silent rollback.

### Scenario F: DHT eclipse attempt

An attacker creates thousands of identities and attempts to dominate a victim's routing table.

Mitigations include:

- Proof-of-work for DHT-node admission.
- ASN and IP-prefix diversity.
- Persistent outbound anchor peers.
- Randomized peer selection.
- Verified-versus-unverified peer separation.
- Parallel, independent lookups.
- Signed checkpoint comparison.
- Witness gossip.

The attack can still cause disruption, especially with substantial network resources or control over connectivity.

### Scenario G: A purge notification is missed

A client is offline when a parent delegation changes.

Its subscription expires.

Upon reconnecting, it reestablishes subscriptions and fetches newer checkpoints.

MMR consistency proofs verify append-only progression from its previously observed state.

The cached resolution remains unusable after its permitted freshness interval until the client refreshes or otherwise obtains sufficient authentication.

### Scenario H: A publisher equivocates

A publisher signs two incompatible checkpoint histories.

Independent witnesses observe different branches.

Checkpoint gossip eventually exposes the conflict when observations meet.

Clients can preserve cryptographic evidence and apply a configurable policy:

- Reject the identity temporarily.
- Require manual intervention.
- Accept only a recovery-authorized continuation.
- Require additional witness attestations.

The protocol must define what happens rather than automatically choosing the numerically highest checkpoint.

---

## 19. Key Architectural Invariants

These properties should guide the formal design.

**Invariant 1: Self-certifying identity**

Network endpoints are authenticated against a cryptographic identity commitment, not merely their IP addresses or names.

**Invariant 2: Local trust sovereignty**

Users can manage their own trust anchors independently of operating-system certificate stores.

**Invariant 3: Directional delegation**

Trust in a parent may authorize scoped descendants, but trust in a child never automatically authorizes ancestors.

**Invariant 4: Identity independent of location**

Changing an IP address does not change cryptographic identity.

**Invariant 5: Identity independent of namespace position**

Adding or removing a parent does not necessarily change the child's identity.

**Invariant 6: Discovery is not authority**

DHT responses are untrusted until independently verified.

**Invariant 7: No circular bootstrap dependency**

Connecting to a bootstrap peer must not require a successful lookup through the DHT being bootstrapped.

**Invariant 8: Auditable changes**

Authority-bearing changes must be represented through authenticated history and state commitments.

**Invariant 9: Explicit equivocation assumptions**

A valid signature alone cannot establish a globally unique history.

**Invariant 10: Recoverability is defined cryptographically**

The recovery mechanism must identify who can replace compromised keys without depending solely on those compromised keys.

**Invariant 11: Bounded resource consumption**

Logical namespace extensibility cannot entail unlimited resolver, routing, storage, or notification work.

**Invariant 12: Fail-safe cache freshness**

Push notifications accelerate invalidation, but security must not depend on perfect notification delivery.

**Invariant 13: Federation without universal authority**

Independent infrastructure operators can exchange and replicate verifiable data without becoming universal sources of trust.

**Invariant 14: Cryptographic scope separation**

Identity authorization, namespace delegation, session authentication, and application permissions must not be accidentally interchangeable.

---

## 20. Open Architectural Decisions

The following remain unresolved and should not be represented as final choices.

### Identity representation

- Exact genesis Merkle manifest encoding.
- Which public keys belong in the stable identity commitment.
- How recovery-policy updates work.
- Whether long-lived identities require threshold recovery.
- How new identity commitments supersede old ones.

### Naming

- Exact name grammar.
- Namespace aliasing.
- Handling multiple parents.
- Delegation policy language.
- Resolution of ambiguous names.
- Local alias and default-root behavior.
- Cycle and traversal limits.

### MMR design

- Exact entry format.
- Checkpoint frequency.
- Current-state authenticated-map structure.
- Historical retention obligations.
- Witness selection and quorum rules.
- Equivocation evidence format.
- Multi-writer authority support, if any.

### DHT design

- Exact Kademlia variant.
- Node-ID derivation.
- Identity proof-of-work difficulty.
- Routing-bucket diversity constraints.
- Replica placement.
- Record admission and eviction policy.
- Lookup concurrency.
- Bootstrap distribution and recovery.

### Notifications

- Relay discovery.
- Subscription sharding.
- Dependency tracking.
- Signed invalidation format.
- Replay protection.
- Freshness semantics.
- Reconnection reconciliation.
- Privacy leakage from subscriptions.
- Notification-flood resistance.

### Security and cryptography

- BLINCS key generation time and tree cache size on a phone (the revision is pinned and its signer is hedged; 16.1), and whether to adopt a 144-bit profile if the authors ship one.
- Group messages: decided 2026-12-16, each message signed with LMS (W=8, H=10, 1,452 B) under a chain record BLINCS signs once; chains rotate at 1,024 signatures or 24 hours, and the leaf counter is reserved on disk before any signature exists (16.5). The interim per-message Ed25519 is verified forever but no longer made.
- Decided 2026-12-16, the suite v2 handshake as built (`src/e2e/protocol.jai`, `src/suite2/identity.jai`): a Hello is `[5][1] root[32] cert_len u32 cert signed_set` and an Init is `[5][2] hello_id[32] cert_len u32 cert shares[16021] signature[6656] header[40] ciphertext tag[16]`, where `hello_id` is BLAKE3 of the whole Hello, the root comes first so a server can read a bundle's owner at the offset it reads today, and the signature covers a length-prefixed transcript of the context, the conversation binding, `hello_id`, both roots and BLINCS keys, the signed set and the shares. Bob verifies the signature before decapsulating. The session ID is BLAKE3 of the Init up to the header, and the first 32 B of `SK` are the Double Ratchet's root key. Messages, group chains and bottles stay packet version 4 for both suites; a handshake packet may be up to 65,536 B (`MAX_HANDSHAKE`), user text stays at 1,497 B. A certificate is either native (kind 1: signing key and the recovery and policy leaves, 113 B; the root is their Merkle root under suite v2 hash contexts) or rotated (kind 2: the v1 recovery key, its proof in the v1 root, the new keys and three signatures: SLH-DSA, new signing, new recovery; 21,361 B). The rotated certificate is self-contained, so the authority log doesn't carry BLINCS keys yet (TODO E2E 9).
- Decided 2026-12-16, anti-downgrade: an identity holding suite v2 keys always posts a v2 Hello or bundle. It answers a v1 Hello only if it still has v1 keys and no suite v2 session with that peer exists. A v1-only identity can't answer a v2 Hello; both cases give `Unsupported`, which the app turns into the DM saying the peer must update. A suite v2 session becomes the newest for its conversation, so it carries the next messages; older v1 sessions stay readable for what is in flight. Single-use sets last 7 days; a bundle's last-resort set is reused up to 6 days and expires after 14.
- Open: the exact `fc/2` encoding.
- HQC's FIPS status, and which HQC implementation is constant-time enough to vendor; earlier reference code had timing leaks.
- Recovery-signature policies.
- Post-quantum group messaging.
- Algorithm agility.
- Key and checkpoint expiration.
- Clock assumptions.
- Anti-downgrade rules.

### Application design

- The precise boundary between the naming layer and chat application.
- Chat federation and replication.
- Durable encrypted message storage.
- Group membership and device management.
- History synchronization.
- Application-level authorization.

These questions require deliberate engineering choices rather than assumptions inferred from the high-level architecture.

---

## 21. Recommended Implementation Sequence

The following is a proposed sequence, not an established project schedule.

### Phase 1: Specify identity and trust

Define:

- Canonical identity commitment.
- Genesis key manifest.
- Public-key membership proofs.
- Endpoint authentication.
- Direct trust pinning.
- Delegation verification.
- Downward-only trust semantics.
- Identity recovery policy.

This provides a minimal system for authenticating servers without a conventional CA hierarchy.

### Phase 2: Implement historical authority records

Add:

- Append-only MMR records.
- Signed checkpoints.
- Authenticated current-state maps.
- Inclusion and consistency proofs.
- Key rotation and delegation revocation.
- Persistent client checkpoint state.

Test conflicting checkpoint histories explicitly.

### Phase 3: Implement decentralized discovery

Add:

- Authenticated DHT peers.
- Direct-address bootstrapping.
- Kademlia routing.
- Signed mutable records.
- Immutable history retrieval.
- Persistent peer caches.
- Independent lookups.

Initially test correctness before adding sophisticated anti-Sybil admission controls.

### Phase 4: Harden routing and storage

Add:

- ASN and network-prefix diversity.
- Outbound peer anchoring.
- Identity proof-of-work.
- Peer admission policies.
- Record quotas.
- Storage expiration.
- Replication diversity.
- Eclipse-attack simulation.

### Phase 5: Implement TTL + purge

Add:

- Distributed subscription relays.
- Signed update notifications.
- Dependency tracking.
- Redundant subscriptions.
- Durable update-sequence reconciliation.
- Expiration fallback.
- Offline recovery.

Test arbitrary notification loss and relay failures.

### Phase 6: Witnessed transparency

Add:

- Independent checkpoint witnesses.
- Checkpoint gossip.
- Equivocation detection.
- Conflict evidence.
- Recovery-aware fork handling.
- Client-side audit interfaces.

### Phase 7: Integrate the chat application

Implement the self-hosted chat system using the established networking, identity, and naming primitives.

Keep application-level encryption and membership management separate from the public naming history.

---

## 22. Existing Systems Worth Studying

The architecture combines ideas from several existing systems.

| System | Relevant idea |
|---|---|
| GNU Name System (GNS) | Rootless naming, cryptographic namespace delegation, local trust anchors |
| SDSI/SPKI | Local names, public-key principals, delegated authorization |
| IPFS / libp2p | Content addressing, authenticated peers, decentralized networking |
| IPNS | Signed mutable records |
| Kademlia | XOR-distance DHT routing |
| Bitcoin AddrMan | Durable peer discovery, diversified peer management |
| Certificate Transparency | Auditable histories, consistency proofs, equivocation detection |
| Merkle Mountain Ranges | Efficient append-only authenticated histories |
| DNS Push Notifications | Subscription-driven DNS cache updates |
| Signal | Ratcheted end-to-end messaging |
| MLS | Authenticated group key management |

The strongest conceptual resemblance is to **GNS with IPFS-like discovery and Certificate-Transparency-like history auditing**, extended with recovery-capable post-quantum identity commitments and federated notification delivery.

The system is not simply a replacement for DNS.

It is an attempt to unify authenticated identities, decentralized naming, mutable records, transparency, recovery, and cache coherence into one cryptographic architecture.

---

## 23. Important Security Corrections

A future engineering agent should explicitly avoid the following incorrect assumptions.

1. **A signed MMR is not automatically globally consistent.** Equivocation remains possible.

2. **A Merkle root of mutable keys is not a stable identity.** Stable identities require appropriate commitment and recovery semantics.

3. **TOFU does not authenticate initial identity provenance.** A malicious initial invitation can install an attacker's key.

4. **Bundled roots reproduce some root-store governance risks.** Their advantage comes from explicit scope, user control, and auditability.

5. **A DHT cannot establish authoritative freshness by itself.** A malicious neighborhood can return old but correctly signed records.

6. **Parent-directed naming authority must not override direct identity pins.** Otherwise upward authority can be introduced indirectly.

7. **Post-quantum signatures do not automatically secure every layer of a hybrid handshake.** Authentication binding must be explicitly defined.

8. **Proof-of-work does not eliminate Sybil attacks.** It merely imposes an economic cost.

9. **ASN diversity does not guarantee independent control.** An attacker can operate across many networks.

10. **Notification delivery cannot be guaranteed under arbitrary network partitions.** TTL and freshness policies remain necessary.

11. **Public append-only logs have privacy consequences.** Publicly available historical data may be impossible to retract.

12. **A single logical SQLite database in WAL mode is not necessarily one physical file at runtime.**

13. **An MMR alone does not solve multi-writer consensus.** Concurrent authority requires explicit serialization or conflict resolution.

14. **Cryptographic naming does not prevent censorship, denial of service, or loss of connectivity.** Authentication and availability are distinct properties.

These should be treated as core constraints rather than implementation afterthoughts.

---

## 24. Further Extrapolation

The following extensions are consistent with the design philosophy but remain proposals.

### 24.1 Portable trust profiles

A user's trust store could itself be an authenticated, versioned object.

This would allow:

- Reproducible trust configuration.
- Secure migration between devices.
- Inspection of historical trust changes.
- Independent trust profiles for different applications.
- Explicit trust-anchor provenance.

Trust profiles should avoid exposing private social or organizational relationships unnecessarily.

### 24.2 Cryptographically portable services

A service identity could move between hosts, hosting providers, geographic regions, and transport protocols without changing its identity.

Clients would care about the stable identity commitment, not the provider currently hosting it.

### 24.3 Delegation proofs as portable credentials

A valid scoped delegation chain could serve as a portable proof of namespace authority.

Applications could verify such proofs without contacting the issuer on every request, subject to freshness and revocation constraints.

This resembles capability-based authorization, though naming delegation and application permission delegation should remain distinguishable.

### 24.4 Independent history archives

Any interested operator could preserve MMR history fragments.

Clients could audit historical changes using competing archives.

Archives need not be trusted for integrity, although their willingness to retain and serve data affects availability.

### 24.5 Application-specific trust policies

Different applications could use different witness requirements, permitted delegation scopes, and freshness limits while sharing the same cryptographic identities.

The network layer would expose verifiable facts.

Application policy would decide how much assurance is sufficient.

### 24.6 Offline-verifiable proofs

A client could receive a bundled authority proof and verify it without immediate DHT access.

This enables local-first applications and disconnected verification.

Offline verification proves authenticity relative to the supplied evidence, not necessarily current validity or freshness.

### 24.7 Explicit security modes

A client could distinguish ordinary first-use onboarding from high-assurance operation.

For example, high-assurance mode could require:

- Independently verified trust anchors.
- Multiple witness attestations.
- Very recent checkpoints.
- A complete verified delegation chain.
- Strict rejection of unresolved conflicts.

This allows a usable default without pretending all first-use connections have equivalent security guarantees.

---

## 25. Final Architectural Synthesis

The intended architecture can be summarized as follows.

**Identity layer:** Stable self-certifying Merkle commitments to BLINCS-128 identity keys and recovery policies; every exchange key is ephemeral and signed by them.

**Transport layer:** Direct IP/port connections authenticated against those commitments, with protocol-magic and transcript binding.

**Trust layer:** Locally controlled trust anchors, first-use pinning, and downward-only scoped delegation.

**Naming layer:** Rootless, recursively extensible namespace graphs supporting arbitrary ancestry, descendants, aliases, and reparenting.

**History layer:** Signed MMR checkpoints plus authenticated current-state commitments.

**Transparency layer:** Independent witnesses, checkpoint gossip, equivocation evidence, and historical archives.

**Discovery layer:** A Kademlia-like DHT serving signed mutable heads and content-addressed immutable records.

**Networking resilience:** Direct bootstrap addresses, persistent peers, outbound anchoring, ASN diversity, diversified queries, and optional node-admission proof-of-work.

**Cache layer:** TTL expiration combined with authenticated push invalidation through federated subscription relays.

**Recovery layer:** Explicit, higher-authority recovery policies allowing operational-key revocation and rotation.

**Application layer:** Self-hosted, end-to-end encrypted services, initially a Discord-like chat platform using SQLite for persistent state.

The central principle is:

**Trust and identity are cryptographically established by the user and delegated authorities. Networks merely transport and replicate evidence.**

No DHT operator, hosting provider, cache, DNS authority, or globally designated certificate authority should become an implicit universal source of truth.

The system's goal is not to abolish trust but to make trust **local, explicit, directional, inspectable, portable, recoverable, and cryptographically auditable**.

### Instructions for an engineering agent

Treat this document as a conceptual architecture, not a completed wire-protocol specification.

Preserve the established design intentions, but challenge assumptions that undermine their actual security properties.

Prioritize rigorous definitions of identity, authorization, freshness, recovery, and equivocation before implementing distributed infrastructure.

Separate security claims that can be proved cryptographically from properties dependent on networking, clocks, availability, witnesses, or economic assumptions.

Prefer well-studied cryptographic constructions and existing protocol components over custom replacements.

Avoid introducing a blockchain, global consensus mechanism, mandatory central authority, or operating-system certificate-store dependency unless a specific requirement demonstrably cannot be satisfied otherwise.

Maintain clear boundaries between the naming protocol and the application-layer encrypted chat system.

For every major mechanism, specify its threat model, trust assumptions, failure cases, resource bounds, and interaction with the rest of the architecture.

**The eventual objective is a protocol whose correctness and trust relationships can be independently verified, rather than a protocol whose safety depends on the reputation of its infrastructure operators.**

---

## 26. Starting UX for User Keys

These notes, from October 28, 2026, set how keys work for users at first, before the federated infrastructure exists. Self-hosting ships first; the PKI plugs in later.

### 26.1 Keypairs are accounts

- At startup, the client generates a keypair if it has none.
- Joining a self-hosted server sends the user's public key along with the invite code. That uses up the invite code, and the key becomes the account on that server. There are no passwords.
- If the user already has a keypair, joining reuses it rather than generating a new one.
- Users can manage their keypairs from the menu and from settings.

### 26.2 Durable keys

- Generated keys are very durable. Neither fastcord bugs nor deleting settings files or folders should easily delete or corrupt them.
- Still to work out: easy syncing of keypairs between devices.
- Possibly: good integration with password managers, and passkey support. Passkeys are P-256, classical and usually non-exportable, so they can serve as an extra login key but not as the identity.

### 26.3 Recovery through the server admin

- Server admins can see and manage the public keys of their server's members. They never see members' private keys.
- A user who loses a private key generates a new keypair and contacts the server admin out of band. The admin may grant the new key the permissions of the old, lost one. The user then regains access to their old messages, to edit or delete them, and to the same channels.
- This happens only if the admin decides to do it, and the admin can revoke it later.
- There seems to be no way around this. It also means an admin can link any key to any account on their server, which is the same trust the host already holds by reading server channels. End-to-end encrypted DMs are unaffected: the peer still sees the root-changed warning.

### 26.4 No self-rotation and no revoke records

- An everyday private key cannot sign a rotate record. Otherwise a thief who stole it could rotate the user's keys on every server at once. Only the recovery key signs rotations.
- There are no revoke records, only rotate records.
- Open question: should a private key be able to revoke itself? That would let users kill a stolen key everywhere at once. It would also let a thief who exfiltrated the key deny the user service. A thief holding the key can already impersonate the user, so self-revocation adds little to what the attacker can do. PGP's revocation certificates are the precedent for allowing it. Undecided.

## 27. Public Server Listing (Federation 7)

A server that wants strangers to find it lists itself. Nothing is listed unless its owner starts the server with `-list:<topics>` (and `-list-about:<line>`); a server never lists itself by default, and a client never asks about a server it is not in.

### 27.1 The problem

A DHT record is one value per (root, tag), and `keep` holds only the highest seq, so many servers cannot all announce under one key: the newest announce would replace every other. Hashing a tag into a key has the same trouble. Two parts fix it: each server's listing lives under its own root, and the shared part is a set that nodes merge.

### 27.2 Two kinds of record

- The listing: tag `lsr` under the server's own root, so one record per server and no clash. The body (name, description, up to 4 topics, a public invite, member count, seq, expiry) is signed with the root's BLINCS key. The value carries the root's authority log update beside it, so anyone follows the log from nothing and finds the key that signed. A reader needs no trust in the node that served it. This record is the opt-in proof: only the owner of the root can make it, and it names the topics.
- The pointer: 48 bytes (root, seq, nonce) in a set. A set tag (`dht.register_set`) holds many entries under one key. Each entry is checked alone by the tag's check (here: seq not from the future, and the proof of work below). Nodes merge sets instead of replacing them: the union, one entry per name (the root) at its highest seq, expired entries dropped, the heaviest 128 kept, sorted by name. The merge is idempotent, so replicas that missed each other converge, and a store that changes nothing is not counted as stored.

### 27.3 Buckets and proof of work

- A topic has 4 buckets, each a set under the key `H(topic, bucket)`. A server files its pointer in the one bucket its root hashes to, so a set holds a share of the topic and a flood has to be spread to be heard.
- A pointer carries a proof: BLAKE3 of (bucket, entry) with 18 leading zero bits, about a quarter of a million hashes (a moment for one server). The work is per bucket and per announce (the seq is in the entry), so a stored pointer cannot be moved to another set and a fake costs work each time. A full set keeps the heaviest proofs.
- Pointers last 3 days; a server announces again every 12 hours. Signing the listing and mining the pointers run on a thread of their own; the DHT thread, which keeps answering its peers, only files the finished records (`list_tick`).

### 27.4 Reading

A reader fetches a topic's buckets, takes the heaviest pointers (up to 32), and fetches each root's `lsr` record. It keeps a pointer only if the listing verifies end to end, names the topic, and is filed in the bucket its root hashes to. A pointer to nothing, a misfiled one or one with no work is dropped. Ranking: servers you are already in first, then the pointer's work, then the member count. Weight and member count are the server's own claims, so they only order the list; they are never trusted for anything else.

In the app a member of a fastcord server searches through it: `GET /api/v9/fc/listing/<topic>` on that server returns what its own DHT node found, and the client checks every listing again with `listing.check_value`, so the server it asks can hide listings but cannot forge one. Add a Server > Browse Public Servers shows the result with a Join button for the listing's invite.

### 27.5 What it does not do

- It does not stop a determined spammer with many roots and CPU: each listing costs one root and one proof, and the buckets bound what a flood displaces. Ranking by servers you are already in is the main defence.
- A server that lists a misleading name or topic is found; the list is not moderation. Nothing here vouches for a server beyond its key.
- Search is by exact topic word. There is no free-text search, and no browsing without a server of your own to ask.