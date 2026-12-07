/// A process killed at any moment of a write leaves the previous object or the whole new one
/// at the key, never part of one.
@TestOn('vm')
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import 'support/fs_shim_write_child.dart' show writeMebibytes;

const int _rounds = 30;

void main() {
  test('a killed write leaves a whole object or none', () async {
    final temp = await makeTempDir('fs_shim_kill_');
    addTearDown(() => temp.delete(recursive: true));
    final program = '${temp.path}/child';
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'test/platform/native/support/fs_shim_write_child.dart',
      '-o',
      program,
    ]);
    expect(compiled.exitCode, 0, reason: '${compiled.stderr}');

    final random = Random(7);
    var objects = 0;
    var unfinished = 0;
    for (var round = 0; round < _rounds; round++) {
      final root = Directory('${temp.path}/root$round');
      final child = await Process.start(program, [root.path]);
      await child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((line) => line == 'STARTED');
      await Future<void>.delayed(Duration(milliseconds: random.nextInt(250)));
      child.kill(ProcessSignal.sigkill);
      await child.exitCode;
      if (!root.existsSync()) continue;

      final object = File('${root.path}/k');
      if (object.existsSync()) {
        objects++;
        final bytes = object.readAsBytesSync();
        expect(
          bytes.length,
          writeMebibytes << 20,
          reason: 'round $round: a partial object',
        );
        expect(
          bytes.every((b) => b == bytes.first),
          isTrue,
          reason: 'round $round: two writes mixed',
        );
      }
      if (root.listSync().any(
        (e) => e.path.contains(FsShimDataStore.writeTempSuffix),
      )) {
        unfinished++;
      }
      root.deleteSync(recursive: true);
    }
    // Else the test showed nothing.
    expect(unfinished, greaterThan(0), reason: 'no kill landed during a write');
    expect(objects, greaterThan(0), reason: 'no write ever finished');
  });
}
