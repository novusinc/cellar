import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/key_validation.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/data/key_order.dart';
import 'package:cellar/src/data/data_entry.dart';
import 'package:cellar/src/data/data_store.dart';
import 'package:cellar/src/data/staged_object.dart';
import 'package:web/web.dart' as web;

/// A [DataStore] over the browser's **origin-private file system** (OPFS): files only this
/// origin can see, with no path, that survive a reload. An object is **one file** at the key's
/// path (a directory per segment), with no record beside it, so bytes stream in and out
/// without passing through memory whole, a range is a `File.slice`, and `materialize` is an
/// object URL of the file itself: playing or uploading a 300 MB video holds none of it in the
/// page.
///
/// **A write is atomic**, by the same protocol as the native store: the bytes go into a temp
/// file beside the key (`createWritable`, which the browser keeps in a swap file of its own
/// until `close`), and the temp is **renamed over the key** (`FileSystemFileHandle.move`) only
/// when complete. A reader, or a crash, sees the previous object or the whole new one; a stream
/// that fails, or a tab that dies, leaves a temp that listings skip and [sweepLeftovers]
/// removes. (Writing straight to the key would not do: a new file is visible, empty, from the
/// moment it is created, and stays so if the writer is aborted.)
///
/// **What it does not do.** It takes no locks: two tabs writing one key each write their own
/// temp and the last rename wins, which is whole either way, and a read that races a replace or
/// delete of the same key may fail (the browser fails a `File` whose file changed after it was
/// handed out), so callers that need more serialize per key. A browser without OPFS, without
/// `createWritable` or without `move` (Safari before 26) cannot use it: [isSupported] says,
/// and the IndexedDB backend is the fallback.
class OpfsDataStore with DisposeGuard implements DataStore {
  /// A store in the OPFS directory `directory`, created when it does not exist: a `/`-separated
  /// path of key-grammar segments, relative to the origin's root. `now` is the clock the temp
  /// names are stamped with and [sweepLeftovers] measures by; a test replaces it.
  OpfsDataStore(this._directory, {DateTime Function() now = DateTime.now})
    : _now = now {
    validateKey(_directory);
  }

  /// Whether this browser can host the store: it has the origin-private file system, in a
  /// secure context, and a file handle that can write through a stream (`createWritable`) and
  /// be renamed (`move`). Safari before 26 has the file system but not these.
  static bool get isSupported {
    if (!web.window.navigator.storage.has('getDirectory')) return false;
    if (!web.window.isSecureContext) return false;
    final handle = globalContext['FileSystemFileHandle'];
    if (!handle.isDefinedAndNotNull) return false;
    final prototype = (handle! as JSObject)['prototype'];
    return prototype.isDefinedAndNotNull &&
        (prototype! as JSObject).has('createWritable') &&
        (prototype as JSObject).has('move');
  }

  /// Marks the temp file of a write in progress: the key's file name, this, the microsecond
  /// the write began and a random token. As in the native store.
  static const String writeTempSuffix = '.cellar_write.';

  /// The folder, inside the store's directory, that staged objects wait in. A segment of a
  /// key cannot begin with a dot, so no key names it or anything in it.
  static const String stagedDirectory = '.cellar_staged';

  @override
  String get disposeLabel => 'OpfsDataStore';

  final String _directory;
  final DateTime Function() _now;
  static final Random _random = Random.secure();

  web.FileSystemDirectoryHandle? _rootHandle;

  // ── Directories ──

  /// The store's own directory, made on first use.
  Future<web.FileSystemDirectoryHandle> _root() async {
    final held = _rootHandle;
    if (held != null) return held;
    var directory = await web.window.navigator.storage.getDirectory().toDart;
    for (final segment in _directory.split('/')) {
      directory = await _child(directory, segment, create: true) ?? directory;
    }
    return _rootHandle = directory;
  }

  /// The directory [name] inside [parent], or null when there is none (and [create] is false).
  Future<web.FileSystemDirectoryHandle?> _child(
    web.FileSystemDirectoryHandle parent,
    String name, {
    required bool create,
  }) async {
    try {
      return await parent
          .getDirectoryHandle(
            name,
            web.FileSystemGetDirectoryOptions(create: create),
          )
          .toDart;
    } on Object catch (e) {
      if (_isMissing(e)) return null;
      rethrow;
    }
  }

