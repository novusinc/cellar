import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/windows_file_system_os.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/data/fs_shim_platform.dart';
import 'package:cellar/src/data/native_files.dart';
import 'package:fs_shim/fs_io.dart' show FileSystem, fileSystemIo;

/// Every phone and desktop has files.
bool get fsShimSupported => true;

/// `dart:io`'s file system, with cellar's per-OS behaviour.
FsShimHost fsShimHost() =>
    (fileSystem: fileSystemIo, platform: FsShimNativePlatform());

/// There is no browser file system here.
FsShimPlatform fsShimBrowserPlatform(FileSystem fileSystem) =>
    throw UnsupportedError('FsShimDataStore.inBrowser needs a browser');

/// Native: each call is `dart:io`'s, or cellar's per-OS seam ([FileSystemOs]) for what
/// differs between systems (folder flush, backup exclusion, Windows delete-while-open).
class FsShimNativePlatform implements FsShimPlatform {
  /// [os] replaces the per-OS behaviour in a test.
  FsShimNativePlatform({FileSystemOs? os}) : _os = os ?? FileSystemOs.current();

  final FileSystemOs _os;

  @override
  bool get hasFilePaths => true;

  @override
  Future<void> createFolder(String path) => _os.createFolder(path);

  @override
  Future<void> flushFile(String path) => flushFileToDisk(File(path));

  @override
  Future<void> syncFolder(String path) => _os.syncFolder(path);

  @override
  Future<void> renameOver(String from, String to) =>
      _os.renameOver(File(from), to);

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
  Future<void> deleteFile(String path) => _os.deleteFile(File(path));

  @override
  Future<void> deleteFolder(String path) => deleteTree(_os, Directory(path));

  @override
  Future<bool> isSameFile(String first, String second) =>
      FileSystemEntity.identical(first, second);

  @override
  bool isTombstone(String path) =>
      path.contains(WindowsFileSystemOs.tombstoneSuffix);

  @override
  Future<void> sweepTombstones(String root) => _os.sweepTombstones(root);

  @override
  Future<void> excludeFromBackup(String path) => _os.excludeFromBackup(path);

  @override
  Future<void> removeOwnBackupExclusion(String path) =>
      _os.removeOwnExclusion(path);

  @override
  Future<MaterializedFile> materialize(
    String path,
    String key, {
    required bool exclusive,
  }) => materializeNativeFile(File(path), key, exclusive: exclusive);
}
