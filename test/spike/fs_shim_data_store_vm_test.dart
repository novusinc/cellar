// SPIKE (phase AI): the shared `DataStore` battery over fs_shim's `dart:io` file system.
@TestOn('vm')
library;

import 'dart:io';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/data/fs_shim_data_store.dart';
import 'package:cellar/src/data/fs_shim_platform_native.dart';
import 'package:fs_shim/fs_io.dart' show fileSystemIo;
import 'package:test/test.dart';

import '../batteries/data_store_battery.dart';

class _Fixture implements DataStoreFixture {
  late Directory temp;

  @override
  Future<void> setUp() async =>
      temp = await Directory.systemTemp.createTemp('fs_shim_spike_');

  @override
  Future<void> tearDown() async {
    if (temp.existsSync()) await temp.delete(recursive: true);
  }

  @override
  Future<DataStore> open() async => FsShimDataStore(
    fileSystemIo,
    '${temp.path}/root',
    platform: FsShimNativePlatform(),
  );

  @override
  Future<List<String>> leftovers() async => [
    if (temp.existsSync())
      for (final entity in temp.listSync(recursive: true))
        if (entity is File &&
            entity.path.contains(FsShimDataStore.writeTempSuffix))
          entity.path,
  ];
}

void main() => runDataStoreBattery('FsShimDataStore (io)', _Fixture.new);
