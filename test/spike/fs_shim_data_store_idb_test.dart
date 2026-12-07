// SPIKE (phase AI): the shared `DataStore` battery over fs_shim's IndexedDB file system,
// which a browser without OPFS would use. `materialize` is not covered: there is no file
// there to make a `Blob` from without reading it whole.
@TestOn('browser')
library;

import 'dart:math';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/data/fs_shim_data_store.dart';
import 'package:cellar/src/data/fs_shim_platform_web.dart';
import 'package:fs_shim/fs_browser.dart';
import 'package:test/test.dart';

import '../batteries/data_store_battery.dart';

class _Fixture implements DataStoreFixture {
  final String root =
      '/fs_shim_spike_${Random().nextInt(0x7fffffff).toRadixString(16)}';

  @override
  Future<void> setUp() async {}

  @override
  Future<void> tearDown() async {
    final folder = fileSystemWeb.directory(root);
    if (await folder.exists()) await folder.delete(recursive: true);
  }

  @override
  Future<DataStore> open() async => FsShimDataStore(
    fileSystemWeb,
    root,
    platform: FsShimWebPlatform(fileSystemWeb),
  );

  @override
  Future<List<String>> leftovers() async {
    final folder = fileSystemWeb.directory(root);
    if (!await folder.exists()) return [];
    return [
      await for (final entity in folder.list(recursive: true))
        if (entity is File &&
            entity.path.contains(FsShimDataStore.writeTempSuffix))
          entity.path,
    ];
  }
}

void main() => runDataStoreBattery('FsShimDataStore (idb)', _Fixture.new);
