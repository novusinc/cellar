import 'package:cellar/src/backends/file_system/os/file_system_os.dart';

/// Keeps [directory] and everything in it out of the device's backups
/// ([excluded] true), or lets it back in (false): for a folder that goes with a
/// store's objects and is not one of its own, such as a metadata database's.
/// Excluding creates the folder if need be; letting it back creates nothing.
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
    if (excluded) {
      // The mark can only go on something that exists.
      await system.createFolder(directory);
      await system.excludeFromBackup(directory);
    } else {
      await system.includeInBackup(directory);
    }
  } on Exception {
    // A caller is never failed because the flag could not be set.
  }
}
