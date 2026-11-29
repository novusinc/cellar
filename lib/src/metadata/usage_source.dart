import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/decorators/forwarding/forwarding_backend.dart';
import 'package:cellar/src/metadata/eviction_order.dart';

/// Told that something under a prefix was added or became larger, with the bytes the
/// prefix holds now. Runs inside the write that caused it, so it must return at once
/// and must not throw; start the work it implies and let that run on its own.
typedef UsageGrowthListener = void Function(int bytes);

/// What a backend offers when it knows what it holds without listing it: how many
/// bytes, and which objects to evict first.
///
/// A cap on a partition needs one number, "how many bytes are in it", and an order to
/// evict in. From a backend that only stores objects, the one way to get either is to
/// list every object (on a disk, one sidecar read each). A backend that keeps its own
/// tally, a `LedgerBackend` in memory or a metadata database, implements this, and the
/// lifecycle uses it wherever it finds one in a partition's stack ([usageSourceOf]):
/// for the cap check on write, `Cellar.freeBytes`, `Cellar.shrinkTo`,
/// `Cellar.runLifecycleNow` and the timer's pass. A backend without it is listed, as
/// it always was.
///
/// Every key here is the **backend's** key, with the cellar's `keyPrefix` on it, and
/// `prefix` says which of them are asked about; the cellar strips the prefix itself.
///
/// A source that cannot answer yet (a ledger that has not been loaded) answers null,
/// and the lifecycle lists instead, which is what loads it.
abstract interface class UsageSource {
  /// The bytes held by the objects whose key starts with [prefix], or null when this
  /// source cannot say yet.
  Future<int?> bytesUnder(String prefix);

  /// The objects whose key starts with [prefix], in [order] (the first is evicted
  /// first; a tie is broken by key), after skipping the first [skip] and at most
  /// [limit] of them (all of them when null). Null when this source cannot say yet.
  ///
  /// [skip] is how a pass walks past what the application keeps (`canEvict`) without
  /// reading it again: an object that was kept stays where it is in the order.
  Future<List<ObjectInfo>?> candidates(
    String prefix, {
    required EvictionOrder order,
    int? limit,
    int skip = 0,
  });

  /// Calls [listener] whenever the bytes under [prefix] grow, until the returned
  /// function is called. Not told while [bytesUnder] would answer null.
  void Function() addGrowthListener(
    String prefix,
    UsageGrowthListener listener,
  );

  /// Brings what this source holds under [prefix] into line with the storage beneath
  /// it, for whatever changed there behind its back (another tab, another process,
  /// the OS clearing a cache folder). A source that is itself the truth has nothing to
  /// do. A source that has not been loaded is loaded by this.
  ///
  /// The timer's pass calls it first, so a partition is put right at least that often.
  Future<void> reconcile(String prefix);

  /// The object at [key] is gone from the storage beneath, whatever this source
  /// believed: drop what it holds for it, so it stops counting against a cap and is not
  /// offered as a candidate again. The lifecycle calls it for an object it tried to
  /// evict and found already gone.
  Future<void> forget(String key);
}

/// The first [UsageSource] in [backend]'s stack, looking down through decorators, or
/// null when no layer offers one.
UsageSource? usageSourceOf(StorageBackend backend) {
  var current = backend;
  while (true) {
    if (current is UsageSource) return current as UsageSource;
    if (current is! ForwardingBackend) return null;
    current = current.inner;
  }
}
