/// What `FileMetadataStore.rebuild` did.
class RebuildReport {
  /// A report of a rebuild that kept [kept] records, added [added] for files that had
  /// none and dropped [dropped] whose file was gone, restoring [restored] of the
  /// records it wrote from a snapshot.
  const RebuildReport({
    this.kept = 0,
    this.added = 0,
    this.dropped = 0,
    this.restored = 0,
  });

  /// Records whose file is there, left as they were.
  final int kept;

  /// Files that had no record, for which one was made (a key, a size and a time from
  /// the file; the rest from a snapshot where there is one, and a default where not).
  final int added;

  /// Records whose file is gone, which were removed.
  final int dropped;

  /// Of the records made, how many took their content type, metadata and use counts
  /// from a snapshot.
  final int restored;

  @override
  bool operator ==(Object other) =>
      other is RebuildReport &&
      other.kept == kept &&
      other.added == added &&
      other.dropped == dropped &&
      other.restored == restored;

  @override
  int get hashCode => Object.hash(kept, added, dropped, restored);

  @override
  String toString() =>
      'RebuildReport(kept: $kept, added: $added, dropped: $dropped, '
      'restored: $restored)';
}
