# WalKey and Key-Value Store Theory

How WalKey compares with the general theory of key-value stores: the
interface, the data model, storage engines, durability, concurrency,
distribution, consistency and caching.

WalKey covers the top layer of that theory and very little of the layers
beneath it. That fits its design: it is a facade over existing stores, modelled
on py-key-value, not a storage engine. Most of key-value theory describes what
goes on underneath a KV interface, and WalKey sits above that line on purpose.

## Where WalKey matches the theory

| Key-value theory | WalKey |
|---|---|
| A small core interface: `get` / `put` / `delete` | `IKeyValue`: `Get`/`TryGet`/`Put`/`Delete`, plus `*Many` bulk calls and `Exists` |
| A narrow core interface lets the engine underneath be optimized | Same idea: methods are not added to `IKeyValue`, and extras live in separate capability interfaces found with `Supports` |
| Values are opaque blobs the store never inspects | Values are opaque strings that nothing in the library parses, and `TKVEnvelope` escapes them so they stay opaque |
| Key design is the schema; prefixes act as namespaces | Collections, plus the prefix-keys and prefix-collections wrappers |
| TTL is an expiry policy, not a capacity policy on its own | TTL is uniform in `TKVEntry` and enforced in `TKVStoreBase`. The memory store keeps TTL entries in an expiry queue (a min-heap): every write sweeps up to `SweepBatch` expired entries, and `Cull` costs what it removes. Capacity is a separate setting, `MaxEntries` |
| Capacity eviction policies (LRU, LFU, TTL-based such as Redis `volatile-ttl`) | The memory store's `MaxEntries` evicts expired entries first, then the live entry closest to expiring: `volatile-ttl`. An entry without a TTL is never evicted; when only those are left, the write raises `EKVStoreError` |
| Writes that cannot be torn (copy-on-write, never overwriting in place) | The file store writes a temp file, then swaps it in with `MoveFileEx(..., MOVEFILE_REPLACE_EXISTING)` (`Source/WalKey.Stores.FileTree.pas`, `MoveOver`). A reader sees the old file or the new one, never half of one |
| Per-record checksums: a corrupt record is detected and discarded | Each file records its own key, and a missing or corrupt key or expiry reads as a miss |
| A cache in front of a store, and eviction | The near cache is cache-aside with invalidation driven by the watch. It evicts LRU in batches: sort by `LastUsed`, drop the oldest tenth (`TKVNearCacheWrapper.Evict`) |
| Replicas can miss updates, so staleness must be bounded | `MaxAge` cannot be switched off, and a generation counter stops a stale read from repopulating the cache |
| Single-key atomicity: every reader sees a whole value | Memory store: one lock. Thread-safe wrapper: guards every call, capability calls included |

## Where the theory goes further than WalKey

1. **No `cas` or versions.** Compare-and-set is the smallest primitive that
   makes concurrent updates safe. WalKey has no conditional write, so two
   read-modify-write cycles from separate clients can lose an update. This
   matters most for NATS, which has native revisions
   (`update(key, value, lastRevision)`) that WalKey does not expose. An
   `IKeyValueVersioned` capability (`TryGetVersioned` / `PutIfVersion`) would
   slot in without touching `IKeyValue`.
2. **No ordering or `scan`.** `IKeyValueEnumerable.Keys` returns names with no
   promised order and no range or prefix query. All of WalKey's backends are
   effectively unordered, like hash-based stores. The roadmap's SQLite store
   would be the first that could offer an ordered scan cheaply.
3. **No transactions.** `PutMany` is a loop of `Put`s through `TKVStoreBase`,
   with no all-or-nothing guarantee. On the usual ladder of guarantees, WalKey
   reaches single-key atomicity, but not atomic read-modify-write or atomic
   batches, let alone multi-key transactions.
4. **Durability is not stated.** The file store does an atomic rename but never
   fsyncs: there is no `FlushFileBuffers` anywhere. Since fsync is the real
   commit point, an acknowledged `Put` can be lost on power failure. That is a
   defensible choice (no sync is acceptable for caches), but `Docs/stores.md`
   should say so, or the store could take a sync option.
5. **Capacity is bounded only in memory.** The memory store and the near cache
   both have `MaxEntries`. The file tree store has no bound, and its expired
   entries remain until they are read or `Cull` runs, which opens every file.
6. **The consistency model is not stated.** NATS JetStream KV is a
   Raft-replicated stream: a CP store (consistent under partition) with
   linearizable writes. The near cache on top of it is deliberately eventual,
   with staleness bounded by `MaxAge`. Neither fact is written down; one
   paragraph in `Docs/wrappers.md` naming the guarantee would make the design
   read as intended.
7. **Things that rightly do not apply:** storage engines (B-tree, LSM, Bloom
   filters), partitioning, quorums and conflict resolution. These belong to the
   backends; WalKey delegates them, and that is correct.

## Summary

WalKey covers the interface, the data model and caching well, and in a couple
of places (watch-driven invalidation with bounded trust, the atomic file swap
with self-describing records) it is more careful than the theory requires. The
gaps are around concurrency (`cas`/versions, atomic batches) and around stating
its durability and consistency guarantees. Of these, versioned conditional
writes would add the most, especially since NATS already supports them.
