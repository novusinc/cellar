// SPIKE (novus unified-file-cache, phase AI): a `DataStore` over `fs_shim`'s portable file
// system, to learn whether one implementation can replace `FileDataStore` (dart:io) and
// `OpfsDataStore` (browser). Not offered upstream.

import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/key_validation.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/data/data_entry.dart';
import 'package:cellar/src/data/data_store.dart';
import 'package:cellar/src/data/key_order.dart';
import 'package:cellar/src/data/staged_object.dart';
import 'package:fs_shim/fs.dart' as fs;

/// What the portable file API does not offer, which each platform has to supply.
abstract interface class FsShimPlatform {
  /// Whether a file outside the store can be named by a path (false in a browser).
  bool get hasFilePaths;

  /// Makes the file's bytes durable (an `fsync`).
  Future<void> flushFile(String path);

  /// Makes the names in a folder durable.
  Future<void> syncFolder(String path);

  /// Keeps the folder out of the platform's backup.
  Future<void> excludeFromBackup(String path);

  /// Renames [from] over [to] atomically.
  Future<void> renameOver(String from, String to);

  /// Removes the file, also one something has open. Harmless when there is none.
  Future<void> deleteFile(String path);

  /// Whether both paths are the same file.
  Future<bool> isSameFile(String first, String second);

  /// A handle for code that wants a file: a path, or an object URL and a `Blob`.
  Future<MaterializedFile> materialize(
    String path,
    String key, {
    required bool exclusive,
  });
}

/// `fs_shim`'s status for a full disk or quota.
const int _statusNoSpace = 28;

/// A [DataStore] over an `fs_shim` [fs.FileSystem]: the key is the path under a root folder
/// and an object is one file. The write protocol is `FileDataStore`'s (a temp beside the key,
/// flushed, renamed over it).
class FsShimDataStore with DisposeGuard implements DataStore {
  /// A store of the files under [_root] in [_fs].
  FsShimDataStore(
    this._fs,
    this._root, {
    required FsShimPlatform platform,
    bool osBackup = true,
  }) : _platform = platform,
       _osBackup = osBackup;

  /// Marks the temp file of a write in progress.
  static const String writeTempSuffix = '.cellar_write.';

  /// The folder staged objects wait in.
  static const String stagedDirectory = '.cellar_staged';

  /// How many files a listing `stat`s at once.
  static const int _listConcurrency = 16;

  static final RegExp _stagedId = RegExp(r'^[0-9]+-[0-9a-f]+$');
  static final Random _random = Random.secure();

  final fs.FileSystem _fs;
  final String _root;
  final FsShimPlatform _platform;
  final bool _osBackup;
  bool _backupApplied = false;

  @override
  String get disposeLabel => 'FsShimDataStore';

  // ── Paths ──

  fs.File _file(String key) {
    validateKey(key);
    return _fs.file('$_root/$key');
  }

  String _keyForm(String path) => path.replaceAll('\\', '/');

  String get _stagedPath => '$_root/$stagedDirectory';

  /// Whether a file is at [file]'s path. Not `File.exists`: on `fs_shim`'s OPFS file system
  /// that is true for a directory too, unlike `dart:io`.
  Future<bool> _isFile(fs.File file) async =>
      (await file.stat()).type == fs.FileSystemEntityType.file;

  fs.File _stagedFile(String id) {
    if (!_stagedId.hasMatch(id)) {
      throw ArgumentError.value(id, 'id', 'is not the id of a staged object');
    }
    return _fs.file('$_stagedPath/$id');
  }

  /// Eight hex digits, four times: a temp or staged name no other write shares.
  String _token() => [
    for (var i = 0; i < 4; i++) _random.nextInt(0x100000000).toRadixString(16),
  ].join();

  Future<void> _createFolder(String path) =>
      _fs.directory(path).create(recursive: true);

