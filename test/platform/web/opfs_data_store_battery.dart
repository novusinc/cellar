/// `OpfsDataStore` in a real browser: the shared `DataStore` contract over the origin-private
/// file system, and what only a browser has — a write that never finishes, an object URL.
/// Invoked ONLY by the web runner.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../batteries/data_store_battery.dart';

/// A directory of the origin-private file system for one test, removed afterwards.
class _OpfsFixture implements DataStoreFixture {
  _OpfsFixture({this.now});

  /// The clock the stores opened here use, or the real one.
  DateTime Function()? now;

  final String name =
      'cellar_test_${Random().nextInt(0x7fffffff).toRadixString(16)}';

  @override
  Future<void> setUp() async {}

  @override
  Future<void> tearDown() async {
    final root = await web.window.navigator.storage.getDirectory().toDart;
    try {
      await root
          .removeEntry(name, web.FileSystemRemoveOptions(recursive: true))
          .toDart;
    } on Object {
      // Never created.
    }
  }

  @override
  Future<DataStore> open() async => now == null
      ? OpfsDataStore(name)
      : OpfsDataStore(name, now: () => now!());

  /// Makes a closed file [name] beside the objects, as a tab that died leaves behind.
  Future<void> plant(String name) async {
    final root = await web.window.navigator.storage.getDirectory().toDart;
    final directory = await root
        .getDirectoryHandle(
          this.name,
          web.FileSystemGetDirectoryOptions(create: true),
        )
        .toDart;
    final handle = await directory
        .getFileHandle(name, web.FileSystemGetFileOptions(create: true))
        .toDart;
    final writable = await handle.createWritable().toDart;
    await writable.write(_bytes(10, 1).toJS).toDart;
    await writable.close().toDart;
  }

  /// The temps of writes that have not finished. The browser keeps a swap file of its own
  /// beside each (`.crswap`) for as long as the writer is open, which is not one of ours.
  Future<List<String>> pending() async => [
    for (final name in await leftovers())
      if (!name.endsWith('.crswap')) name,
  ];

  @override
  Future<List<String>> leftovers() async {
    final root = await web.window.navigator.storage.getDirectory().toDart;
    final found = <String>[];
    Future<void> walk(
      web.FileSystemDirectoryHandle directory,
      String path,
    ) async {
      final iterator = directory.callMethod<JSObject>('values'.toJS);
      while (true) {
        final step = await iterator
            .callMethod<JSPromise<JSObject>>('next'.toJS)
            .toDart;
        if (step.getProperty<JSBoolean>('done'.toJS).toDart) break;
        final handle = step.getProperty<web.FileSystemHandle>('value'.toJS);
        if (handle.kind == 'directory') {
          await walk(
            handle as web.FileSystemDirectoryHandle,
            '$path${handle.name}/',
          );
        } else if (handle.name.contains(OpfsDataStore.writeTempSuffix)) {
          found.add('$path${handle.name}');
        }
      }
    }

    try {
      await walk(
        await root
            .getDirectoryHandle(name, web.FileSystemGetDirectoryOptions())
            .toDart,
        '',
      );
    } on Object {
      return []; // Never created.
    }
    return found;
  }
}

Uint8List _bytes(int length, int seed) =>
    Uint8List.fromList(List.generate(length, (i) => (i + seed) & 0xff));