  /// The directory that holds [key]'s file, and the file's name; null directory when it does
  /// not exist (and [create] is false).
  Future<(web.FileSystemDirectoryHandle?, String)> _locate(
    String key, {
    bool create = false,
  }) async {
    validateKey(key);
    final segments = key.split('/');
    var directory = await _root();
    for (final segment in segments.take(segments.length - 1)) {
      final next = await _child(directory, segment, create: create);
      if (next == null) return (null, segments.last);
      directory = next;
    }
    return (directory, segments.last);
  }

  /// The `File` at [key], or null when there is none.
  Future<web.File?> _fileOrNull(String key) async {
    final (directory, name) = await _locate(key);
    if (directory == null) return null;
    try {
      final handle = await directory.getFileHandle(name).toDart;
      return await handle.getFile().toDart;
    } on Object catch (e) {
      if (_isMissing(e)) return null;
      rethrow;
    }
  }

  Future<web.File> _file(String key) async =>
      await _fileOrNull(key) ?? (throw FileNotFoundError(key));

  // ── Write ──

  /// A fresh temp name beside [name]. The random token means two writes, in two tabs or in the
  /// same microsecond, never share a temp.
  String _tempName(String name) {
    final token = [
      for (var i = 0; i < 2; i++)
        _random.nextInt(0x100000000).toRadixString(16),
    ].join();
    return '$name$writeTempSuffix${_now().toUtc().microsecondsSinceEpoch}.$token';
  }

  /// Writes the object atomically: [fill] writes the whole content into a temp beside the key,
  /// and only then is the temp renamed over the key. If a step fails the temp is removed and
  /// the key is as it was. An error of the source [fill] reads from is rethrown as it is;
  /// one of the browser's becomes a [WriteError] (a [QuotaExceededError] for a full quota).
  Future<void> _commit(
    String key,
    Future<void> Function(web.FileSystemWritableFileStream writable) fill,
  ) async {
    final (directory, name) = await _locate(key, create: true);
    final temp = _tempName(name);
    web.FileSystemFileHandle? handle;
    web.FileSystemWritableFileStream? writable;
    try {
      handle = await directory!
          .getFileHandle(temp, web.FileSystemGetFileOptions(create: true))
          .toDart;
      writable = await handle.createWritable().toDart;
      await fill(writable);
      await writable.close().toDart;
      writable = null;
      await _rename(handle, name);
    } on Object catch (e) {
      await _discard(directory!, temp, writable);
      throw _asWriteError(key, e);
    }
  }

  /// How many times a rename that the browser refuses for a lock is tried, and the longest
  /// wait before the next try.
  static const int _renameAttempts = 40;
  static const int _renameMaxWaitMs = 50;

  /// Renames the finished temp [handle] to [name], over the object there. The browser refuses
  /// a rename while another one onto the same name, or something holding the file, has it
  /// locked (`NoModificationAllowedError`): that passes in moments, so the rename is tried
  /// again after a short, growing, random wait. Whichever rename comes last is the object.
  ///
  /// With [into] the file is moved to that directory as well as renamed, which is how a
  /// staged object becomes the object at a key.
  Future<void> _rename(
    web.FileSystemFileHandle handle,
    String name, {
    web.FileSystemDirectoryHandle? into,
  }) async {
    for (var attempt = 1; ; attempt++) {
      try {
        await (into == null
                ? (handle as JSObject).callMethod<JSPromise<JSAny?>>(
                    'move'.toJS,
                    name.toJS,
                  )
                : (handle as JSObject).callMethod<JSPromise<JSAny?>>(
                    'move'.toJS,
                    into,
                    name.toJS,
                  ))
            .toDart;
        return;
      } on Object catch (e) {
        final locked =
            e.isA<web.DOMException>() &&
            (e as web.DOMException).name == 'NoModificationAllowedError';
        if (!locked || attempt >= _renameAttempts) rethrow;
        final wait = min(_renameMaxWaitMs, 1 << min(attempt, 6));
        await Future<void>.delayed(
          Duration(milliseconds: 1 + _random.nextInt(wait)),
        );
      }
    }
  }

  /// Gives up a write: abandons the writer and removes the temp. Best-effort: a temp that
  /// stays is inert, and [sweepLeftovers] reaps it.
  Future<void> _discard(
    web.FileSystemDirectoryHandle directory,
    String temp,
    web.FileSystemWritableFileStream? writable,
  ) async {
    try {
      await writable?.abort().toDart;
    } on Object {
      // Already closed or failed: nothing to give up.
    }
    try {
      await directory.removeEntry(temp).toDart;
    } on Object {
      // Inert: listings skip it and sweepLeftovers reaps it.
    }
  }

