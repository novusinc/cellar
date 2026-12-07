// SPIKE (phase AI), question 9: what a browser does when an object is deleted or replaced
// while it is being read through the adapter.
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/src/data/fs_shim_data_store.dart';
import 'package:cellar/src/data/fs_shim_platform_web.dart';
import 'package:fs_shim/fs_opfs_web.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

void main() {
  const root = '/fs_shim_spike_open_delete';
  final store = FsShimDataStore(
    fileSystemOpfsWeb,
    root,
    platform: FsShimWebPlatform(fileSystemOpfsWeb),
  );
  final big = Uint8List.fromList(List.generate(8 << 20, (i) => i & 0xff));

  tearDownAll(() async {
    final folder = fileSystemOpfsWeb.directory(root);
    if (await folder.exists()) await folder.delete(recursive: true);
  });

  /// Reads [key], running [during] after the first piece, and says what came of it.
  Future<String> readWhile(String key, Future<void> Function() during) async {
    var received = 0;
    var acted = false;
    try {
      await for (final chunk in store.readStream(key)) {
        received += chunk.length;
        if (!acted) {
          acted = true;
          await during();
        }
      }
    } on Object catch (e) {
      return 'failed after $received bytes: ${e.runtimeType}';
    }
    return 'read $received bytes';
  }

  test('delete while reading', () async {
    await store.write('a', big);
    final outcome = await readWhile('a', () => store.delete('a'));
    print('delete while reading: $outcome; exists=${await store.exists('a')}');
  });

  test('replace while reading', () async {
    await store.write('b', big);
    final outcome = await readWhile('b', () => store.write('b', Uint8List(10)));
    print(
      'replace while reading: $outcome; size=${(await store.stat('b'))?.size}',
    );
  });

  test('a materialized object after its delete', () async {
    await store.write('c', big);
    final file = await store.materialize('c');
    await store.delete('c');
    String outcome;
    try {
      final buffer = await (file.blob! as web.Blob).arrayBuffer().toDart;
      outcome = 'still reads ${buffer.toDart.lengthInBytes} bytes';
    } on Object catch (e) {
      outcome = 'no longer reads ($e)';
    }
    print('materialized after delete: $outcome');
    await file.release();
  });
}