void runOpfsDataStoreBattery() {
  runDataStoreBattery('OpfsDataStore', _OpfsFixture.new);

  group('OpfsDataStore in a browser', () {
    late _OpfsFixture fixture;
    late DateTime clock;
    late DataStore store;

    setUp(() async {
      clock = DateTime.utc(2026, 11, 28, 12);
      fixture = _OpfsFixture(now: () => clock);
      await fixture.setUp();
      store = await fixture.open();
    });

    tearDown(() async {
      await store.dispose();
      await fixture.tearDown();
    });

    test('this browser can host it', () {
      expect(OpfsDataStore.isSupported, isTrue);
    });

    test('a store is made of a directory name in the key grammar', () {
      expect(() => OpfsDataStore('has space'), throwsA(isA<InvalidKeyError>()));
      expect(() => OpfsDataStore('../up'), throwsA(isA<InvalidKeyError>()));
      expect(() => OpfsDataStore(''), throwsA(isA<InvalidKeyError>()));
    });

    test('two stores in two directories do not see each other', () async {
      final other = OpfsDataStore('${fixture.name}_other');
      addTearDown(() async {
        await other.deletePrefix('');
        await other.dispose();
      });
      await store.write('k', _bytes(10, 1));
      await other.write('k', _bytes(20, 2));

      await store.deletePrefix('');

      expect(await store.list(''), isEmpty);
      expect(await other.read('k'), _bytes(20, 2));
    });

    test('there is no file to import in a browser', () async {
      await expectLater(
        store.importFile('k', '/some/path'),
        throwsUnsupportedError,
      );
    });

    group('a write that never finishes (a tab that died)', () {
      /// Starts a write that has put [first] into its temp and waits for [finish]. The
      /// returned future completes with the write.
      Future<void> unfinished(
        DataStore on,
        String key,
        Uint8List first,
        Completer<void> finish,
      ) {
        Stream<List<int>> source() async* {
          yield first;
          await finish.future;
        }

        return on.writeStream(key, source());
      }

      /// Lets the temp be made and written to.
      Future<void> settle() =>
          Future<void>.delayed(const Duration(milliseconds: 200));

      test('is not an object: the previous one stands and the temp is not '
          'listed', () async {
        await store.write('k', _bytes(100, 1));
        final finish = Completer<void>();
        final write = unfinished(store, 'k', _bytes(50, 9), finish);
        await settle();

        expect(await store.read('k'), _bytes(100, 1));
        expect((await store.list('')).map((e) => e.key), ['k']);
        expect(await fixture.pending(), hasLength(1));

        finish.complete();
        await write;
        expect(await store.read('k'), _bytes(50, 9));
        expect(await fixture.leftovers(), isEmpty);
      });

      test('a new key stays absent until the write finishes', () async {
        final finish = Completer<void>();
        final write = unfinished(store, 'fresh', _bytes(10, 1), finish);
        await settle();

        expect(await store.exists('fresh'), isFalse);
        expect(await store.list(''), isEmpty);

        finish.complete();
        await write;
        expect(await store.read('fresh'), _bytes(10, 1));
      });

      test('sweepLeftovers leaves a leftover that is still young, and removes '
          'one that no write can own', () async {
        await store.write('k', _bytes(100, 1));
        // What a tab that died leaves: a temp, closed, its stamp the time its write began.
        await fixture.plant(
          'k${OpfsDataStore.writeTempSuffix}${clock.microsecondsSinceEpoch}.dead',
        );
        expect(await fixture.pending(), hasLength(1));
        expect(
          (await store.list('')).map((e) => e.key),
          ['k'],
          reason: 'a temp is not an object',
        );

        clock = clock.add(const Duration(seconds: 30));
        await store.sweepLeftovers();
        expect(await fixture.pending(), hasLength(1), reason: 'still young');

        // Another tab opens, much later, and sweeps.
        clock = clock.add(const Duration(minutes: 10));
        final later = await fixture.open();
        addTearDown(later.dispose);
        await later.sweepLeftovers();

        expect(await fixture.leftovers(), isEmpty);
        expect(await later.read('k'), _bytes(100, 1));
        expect((await later.list('')).map((e) => e.key), ['k']);
      });

      test('a sweep never breaks a write that is going on: it finishes whole, or '
          'fails and stores nothing', () async {
        final finish = Completer<void>();
        final write = unfinished(store, 'k', _bytes(50, 9), finish);
        await settle();
        clock = clock.add(const Duration(hours: 1));
        await store.sweepLeftovers();

        finish.complete();
        Object? failure;
        try {
          await write;
        } on Object catch (e) {
          failure = e;
        }

        // Either the sweep could not remove a temp that is being written (the write then
        // finishes whole) or it did (and the write fails): never a half object.
        if (failure == null) {
          expect(await store.read('k'), _bytes(50, 9));
        } else {
          expect(failure, isA<WriteError>());
          expect(await store.exists('k'), isFalse);
        }
        expect(await fixture.leftovers(), isEmpty);
      });
    });

    group('materialize', () {
      Future<Uint8List> fetch(String url) async {
        final response = await web.window.fetch(url.toJS).toDart;
        if (!response.ok) throw StateError('fetch failed: ${response.status}');
        return (await response.arrayBuffer().toDart).toDart.asUint8List();
      }

      test('is an object URL of the file, which reads the bytes', () async {
        await store.write('k', _bytes(5000, 3));

        final handle = await store.materialize('k');
        addTearDown(handle.release);

        expect(handle.localPath, startsWith('blob:'));
        expect(handle.key, 'k');
        expect(await fetch(handle.localPath), _bytes(5000, 3));
      });

      test(
        'the handle carries the file as a Blob, with the stored bytes',
        () async {
          await store.write('k', _bytes(5000, 3));

          final handle = await store.materialize('k');
          addTearDown(handle.release);

          final blob = handle.blob! as web.Blob;
          expect(blob.size, 5000);
          expect(
            (await blob.arrayBuffer().toDart).toDart.asUint8List(),
            _bytes(5000, 3),
          );
          await handle.release();
          expect(
            (await blob.arrayBuffer().toDart).toDart.asUint8List(),
            _bytes(5000, 3),
            reason: 'releasing revokes the URL and nothing else',
          );
        },
      );

      test(
        'release revokes the URL, and releasing again is harmless',
        () async {
          await store.write('k', _bytes(10, 3));
          final handle = await store.materialize('k');

          await handle.release();
          await handle.release();

          await expectLater(fetch(handle.localPath), throwsA(anything));
        },
      );

      test('exclusive is the same read-only URL', () async {
        await store.write('k', _bytes(10, 4));

        final handle = await store.materialize('k', exclusive: true);
        addTearDown(handle.release);

        expect(await fetch(handle.localPath), _bytes(10, 4));
      });
    });
  });
}
