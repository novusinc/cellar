/// iOS quirk: everything under the app sandbox is uploaded to iCloud
/// backup unless the item carries the exclusion resource property
/// ([AppleBackupExclusion]).
library;

import 'package:cellar/src/backends/file_system/os/apple_backup_exclusion.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/folder_flusher.dart';

/// See library doc.
class IosFileSystemOs extends DefaultFileSystemOs with AppleBackupExclusion {
  /// With a barrier, as on macOS: an `fsync` on Apple platforms does not keep
  /// the drive from writing later data before earlier data.
  @override
  Future<void> syncFolder(String path) =>
      FolderFlusher.shared.flush(path, barrier: true);
}
