/// `FsShimDataStore` in a real browser: the shared `DataStore` contract over the
/// origin-private file system, and what only a browser has: a write that never finishes, a
/// file handed out as a `Blob`. Invoked ONLY by the web runner.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:fs_shim/fs_browser.dart' show newFileSystemWeb;
import 'package:fs_shim/fs_opfs_web.dart' as fs;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../batteries/data_store_battery.dart';

/// A folder of the origin-private file system for one test, removed afterwards.
class _Fixture implements DataStoreFixture {
  final String root =
      '/cellar_fs_shim_${Random().nextInt(0x7fffffff).toRadixString(16)}';

  fs.Directory get _folder => fs.fileSystemOpfsWeb.directory(root);

  @override
  Future<void> setUp() async {}

  @override
  Future<void> tearDown() async {
    if (await _folder.exists()) await _folder.delete(recursive: true);
  }

  @override
  Future<DataStore> open() async => FsShimDataStore(root);

  @override
  Future<List<String>> leftovers() async => [
    if (await _folder.exists())
      await for (final entity in _folder.list(recursive: true))
        if (entity.path.contains(FsShimDataStore.writeTempSuffix)) entity.path,
  ];
}

Uint8List _bytes(int length, int seed) =>
    Uint8List.fromList(List.generate(length, (i) => (i + seed) & 0xff));

/// The same store over IndexedDB, as a browser without the origin-private file system has
/// it: a database for the suite, and a folder in it for each test.
class _IndexedDbFixture implements DataStoreFixture {
  static final fs.FileSystem _fileSystem = newFileSystemWeb(
    name: 'cellar_fs_shim_test_${Random().nextInt(0x7fffffff)}',
  );

  final String root = '/${Random().nextInt(0x7fffffff).toRadixString(16)}';

  fs.Directory get _folder => _fileSystem.directory(root);

  @override
  Future<void> setUp() async {}

  @override
  Future<void> tearDown() async {
    if (await _folder.exists()) await _folder.delete(recursive: true);
  }

  @override
  Future<DataStore> open() async =>
      FsShimDataStore.inBrowser(_fileSystem, root);

  @override
  Future<List<String>> leftovers() async => [
    if (await _folder.exists())
      await for (final entity in _folder.list(recursive: true))
        if (entity.path.contains(FsShimDataStore.writeTempSuffix)) entity.path,
  ];
}

void runFsShimDataStoreBattery() {
  runDataStoreBattery('FsShimDataStore', _Fixture.new);
  runDataStoreBattery('FsShimDataStore over IndexedDB', _IndexedDbFixture.new);

  test('over IndexedDB, a file is handed out as a Blob of its bytes', () async {
    final fixture = _IndexedDbFixture();
    final store = await fixture.open();
    addTearDown(() async {
      await store.dispose();
      await fixture.tearDown();
    });
    await store.write('k', _bytes(300, 4));

    final handle = await store.materialize('k');
    addTearDown(handle.release);

    final blob = handle.blob! as web.Blob;
    expect(
      (await blob.arrayBuffer().toDart).toDart.asUint8List(),
      _bytes(300, 4),
    );
  });

  group('FsShimDataStore in a browser', () {
    late _Fixture fixture;
    late DataStore store;

    setUp(() async {
      fixture = _Fixture();
      await fixture.setUp();
      store = await fixture.open();
    });

    tearDown(() async {
      await store.dispose();
      await fixture.tearDown();
    });

    test('this browser can host it', () {
      expect(FsShimDataStore.isSupported, isTrue);
    });

    group('with a file elsewhere in the origin-private file system', () {
      late fs.File outside;

      setUp(() async {
        outside = fs.fileSystemOpfsWeb.file('${fixture.root}_outside');
        await outside.writeAsBytes(_bytes(300, 7));
      });

      tearDown(() async {
        if (await outside.exists()) await outside.delete();
      });

      test('stageFile with move makes it the staged object', () async {
        final staged = await store.stageFile(outside.path, move: true);

        expect(await outside.exists(), isFalse);
        expect(await store.promote(staged.id, 'k'), isTrue);
        expect(await store.read('k'), _bytes(300, 7));
      });

      test('importFile copies it, or with move takes it', () async {
        await store.importFile('copied', outside.path);
        expect(await outside.exists(), isTrue);

        await store.importFile('moved', outside.path, move: true);

        expect(await outside.exists(), isFalse);
        expect(await store.read('copied'), _bytes(300, 7));
        expect(await store.read('moved'), _bytes(300, 7));
      });

      test('returnStaged puts a moved file back', () async {
        final staged = await store.stageFile(outside.path, move: true);

        await store.returnStaged(staged.id, outside.path);

        expect(await outside.readAsBytes(), _bytes(300, 7));
        expect(await store.isStaged(staged.id), isFalse);
      });

      test('a path that is not a file is not found', () async {
        await expectLater(
          store.stageFile('${fixture.root}_nowhere'),
          throwsA(isA<FileNotFoundError>()),
        );
        expect(await store.listStaged(), isEmpty);
      });

      test(
        'the file already stored at the key is refused, however its path is written',
        () async {
          await store.write('k', _bytes(10, 1));

          await expectLater(
            store.importFile('k', '${fixture.root}//k', move: true),
            throwsArgumentError,
          );
          expect(await store.read('k'), _bytes(10, 1));
        },
      );
    });

    test(
      'a write that has not finished is not an object, and the previous one stands',
      () async {
        await store.write('k', _bytes(100, 1));
        final finish = Completer<void>();
        Stream<List<int>> source() async* {
          // More than the file system keeps in memory, so it is on its way to disk.
          yield _bytes(8 << 20, 9);
          await finish.future;
        }

        final write = store.writeStream('k', source());
        await Future<void>.delayed(const Duration(milliseconds: 300));

        expect(await store.read('k'), _bytes(100, 1));
        expect((await store.list('')).map((e) => e.key), ['k']);

        finish.complete();
        await write;
        expect((await store.stat('k'))!.size, 8 << 20);
        expect(await fixture.leftovers(), isEmpty);
      },
    );

    test('sweepLeftovers removes a temp that no write owns', () async {
      await store.write('k', _bytes(10, 1));
      await fs.fileSystemOpfsWeb
          .file('${fixture.root}/k${FsShimDataStore.writeTempSuffix}dead')
          .writeAsBytes(Uint8List.fromList([1]));
      expect((await store.list('')).map((e) => e.key), ['k']);

      await store.sweepLeftovers();
      expect(await fixture.leftovers(), hasLength(1), reason: 'still young');

      await Future<void>.delayed(const Duration(milliseconds: 20));
      await store.sweepLeftovers(olderThan: Duration.zero);
      expect(await fixture.leftovers(), isEmpty);
      expect(await store.read('k'), _bytes(10, 1));
    });

    test('materialize hands out the Blob and an object URL of it', () async {
      await store.write('k', _bytes(300, 4));

      final handle = await store.materialize('k');
      addTearDown(handle.release);

      final blob = handle.blob! as web.Blob;
      expect(
        (await blob.arrayBuffer().toDart).toDart.asUint8List(),
        _bytes(300, 4),
      );
      final fetched = await web.window.fetch(handle.localPath.toJS).toDart;
      expect(
        (await fetched.arrayBuffer().toDart).toDart.asUint8List(),
        _bytes(300, 4),
      );
      await handle.release();
      await handle.release(); // Releasing twice is harmless.
    });
  });
}
