/// A `DataStore` whose objects can be kept out of the device's backups.
///
/// What keeps something about those objects somewhere else (a metadata database)
/// asks the store, so that it stays out of backups with them: a store told
/// `osBackup: false` must leave nothing of what it holds in a backup.
abstract interface class BackupExcludable {
  /// Whether what the store holds is kept out of backups.
  bool get excludedFromBackup;

  /// Keeps [directory], which holds something about the store's objects, out of
  /// backups by the store's own means, creating it if need be. A directory takes
  /// everything in it along. Best effort, as for the objects: it never throws,
  /// and does nothing on a platform without such a thing.
  Future<void> excludeAlongside(String directory);
}
