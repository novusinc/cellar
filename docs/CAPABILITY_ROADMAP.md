# Capability Roadmap

Every capability the package offers or plans, with status. Nothing ships
while an active row sits un-resolved. Statuses: **DONE** · **BUILDING** ·
**PLANNED** · **WONT_DO**.

**WONT_DO is a design decision, not a backlog.** Each such row is a
capability cellar could technically ship but refuses to, because it
would break a contract rule, lie on some platform, or do another
layer's job (the app's, the OS's, or a sibling package's). Every row
names the reason and what to use instead — so the next maintainer
doesn't "helpfully" re-add it.

**The storage contract — non-negotiable.** Every backend passes the same
conformance battery (VM and real Chrome); every DONE row below holds on
every platform its surface supports. And the core never guesses storage
locations — locations are caller-supplied, autos live in
`cellar_flutter`. A capability that would break either rule is WONT_DO
by definition.

For the architecture see [`ARCHITECTURE.md`](ARCHITECTURE.md). For
maintenance recipes see [`UPDATING.md`](UPDATING.md).

---

## The contract — `StorageBackend`

| Capability | Status | Notes |
|---|---|---|
| 13-method interface, conformance-pinned | DONE | The conformance battery runs against every backend on the VM AND in real Chrome; a new backend's first test is one invocation per runner |
| Raw string-prefix semantics (list / deletePrefix) | DONE | S3-style; pinned by dedicated conformance cases |
| Typed `StorageError` family end to end | DONE | Not-found decided by existence, not exception subtype — dart:io-compatible substrates behave identically |
| `InMemoryBackend` (volatile, conformance-clean) | DONE | Exported from `cellar_lowlevel.dart` so anyone testing code over a `StorageBackend`, or writing a decorator, has a double that passes the same battery as the shipped backends; `materialize` throws (no filesystem) |
| Dispose guards on every backend + facade | DONE | Idempotent `dispose`; every op throws `StateError` after; creator-disposes ownership rule |
| Internal locking | WONT_DO | Only the app knows its write topology — a lock inside the package would serialize every caller to protect the few who race, and cross-isolate/cross-process races would still escape it. The atomic-write rule keeps crash-safety regardless; serialize same-key writes at the app layer |
| Disk-space queries | WONT_DO | A faker method: IndexedDB can't report space at all, and native answers vary by OS quota policy — the same call would mean five different things and `null` on web. The honest contract is reactive: write, and handle the typed `WriteError` (disk full / quota) |
| Filesystem paths on regular CRUD | WONT_DO | Paths are one backend's implementation detail — IndexedDB and remote objects have none, so a `path` getter would be null-on-web API poison and would invite direct-file mutation behind the store's back. `materialize` is the deliberate door: a real path on native, a Blob URL on web, released when done |

## FileSystemBackend (native)

| Capability | Status | Notes |
|---|---|---|
| Atomic writes (temp + rename) | DONE | Crash mid-write leaves the previous object. `write`, `writeStream` and `copy` all write a complete, flushed temp beside the key and rename it over; pinned by crash-injection tests through the `FileSystemOs` seam |
| `importFile(key, path, move:)` (native only; `ImportableBackend`) | DONE | Store a file that already exists on disk without reading its bytes through the app: with `move` it is renamed into the store when it is on the same volume (no copy at all, its modification time kept as `lastModified`), otherwise copied in atomically and deleted only once the object exists; without `move` it is copied and left. Atomic like every write; a crash leaves the previous object or the whole new one, and never loses the source first. It takes a path in and exposes none; a path to the file already stored is refused |
| Sidecar metadata (`.meta.json`) with silent rebuild | DONE | Written to a temp and renamed, together with the body's identity (size + modified time); a sidecar that does not match its body reads as absent, never as another object's metadata; `recoverInterruptedWrites()` at open finishes a write a crash interrupted between the two renames; an unparseable sidecar is deleted + rebuilt on next write; sidecars from 1.0.0 (no identity) are still read |
| Windows tombstoned deletes + `sweepTombstones` | DONE | Real-OS leg in the CI matrix; `delete()` succeeds immediately on every OS |
| Backup exclusion (iOS `kCFURLIsExcludedFromBackupKey` via CFURL FFI · macOS tmutil) | DONE | Via the `FileSystemOs` seam; survives `wipePartition` (the wipe deletes children, never the attributed root); failures degrade to backed-up, never fail a write |
| OS seam (`FileSystemOs` + per-OS overrides, injectable) | DONE | The package's only `Platform.isX` branches live in `current()` |
| Time Machine exclusion observed end-to-end (macOS) | DONE | Observed on real hardware at a real `~/Library` path: `osBackup: false` partition → `tmutil isexcluded` reports **Excluded**, control partition **Included**. `isexcluded` queries the same state backupd consults — the arbiter itself |
| iCloud backup exclusion observed on the iOS runtime | DONE | Observed on the iOS 26.5 simulator via the integration smoke: the `osBackup: false` partition reads back excluded from the OS resource layer — after a wipe. The observation caught two real bugs on arrival (the deprecated `com.apple.MobileBackup` mechanism, and wipe deleting the attributed root) |
| Physical-device backup-size observation (iOS) | DONE | Observed on a real iPhone through real iCloud backup cycles, A/B: with ~8 MiB in the `osBackup: false` partition the app was ABSENT from the backup app list; with ~8 MiB added to the backed-up partition (excluded data still on device) the app appeared at 8.1 MB — exactly the included set. The excluded bytes never entered a backup. Probe targets: `cellar_flutter` example `integration_test/backup_size_probe*_test.dart`; recipe in `UPDATING.md` S7 |

