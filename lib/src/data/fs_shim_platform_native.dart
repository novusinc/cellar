// SPIKE (novus unified-file-cache, phase AI): what `fs_shim` does not offer, on devices.

import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/data/fs_shim_data_store.dart';

/// Native: every item is `dart:io` or cellar's own per-OS seam ([FileSystemOs]), which a
/// store over `fs_shim` still needs (folder flush, backup exclusion, Windows
/// delete-while-open).
class FsShimNativePlatform implements FsShimPlatform {
  /// [os] replaces the per-OS behaviour in a test.
  FsShimNativePlatform({FileSystemOs? os}) : _os = os ?? FileSystemOs.current();

  final FileSystemOs _os;

  @override
  bool get hasFilePaths => true;

  @override
  Future<void> flushFile(String path) async {
    final handle = await File(path).open(mode: FileMode.append);
    try {
      await handle.flush();
    } finally {
      await handle.close();
    }
  }

  @override
  Future<void> syncFolder(String path) => _os.syncFolder(path);

  @override
  Future<void> excludeFromBackup(String path) => _os.excludeFromBackup(path);

  @override
  Future<void> renameOver(String from, String to) =>
      _os.renameOver(File(from), to);

  @override
  Future<void> deleteFile(String path) => _os.deleteFile(File(path));

  @override
  Future<bool> isSameFile(String first, String second) =>
      FileSystemEntity.identical(first, second);

  @override
  Future<MaterializedFile> materialize(
    String path,
    String key, {
    required bool exclusive,
  }) async {
    if (!exclusive) {
      return MaterializedFile(localPath: path, key: key, release: () async {});
    }
    final folder = await Directory.systemTemp.createTemp('cellar_');
    final copy = await File(
      path,
    ).copy('${folder.path}/${path.split('/').last}');
    return MaterializedFile(
      localPath: copy.path,
      key: key,
      release: () async {
        try {
          await folder.delete(recursive: true);
        } on FileSystemException {
          // Held: left to the OS.
        }
      },
    );
  }
}
