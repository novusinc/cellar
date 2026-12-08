import 'package:cellar/src/core/materialized_file.dart';
import 'package:fs_shim/fs.dart' as fs;

/// A file system and what goes with it on the platform it belongs to.
typedef FsShimHost = ({fs.FileSystem fileSystem, FsShimPlatform platform});

/// What the portable file API has no call for, which each platform supplies to a
/// `FsShimDataStore`. A path is one of the file system's.
abstract interface class FsShimPlatform {
  /// Whether a file outside the store can be named by a path: a device's, or in a browser
  /// one of the origin-private file system.
  bool get hasFilePaths;

  /// Creates the folder and any missing above it, durably.
  Future<void> createFolder(String path);

  /// Makes the file's bytes durable.
  Future<void> flushFile(String path);

  /// Makes the names in a folder durable.
  Future<void> syncFolder(String path);

  /// Renames [from] over [to], atomically and durably.
  Future<void> renameOver(String from, String to);

  /// [renameOver], or false when the file system refuses it (another volume), which moves
  /// nothing.
  Future<bool> tryRenameOver(String from, String to);

  /// Removes the file, also one something has open. Harmless when there is none.
  Future<void> deleteFile(String path);

  /// Removes the folder and what is in it. Harmless when there is none.
  Future<void> deleteFolder(String path);

  /// Whether both paths are the same file.
  Future<bool> isSameFile(String first, String second);

  /// Whether [path] is what a deferred delete left, which is not an object.
  bool isTombstone(String path);

  /// Removes what deferred deletes left under [root].
  Future<void> sweepTombstones(String root);

  /// Keeps the folder out of the platform's backup, where there is one.
  Future<void> excludeFromBackup(String path);

  /// Takes off an exclusion this package set on the folder, and no other.
  Future<void> removeOwnBackupExclusion(String path);

  /// A handle for code that wants a file: a path, or an object URL and a `Blob`.
  Future<MaterializedFile> materialize(
    String path,
    String key, {
    required bool exclusive,
  });
}