## IndexedDbBackend (web)

| Capability | Status | Notes |
|---|---|---|
| One database per partition; atomic `wipePartition` | DONE | `deleteDatabase` per partition |
| Chunked records + manifest-last crash safety | DONE | Generation-tagged so torn writes never mix generations. A failed write removes its chunks at once; leftovers of a crash are swept by the next write of the key, and a delete removes the manifest first and then every generation of the key by prefix, so no record outlives it |
| `list` reads manifest records only | DONE | A keys-only cursor finds the manifests and only those records are read (`SuffixListableBackend`), so a listing no longer reads every stored byte; pinned in real Chrome by counting the browser's own IndexedDB calls |
| `QuotaExceededError` on a full browser quota | DONE | A typed `WriteError` subtype, so a caller can free space (`Cellar.freeBytes`, eviction) and retry. Mapped from the browser's `QuotaExceededError` whether it is thrown by `put`, fails the request, or aborts the transaction; writes now wait for the transaction to COMMIT, since a quota failure arrives at commit and a write reported at the request's success was not necessarily stored. Native disk-full is not mapped yet |
| `writtenAt` stamping (`lastModified` non-null on web) | DONE | Missing field = corruption, not compat. `updateMetadata` carries the record's `writtenAt` forward (in the same read-write transaction), so `lastModified` is when the bytes were written on every backend, as on native; a conformance case pins it for every backend |
| Full conformance + Blob materialization in real Chrome | DONE | `make test-web`; Blob URLs verified via actual fetch |

## Remote backends

| Capability | Status | Notes |
|---|---|---|
| First-party remote backend (S3 or otherwise) | WONT_DO | The seam is the product: `StorageBackend` + the conformance battery let anyone implement their remote of choice and run the same exam the built-ins pass. A first-party remote satellite package (family repo) returns only if a real consumer's read/write patterns drive it — an experimental half-implementation shipped for years with zero consumers and was deleted (git history keeps it). Lesson kept: a device-local `Lifecycle` must never delete shared remote data — mirror-only eviction; remote-side lifecycle belongs to the remote's own rules |

## Decorators

