import 'dart:math';

import 'package:cellar/src/data/key_order.dart';
import 'package:test/test.dart';

/// What an entry sorts as, made as a string: the definition [KeyOrderEntry.compare]
/// keeps without making it.
String sortsAs(KeyOrderEntry e) => e.isFolder ? '${e.name}/' : e.name;

void main() {
  test('compares as a name, and a slash after a folder\'s, would', () {
    final random = Random(1);
    // Units around the slash ('-' and '.' come before it, '0' after), so that a folder
    // and a file whose names share a beginning are told apart by the slash.
    const units = ['-', '.', '0', 'a', 'b', 'Z'];
    final entries = [
      for (var i = 0; i < 400; i++)
        KeyOrderEntry(
          [
            for (var n = 0; n < 1 + random.nextInt(4); n++)
              units[random.nextInt(units.length)],
          ].join(),
          isFolder: random.nextBool(),
        ),
      // A folder and a file of one name, and names that are prefixes of each other.
      const KeyOrderEntry('a', isFolder: true),
      const KeyOrderEntry('a', isFolder: false),
      const KeyOrderEntry('a-', isFolder: false),
      const KeyOrderEntry('a0', isFolder: false),
    ];
    for (final a in entries) {
      for (final b in entries) {
        expect(
          KeyOrderEntry.compare(a, b).sign,
          sortsAs(a).compareTo(sortsAs(b)).sign,
          reason: '${sortsAs(a)} and ${sortsAs(b)}',
        );
      }
    }
  });
}
