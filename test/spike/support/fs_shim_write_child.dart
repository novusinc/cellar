// SPIKE (phase AI): writes one key over and over through the adapter until it is killed.
// Each write is the whole object filled with one byte, so a torn one is visible.
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/data/fs_shim_data_store.dart';
import 'package:cellar/src/data/fs_shim_platform_native.dart';
import 'package:fs_shim/fs_io.dart' show fileSystemIo;

Future<void> main(List<String> args) async {
  final store = FsShimDataStore(
    fileSystemIo,
    args[0],
    platform: FsShimNativePlatform(),
  );
  const megabytes = 16;
  stdout.writeln('STARTED');
  for (var round = 1; ; round++) {
    final chunk = Uint8List(1 << 20)..fillRange(0, 1 << 20, round % 251);
    await store.writeStream(
      'k',
      Stream.fromIterable(List.filled(megabytes, chunk)),
    );
  }
}
