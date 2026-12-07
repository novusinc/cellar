// Writes one key over and over until it is killed. Each write is the whole object filled
// with one byte, so a torn one is visible.
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';

/// The size of the object each write puts down, in mebibytes.
const int writeMebibytes = 16;

Future<void> main(List<String> args) async {
  final store = FsShimDataStore(args[0]);
  stdout.writeln('STARTED');
  for (var round = 1; ; round++) {
    final chunk = Uint8List(1 << 20)..fillRange(0, 1 << 20, round % 251);
    await store.writeStream(
      'k',
      Stream.fromIterable(List.filled(writeMebibytes, chunk)),
    );
  }
}
