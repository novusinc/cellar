import 'package:cellar/src/backends/file_system/os/file_system_os.dart';

/// Keeps [directory] and everything in it out of the device's backups
/// ([excluded] true), or lets it back in (false), creating it if need be: for a
/// folder that goes with a store's objects and is not one of its own, such as a
/// metadata database's.
///
/// Best effort, as for a store's folder: it never throws. iOS and macOS only;
/// elsewhere it does nothing (see `PartitionConfig.osBackup`). [os] replaces the
/// per-OS behaviour in a test.
Future<void> setExcludedFromBackup(
  String directory, {
  required bool excluded,
  FileSystemOs? os,
}) async {
  final system = os ?? FileSystemOs.current();
  try {
    await system.createFolder(directory);
    if (excluded) {
      await system.excludeFromBackup(directory);
    } else {
      await system.includeInBackup(directory);
    }
  } on Exception {
    // A caller is never failed because the flag could not be set.
  }
}
