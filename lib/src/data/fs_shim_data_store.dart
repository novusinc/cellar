import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/key_validation.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/data/backup_excludable.dart';
import 'package:cellar/src/data/data_entry.dart';
import 'package:cellar/src/data/data_store.dart';
import 'package:cellar/src/data/fs_shim_host.dart';
import 'package:cellar/src/data/fs_shim_platform.dart';
import 'package:cellar/src/data/key_order.dart';
import 'package:cellar/src/data/staged_object.dart';
import 'package:fs_shim/fs.dart' as fs;

/// A [DataStore] over `fs_shim`'s portable file system: **one implementation for devices and
/// browsers**. The key is the path under a root folder and an object is one file.
///
/// A write is atomic by `FileDataStore`'s protocol: the bytes go to a temp file beside the
/// key, are flushed, and are renamed over the key only when complete, so a reader (or a
/// crash) sees the previous object or the whole new one. A temp that a crash left is inert:
/// listings skip it and [sweepLeftovers] removes it once it is old.
///
/// What the file API has no call for (durable names, backup exclusion, a file to hand out)
/// is the [FsShimPlatform]'s. In a browser the bytes are written through a worker and never
/// with `createWritable`, which in Safari leaves a copy of every file written on disk; a
/// browser that cannot host the store says so in [isSupported].
///
/// A file path ([stageFile], [importFile], [returnStaged]) is a device's, and in a browser
/// one of the origin-private file system: what was written there is moved in, not copied.
class FsShimDataStore with DisposeGuard implements DataStore, BackupExcludable {
  /// A store of the files under [root] in this platform's file system: a directory on a
  /// device, a `/`-separated path in the origin-private file system in a browser.
  /// [osBackup] false keeps the directory out of the platform's backup, where there is one,
  /// from the first write.
  factory FsShimDataStore(String root, {bool osBackup = true}) {
    final host = fsShimHost();
    return FsShimDataStore.over(
      host.fileSystem,
      root,
      platform: host.platform,
      osBackup: osBackup,
    );
  }

  /// A store in one of `fs_shim`'s browser file systems: the origin-private one, or, for a
  /// browser without that (a private window), its IndexedDB one (`newFileSystemWeb`). The
  /// same store either way; over IndexedDB a file handed out is read whole into memory.
  FsShimDataStore.inBrowser(fs.FileSystem fileSystem, String root)
    : this.over(fileSystem, root, platform: fsShimBrowserPlatform(fileSystem));

  /// A store in a file system of the caller's, with [_platform] for what it has no call for.
  FsShimDataStore.over(
    this._fs,
    this._root, {
    required this._platform,
    this._osBackup = true,
  });

  /// Whether this platform can host a store: always on a device, and in a browser with the
  /// origin-private file system in a secure context and a file handle that can be renamed.
  static bool get isSupported => fsShimSupported;

  /// Marks the temp file of a write in progress, as in the other stores.
  static const String writeTempSuffix = '.cellar_write.';

  /// The folder, inside the root, that staged objects wait in. A segment of a key cannot
  /// begin with a dot, so no key names it or anything in it.
  static const String stagedDirectory = '.cellar_staged';

  /// How many files a listing `stat`s at once.
  static const int _listConcurrency = 16;

  /// `ENOSPC`: a full disk or browser quota, for which `fs_shim` names no constant.
  static const int _statusNoSpace = 28;

  static final RegExp _stagedId = RegExp(r'^[0-9]+-[0-9a-f]+$');
  static final Random _random = Random.secure();

  final fs.FileSystem _fs;
  final String _root;
  final FsShimPlatform _platform;
  final bool _osBackup;
  bool _backupApplied = false;

  @override
  String get disposeLabel => 'FsShimDataStore';

  @override
  bool get excludedFromBackup => !_osBackup;

  // ── Paths ──

  fs.File _file(String key) {
    validateKey(key);
    return _fs.file('$_root/$key');
  }

  /// Path separators differ on Windows, keys never do.
  String _keyForm(String path) => path.replaceAll('\\', '/');

  String get _stagedPath => '$_root/$stagedDirectory';

