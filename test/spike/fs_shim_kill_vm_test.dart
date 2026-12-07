// SPIKE (phase AI), question 2: a write killed at any moment leaves the old object or the
// whole new one at the key.
@TestOn('vm')
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';

void main() {
  test('a killed write leaves a whole object or none', () async {
    final temp = await Directory.systemTemp.createTemp('fs_shim_kill_');
    addTearDown(() => temp.delete(recursive: true));
    final program = '${temp.path}/child';
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'test/spike/support/fs_shim_write_child.dart',
      '-o',
      program,
    ]);
    expect(compiled.exitCode, 0, reason: '${compiled.stderr}');

    const size = 16 << 20;
    final random = Random(7);
    var objects = 0;
    var leftTemps = 0;
    for (var round = 0; round < 60; round++) {
      final root = '${temp.path}/root$round';
      final child = await Process.start(program, [root]);
      await child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((line) => line == 'STARTED');
      await Future<void>.delayed(Duration(milliseconds: random.nextInt(250)));
      child.kill(ProcessSignal.sigkill);
      await child.exitCode;

      final object = File('$root/k');
      if (object.existsSync()) {
        objects++;
        final bytes = object.readAsBytesSync();
        expect(bytes.length, size, reason: 'round $round: a partial object');
        expect(
          bytes.every((b) => b == bytes.first),
          isTrue,
          reason: 'round $round: two writes mixed',
        );
      }
      if (Directory(root).existsSync() &&
          Directory(
            root,
          ).listSync().any((e) => e.path.contains('.cellar_write.'))) {
        leftTemps++;
      }
      if (Directory(root).existsSync()) {
        Directory(root).deleteSync(recursive: true);
      }
    }
    print(
      'rounds=60 with an object=$objects, with an unfinished temp=$leftTemps',
    );
    expect(leftTemps, greaterThan(0), reason: 'no kill landed during a write');
    expect(objects, greaterThan(0), reason: 'no write ever finished');
  });
}
