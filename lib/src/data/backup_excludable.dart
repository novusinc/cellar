/// A `DataStore` whose objects can be kept out of the device's backups, saying
/// whether they are (`osBackup: false`).
///
/// What keeps records about those objects somewhere else (a metadata database)
/// asks, to decide whether its own folder is backed up (`setExcludedFromBackup`).
abstract interface class BackupExcludable {
  /// Whether what the store holds is kept out of backups.
  bool get excludedFromBackup;
}