  Future<void> _ensureBackupAttribute() async {
    if (_backupApplied) return;
    _backupApplied = true;
    if (_osBackup) return;
    try {
      await _createFolder(_root);
      await _platform.excludeFromBackup(_root);
    } on Object {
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

  Future<void> _discard(String path) async {
    try {
      await _platform.deleteFile(path);
    } on Exception {
      // Inert: listings skip it and sweepLeftovers reaps it.
    }
  }

  // ── Write ──

  /// Streams [bytes] into [file], pausing the source while the sink is behind.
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
      } on Object {
        // The sink may already be broken; deleting the file is what matters.
      }
      rethrow;
    }
    await _platform.flushFile(file.path);
  }

  Future<void> _commit(
    String key,
    Future<void> Function(fs.File temp) fill,
  ) async {
    final dest = _file(key);
    await _ensureBackupAttribute();
    await _createFolder(dest.parent.path);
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
    await _commit(key, (temp) => temp.writeAsBytes(bytes, flush: true));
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
    if (!await _isFile(file)) throw FileNotFoundError(key);
    yield* file.openRead();
  }

  /// [body] on the file, with a missing one as cellar's typed error.
  Future<T> _reading<T>(
    String key,
    Future<T> Function(fs.File file) body,
  ) async {
    final file = _file(key);
    if (!await _isFile(file)) throw FileNotFoundError(key);
    try {
      return await body(file);
    } on Object {
      // Not only fs.FileSystemException: a race can surface the browser's own error.
      if (!await _isFile(file)) throw FileNotFoundError(key);
      rethrow;
    }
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
    return _isFile(_file(key));
  }

  // ── Delete ──

  @override
  Future<void> delete(String key) async {
    checkNotDisposed();
    await _platform.deleteFile(_file(key).path);
  }

  Future<void> _deleteEntity(fs.FileSystemEntity entity) async {
    if (entity is fs.File) {
      await _platform.deleteFile(entity.path);
    } else if (entity is fs.Directory && await entity.exists()) {
      await entity.delete(recursive: true);
    }
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    validatePrefix(prefix);
    if (prefix.endsWith('/')) {
      await _deleteEntity(_fs.directory('$_root/$prefix'));
      return;
    }
    final parent = _fs.directory(
      '$_root/${prefix.substring(0, prefix.lastIndexOf('/') + 1)}',
    );
    if (!await parent.exists()) return;
    final fullPrefix = _keyForm('$_root/$prefix');
    final doomed = await parent.list(followLinks: false).toList();
    for (final entity in doomed) {
      final path = _keyForm(entity.path);
      if (path.endsWith('/$stagedDirectory')) continue;
      if (!path.startsWith(fullPrefix) && prefix.isNotEmpty) continue;
      await _deleteEntity(entity);
    }
  }

  // ── List ──

  bool _isObject(String path) =>
      !path.contains(writeTempSuffix) && !path.contains('/$stagedDirectory/');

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
    final parent = _fs.directory(
      '$_root/${prefix.substring(0, prefix.lastIndexOf('/') + 1)}',
    );
    if (!await parent.exists()) return [];
    final fullPrefix = _keyForm('$_root/$prefix');
    final root = _keyForm(_root);
    final keys = <String>[];
    await for (final entity in parent.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! fs.File) continue;
      final path = _keyForm(entity.path);
      if (path.startsWith(fullPrefix) && _isObject(path)) {
        keys.add(path.substring(root.length + 1));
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

  Stream<DataEntry> _walkInOrder(
    String path,
    String partial,
    String? after,
  ) async* {
    final folder = _fs.directory('$_root/$path');
    if (!await folder.exists()) return;
    final entries = <KeyOrderEntry>[];
    await for (final entity in folder.list(followLinks: false)) {
      final name = _fs.path.basename(entity.path);
      if (name.startsWith('.') || !name.startsWith(partial)) continue;
      if (entity is fs.Directory) {
        entries.add(KeyOrderEntry(name, isFolder: true));
      } else if (entity is fs.File && _isObject(name)) {
        entries.add(KeyOrderEntry(name, isFolder: false));
      }
    }
    entries.sort(KeyOrderEntry.compare);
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

  Future<(String, fs.File)> _newStaged() async {
    await _ensureBackupAttribute();
    await _createFolder(_stagedPath);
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

  /// Makes a staged object from what [fill] writes; nothing is left if it fails.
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
    return _stageWith((file) => file.writeAsBytes(bytes, flush: true));
  }

  /// The outside file at [path], which must exist.
  Future<fs.File> _outside(String path) async {
    if (!_platform.hasFilePaths) {
      throw UnsupportedError('there are no file paths here');
    }
    final file = _fs.file(path);
    if ((await file.stat()).type != fs.FileSystemEntityType.file) {
      throw FileNotFoundError(path);
    }
    return file;
  }

  /// Renames [source] to [to] when the volume allows it.
  Future<bool> _renamed(fs.File source, String to) async {
    try {
      await _platform.renameOver(source.path, to);
      return true;
    } on Exception {
      return false;
    }
  }

  @override
  Future<StagedObject> stageFile(String path, {bool move = false}) async {
    checkNotDisposed();
    final source = await _outside(path);
    if (move) {
      final (id, file) = await _newStaged();
      if (await _renamed(source, file.path)) return _staged(id, file);
    }
    final staged = await _stageWith((file) async {
      await source.copy(file.path);
      await _platform.flushFile(file.path);
    });
    if (move) await _platform.deleteFile(source.path);
    return staged;
  }

  @override
  Future<bool> promote(String id, String key) async {
    checkNotDisposed();
    final staged = _stagedFile(id);
    final dest = _file(key);
    if (!await staged.exists()) return false;
    await _createFolder(dest.parent.path);
    try {
      await _platform.renameOver(staged.path, dest.path);
    } on Object {
      // Another promotion got there first. In a browser that race surfaces the browser's
      // own error, which is not an fs.FileSystemException.
      if (!await _isFile(staged)) return false;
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
    if (!_platform.hasFilePaths) {
      throw UnsupportedError('there are no file paths here');
    }
    final staged = _stagedFile(id);
    if (!await staged.exists()) throw FileNotFoundError(id);
    if (await _renamed(staged, path)) return;
    await staged.copy(path);
    await _platform.flushFile(path);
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
    final folder = _fs.directory(_stagedPath);
    if (!await folder.exists()) return [];
    final staged = <StagedObject>[];
    await for (final entity in folder.list(followLinks: false)) {
      if (entity is! fs.File) continue;
      final id = _fs.path.basename(entity.path);
      if (!_stagedId.hasMatch(id)) continue;
      final stat = await entity.stat();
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
    await _createFolder(dest.parent.path);
    if (move && await _renamed(source, dest.path)) return;
    await _commit(key, (temp) async {
      await source.copy(temp.path);
      await _platform.flushFile(temp.path);
    });
    if (move) await _platform.deleteFile(source.path);
  }

  // ── Materialize and housekeeping ──

  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool exclusive = false,
  }) async {
    checkNotDisposed();
    final file = _file(key);
    if (!await _isFile(file)) throw FileNotFoundError(key);
    return _platform.materialize(file.path, key, exclusive: exclusive);
  }

  @override
  Future<void> sweepLeftovers({
    Duration olderThan = const Duration(minutes: 1),
  }) async {
    checkNotDisposed();
    final root = _fs.directory(_root);
    if (!await root.exists()) return;
    final cutoff = DateTime.now().toUtc().subtract(olderThan);
    final temps = await root
        .list(recursive: true, followLinks: false)
        .where((e) => e is fs.File && e.path.contains(writeTempSuffix))
        .toList();
    for (final entity in temps) {
      final stat = await entity.stat();
      if (stat.type == fs.FileSystemEntityType.file &&
          stat.modified.toUtc().isBefore(cutoff)) {
        await _discard(entity.path);
      }
    }
  }

  @override
  Future<void> dispose() async {
    markDisposed();
  }
}