  /// The file of the staged object [id]. The id is checked so that it cannot name anything
  /// outside the staged folder.
  fs.File _stagedFile(String id) {
    if (!_stagedId.hasMatch(id)) {
      throw ArgumentError.value(id, 'id', 'is not the id of a staged object');
    }
    return _fs.file('$_stagedPath/$id');
  }

  /// A random name part, so that two writes made at once never share a file.
  String _token() => [
    for (var i = 0; i < 4; i++) _random.nextInt(0x100000000).toRadixString(16),
  ].join();

  /// As the store opens: a folder that is there takes the current setting at once.
  /// One that is not made yet holds nothing, and gets it with the first write, so
  /// that opening makes no folder.
  Future<void> _applyBackupToExisting() async {
    if (await _fs.directory(_root).exists()) await _ensureBackupAttribute();
  }

  Future<void> _ensureBackupAttribute() async {
    if (_backupApplied) return;
    _backupApplied = true;
    try {
      if (_osBackup) return await _platform.removeOwnBackupExclusion(_root);
      await _platform.createFolder(_root);
      await _platform.excludeFromBackup(_root);
    } on Exception {
      // Best-effort: a write is never failed because the flag could not be set.
    }
  }

  // ── Errors ──

  /// [body], with a full disk or quota as cellar's typed error.
  Future<T> _writing<T>(String key, Future<T> Function() body) async {
    try {
      return await body();
    } on fs.FileSystemException catch (e) {
      if (e.status == _statusNoSpace) throw QuotaExceededError(key, cause: e);
      rethrow;
    }
  }

  /// [body] on the object at [key], with a missing one as cellar's typed error.
  Future<T> _reading<T>(
    String key,
    Future<T> Function(fs.File file) body,
  ) async {
    final file = _file(key);
    if (!await file.exists()) throw FileNotFoundError(key);
    try {
      return await body(file);
    } on Exception {
      // Removed since: the kind of error varies, so existence decides.
      if (!await file.exists()) throw FileNotFoundError(key);
      rethrow;
    }
  }

  Future<void> _discard(String path) async {
    try {
      await _platform.deleteFile(path);
    } on Exception {
      // Inert: listings skip it and sweepLeftovers reaps it.
    }
  }

  // ── Write ──

  /// Streams [bytes] into [file] and makes them durable, pausing the source while the sink
  /// is behind.
  Future<void> _fill(
    fs.File file,
    Stream<List<int>> bytes,
    void Function(int written)? onProgress,
  ) async {
    final sink = file.openWrite();
    var written = 0;
    try {
      await sink.addStream(
        bytes.map((chunk) {
          written += chunk.length;
          onProgress?.call(written);
          return chunk;
        }),
      );
      await sink.close();
    } on Object {
      try {
        await sink.close();
      } on Exception {
        // The sink may already be broken; deleting the file is what matters.
      }
      rethrow;
    }
    await _platform.flushFile(file.path);
  }

  Future<void> _fillBytes(fs.File file, Uint8List bytes) =>
      file.writeAsBytes(bytes, flush: true);

  /// Writes the object at [key] atomically: [fill] writes the whole content into a temp
  /// beside it, and only then is the temp renamed over it. If a step fails, the temp is
  /// removed and the key is as it was.
  Future<void> _commit(
    String key,
    Future<void> Function(fs.File temp) fill,
  ) async {
    final dest = _file(key);
    await _ensureBackupAttribute();
    await _platform.createFolder(dest.parent.path);
    final temp = _fs.file('${dest.path}$writeTempSuffix${_token()}');
    try {
      await _writing(key, () async {
        await fill(temp);
        await _platform.renameOver(temp.path, dest.path);
      });
    } on Object {
      await _discard(temp.path);
      rethrow;
    }
  }

  @override
  Future<void> write(String key, Uint8List bytes) async {
    checkNotDisposed();
    await _commit(key, (temp) => _fillBytes(temp, bytes));
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> bytes, {
    void Function(int written)? onProgress,
  }) async {
    checkNotDisposed();
    await _commit(key, (temp) => _fill(temp, bytes, onProgress));
  }

  // ── Read ──