  /// [error] as what a failed write throws: the browser's own errors are typed, anything else
  /// (the stream being written failed) is the caller's and is rethrown by the caller's catch.
  Object _asWriteError(String key, Object error) {
    if (error.isA<web.DOMException>()) {
      final name = (error as web.DOMException).name;
      if (name == 'QuotaExceededError') {
        return QuotaExceededError(key, cause: error);
      }
      return WriteError(key, cause: error);
    }
    return error;
  }

  @override
  Future<void> write(String key, Uint8List bytes) async {
    checkNotDisposed();
    await _commit(key, (writable) => writable.write(bytes.toJS).toDart);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> bytes, {
    void Function(int written)? onProgress,
  }) async {
    checkNotDisposed();
    await _commit(key, (writable) async {
      var written = 0;
      await for (final chunk in bytes) {
        final data = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
        await writable.write(data.toJS).toDart;
        written += data.length;
        onProgress?.call(written);
      }
    });
  }

  // ── A write in two steps ──

  static final RegExp _stagedId = RegExp(r'^[0-9]+-[0-9a-f]+$');

  void _checkStagedId(String id) {
    if (!_stagedId.hasMatch(id)) {
      throw ArgumentError.value(id, 'id', 'is not the id of a staged object');
    }
  }

  /// The folder of staged objects, or null when there is none (and [create] is false).
  Future<web.FileSystemDirectoryHandle?> _stagedDir({
    required bool create,
  }) async => _child(await _root(), stagedDirectory, create: create);

  /// Stages what [fill] writes: a file in the staged folder, named by the microsecond it was
  /// begun and a random token, closed whole or removed.
  Future<StagedObject> _stage(
    Future<void> Function(web.FileSystemWritableFileStream writable) fill,
  ) async {
    final directory = (await _stagedDir(create: true))!;
    final token = [
      for (var i = 0; i < 2; i++)
        _random.nextInt(0x100000000).toRadixString(16),
    ].join();
    final id = '${_now().toUtc().microsecondsSinceEpoch}-$token';
    web.FileSystemWritableFileStream? writable;
    try {
      final handle = await directory
          .getFileHandle(id, web.FileSystemGetFileOptions(create: true))
          .toDart;
      writable = await handle.createWritable().toDart;
      await fill(writable);
      await writable.close().toDart;
      writable = null;
      final file = await handle.getFile().toDart;
      return StagedObject(
        id: id,
        size: file.size,
        modified: DateTime.fromMillisecondsSinceEpoch(
          file.lastModified,
          isUtc: true,
        ),
      );
    } on Object catch (e) {
      await _discard(directory, id, writable);
      throw _asWriteError(id, e);
    }
  }

  @override
  Future<StagedObject> stage(
    Stream<List<int>> bytes, {
    void Function(int written)? onProgress,
  }) {
    checkNotDisposed();
    return _stage((writable) async {
      var written = 0;
      await for (final chunk in bytes) {
        final data = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
        await writable.write(data.toJS).toDart;
        written += data.length;
        onProgress?.call(written);
      }
    });
  }

  @override
  Future<StagedObject> stageBytes(Uint8List bytes) {
    checkNotDisposed();
    return _stage((writable) => writable.write(bytes.toJS).toDart);
  }

  /// A browser has no file paths, so there is no file to stage.
  @override
  Future<StagedObject> stageFile(String path, {bool move = false}) async {
    throw UnsupportedError(
      'OpfsDataStore cannot stage a file: a browser has no file paths. '
      'Stage its bytes with stage.',
    );
  }

  @override
  Future<bool> promote(String id, String key) async {
    checkNotDisposed();
    _checkStagedId(id);
    final staged = await _stagedDir(create: false);
    if (staged == null) return false;
    final web.FileSystemFileHandle handle;
    try {
      handle = await staged.getFileHandle(id).toDart;
    } on Object catch (e) {
      if (_isMissing(e)) return false;
      rethrow;
    }
    final (directory, name) = await _locate(key, create: true);
    try {
      await _rename(handle, name, into: directory);
    } on Object catch (e) {
      // Another tab promoted the same object first: that is a promotion done.
      if (_isMissing(e)) return false;
      throw _asWriteError(key, e);
    }
    return true;
  }

