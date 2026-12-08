import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/data/fs_shim_platform.dart';
import 'package:cellar/src/data/materialized_blob.dart';
import 'package:fs_shim/fs_opfs_web.dart';
import 'package:web/web.dart' as web;

/// Whether this browser has the origin-private file system, in a secure context, and a file
/// handle that can be renamed (`move`). Writing needs no `createWritable`: it goes through
/// the file system's writer worker.
bool get fsShimSupported {
  if (!web.window.navigator.storage.has('getDirectory')) return false;
  if (!web.window.isSecureContext) return false;
  final handle = globalContext['FileSystemFileHandle'];
  if (!handle.isDefinedAndNotNull) return false;
  final prototype = (handle! as JSObject)['prototype'];
  return prototype.isDefinedAndNotNull && (prototype! as JSObject).has('move');
}

/// The origin-private file system.
FsShimHost fsShimHost() => (
  fileSystem: fileSystemOpfsWeb,
  platform: FsShimWebPlatform(fileSystemOpfsWeb),
);

/// What goes with [fileSystem], one of `fs_shim`'s in a browser.
FsShimPlatform fsShimBrowserPlatform(FileSystem fileSystem) =>
    FsShimWebPlatform(fileSystem);

/// Browser: there is nothing to flush or to keep out of a backup, a rename and a delete are
/// the file system's own, and a file is handed out as a `Blob`: the origin-private file
/// system's own, or from IndexedDB one made of its bytes.
class FsShimWebPlatform implements FsShimPlatform {
  /// Over the file system the store uses.
  FsShimWebPlatform(this._fs);

  final FileSystem _fs;

  /// A path of the same file system, so that what was written there is moved into a store
  /// without being copied.
  @override
  bool get hasFilePaths => true;

  @override
  Future<void> createFolder(String path) async {
    await _fs.directory(path).create(recursive: true);
  }

  @override
  Future<void> flushFile(String path) async {}

  @override
  Future<void> syncFolder(String path) async {}

  @override
  Future<void> renameOver(String from, String to) async {
    await _fs.file(from).rename(to);
  }

  @override
  Future<bool> tryRenameOver(String from, String to) async {
    try {
      await renameOver(from, to);
      return true;
    } on FileSystemException {
      return false;
    }
  }

  @override
  Future<void> deleteFile(String path) => _delete(_fs.file(path));

  @override
  Future<void> deleteFolder(String path) => _delete(_fs.directory(path));

  Future<void> _delete(FileSystemEntity entity) async {
    try {
      await entity.delete(recursive: true);
    } on FileSystemException {
      // Gone, or never there, is what a delete is for.
      if (await entity.exists()) rethrow;
    }
  }

  @override
  Future<bool> isSameFile(String first, String second) async =>
      _fs.path.canonicalize(first) == _fs.path.canonicalize(second);

  @override
  bool isTombstone(String path) => false;

  @override
  Future<void> sweepTombstones(String root) async {}

  @override
  Future<void> excludeFromBackup(String path) async {}

  @override
  Future<void> removeOwnBackupExclusion(String path) async {}

  /// Only the origin-private file system has a file to point at; elsewhere the content
  /// is read whole into memory to make the `Blob`.
  Future<web.Blob> _blobOf(String path) async {
    final fileSystem = _fs;
    if (fileSystem is FileSystemOpfsWeb) {
      return await fileSystem.fileBlob(path) as web.Blob;
    }
    final bytes = await fileSystem.file(path).readAsBytes();
    return web.Blob([bytes.toJS].toJS);
  }

  @override
  Future<MaterializedFile> materialize(
    String path,
    String key, {
    required bool exclusive,
  }) async => materializedBlob(await _blobOf(path), key);
}
