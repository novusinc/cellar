/// Bytes that are in a `DataStore` but are not an object yet: what `DataStore.stage`
/// returns, and what `DataStore.promote` makes the object at a key.
class StagedObject {
  /// A staged object named [id], [size] bytes long, whose bytes were written at
  /// [modified].
  const StagedObject({
    required this.id,
    required this.size,
    required this.modified,
  });

  /// What the store calls it until it is promoted or discarded.
  final String id;

  /// Its length in bytes.
  final int size;

  /// When its bytes were written (UTC).
  final DateTime modified;

  @override
  bool operator ==(Object other) =>
      other is StagedObject &&
      other.id == id &&
      other.size == size &&
      other.modified == modified;

  @override
  int get hashCode => Object.hash(id, size, modified);

  @override
  String toString() => 'StagedObject($id, $size bytes, $modified)';
}