  @override
  Future<void> discardStaged(String id) async {
    checkNotDisposed();
    _checkStagedId(id);
    final staged = await _stagedDir(create: false);
    if (staged != null) await _remove(staged, id);
  }

  /// A browser has no file paths to return a staged object to.
  @override
  Future<void> returnStaged(String id, String path) async {
    throw UnsupportedError(
      'OpfsDataStore cannot return a staged object to a path: a browser has '
      'no file paths.',
    );
  }

  @override
  Future<bool> isStaged(String id) async {
    checkNotDisposed();
    _checkStagedId(id);
    final staged = await _stagedDir(create: false);
    if (staged == null) return false;
    try {
      await staged.getFileHandle(id).toDart;
      return true;
    } on Object catch (e) {
      if (_isMissing(e)) return false;
      rethrow;
    }
  }

  @override
  Future<List<StagedObject>> listStaged() async {
    checkNotDisposed();
    final staged = await _stagedDir(create: false);
    if (staged == null) return [];
    final found = <StagedObject>[];
    for (final entry in await _entries(staged)) {
      if (entry.isDirectory || !_stagedId.hasMatch(entry.name)) continue;
      try {
        final file = await (entry.handle as web.FileSystemFileHandle)
            .getFile()
            .toDart;
        found.add(
          StagedObject(
            id: entry.name,
            size: file.size,
            modified: DateTime.fromMillisecondsSinceEpoch(
              file.lastModified,
              isUtc: true,
            ),
          ),
        );
      } on Object catch (e) {
        // One promoted or discarded between the walk and the open is simply not there.
        if (!_isMissing(e)) rethrow;
      }
    }
    return found;
  }

  // ── Read ──

