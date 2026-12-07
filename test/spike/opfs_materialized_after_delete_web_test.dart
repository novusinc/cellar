// SPIKE (phase AI): the same probe on cellar's own OpfsDataStore, to tell browser behaviour
// from the library's.
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

void main() {
  test('a materialized object after its delete (OpfsDataStore)', () async {
    final store = OpfsDataStore('opfs_spike_materialized');
    await store.write('c', Uint8List(8 << 20));
    final file = await store.materialize('c');
    await store.delete('c');
    String outcome;
    try {
      final buffer = await (file.blob! as web.Blob).arrayBuffer().toDart;
      outcome = 'still reads ${buffer.toDart.lengthInBytes} bytes';
    } on Object catch (e) {
      outcome = 'no longer reads ($e)';
    }
    print('OpfsDataStore materialized after delete: $outcome');
    await file.release();
    await store.deletePrefix('');
  });
}