| Capability | Status | Notes |
|---|---|---|
| `ChunkedBackend` (chunk + manifest over any backend) | DONE | Range reads touch only overlapping chunk records |
| `ForwardingBackend` (public base class for decorators) | DONE | Exported from `cellar_lowlevel.dart`: forwards all 13 methods to `inner`, so a decorator overrides only what it changes; follows the ownership rule (`dispose` never disposes `inner`) and the post-dispose `StateError` contract; conformance-run over `InMemoryBackend` in both runners |
| `patchMetadata`: an atomic partial metadata update (optional capability) | DONE | `MetadataPatchableBackend.patchMetadata(key, {key: value, key: null})` sets and removes the named metadata keys and leaves the rest, the content type, the bytes and `lastModified` alone. IndexedDB does it in one read-write transaction (it keeps whatever chunk pointer a writer just committed, and needs no lock across tabs); the filesystem merges and replaces the sidecar atomically (concurrent patches or a patch racing a write to one key can lose one; serialize same-key writes). `patchMetadata(backend, key, changes)` falls back to `head` plus `updateMetadata`, documented as not atomic, for a backend without it. The 13-method contract is unchanged |
| `EncryptedBackend` (BYO `FileEncryptor` + `EncryptionKeyResolver`) | DONE | Streaming chunks, per-chunk MACs, self-describing header, range reads decrypt only overlapping chunks, cross-key `copy` re-encrypts |
| `VerifyingBackend` (BYO `ContentDigester`) | DONE | `writeVerified(key, stream, expectedSize:, expectedDigest:)` stores an object only if its length and digest match: a short, long or wrong stream fails the source at its end (a long one as soon as it goes over), so the inner atomic write keeps nothing and the previous object stays; a typed `ContentVerificationError`. The verified size and digest are recorded in metadata; reads check the recorded length (a torn or truncated object is rejected), `verify(key)` re-hashes. cellar ships no hashing; place it over encryption so the digest is the plaintext's |
| `AccessTrackingBackend`: when and how often an object is read | DONE | Records `cellar.accessedAt` and `cellar.accessCount` in the object's own metadata (the manifest on the web, the sidecar on native) through `patchMetadata`, so `EvictionPolicy.leastRecentlyUsed` and `leastFrequentlyUsed` have something to read. Never changes the bytes or `lastModified`. A read never waits for it and never fails because of it (it runs after the read, failures go to `onError`), and it is throttled per key (default one minute), so the count is the number of throttle windows in which the object was read, not every read. `idle()` waits for pending records; an optional `patcher` makes the record the caller's way (to take a lock it must respect, or to skip when it cannot do so without waiting) |
| `HookedBackend` / `StorageHooks`: application code before and after a call | DONE | `beforeWrite` (returns the options to write with, or throws to veto), `afterWrite`, `beforeDelete` (throws to veto), `afterDelete`, `afterRead` (after `read`, `readRange`, `materialize`, and a `readStream` read to its end), around `write`, `writeStream`, `copy` (as a write of the destination, with empty options), `delete`, `deletePrefix` and the reads. Hooks observe or veto and hold no locks; an `after` hook that throws neither undoes nor fails the call and goes to `onHookError`. `updateMetadata` and `patchMetadata` are not hooked |
| cellar's own metadata keys under `cellar.` | DONE | `cellar.generation`, `cellar.chunkCount`, `cellar.totalSize` (chunked layer) and `cellar.encrypted`, `cellar.originalSize` (encryption layer) replace the unprefixed names, so a caller's own `generation`, `totalSize` or `encrypted` can no longer collide with them and make an object unreadable. Callers pass and read their keys as given and never add the prefix. Objects written by 1.0.0 still read (an object without the layer's marker is read with the old names, and its keys are mapped to the new names for the caller); updating or copying one rewrites it in the new names. The encryption layer writes `cellar.encrypted` on every write (`'false'` for plaintext) so the two cannot be mistaken. **Older cellar reading a new object misreads it**; see the PR |
| The `cellar.` prefix is reserved at the facade | DONE | `Cellar.write`, `writeStream` and `updateMetadata` refuse a caller's own key that starts with `cellar.` (an `ArgumentError`, as a failed future) and ignore the ones cellar returns from `head` (`cellar.encrypted`, `cellar.originalSize`, `cellar.accessedAt`, `cellar.accessCount`, `cellar.contentSize`, `cellar.contentDigest`, `cellar.contentDigestAlgorithm`), so a caller can pass a `head`'s metadata back without error and cannot set them. Layers below the facade, including cellar's own copy functions, are not checked. A test over every decorator stack fails if anything unprefixed of cellar's is stored |
| Compression decorator | WONT_DO | Apps that store compressible data do it in two lines (`gzip.encode` before write) and own the trade; media is already compressed (~0% gain for the main payload class); transparent compression breaks the O(range) `readRange` promise unless cellar grows a block-compression format forever; S3/GCS made the same refusal. One rule to know: compress BEFORE encrypting — ciphertext doesn't compress |

## The facade — `Cellar`

| Capability | Status | Notes |
|---|---|---|
| Three constructors (default / `atPath` / `withBackends`) | DONE | Sync construction, explicit async `open()` |
| Pure-Dart package (no Flutter SDK, no plugins) | DONE | Native roots are caller-supplied (`roots:` / `atPath`) — the core never guesses; Flutter apps route through `cellar_flutter` |
| Named partitions + `PartitionConfig` | DONE | Name grammar validated at construction; `system_` reserved |
| `keyPrefix` tenant scoping, scope-relative results | DONE | Listed keys round-trip into `read()` unchanged |
| Lifecycle (maxBytes / maxAge / wipeOnOpen / runInterval / osManaged) | DONE | Eviction-error resilience via `onEvictionError`; `runLifecycleNow()` on demand; injectable clock |
| Pluggable eviction order, `canEvict`, `evictionGuard`, `onEvicted` | DONE | `EvictionPolicy` orders the objects a partition evicts when over `maxBytes`: `oldestWritten` (default, what cellar always did), `leastRecentlyUsed`, `leastFrequentlyUsed`, or your own subclass; `canEvict` exempts an object (an app's pins); `evictionGuard` wraps each delete so an app can lock and re-check the object first (a pass lists, then deletes by key); `onEvicted` reports. LRU and LFU read `cellar.accessedAt` / `cellar.accessCount` metadata, which nothing writes until access tracking exists; absent, they fall back to `lastModified` |
| Free space on request: `Cellar.freeBytes(bytes, {partition})` | DONE | Evicts at least N bytes from one partition (the default one when omitted) now, in that partition's own `evictionPolicy` and through its `canEvict`, `evictionGuard` and `onEvicted` (told `EvictionReason.freeBytes`), for a write that failed because the device or browser ran out of room. It frees whether or not the partition is over its own cap, and returns what it freed, less than asked when what is left is kept. It frees from one partition, never across several: policies differ between partitions and there is no order across them, so a caller that wants more asks another partition too. A partition with no lifecycle is permanent and is refused with `StateError`; an unknown name throws `ArgumentError`. (An earlier version freed across a `ByteBudget` of several partitions; the budget was removed, since no one used a cap across partitions.) |
| Run the lifecycle by hand: `Cellar.runLifecycleNow({partition})` | DONE | The timer's own pass, on request: expire what is past `maxAge` and evict to each partition's `maxBytes`, in the policy's order and through `canEvict`, `evictionGuard` and `onEvicted`. It already existed as a test hook; it is now documented as public API and takes an optional partition, which runs only that partition's own rules. A name that is not a partition throws `ArgumentError`. It first waits for the passes writes started |
| Reduce one partition to a size: `Cellar.shrinkTo(maxBytes, {partition})` | DONE | Evicts from the partition (the default one when omitted) until it holds at most `maxBytes`, in that partition's own `evictionPolicy` and through its `canEvict`, `evictionGuard` and `onEvicted` (told `EvictionReason.shrinkTo`); returns the bytes freed, less than the target needs when what is left is kept, and 0 when it already fits. A one-off: the configured `maxBytes` is unchanged. It works on a partition that has a policy but no cap, so an application can trim by hand what it does not cap. It reduces one partition, never the whole cellar: policies differ between partitions and there is no order across them. A partition with no lifecycle is permanent data and is refused with `StateError`; a negative size or an unknown name throws `ArgumentError`. A cellar now keeps its lifecycle runner for any partition with a lifecycle, not only one with rules to run on a timer |
| Enforce a cap on write: `UsageLedger`, `LedgerBackend`, `Lifecycle.enforceOnWrite`, `Cellar.settle` | DONE | The timer is the only thing that enforces a cap, so a partition can sit over it for up to `runInterval`, and finding out whether it is over means listing every object (one sidecar read each on disk). `LedgerBackend` keeps a `UsageLedger` (each object's `ObjectInfo` and the total, in memory, built from one listing and kept current by every write, copy, move, import, delete and metadata change through it; never persisted, so there is no second record to disagree after a crash). With `enforceOnWrite: true` on a partition, a write that takes it over its cap starts an eviction pass at once, in the background, in the policy's order and through `canEvict` and `evictionGuard`; a write that leaves it under its cap costs one `head` and no listing, and a pass takes its victims from memory. Passes of one partition run one at a time, the timer's included, and writes that arrive during one are covered by one more. A listing through the ledger is the truth: it corrects the tally for changes made behind the cellar's back, and a listing that overlaps writes does not undo them. The cellar adds its own ledger on top of a partition's stack unless one is already in it (place one beneath the decorators that must see every change). `Cellar.settle` waits for the passes writes started; `close` waits for the one running. Off by default, so a cellar that does not ask behaves as before; `freeBytes` and the budget pass use the ledgers when they are loaded |
| Bytes only: `DataStore`, `DataEntry`, `FileDataStore` (native) | DONE | The data half of a store whose metadata lives in a database (which is a separate package's job). A `DataStore` knows an object's bytes, its length and when it was written, and nothing else: no content type, no caller metadata, no sidecar, so a listing is a directory walk and a `stat` and a write is one flush and one rename. What it keeps from `FileSystemBackend`: atomic writes (temp, `fsync`, rename over the key: the previous object or the whole new one, never a partial), streaming in and out, `readRange`, `importFile` with `move` (a rename on one volume, an atomic copy across volumes, the source deleted only after the object exists) and `materialize` (the object's own path, or a private copy). Keys follow the key grammar, so one that could leave the root is refused. `sweepLeftovers` removes a temp old enough that no write owns it. The web has the same interface over OPFS in a later change; `FileDataStore` is the throwing stub there |
| Cross-partition copy / move / `movePartition` filter | DONE | Streams through, metadata carried |
| `Cellar.move` by rename where the backend can (`MovableBackend`) | DONE | `moveObject(backend, from, to)` renames in one step when the backend offers it (the filesystem backend within a partition, in memory), otherwise copies then deletes, as before; the 13-method contract is unchanged. A moved file is never copied or in two places, keeps its `lastModified`, and a crash leaves it at the source or at the destination (its sidecar is completed at the next open). Chunked and encrypted objects still copy then delete (they have no single record to rename) |
| Materialize with `decrypt` / `exclusive` axes | DONE | Path on native, Blob URL on web; live handles survive deletes |
| `totalSize` / `fileSize` accounting | DONE | |
| Key queries / secondary indexes | WONT_DO | Cellar lists by raw prefix, nothing more — search needs an index, an index needs a schema, and that's a database's job. Keep the query→key mapping in your DB (drift/hive) and fetch bytes here |
| Per-key TTL | WONT_DO | Per-key expiry means a metadata scan (or an index) on every sweep and a second expiry vocabulary beside partitions — cost forever, for a need partitions already answer: give expiring data its own partition (`maxAge`), or key it under a prefix and evict by prefix |
| User-visible file storage (Files app, Downloads) | WONT_DO | A different product with different physics: user-visible files need OS dialogs, permissions, share sheets, and survive-the-app semantics. That's `device_io`'s whole job. Cellar is the app-private store; pipe bytes between them at the app layer |
| Cross-cellar sync | WONT_DO | Sync is a distributed-systems product (conflict resolution, identity, transport, retry) that would dwarf the storage engine and force every consumer to carry it. Cellar stays a local store; sync layers compose ON TOP of the byte contract |

## Infrastructure

| Capability | Status | Notes |
|---|---|---|
| Strict lints + zero-issue analyzer | DONE | `analyze_core.sh` with `--fatal-infos`; suppression comments banned |
| Makefile gates (format / analyze / analyze-floor / platforms / lint-shell / test-guards) | DONE | Shared gate scripts stamped from whuppi/ci |
| Batteries × runners test suite | DONE | 385 VM + 325 real-Chrome executions; shape in `ARCHITECTURE.md`, the test-architecture section |
| Runnable pure-Dart example (`example/main.dart`) | DONE | Full lifecycle as a CLI run; CI runs it (int) and its `dart compile exe` build (verify) per OS; the 7-tab Flutter showcase (journeys + smoke) lives with `cellar_flutter` |
| CI via the shared workflow repo | BUILDING | Stock single-package callers (fast PR gate + label-triggered full-test + release lanes); first real run happens at repo go-live |
| Repo go-live (GitHub whuppi/cellar, branch protection, release train) | DONE | Live: dev (default) + prod, device_io-parity protection (2 approvals + codeowners + the three required checks), dev/prod environments (prod release gated on maintainer review), labels seeded, maintainer + slopfairy team access. cellar_flutter is its own live repo pinning this one as a submodule |
| Publish to pub.dev | PLANNED | Maintainer-gated; plausibly clears the publication bar (cellar_flutter publishes from its own repo) |
| README banner image | DONE | Dark/light `<picture>` pair in `assets/` with the pub.dev flatten comment |
