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

  /// The code unit at [i] of what it sorts as (its name, and a slash for a folder), or
  /// -1 past the end.
  int _unitAt(int i) => i < name.length
      ? name.codeUnitAt(i)
      : (i == name.length && isFolder ? 0x2f : -1);

  /// The length of what it sorts as.
  int get _length => name.length + (isFolder ? 1 : 0);

  /// The order of two entries of one folder: of their names, a folder's followed by a
  /// slash, compared a code unit at a time as `String.compareTo` does. No string is
  /// made for it: sorting a folder of 50,000 names compares about 800,000 times, and
  /// making `'$name/'` at each comparison grew the process by tens of megabytes.
  static int compare(KeyOrderEntry a, KeyOrderEntry b) {
    final n = a._length < b._length ? a._length : b._length;
    for (var i = 0; i < n; i++) {
      final d = a._unitAt(i) - b._unitAt(i);
      if (d != 0) return d;
    }
    return a._length - b._length;
  }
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
