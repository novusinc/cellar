// SPIKE (novus unified-file-cache, phase AI): what `fs_shim` does not offer, in a browser.

import 'dart:js_interop';

import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/data/fs_shim_data_store.dart';
import 'package:fs_shim/fs.dart' as fs;
import 'package:web/web.dart' as web;

/// Browser: nothing to flush or exclude, and `fs_shim` gives no way to a file's `Blob`, so
/// `materialize` walks the origin-private file system itself, beside the library.
class FsShimWebPlatform implements FsShimPlatform {
  /// Over the same file system the store uses.
  FsShimWebPlatform(this._fs);

  final fs.FileSystem _fs;

  @override
  bool get hasFilePaths => false;

  @override
  Future<void> flushFile(String path) async {}

  @override
  Future<void> syncFolder(String path) async {}

  @override
  Future<void> excludeFromBackup(String path) async {}

  @override
  Future<void> renameOver(String from, String to) async {
    await _fs.file(from).rename(to);
  }

  @override
  Future<void> deleteFile(String path) async {
    try {
      await _fs.file(path).delete();
    } on fs.FileSystemException catch (e) {
      if (e.status != fs.FileSystemException.statusNotFound) rethrow;
    }
  }

  @override
  Future<bool> isSameFile(String first, String second) async => first == second;

  @override
  Future<MaterializedFile> materialize(
    String path,
    String key, {
    required bool exclusive,
  }) async {
    var folder = await web.window.navigator.storage.getDirectory().toDart;
    final parts = [
      for (final part in path.split('/'))
        if (part.isNotEmpty) part,
    ];
    for (final part in parts.take(parts.length - 1)) {
      folder = await folder.getDirectoryHandle(part).toDart;
    }
    final handle = await folder.getFileHandle(parts.last).toDart;
    final file = await handle.getFile().toDart;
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
}
