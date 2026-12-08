/// macOS quirk: Time Machine backs up everything unless a directory
/// carries the sticky exclusion ([AppleBackupExclusion]).
library;

import 'package:cellar/src/backends/file_system/os/apple_backup_exclusion.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/folder_flusher.dart';

/// See library doc.
class MacosFileSystemOs extends DefaultFileSystemOs with AppleBackupExclusion {
  /// With a barrier: an `fsync` on Apple platforms does not keep the drive
  /// from writing later data before earlier data (see `folder_sync.dart`).
  @override
  Future<void> syncFolder(String path) =>
      FolderFlusher.shared.flush(path, barrier: true);
}
