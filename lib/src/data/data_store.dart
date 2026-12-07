import 'dart:typed_data';

import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/data/data_entry.dart';
import 'package:cellar/src/data/staged_object.dart';

/// A flat store of **bytes only**: a key names an object, and the store knows its length and
/// when it was written, and nothing else. No content type, no caller metadata, no record of
/// how often it is used: that is the metadata store's job, so a listing costs a directory
/// walk and a `stat` and never a second file per object.
///
/// What it keeps from the file system backend: **a write is atomic** (the previous object or
/// the whole new one is at the key, whatever kills the process), bytes **stream** in and out,
/// a range can be read without the rest, and a file can be **adopted by rename**
/// ([importFile]) without copying it.
///
/// It is the data half of a store whose records live elsewhere, so it does not decide what a
/// key means and does not evict. A key follows cellar's key grammar; one that could leave the
/// store's root is refused.
///
/// **A write in two steps, for a store that keeps its records in a database.** [stage] puts
/// the bytes in the store without making them an object: nothing lists them and no key
/// reads them. [promote] makes a staged object the object at a key, atomically. Between the
/// two the caller commits its record of the object, together with a note that the promotion
/// is owed; if the process dies before the promotion, the note says to do it at the next
/// open, and the staged bytes are still there to do it with. So a record never describes
/// bytes that were lost, and bytes that never got a record are found in one small place
/// ([listStaged]) and not by walking the whole store.
abstract interface class DataStore {
  /// Writes [bytes] at [key], replacing what is there, atomically.
  Future<void> write(String key, Uint8List bytes);

  /// Writes what [bytes] yields at [key], replacing what is there, atomically: a stream
  /// that fails part-way leaves the previous object (or none) and no readable partial one.
  /// [onProgress] is told the bytes written so far.
  Future<void> writeStream(
    String key,
    Stream<List<int>> bytes, {
    void Function(int written)? onProgress,
  });

  /// The object's bytes as a stream. Throws `FileNotFoundError` when there is none.
  Stream<List<int>> readStream(String key);

  /// The whole object. Throws `FileNotFoundError` when there is none.
  Future<Uint8List> read(String key);

  /// [length] bytes of the object from [start], without reading the rest (fewer when the
  /// object ends first). Throws `FileNotFoundError` when there is none.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  });

  /// The size and write time of the object at [key], or null when there is none.
  Future<DataEntry?> stat(String key);

  /// Whether an object is stored at [key].
  Future<bool> exists(String key);

  /// Removes the object at [key]. Harmless when there is none.
  Future<void> delete(String key);

  /// Removes every object whose key starts with [prefix] (an empty prefix removes all of
  /// them, and leaves the store's root in place).
  Future<void> deletePrefix(String prefix);

  /// Every object whose key starts with [prefix], with its size and write time. Reads no
  /// object's bytes. What a crash left half-written is not listed.
  Future<List<DataEntry>> list(String prefix);

  /// The same objects as [list], **in the order of the keys** (the order of strings,
  /// which is a database's), and only those whose key comes after [after] when it is
  /// given. It streams a folder at a time: a folder's names are read, sorted and walked,
  /// and a folder below is read when it is reached, so what it holds is the names of the
  /// folders on the way down, never the whole listing; and a folder whose keys all come
  /// before [after] is not read at all. For a walk of the objects beside something kept
  /// in the same order (a database's records), and one that takes up where it stopped.
  Stream<DataEntry> listInOrder({String prefix = '', String? after});

  // ── A write in two steps ──

  /// Writes what [bytes] yields into the store as a staged object, which is not at any key:
  /// [list] does not show it and [deletePrefix] leaves it alone. A stream that fails
  /// part-way leaves nothing staged. [onProgress] is told the bytes written so far.
  Future<StagedObject> stage(
    Stream<List<int>> bytes, {
    void Function(int written)? onProgress,
  });

  /// [stage] for bytes already in memory.
  Future<StagedObject> stageBytes(Uint8List bytes);

  /// Stages the file at [path]. With [move] the file itself becomes the staged object when
  /// a rename is possible (the same volume), so no bytes are copied; when it is not, it is
  /// copied in and the source deleted once the copy is whole. Without [move] it is copied
  /// and left where it was. A store with no file paths refuses it (`OpfsDataStore`;
  /// `FsShimDataStore` in a browser takes a path of the origin-private file system).
  Future<StagedObject> stageFile(String path, {bool move = false});

  /// Makes the staged object [id] the object at [key], replacing what is there,
  /// atomically. Returns false, and changes nothing, when there is no such staged object:
  /// it was promoted already, or discarded. So a promotion can be repeated safely.
  Future<bool> promote(String id, String key);

  /// Removes the staged object [id]. Harmless when there is none.
  Future<void> discardStaged(String id);

  /// Moves the staged object [id] out of the store to [path], the reverse of a [stageFile]
  /// with `move`: for a caller whose record could not be committed, so that the file it
  /// was given is not lost. Where there are no file paths it is unsupported.
  Future<void> returnStaged(String id, String path);

  /// Whether [id] is still staged.
  Future<bool> isStaged(String id);

  /// Every staged object: what was staged and neither promoted nor discarded, by this
  /// process or by one that died. Never many, since a staged object lives only between its
  /// bytes arriving and its record being committed.
  Future<List<StagedObject>> listStaged();

  // ── Adopting a file in one step ──

  /// Adopts the file at [path] as the object at [key]. With [move] the file is renamed into
  /// place when the rename is possible (the same volume), so no bytes are copied; when it is
  /// not, the file is copied in atomically and the source deleted only after the object exists.
  /// Without it the file is copied and left where it was.
  Future<void> importFile(String key, String path, {bool move = false});

  /// A handle to the object for code that wants a file: a path on native. With [exclusive]
  /// the handle is a private copy the caller may change; release it when done.
  Future<MaterializedFile> materialize(String key, {bool exclusive = false});

  /// Removes what an interrupted write left behind: a temp file older than the grace period,
  /// so a write in progress (this process's, or another's) is never touched. Call it when the
  /// store is opened. Best-effort: what it cannot delete is left. **Staged objects are not
  /// touched:** whether one is still owed to a record is its caller's to know
  /// ([listStaged], [discardStaged]).
  Future<void> sweepLeftovers({
    Duration olderThan = const Duration(minutes: 1),
  });

  /// Lets go of the store. Using it afterwards fails.
  Future<void> dispose();
}