  @override
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    final file = _file(key);
    if (!await file.exists()) throw FileNotFoundError(key);
    yield* file.openRead();
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    return _reading(key, (file) => file.readAsBytes());
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    return _reading(key, (file) async {
      final size = (await file.stat()).size;
      if (start >= size || length == 0) return Uint8List(0);
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in file.openRead(
        start,
        min(start + length, size),
      )) {
        bytes.add(chunk);
      }
      return bytes.takeBytes();
    });
  }

  @override
  Future<DataEntry?> stat(String key) async {
    checkNotDisposed();
    final stat = await _file(key).stat();
    if (stat.type != fs.FileSystemEntityType.file) return null;
    return DataEntry(
      key: key,
      size: stat.size,
      modified: stat.modified.toUtc(),
    );
  }

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    return _file(key).exists();
  }

  // ── Delete ──

  @override
  Future<void> delete(String key) async {
    checkNotDisposed();
    await _platform.deleteFile(_file(key).path);
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    validatePrefix(prefix);
    // A prefix ending in '/' is exactly a folder and what is below it.
    if (prefix.endsWith('/')) {
      await _platform.deleteFolder('$_root/$prefix');
      return;
    }
    // Otherwise it is a raw string prefix: the object named by it, the folder of that name
    // and every sibling that shares the partial segment. An empty one takes the children,
    // never the root, which carries the platform's attributes.
    final parent = _folderOf(prefix);
    if (!await parent.exists()) return;
    final fullPrefix = _keyForm('$_root/$prefix');
    for (final entity in await parent.list(followLinks: false).toList()) {
      final path = _keyForm(entity.path);
      // What is staged is not an object: it is its caller's, not this prefix's.
      if (path.endsWith('/$stagedDirectory')) continue;
      if (!path.startsWith(fullPrefix)) continue;
      if (entity is fs.Directory) {
        await _platform.deleteFolder(entity.path);
      } else {
        await _platform.deleteFile(entity.path);
      }
    }
  }

  // ── List ──

  /// The deepest folder that holds every key beginning with [prefix].
  fs.Directory _folderOf(String prefix) => _fs.directory(
    '$_root/${prefix.substring(0, prefix.lastIndexOf('/') + 1)}',
  );

  bool _isObject(String path) =>
      !_platform.isTombstone(path) &&
      !path.contains(writeTempSuffix) &&
      !path.contains('/$stagedDirectory/');

  /// The entries of the objects at [keys], a few `stat`ed at once.
  Future<List<DataEntry>> _entriesOf(List<String> keys) async {
    final entries = <DataEntry>[];
    for (var i = 0; i < keys.length; i += _listConcurrency) {
      final batch = keys.skip(i).take(_listConcurrency).toList();
      final stats = await Future.wait([
        for (final key in batch) _fs.file('$_root/$key').stat(),
      ]);
      for (var n = 0; n < batch.length; n++) {
        // A file deleted between the walk and the stat is simply not there.
        if (stats[n].type != fs.FileSystemEntityType.file) continue;
        entries.add(
          DataEntry(
            key: batch[n],
            size: stats[n].size,
            modified: stats[n].modified.toUtc(),
          ),
        );
      }
    }
    return entries;
  }

  @override
  Future<List<DataEntry>> list(String prefix) async {
    checkNotDisposed();
    validatePrefix(prefix);
    final parent = _folderOf(prefix);
    if (!await parent.exists()) return [];
    final fullPrefix = _keyForm('$_root/$prefix');
    final rootLength = _keyForm('$_root/').length;
    final keys = <String>[];
    await for (final entity in parent.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! fs.File) continue;
      final path = _keyForm(entity.path);
      if (path.startsWith(fullPrefix) && _isObject(path)) {
        keys.add(path.substring(rootLength));
      }
    }
    return _entriesOf(keys);
  }

  @override
  Stream<DataEntry> listInOrder({String prefix = '', String? after}) async* {
    checkNotDisposed();
    validatePrefix(prefix);
    final cut = prefix.lastIndexOf('/') + 1;
    yield* _walkInOrder(prefix.substring(0, cut), prefix.substring(cut), after);
  }

  /// The objects in the folder [path] and below it, whose names in the folder itself begin
  /// with [partial], in the order of the keys (see `key_order.dart`).
  Stream<DataEntry> _walkInOrder(
    String path,
    String partial,
    String? after,
  ) async* {
    final folder = _fs.directory('$_root/$path');
    if (!await folder.exists()) return;
    // The folder's names only: not the listing's entities, each with its whole path.
    final entries = <KeyOrderEntry>[];
    try {
      await for (final entity in folder.list(followLinks: false)) {
        final name = _fs.path.basename(entity.path);
        // A name that begins with a dot is never a key (staged objects, and the like).
        if (name.startsWith('.') || !name.startsWith(partial)) continue;
        if (entity is fs.Directory) {
          entries.add(KeyOrderEntry(name, isFolder: true));
        } else if (entity is fs.File && _isObject(name)) {
          entries.add(KeyOrderEntry(name, isFolder: false));
        }
      }
    } on fs.FileSystemException catch (e) {
      // Removed (its prefix deleted) after its parent was read: nothing is in it.
      if (e.status != fs.FileSystemException.statusNotFound) rethrow;
      return;
    }
    entries.sort(KeyOrderEntry.compare);
    // The files between two folders are looked at together and handed out in order.
    final run = <String>[];
    for (final entry in entries) {
      if (entry.isFolder) {
        final folderKey = '$path${entry.name}/';
        if (!folderHasKeysAfter(folderKey, after)) continue;
        yield* Stream.fromIterable(await _entriesOf(run));
        run.clear();
        yield* _walkInOrder(folderKey, '', afterWithin(folderKey, after));
      } else {
        final key = '$path${entry.name}';
        if (after == null || key.compareTo(after) > 0) run.add(key);
      }
    }
    yield* Stream.fromIterable(await _entriesOf(run));
  }

  // ── A write in two steps ──

  /// A fresh file in the staged folder, named by the microsecond it was made and a token.
  Future<(String, fs.File)> _newStaged() async {
    await _ensureBackupAttribute();
    await _platform.createFolder(_stagedPath);
    final id = '${DateTime.now().toUtc().microsecondsSinceEpoch}-${_token()}';
    return (id, _stagedFile(id));
  }

  Future<StagedObject> _staged(String id, fs.File file) async {
    final stat = await file.stat();
    return StagedObject(
      id: id,
      size: stat.size,
      modified: stat.modified.toUtc(),
    );
  }

  /// Makes a staged object from what [fill] writes; nothing is left if it fails. Its name is
  /// on the disk when this returns, before a record anywhere names it.
  Future<StagedObject> _stageWith(
    Future<void> Function(fs.File file) fill,
  ) async {
    final (id, file) = await _newStaged();
    try {
      await _writing(id, () async {
        await fill(file);
        await _platform.syncFolder(_stagedPath);
      });
    } on Object {
      await _discard(file.path);
      rethrow;
    }
    return _staged(id, file);
  }

  @override
  Future<StagedObject> stage(
    Stream<List<int>> bytes, {
    void Function(int written)? onProgress,
  }) async {
    checkNotDisposed();
    return _stageWith((file) => _fill(file, bytes, onProgress));
  }

  @override
  Future<StagedObject> stageBytes(Uint8List bytes) async {
    checkNotDisposed();
    return _stageWith((file) => _fillBytes(file, bytes));
  }

  void _requireFilePaths() {
    if (!_platform.hasFilePaths) {
      throw UnsupportedError('there are no file paths here');
    }
  }

  /// The outside file at [path], which must exist.
  Future<fs.File> _outside(String path) async {
    _requireFilePaths();
    final file = _fs.file(path);
    if (!await file.exists()) throw FileNotFoundError(path);
    return file;
  }

  Future<void> _copyDurably(fs.File source, fs.File to) async {
    await source.copy(to.path);
    await _platform.flushFile(to.path);
  }

  @override
  Future<StagedObject> stageFile(String path, {bool move = false}) async {
    checkNotDisposed();
    final source = await _outside(path);
    if (move) {
      final (id, file) = await _newStaged();
      if (await _platform.tryRenameOver(source.path, file.path)) {
        return _staged(id, file);
      }
    }
    final staged = await _stageWith((file) => _copyDurably(source, file));
    // The source goes only now that the copy is whole.
    if (move) await _platform.deleteFile(source.path);
    return staged;
  }

  @override
  Future<bool> promote(String id, String key) async {
    checkNotDisposed();
    final staged = _stagedFile(id);
    final dest = _file(key);
    if (!await staged.exists()) return false;
    await _platform.createFolder(dest.parent.path);
    try {
      // Atomic: the key holds the previous object or the whole new one.
      await _platform.renameOver(staged.path, dest.path);
    } on Exception {
      // Another promotion of the same object got there first: that is a promotion done.
      if (!await staged.exists()) return false;
      rethrow;
    }
    return true;
  }

  @override
  Future<void> discardStaged(String id) async {
    checkNotDisposed();
    await _platform.deleteFile(_stagedFile(id).path);
  }

  @override
  Future<void> returnStaged(String id, String path) async {
    checkNotDisposed();
    _requireFilePaths();
    final staged = _stagedFile(id);
    if (!await staged.exists()) throw FileNotFoundError(id);
    if (await _platform.tryRenameOver(staged.path, path)) return;
    // Another volume: copy it out, and let go of the staged one only when that is whole
    // and on the disk (it may be the only copy).
    await _copyDurably(staged, _fs.file(path));
    await _platform.syncFolder(_fs.path.dirname(path));
    await _platform.deleteFile(staged.path);
  }

  @override
  Future<bool> isStaged(String id) async {
    checkNotDisposed();
    return _stagedFile(id).exists();
  }

  @override
  Future<List<StagedObject>> listStaged() async {
    checkNotDisposed();
    await _applyBackupToExisting();
    final folder = _fs.directory(_stagedPath);
    if (!await folder.exists()) return [];
    final staged = <StagedObject>[];
    await for (final entity in folder.list(followLinks: false)) {
      if (entity is! fs.File) continue;
      final id = _fs.path.basename(entity.path);
      if (!_stagedId.hasMatch(id)) continue;
      final stat = await entity.stat();
      // One promoted or discarded between the walk and the stat is simply not there.
      if (stat.type != fs.FileSystemEntityType.file) continue;
      staged.add(
        StagedObject(id: id, size: stat.size, modified: stat.modified.toUtc()),
      );
    }
    return staged;
  }

  // ── Import ──

  @override
  Future<void> importFile(String key, String path, {bool move = false}) async {
    checkNotDisposed();
    final dest = _file(key);
    await _ensureBackupAttribute();
    final source = await _outside(path);
    if (await dest.exists() &&
        await _platform.isSameFile(source.path, dest.path)) {
      throw ArgumentError.value(
        path,
        'path',
        'is the file already stored at "$key"',
      );
    }
    await _platform.createFolder(dest.parent.path);
    // Same volume: the file itself becomes the object, no bytes are copied.
    if (move && await _platform.tryRenameOver(source.path, dest.path)) return;
    await _commit(key, (temp) => _copyDurably(source, temp));
    // The source goes only now that the object exists.
    if (move) await _platform.deleteFile(source.path);
  }

  // ── Materialize and housekeeping ──

  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool exclusive = false,
  }) async {
    checkNotDisposed();
    return _reading(
      key,
      (file) => _platform.materialize(file.path, key, exclusive: exclusive),
    );
  }

  @override
  Future<void> sweepLeftovers({
    Duration olderThan = const Duration(minutes: 1),
  }) async {
    checkNotDisposed();
    await _applyBackupToExisting();
    final root = _fs.directory(_root);
    if (!await root.exists()) return;
    await _platform.sweepTombstones(_root);
    final cutoff = DateTime.now().toUtc().subtract(olderThan);
    final temps = await root
        .list(recursive: true, followLinks: false)
        .where((e) => e is fs.File && e.path.contains(writeTempSuffix))
        .toList();
    for (final entity in temps) {
      try {
        final stat = await entity.stat();
        if (stat.type == fs.FileSystemEntityType.file &&
            stat.modified.toUtc().isBefore(cutoff)) {
          await _platform.deleteFile(entity.path);
        }
      } on Exception {
        // Best-effort: what it cannot handle is left, never a failed open.
      }
    }
  }

  @override
  Future<void> dispose() async {
    markDisposed();
  }
}
