/// How a folder's entries are walked so that the keys under them come out in the order
/// of strings, which is the order a database keeps its keys in.
///
/// Every key under a folder named `n` begins with `n/`, so the folder sorts as `n/`:
/// `a.b` (a file) comes before the folder `a`, whose keys begin `a/`, because `.` comes
/// before `/`; and the folder `a` comes before the file `a0`, because `/` comes before
/// `0`. The keys under one folder are next to one another in that order, so walking a
/// folder when it is reached gives the order of strings, one folder's names at a time.
library;

/// One entry of a folder: a name, and whether it is a folder.
class KeyOrderEntry {
  /// An entry named [name].
  const KeyOrderEntry(this.name, {required this.isFolder});

  /// The entry's name in its folder.
  final String name;

  /// Whether it is a folder (its keys begin with its name and a slash).
  final bool isFolder;

  /// What it sorts as.
  String get _order => isFolder ? '$name/' : name;

  /// The order of two entries of one folder.
  static int compare(KeyOrderEntry a, KeyOrderEntry b) =>
      a._order.compareTo(b._order);
}

/// Whether a folder whose keys all begin with [folderKey] (which ends in a slash) may
/// hold a key that comes after [after]: either [after] is inside it, or the whole folder
/// comes after it.
bool folderHasKeysAfter(String folderKey, String? after) =>
    after == null ||
    after.startsWith(folderKey) ||
    folderKey.compareTo(after) > 0;

/// What [after] means inside the folder of [folderKey]: itself when it falls inside the
/// folder, and nothing (every key there comes after it) when it does not.
String? afterWithin(String folderKey, String? after) =>
    after != null && after.startsWith(folderKey) ? after : null;
