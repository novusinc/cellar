/// Per-OS behavior seam for `FileSystemBackend`.
///
/// The backend body is OS-blind: every operation whose semantics differ
/// between operating systems goes through this interface. [DefaultFileSystemOs]
/// carries the common (POSIX) behavior; each OS class extends it and
/// overrides ONLY its own quirk. [FileSystemOs.current] is the single
/// runtime platform branch in the entire package.
///
/// `dart:io` only — imported solely by the native implementation.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/os/folder_flusher.dart';
import 'package:cellar/src/backends/file_system/os/ios_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/windows_file_system_os.dart';

/// The operations whose semantics differ per operating system.
abstract interface class FileSystemOs {
  /// The implementation for the OS this process is running on.
  static FileSystemOs current() {
    if (Platform.isWindows) return WindowsFileSystemOs();
    if (Platform.isMacOS) return MacosFileSystemOs();
    if (Platform.isIOS) return IosFileSystemOs();
    return DefaultFileSystemOs();
  }

  /// Delete [file] with POSIX-equivalent semantics: succeeds even while
  /// another handle holds the file open. No-op when absent.
  Future<void> deleteFile(File file);

  /// Rename [from] onto [toPath], replacing any existing file — the
  /// promote step of an atomic write. Durable when it returns: the folder
  /// of [toPath] is flushed ([syncFolder]), so the new name survives a power
  /// cut.
  Future<void> renameOver(File from, String toPath);

  /// Flush the folder at [path], so that its entries (a file created in it,
  /// renamed into or out of it, a folder made in it) survive a power cut. A
  /// file's own flush makes its bytes durable, not its name. Throws a
  /// [FileSystemException] when the folder cannot be flushed.
  Future<void> syncFolder(String path);

  /// Create the folder at [path] and any missing above it, each new one
  /// durable in its parent ([syncFolder]).
  Future<void> createFolder(String path);

  /// Reap deferred-delete leftovers under [baseDir], if this OS produces
  /// any. Safe to call any time.
  Future<void> sweepTombstones(String baseDir);

  /// Exclude [directoryPath] from the OS backup mechanism (iCloud,
  /// Time Machine, …). Returns true when an exclusion was applied;
  /// false when this OS has no such concept.
  Future<bool> excludeFromBackup(String directoryPath);

  /// Undo [excludeFromBackup] for [directoryPath]. Returns true when the
  /// exclusion was removed or there was none; false when this OS has no such
  /// concept.
  Future<bool> includeInBackup(String directoryPath);

  /// [includeInBackup], only for an exclusion this package set on
  /// [directoryPath]: what a folder that is to be backed up asks, so that
  /// turning backups on takes effect and an exclusion somebody else set stays.
  Future<void> removeOwnExclusion(String directoryPath);
}

/// The common behavior — POSIX semantics, no backup concept. Linux and
/// Android use it as-is; other OS classes extend it and override only
/// what their OS does differently.
class DefaultFileSystemOs implements FileSystemOs {
  @override
  Future<void> deleteFile(File file) async {
    // POSIX unlink succeeds with open handles; the file persists until
    // the last one closes.
    if (await file.exists()) await file.delete();
  }

  @override
  Future<void> renameOver(File from, String toPath) async {
    await from.rename(toPath); // POSIX rename replaces atomically.
    await syncFolder(File(toPath).parent.path);
  }

  /// On a helper isolate, shared with the writes that ask for the same folder at the
  /// same moment ([FolderFlusher]).
  @override
  Future<void> syncFolder(String path) =>
      FolderFlusher.shared.flush(path, barrier: false);

  @override
  Future<void> createFolder(String path) async {
    final target = Directory(path);
    if (await target.exists()) return;
    // The highest folder that is missing: everything from it down is new, and each new
    // folder is an entry of its parent.
    var top = target;
    while (top.parent.path != top.path && !await top.parent.exists()) {
      top = top.parent;
    }
    await target.create(recursive: true);
    for (var made = target; ; made = made.parent) {
      await syncFolder(made.parent.path);
      if (made.path == top.path) break;
    }
  }

  @override
  Future<void> sweepTombstones(String baseDir) async {
    // POSIX deletes never defer — nothing to reap.
  }

  @override
  Future<bool> excludeFromBackup(String directoryPath) async => false;

  @override
  Future<bool> includeInBackup(String directoryPath) async => false;

  @override
  Future<void> removeOwnExclusion(String directoryPath) async {}
}
