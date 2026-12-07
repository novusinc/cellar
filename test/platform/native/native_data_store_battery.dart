/// What a data store over native files does beyond the shared contract: one file per object,
/// written atomically and durably, streamed, adopted by rename, with faults injected into the
/// OS seam. Run against `FileDataStore` and `FsShimDataStore`.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:cellar/cellar_lowlevel.dart' hide FileDataStore;
// The constants both stores write by, and the OS seam, so a test can inject an OS that
// dies, or refuses a rename, at a chosen step.
import 'package:cellar/src/data/file_data_store_native.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';

import '../../batteries/data_store_battery.dart';
import '../../harness/temp_dir.dart';

/// Makes the store under test over the directory [root], with [os] in place of the
/// platform's own behaviour and [osBackup] as the store's.
typedef NativeDataStoreFactory =
    DataStore Function(String root, {FileSystemOs? os, bool osBackup});

void runNativeDataStoreBattery(String label, NativeDataStoreFactory create) {
  group('$label over files', () {
    late Directory tempDir;
    late _FaultyOs os;
    late DataStore store;

    Uint8List bytes(int length, int seed) =>
        Uint8List.fromList(List.generate(length, (i) => (i + seed) & 0xff));

    setUp(() async {
      tempDir = await makeTempDir('data_store_');
      os = _FaultyOs();
      store = create('${tempDir.path}/root', os: os);
    });

    tearDown(() async {
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    /// Every file under the root, relative to it, temp files included.
    List<String> filesOnDisk() {
      final root = Directory('${tempDir.path}/root');
      if (!root.existsSync()) return [];
      return [
        for (final e in root.listSync(recursive: true))
          if (e is File) e.path.substring(root.path.length + 1),
      ]..sort();
    }

    runDataStoreBattery(label, () => _NativeFixture(create));

    group('backups', () {
      String root() => '${tempDir.path}/root';

      DataStore excluded(_RecordingOs os) =>
          create(root(), os: os, osBackup: false);

      test('a store is backed up unless it is told otherwise', () async {
        final os = _RecordingOs();
        final plain = create(root(), os: os);

        await plain.write('a', bytes(3, 1));

        expect((plain as BackupExcludable).excludedFromBackup, isFalse);
        expect(os.excluded, isEmpty);
      });

      test('an excluded one says so and marks its root as it writes', () async {
        final os = _RecordingOs();
        final store = excluded(os);

        await store.write('a', bytes(3, 1));
        await store.write('b', bytes(3, 2));

        expect((store as BackupExcludable).excludedFromBackup, isTrue);
        expect(os.excluded, [root()]);
      });

      test('a staged object is in the marked root too', () async {
        final os = _RecordingOs();

        await excluded(os).stageBytes(bytes(3, 1));

        expect(os.excluded, [root()]);
      });

      test('a folder of records about it is made and marked', () async {
        final os = _RecordingOs();
        final records = '${tempDir.path}/records';

        await (excluded(os) as BackupExcludable).excludeAlongside(records);

        expect(os.excluded, [records]);
        expect(Directory(records).existsSync(), isTrue);
      });

      test('a mark that cannot be set fails nothing', () async {
        final os = _RecordingOs()..refuseExclusion = true;
        final store = excluded(os);

        await store.write('a', bytes(3, 1));
        await (store as BackupExcludable).excludeAlongside(
          '${tempDir.path}/records',
        );

        expect(await store.read('a'), bytes(3, 1));
      });
    });

    group('an object is one file of bytes', () {
      test('there is no sidecar: the directory holds the one file', () async {
        await store.write('a/b', bytes(10, 1));

        expect(filesOnDisk(), ['a/b']);
      });
    });

    group('what a write puts down survives a power cut', () {
      test(
        'a staged object is in a flushed folder before it is handed out, and a promotion '
        'flushes the folders it made and renamed into',
        () async {
          final dir = await makeTempDir('fds_sync_');
          addTearDown(() => dir.delete(recursive: true));
          final os = _RecordingOs();
          final store = create(dir.path, os: os);
          addTearDown(store.dispose);
          final staged = await store.stageBytes(Uint8List.fromList([1, 2]));
          expect(os.synced.last, endsWith('.cellar_staged'));
          os.synced.clear();
          await store.promote(staged.id, 'x/y/k');
          expect(os.synced, [
            // The two folders it made (x, then x/y), each in its parent.
            '${dir.path}/x',
            dir.path,
            // The rename into the key's folder.
            '${dir.path}/x/y',
          ]);
        },
      );

      test('a write flushes the folder it renames into', () async {
        final dir = await makeTempDir('fds_sync_');
        addTearDown(() => dir.delete(recursive: true));
        final os = _RecordingOs();
        final store = create(dir.path, os: os);
        addTearDown(store.dispose);
        await store.write('k', Uint8List.fromList([1]));
        os.synced.clear();
        await store.write('k', Uint8List.fromList([2]));
        expect(os.synced, [dir.path]);
      });
    });

    group('a write is atomic', () {
      test('a process that dies before the promote keeps the previous object; '
          'what it left is not an object', () async {
        await store.write('k', bytes(100, 1));

        os.crashOnNextRename = true;
        await expectLater(
          store.write('k', bytes(200, 2)),
          throwsA(isA<_Crash>()),
        );

        expect(await store.read('k'), bytes(100, 1));
        expect(
          filesOnDisk().where((f) => f.contains(FileDataStore.writeTempSuffix)),
          hasLength(1),
          reason: 'a dead process cleans nothing up',
        );
        expect((await store.list('')).map((e) => e.key), ['k']);
      });

      test('a write to a new key that dies leaves no object', () async {
        os.crashOnNextRename = true;
        await expectLater(
          store.writeStream('k', Stream.value(bytes(300, 3))),
          throwsA(isA<_Crash>()),
        );

        expect(await store.exists('k'), isFalse);
        expect(await store.list(''), isEmpty);
      });

      test('sweepLeftovers removes a temp old enough that no write owns it, '
          'and leaves a fresh one', () async {
        os.crashOnNextRename = true;
        await expectLater(
          store.write('a', bytes(10, 1)),
          throwsA(isA<_Crash>()),
        );
        os.crashOnNextRename = true;
        await expectLater(
          store.write('b', bytes(10, 1)),
          throwsA(isA<_Crash>()),
        );
        os.dead = false;
        await store.write('keep', bytes(10, 1));
        final temps = Directory('${tempDir.path}/root')
            .listSync()
            .whereType<File>()
            .where((f) => f.path.contains(FileDataStore.writeTempSuffix))
            .toList();
        // One temp is made old; the other is a write that is still going.
        temps.first.setLastModifiedSync(
          DateTime.now().subtract(const Duration(minutes: 10)),
        );

        await store.sweepLeftovers();

        expect(
          filesOnDisk().where((f) => f.contains(FileDataStore.writeTempSuffix)),
          hasLength(1),
        );
        expect(await store.read('keep'), bytes(10, 1));
      });
    });

    group('list', () {
      test('a tombstone and a write temp are not listed', () async {
        await store.write('other', bytes(40, 1));
        File(
          '${tempDir.path}/root/other${FileDataStore.tombstoneSuffix}1',
        ).writeAsBytesSync([1]);
        File(
          '${tempDir.path}/root/other${FileDataStore.writeTempSuffix}ab',
        ).writeAsBytesSync([1]);

        expect((await store.list('other')).map((e) => e.key), ['other']);
      });

      test(
        'listInOrder lists no tombstone, no write temp, and nothing under a name that '
        'begins with a dot',
        () async {
          await store.write('other', bytes(40, 1));
          File(
            '${tempDir.path}/root/other${FileDataStore.tombstoneSuffix}1',
          ).writeAsBytesSync([1]);
          File(
            '${tempDir.path}/root/other${FileDataStore.writeTempSuffix}ab',
          ).writeAsBytesSync([1]);
          File('${tempDir.path}/root/.hidden/x')
            ..createSync(recursive: true)
            ..writeAsBytesSync([1]);

          expect(await store.listInOrder().map((e) => e.key).toList(), [
            'other',
          ]);
        },
      );
    });

    group('delete', () {
      test('an empty prefix removes every object and keeps the root', () async {
        await store.write('photos/a', bytes(10, 1));
        await store.deletePrefix('');

        expect(await store.list(''), isEmpty);
        expect(Directory('${tempDir.path}/root').existsSync(), isTrue);
      });
    });

    group('importFile', () {
      late File source;

      setUp(() async {
        source = File('${tempDir.path}/picked.bin')
          ..writeAsBytesSync(bytes(500, 7));
      });

      test('copies the file and leaves the source', () async {
        await store.importFile('k', source.path);

        expect(await store.read('k'), bytes(500, 7));
        expect(source.existsSync(), isTrue);
      });

      test('with move, the file itself is renamed into place', () async {
        await store.importFile('k', source.path, move: true);

        expect(await store.read('k'), bytes(500, 7));
        expect(source.existsSync(), isFalse);
        expect(os.renamed, contains(source.path));
        expect(
          os.renamed.where((p) => p.contains(FileDataStore.writeTempSuffix)),
          isEmpty,
          reason: 'no copy through a temp: the bytes were not copied',
        );
      });

      test('with move, a refused rename falls back to a copy and deletes the '
          'source only afterwards', () async {
        os.refuseRenameOf = source.path;

        await store.importFile('k', source.path, move: true);

        expect(await store.read('k'), bytes(500, 7));
        expect(source.existsSync(), isFalse);
      });

      test('a move that falls back and then fails keeps the source', () async {
        os.refuseRenameOf = source.path;
        os.crashOnNextRename = true;
        // The refused rename is not the crash: the promote of the copy is.
        os.crashAfterRefusal = true;

        await expectLater(
          store.importFile('k', source.path, move: true),
          throwsA(isA<_Crash>()),
        );

        expect(source.existsSync(), isTrue);
        expect(await store.exists('k'), isFalse);
      });

      test('a path that is not a file is not found', () async {
        await expectLater(
          store.importFile('k', '${tempDir.path}/nope'),
          throwsA(isA<FileNotFoundError>()),
        );
      });

      test('the file already stored at the key is refused', () async {
        await store.write('k', bytes(10, 1));

        await expectLater(
          store.importFile('k', '${tempDir.path}/root/k'),
          throwsArgumentError,
        );
        expect(await store.read('k'), bytes(10, 1));
      });
    });

    group('a write in two steps, with files', () {
      late File source;

      setUp(() async {
        source = File('${tempDir.path}/picked.bin')
          ..writeAsBytesSync(bytes(500, 7));
      });

      test('a staged object waits in its own folder inside the root', () async {
        final staged = await store.stageBytes(bytes(10, 1));

        expect(
          File(
            '${tempDir.path}/root/${FileDataStore.stagedDirectory}/${staged.id}',
          ).existsSync(),
          isTrue,
        );
        expect(await store.list(''), isEmpty);
      });

      test('a promotion is one rename: no bytes are copied', () async {
        final staged = await store.stageBytes(bytes(10, 1));
        os.renamed.clear();

        await store.promote(staged.id, 'a/k');

        expect(os.renamed, hasLength(1));
        expect(await store.read('a/k'), bytes(10, 1));
      });

      test(
        'a promotion that dies leaves the staged object, and the key as it was',
        () async {
          await store.write('k', bytes(5, 1));
          final staged = await store.stageBytes(bytes(10, 2));
          os.crashOnNextRename = true;

          await expectLater(
            store.promote(staged.id, 'k'),
            throwsA(isA<_Crash>()),
          );

          expect(await store.read('k'), bytes(5, 1));
          expect(await store.isStaged(staged.id), isTrue);
          // A store opened afterwards does what the dead one owed.
          final next = create('${tempDir.path}/root');
          expect(await next.promote(staged.id, 'k'), isTrue);
          expect(await next.read('k'), bytes(10, 2));
        },
      );

      test('stageFile copies the file and leaves the source', () async {
        final staged = await store.stageFile(source.path);

        expect(source.existsSync(), isTrue);
        expect(staged.size, 500);
        await store.promote(staged.id, 'k');
        expect(await store.read('k'), bytes(500, 7));
      });

      test(
        'stageFile with move makes the file itself the staged object',
        () async {
          final staged = await store.stageFile(source.path, move: true);

          expect(source.existsSync(), isFalse);
          expect(os.renamed, contains(source.path));
          await store.promote(staged.id, 'k');
          expect(await store.read('k'), bytes(500, 7));
        },
      );

      test('stageFile with move, when the rename is refused, copies and then '
          'deletes the source', () async {
        os.refuseRenameOf = source.path;

        final staged = await store.stageFile(source.path, move: true);

        expect(source.existsSync(), isFalse);
        await store.promote(staged.id, 'k');
        expect(await store.read('k'), bytes(500, 7));
      });

      test('stageFile of a path that is not a file is not found', () async {
        await expectLater(
          store.stageFile('${tempDir.path}/nope'),
          throwsA(isA<FileNotFoundError>()),
        );
        expect(await store.listStaged(), isEmpty);
      });

      test('returnStaged puts a moved file back where it came from', () async {
        final staged = await store.stageFile(source.path, move: true);

        await store.returnStaged(staged.id, source.path);

        expect(source.readAsBytesSync(), bytes(500, 7));
        expect(await store.isStaged(staged.id), isFalse);
      });
    });

    group('materialize', () {
      test('a handle has no Blob: that is the web\'s', () async {
        await store.write('k', bytes(5, 1));

        final handle = await store.materialize('k');
        addTearDown(handle.release);

        expect(handle.blob, isNull);
      });

      test('shared gives the object\'s own path, with no copy', () async {
        await store.write('k', bytes(10, 1));

        final handle = await store.materialize('k');

        expect(handle.localPath, '${tempDir.path}/root/k');
        await handle.release();
        expect(
          await store.exists('k'),
          isTrue,
          reason: 'release keeps the object',
        );
      });

      test('exclusive gives a private copy that release deletes', () async {
        await store.write('k', bytes(10, 1));

        final handle = await store.materialize('k', exclusive: true);

        expect(handle.localPath, isNot('${tempDir.path}/root/k'));
        expect(File(handle.localPath).readAsBytesSync(), bytes(10, 1));
        await handle.release();
        expect(File(handle.localPath).existsSync(), isFalse);
        expect(await store.read('k'), bytes(10, 1));
      });
    });
  });
}

/// The native store over a temp directory, for the shared `DataStore` battery.
class _NativeFixture implements DataStoreFixture {
  _NativeFixture(this._create);

  final NativeDataStoreFactory _create;
  late Directory _dir;

  @override
  Future<void> setUp() async => _dir = await makeTempDir('data_store_battery_');

  @override
  Future<void> tearDown() async {
    if (_dir.existsSync()) await _dir.delete(recursive: true);
  }

  @override
  Future<DataStore> open() async => _create('${_dir.path}/root');

  @override
  Future<List<String>> leftovers() async {
    final root = Directory('${_dir.path}/root');
    if (!root.existsSync()) return [];
    return [
      for (final e in root.listSync(recursive: true))
        if (e is File && e.path.contains(FileDataStore.writeTempSuffix))
          e.path.substring(root.path.length + 1),
    ];
  }
}

class _Crash implements Exception {}

/// An OS that can "die" at the promote step, refuse one rename (as a different volume does),
/// and records every rename that ran.
class _FaultyOs extends DefaultFileSystemOs {
  bool crashOnNextRename = false;
  bool crashAfterRefusal = false;
  bool dead = false;
  String? refuseRenameOf;

  /// The source path of every rename that ran.
  final List<String> renamed = [];

  @override
  Future<void> renameOver(File from, String toPath) async {
    if (from.path == refuseRenameOf) {
      refuseRenameOf = null;
      // A refused rename moves nothing: a different volume says so.
      if (!crashAfterRefusal) crashOnNextRename = false;
      throw const FileSystemException('cross-device link');
    }
    if (crashOnNextRename) {
      crashOnNextRename = false;
      dead = true;
      throw _Crash();
    }
    renamed.add(from.path);
    await super.renameOver(from, toPath);
  }

  @override
  Future<void> deleteFile(File file) async {
    // A dead process deletes nothing; the test reads the wreckage.
    if (dead && file.path.contains(FileDataStore.writeTempSuffix)) return;
    await super.deleteFile(file);
  }
}

/// The default seam, recording the folders it flushes and keeps out of backups.
class _RecordingOs extends DefaultFileSystemOs {
  final List<String> synced = [];
  final List<String> excluded = [];
  bool refuseExclusion = false;

  @override
  Future<bool> excludeFromBackup(String directoryPath) async {
    if (refuseExclusion) throw const FileSystemException('refused');
    excluded.add(directoryPath);
    return true;
  }

  @override
  Future<void> syncFolder(String path) async {
    synced.add(path);
    await super.syncFolder(path);
  }
}
