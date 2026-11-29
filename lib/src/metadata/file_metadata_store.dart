import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/data/data_entry.dart';
import 'package:cellar/src/metadata/eviction_order.dart';
import 'package:cellar/src/metadata/repair_report.dart';

/// The database that holds one record per stored object: its key, size, content type,
/// times, use counts and the caller's own metadata. For a store whose bytes live
/// elsewhere (a `DataStore`), it is the source of truth for everything about an object
/// except its bytes, and the object exists if and only if its record does.
///
/// It is not a `StorageBackend`, and does not change what one is: a package that
/// implements this one composes it with a `DataStore` into a backend, and that backend
/// offers the `UsageSource` capability from this store's partition view, so the
/// lifecycle's questions ("how many bytes", "what goes first") are queries here and not
/// listings. cellar's core has no implementation of this interface; the package that
/// has one tests it.
///
/// **One record per object, in one partition.** A store holds every partition of one
/// cellar, and each record carries its `partition`; the identity of a record is the pair
/// (partition, key). A move across partitions is one transaction.
///
/// **A write puts the bytes down first, and the record is the commit.** [commit] is
/// called once the bytes are in place: it writes the record and updates the partition's
/// total in one transaction. A crash between leaves a file with no record, which a
/// repair finds; a delete is the reverse, the record and the total first, then the
/// bytes.
///
/// **The fields eviction needs belong to the store, not to the caller:** `size`,
/// `lastModified` (when the bytes were last written), the last use and how often, and
/// the later of written and read, which the orders below sort by. They are shown to
/// the caller in `ObjectInfo` as `cellar.accessedAt` and `cellar.accessCount`, so the
/// existing `EvictionPolicy` values work unchanged.
abstract interface class FileMetadataStore {
  /// The record of [key] in [partition], or null when there is none.
  Future<ObjectInfo?> get(String partition, String key);

  /// The records of [partition] whose key starts with [prefix], in no particular
  /// order. No object's bytes are read.
  Future<List<ObjectInfo>> list(String partition, String prefix);

  /// Writes [info] as the record of its key in [partition], and updates the
  /// partition's total, in one transaction. Replaces a record that is there.
  Future<void> commit(String partition, ObjectInfo info);

  /// Removes the record of [key] in [partition], and takes its size off the total, in
  /// one transaction. A key with no record is not an error.
  Future<void> remove(String partition, String key);

  /// Removes the records of every key in [partition] that starts with [prefix], and
  /// takes their sizes off the total, in one transaction.
  Future<void> removePrefix(String partition, String prefix);

  /// Changes the caller's metadata of [key] in [partition]: each entry of [changes] is
  /// set, and a null value removes the key. Throws when there is no such record.
  Future<void> patch(
    String partition,
    String key,
    Map<String, String?> changes,
  );

  /// The bytes held by the records of [partition] under [prefix], or by every
  /// partition when [partition] is null. From the totals the store keeps, not by
  /// adding up records, when the prefix is empty.
  Future<int> totalBytes({String? partition, String prefix = ''});

  /// The records of [partitions] under [prefix], in [order] (the first is evicted
  /// first; a tie is broken by key), after skipping the first [skip] and at most
  /// [limit] of them. Served from an index for every [EvictionOrder].
  Future<List<ObjectInfo>> candidates({
    required Set<String> partitions,
    String prefix = '',
    required EvictionOrder order,
    required int limit,
    int skip = 0,
  });

  /// Notes that [key] in [partition] was used at [at]: its last use moves to [at] if
  /// that is later, and its use count goes up. The store throttles this itself (one
  /// write for an object in a window, however often it is read), and a use of a key
  /// with no record is ignored. Never throws for a use that could not be recorded: a
  /// read must not fail for it.
  Future<void> noteUse(String partition, String key, DateTime at);

  /// Brings the records of [partition] in sync with its bytes: [dataListing] is every
  /// object the partition's data store holds, **in the order of the keys**, so that a
  /// store can walk the files and its records together in one pass and take up, another
  /// time, after the last key it dealt with. A file with no record gets one (its key,
  /// size and written time from the file, and the rest from the latest snapshot where
  /// there is one), and a record with no file is removed. It changes only what differs:
  /// a repair, not a reload. Runs when the database is missing, reset or unreadable,
  /// and may be called at any time.
  ///
  /// It takes one partition because each partition has its own data store (its own
  /// folder, with its own backup and OS-cache rules), so no listing covers them all.
  Future<RepairReport> repair(String partition, Stream<DataEntry> dataListing);
}
