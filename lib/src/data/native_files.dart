// What the data stores over native files share (`dart:io` only).

import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/core/materialized_file.dart';

/// Flushes [file] to disk (an `fsync`), so the rename that promotes it cannot outlive the
/// data on a file system that reorders the two.
Future<void> flushFileToDisk(File file) async {
  final handle = await file.open(mode: FileMode.append);
  try {
    await handle.flush();
  } finally {
    await handle.close();
  }
}

/// Deletes the tree at [directory], honouring Windows tombstones: the fast whole-tree delete
/// first, and per-file safe deletes through [os] when held files block it. Harmless when
/// there is none.
Future<void> deleteTree(FileSystemOs os, Directory directory) async {
  if (!await directory.exists()) return;
  try {
    await directory.delete(recursive: true);
    return;
  } on FileSystemException {
    // Fall through to per-file deletion with a tombstone fallback.
  }
  await for (final entity in directory.list(
    recursive: true,
    followLinks: false,
  )) {
    if (entity is File) await os.deleteFile(entity);
  }
  try {
    await directory.delete(recursive: true);
  } on FileSystemException {
    // A tombstoned file may still hold the directory; sweepLeftovers reaps it.
  }
}

/// A handle to the stored [file] of [key]: its own path, or with [exclusive] a private copy
/// the caller owns, removed on release.
Future<MaterializedFile> materializeNativeFile(
  File file,
  String key, {
  required bool exclusive,
}) async {
  if (!exclusive) {
    // Shared: the object's own path, no copy. Release is a no-op.
    return MaterializedFile(
      localPath: file.path,
      key: key,
      release: () async {},
    );
  }
  final tempDir = await Directory.systemTemp.createTemp('cellar_');
  final tempFile = File('${tempDir.path}/${file.path.split('/').last}');
  await file.copy(tempFile.path);
  return MaterializedFile(
    localPath: tempFile.path,
    key: key,
    release: () async {
      try {
        await tempFile.delete();
      } on FileSystemException {
        return; // The OS temp reaper owns it now.
      }
      try {
        await tempDir.delete();
      } on FileSystemException {
        // Non-empty or held: left to the OS.
      }
    },
  );
}