  @override
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    final file = await _file(key);
    final reader = file.stream().getReader() as web.ReadableStreamDefaultReader;
    try {
      while (true) {
        final chunk = await reader.read().toDart;
        if (chunk.done) break;
        yield (chunk.value! as JSUint8Array).toDart;
      }
    } finally {
      // Let the browser go of the file; a failure to is of no interest.
      await reader.cancel().toDart.then<void>((_) {}, onError: (_) {});
    }
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    final file = await _file(key);
    return (await file.arrayBuffer().toDart).toDart.asUint8List();
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    final file = await _file(key);
    final from = start.clamp(0, file.size);
    final to = (start + length).clamp(from, file.size);
    if (from == to) return Uint8List(0);
    return (await file.slice(from, to).arrayBuffer().toDart).toDart
        .asUint8List();
  }

  @override
  Future<DataEntry?> stat(String key) async {
    checkNotDisposed();
    final file = await _fileOrNull(key);
    return file == null ? null : _entry(key, file);
  }

  DataEntry _entry(String key, web.File file) => DataEntry(
    key: key,
    size: file.size,
    modified: DateTime.fromMillisecondsSinceEpoch(
      file.lastModified,
      isUtc: true,
    ),
  );

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    return await _fileOrNull(key) != null;
  }

  // ── Delete ──

  @override
  Future<void> delete(String key) async {
    checkNotDisposed();
    final (directory, name) = await _locate(key);
    if (directory == null) return;
    await _remove(directory, name);
  }

  /// Removes the entry [name] of [directory], a directory with everything in it; there being
  /// none is not an error.
  Future<void> _remove(
    web.FileSystemDirectoryHandle directory,
    String name,
  ) async {
    try {
      await directory
          .removeEntry(name, web.FileSystemRemoveOptions(recursive: true))
          .toDart;
    } on Object catch (e) {
      if (!_isMissing(e)) rethrow;
    }
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    validatePrefix(prefix);
    final (parent, partial) = await _parentOf(prefix);
    if (parent == null) return;
    // An empty prefix removes the children, never the store's own directory; a prefix that
    // ends in '/' is exactly a subtree; a bare one is a raw string prefix: the object named by
    // it, the subtree under it and every sibling that shares the partial segment.
    for (final entry in await _entries(parent)) {
      // What is staged is not an object: it is its caller's, not this prefix's.
      if (entry.name == stagedDirectory) continue;
      if (entry.name.startsWith(partial)) await _remove(parent, entry.name);
    }
  }

  /// The directory that fully contains every key that starts with [prefix] (its part up to the
  /// last '/'), or null when there is none, and the partial segment after it.
  Future<(web.FileSystemDirectoryHandle?, String)> _parentOf(
    String prefix,
  ) async {
    final cut = prefix.lastIndexOf('/') + 1;
    var directory = await _root();
    for (final segment in prefix.substring(0, cut).split('/')) {
      if (segment.isEmpty) continue;
      final next = await _child(directory, segment, create: false);
      if (next == null) return (null, '');
      directory = next;
    }
    return (directory, prefix.substring(cut));
  }

  // ── List ──

  /// How many files a listing opens at once: they wait on the disk and not on each other, and
  /// a bound keeps a listing of thousands from asking for thousands together.
  static const int _listConcurrency = 16;

  @override
  Future<List<DataEntry>> list(String prefix) async {
    checkNotDisposed();
    validatePrefix(prefix);
    final (parent, partial) = await _parentOf(prefix);
    if (parent == null) return [];
    final base = prefix.substring(0, prefix.lastIndexOf('/') + 1);
    final found = <(String, web.FileSystemFileHandle)>[];
    Future<void> walk(
      web.FileSystemDirectoryHandle directory,
      String path,
      String partial,
    ) async {
      for (final entry in await _entries(directory)) {
        if (!entry.name.startsWith(partial)) continue;
        if (entry.name == stagedDirectory) continue;
        if (entry.isDirectory) {
          await walk(
            entry.handle as web.FileSystemDirectoryHandle,
            '$path${entry.name}/',
            '',
          );
        } else if (!entry.name.contains(writeTempSuffix)) {
          found.add((
            '$path${entry.name}',
            entry.handle as web.FileSystemFileHandle,
          ));
        }
      }
    }

    await walk(parent, base, partial);
    final entries = <DataEntry>[];
    for (var i = 0; i < found.length; i += _listConcurrency) {
      final batch = found.skip(i).take(_listConcurrency).toList();
      final files = await Future.wait([
        for (final (_, handle) in batch)
          handle.getFile().toDart.then<web.File?>(
            (file) => file,
            // A file deleted between the walk and the open is simply not there.
            onError: (Object e) => _isMissing(e) ? null : throw e,
          ),
      ]);
      for (var n = 0; n < batch.length; n++) {
        final file = files[n];
        if (file != null) entries.add(_entry(batch[n].$1, file));
      }
    }
    return entries;
  }

  @override
  Stream<DataEntry> listInOrder({String prefix = '', String? after}) async* {
    checkNotDisposed();
    validatePrefix(prefix);
    final (parent, partial) = await _parentOf(prefix);
    if (parent == null) return;
    final base = prefix.substring(0, prefix.lastIndexOf('/') + 1);
    yield* _walkInOrder(parent, base, partial, after);
  }

  /// The objects in [directory] and below it, whose keys begin with [path] and, in
  /// [directory] itself, with [partial], in the order of the keys (see
  /// `key_order.dart`).
  Stream<DataEntry> _walkInOrder(
    web.FileSystemDirectoryHandle directory,
    String path,
    String partial,
    String? after,
  ) async* {
    final handles = <String, web.FileSystemHandle>{};
    final entries = <KeyOrderEntry>[];
    final List<_Entry> listed;
    try {
      listed = await _entries(directory);
    } on Object catch (e) {
      // Removed (its prefix deleted) after its parent was read: nothing is in it.
      if (_isMissing(e)) return;
      rethrow;
    }
    for (final entry in listed) {
      // A name that begins with a dot is never a key (staged objects, and the like).
      final name = entry.name;
      if (name.startsWith('.') || !name.startsWith(partial)) continue;
      if (!entry.isDirectory && entry.name.contains(writeTempSuffix)) continue;
      entries.add(KeyOrderEntry(entry.name, isFolder: entry.isDirectory));
      handles[entry.name] = entry.handle;
    }
    entries.sort(KeyOrderEntry.compare);
    // The files between two folders are opened together, a few at once, and handed out
    // in order.
    final run = <(String, web.FileSystemFileHandle)>[];
    Stream<DataEntry> files() async* {
      final found = List.of(run);
      run.clear();
      for (var i = 0; i < found.length; i += _listConcurrency) {
        final batch = found.skip(i).take(_listConcurrency).toList();
        final opened = await Future.wait([
          for (final (_, handle) in batch)
            handle.getFile().toDart.then<web.File?>(
              (file) => file,
              // A file deleted between the walk and the open is simply not there.
              onError: (Object e) => _isMissing(e) ? null : throw e,
            ),
        ]);
        for (var n = 0; n < batch.length; n++) {
          final file = opened[n];
          if (file != null) yield _entry(batch[n].$1, file);
        }
      }
    }

    for (final entry in entries) {
      if (entry.isFolder) {
        final folderKey = '$path${entry.name}/';
        if (!folderHasKeysAfter(folderKey, after)) continue;
        yield* files();
        yield* _walkInOrder(
          handles[entry.name]! as web.FileSystemDirectoryHandle,
          folderKey,
          '',
          afterWithin(folderKey, after),
        );
      } else {
        final key = '$path${entry.name}';
        if (after == null || key.compareTo(after) > 0) {
          run.add((key, handles[entry.name]! as web.FileSystemFileHandle));
        }
      }
    }
    yield* files();
  }

  /// What [directory] holds directly: each entry's name, kind and handle.
  Future<List<_Entry>> _entries(web.FileSystemDirectoryHandle directory) async {
    // `values()` is an async iterator, which package:web does not wrap.
    final iterator = directory.callMethod<JSObject>('values'.toJS);
    final entries = <_Entry>[];
    while (true) {
      final step = await iterator
          .callMethod<JSPromise<JSObject>>('next'.toJS)
          .toDart;
      if (step.getProperty<JSBoolean>('done'.toJS).toDart) break;
      final handle = step.getProperty<web.FileSystemHandle>('value'.toJS);
      entries.add(_Entry(handle.name, handle.kind == 'directory', handle));
    }
    return entries;
  }

  // ── Import ──

  /// A browser has no file paths, so there is no file to adopt.
  @override
  Future<void> importFile(String key, String path, {bool move = false}) async {
    throw UnsupportedError(
      'OpfsDataStore cannot import a file: a browser has no file paths. '
      'Write its bytes with writeStream.',
    );
  }

  // ── Materialize ──

  /// An object URL of the file itself, with no copy: the browser reads it from disk on demand,
  /// so a player or an upload starts at once and the page holds none of it. Release revokes
  /// the URL. [exclusive] changes nothing, since a URL is read-only whoever holds it.
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool exclusive = false,
  }) async {
    checkNotDisposed();
    final file = await _file(key);
    final url = web.URL.createObjectURL(file);
    var released = false;
    return MaterializedFile(
      localPath: url,
      key: key,
      release: () async {
        if (released) return;
        released = true;
        web.URL.revokeObjectURL(url);
      },
      blob: file,
    );
  }

  // ── Housekeeping ──

  @override
  Future<void> sweepLeftovers({
    Duration olderThan = const Duration(minutes: 1),
  }) async {
    checkNotDisposed();
    final cutoff = _now().toUtc().subtract(olderThan).microsecondsSinceEpoch;
    Future<void> sweep(web.FileSystemDirectoryHandle directory) async {
      for (final entry in await _entries(directory)) {
        if (entry.name == stagedDirectory) continue;
        if (entry.isDirectory) {
          await sweep(entry.handle as web.FileSystemDirectoryHandle);
          continue;
        }
        final started = _startedAt(entry.name);
        if (started == null || started >= cutoff) continue;
        try {
          await _remove(directory, entry.name);
        } on Object {
          // Best-effort: what it cannot handle is left, never a failed open.
        }
      }
    }

    await sweep(await _root());
  }

  /// The microsecond the write that made the temp [name] began, or null when [name] is not a
  /// temp. The name says, because a browser file's own time stays at its creation until the
  /// write is closed, and a clock the test can replace is the one measured against.
  int? _startedAt(String name) {
    final at = name.indexOf(writeTempSuffix);
    if (at < 0) return null;
    final stamp = name.substring(at + writeTempSuffix.length).split('.').first;
    return int.tryParse(stamp);
  }

  @override
  Future<void> dispose() async {
    markDisposed();
  }

  /// Whether [error] is the browser saying there is no such entry: not found, or a file where
  /// a directory was wanted (a key's segment that names an object).
  static bool _isMissing(Object error) =>
      error.isA<web.DOMException>() &&
      const {
        'NotFoundError',
        'TypeMismatchError',
      }.contains((error as web.DOMException).name);
}

/// One entry of a directory.
class _Entry {
  _Entry(this.name, this.isDirectory, this.handle);

  final String name;
  final bool isDirectory;
  final web.FileSystemHandle handle;
}
