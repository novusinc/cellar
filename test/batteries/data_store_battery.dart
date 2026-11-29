/// The contract of a `DataStore` — one battery, run against every implementation: the native
/// `FileDataStore` on the VM and the browser's `OpfsDataStore` in Chrome.
///
/// What is specific to one implementation (a fault injected into the native OS layer, a
/// temp planted on disk, an object URL) is in that implementation's own suite.
library;

import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

/// The storage a `DataStore` implementation is run over.
abstract class DataStoreFixture {
  /// Makes fresh, empty storage. Called before each test.
  Future<void> setUp();

  /// Removes the storage. Called after each test.
  Future<void> tearDown();

  /// A store over the storage. Each call is a new instance over the same storage, as a
  /// second tab (or a second process) would be.
  Future<DataStore> open();

  /// The names of the temp artifacts of writes that are not finished, as they are on
  /// the storage now.
  Future<List<String>> leftovers();
}

Uint8List _bytes(int length, int seed) =>
    Uint8List.fromList(List.generate(length, (i) => (i + seed) & 0xff));

void runDataStoreBattery(String label, DataStoreFixture Function() create) {
  group('DataStore: $label', () {
    late DataStoreFixture fixture;
    late DataStore store;

    setUp(() async {
      fixture = create();
      await fixture.setUp();
      store = await fixture.open();
    });

    tearDown(() async {
      await store.dispose();
      await fixture.tearDown();
    });

    group('an object is one file of bytes', () {
      test('write, read, stat and exists round trip', () async {
        await store.write('a/b', _bytes(100, 1));

        expect(await store.read('a/b'), _bytes(100, 1));
        expect(await store.exists('a/b'), isTrue);
        final entry = await store.stat('a/b');
        expect(entry!.key, 'a/b');
        expect(entry.size, 100);
        expect(entry.modified.isUtc, isTrue);
        expect(
          entry.modified.difference(DateTime.now().toUtc()).inMinutes.abs(),
          lessThan(2),
        );
      });

      test('an empty object is an object', () async {
        await store.write('empty', Uint8List(0));

        expect(await store.exists('empty'), isTrue);
        expect((await store.stat('empty'))!.size, 0);
        expect(await store.read('empty'), isEmpty);
        expect(await store.readStream('empty').toList(), everyElement(isEmpty));
      });

      test('a write replaces what was at the key', () async {
        await store.write('k', _bytes(100, 1));
        await store.write('k', _bytes(40, 2));

        expect(await store.read('k'), _bytes(40, 2));
        expect((await store.stat('k'))!.size, 40);
        expect(await fixture.leftovers(), isEmpty);
      });

      test('a missing object reads as not found, and stats as null', () async {
        expect(await store.stat('nope'), isNull);
        expect(await store.stat('no/such/dir'), isNull);
        expect(await store.exists('nope'), isFalse);
        await expectLater(
          store.read('nope'),
          throwsA(isA<FileNotFoundError>()),
        );
        await expectLater(
          store.readStream('nope').toList(),
          throwsA(isA<FileNotFoundError>()),
        );
        await expectLater(
          store.readRange('nope', start: 0, length: 1),
          throwsA(isA<FileNotFoundError>()),
        );
        await expectLater(
          store.materialize('nope'),
          throwsA(isA<FileNotFoundError>()),
        );
        await store.delete('no/such/dir'); // harmless
      });

      test(
        'a key that is a directory of other keys is not an object',
        () async {
          await store.write('dir/file', _bytes(3, 1));

          expect(await store.exists('dir'), isFalse);
          expect(await store.stat('dir'), isNull);
          await expectLater(
            store.read('dir'),
            throwsA(isA<FileNotFoundError>()),
          );
        },
      );

      test('a key that could leave the root is refused', () async {
        for (final key in ['../x', '/x', 'a/../b', 'a b', '']) {
          await expectLater(
            store.write(key, _bytes(1, 1)),
            throwsA(isA<InvalidKeyError>()),
            reason: key,
          );
        }
        expect(await store.list(''), isEmpty);
        await expectLater(store.list('../x'), throwsA(isA<InvalidKeyError>()));
        await expectLater(
          store.deletePrefix('../x'),
          throwsA(isA<InvalidKeyError>()),
        );
      });

      test(
        'using it after dispose fails, and disposing again is harmless',
        () async {
          await store.dispose();
          await store.dispose();

          await expectLater(store.write('k', _bytes(1, 1)), throwsStateError);
          await expectLater(store.read('k'), throwsStateError);
          await expectLater(store.list(''), throwsStateError);
        },
      );
    });

    group('streams and ranges', () {
      test(
        'writeStream stores what it is given and reports progress',
        () async {
          final progress = <int>[];

          await store.writeStream(
            'k',
            Stream.fromIterable([_bytes(30, 1), _bytes(20, 2), _bytes(10, 3)]),
            onProgress: progress.add,
          );

          expect(await store.read('k'), [
            ..._bytes(30, 1),
            ..._bytes(20, 2),
            ..._bytes(10, 3),
          ]);
          expect(progress, [30, 50, 60]);
        },
      );

      test(
        'writeStream takes chunks that are plain lists, not only typed data',
        () async {
          await store.writeStream(
            'k',
            Stream.fromIterable([
              <int>[1, 2, 3],
              <int>[4, 5],
            ]),
          );

          expect(await store.read('k'), [1, 2, 3, 4, 5]);
        },
      );

      test('readStream yields the bytes', () async {
        await store.write('k', _bytes(1000, 5));

        final read = [
          for (final c in await store.readStream('k').toList()) ...c,
        ];

        expect(read, _bytes(1000, 5));
      });

      test(
        'readRange reads only what is asked, and fewer at the end',
        () async {
          await store.write('k', _bytes(100, 0));

          expect(
            await store.readRange('k', start: 10, length: 5),
            _bytes(5, 10),
          );
          expect(
            await store.readRange('k', start: 95, length: 50),
            _bytes(5, 95),
            reason: 'the object ends before the range does',
          );
          expect(await store.readRange('k', start: 100, length: 5), isEmpty);
          expect(await store.readRange('k', start: 0, length: 0), isEmpty);
        },
      );

      test(
        'a 24 MiB stream is stored whole, streamed back and read by range',
        () async {
          const chunk = 1024 * 1024;
          const chunks = 24;
          Stream<List<int>> source() async* {
            for (var i = 0; i < chunks; i++) {
              yield _bytes(chunk, i);
            }
          }

          await store.writeStream('big', source());

          expect((await store.stat('big'))!.size, chunk * chunks);
          // Streamed back in whatever pieces the store chooses; the byte at offset p is the
          // one the write put there: (p % chunk + p ~/ chunk) & 0xff.
          var offset = 0;
          var wrong = 0;
          await for (final part in store.readStream('big')) {
            for (var i = 0; i < part.length; i += 997) {
              final p = offset + i;
              if (part[i] != ((p % chunk) + (p ~/ chunk)) & 0xff) wrong++;
            }
            offset += part.length;
          }
          expect(offset, chunk * chunks);
          expect(wrong, 0);
          expect(
            await store.readRange('big', start: 5 * chunk + 7, length: 4),
            _bytes(4, 5 + 7),
          );
          expect(await fixture.leftovers(), isEmpty);
        },
      );
    });

    group('a write is atomic', () {
      Stream<List<int>> failing() async* {
        yield _bytes(50, 9);
        throw StateError('the source broke');
      }

      test('a stream that fails part-way keeps the previous object and leaves '
          'no temp', () async {
        await store.write('k', _bytes(100, 1));

        await expectLater(store.writeStream('k', failing()), throwsStateError);

        expect(await store.read('k'), _bytes(100, 1));
        expect(await fixture.leftovers(), isEmpty);
        expect((await store.list('')).map((e) => e.key), ['k']);
      });

      test(
        'a stream that fails with no previous object leaves nothing',
        () async {
          await expectLater(
            store.writeStream('k', failing()),
            throwsStateError,
          );

          expect(await store.exists('k'), isFalse);
          expect(await store.list(''), isEmpty);
          expect(await fixture.leftovers(), isEmpty);
        },
      );
    });

    group('listInOrder', () {
      // Names where the order of folders and the order of strings could disagree: a
      // dot and a hyphen come before a slash, and a slash before a digit. (A name is a
      // file or a folder, never both.)
      const keys = [
        'a-b',
        'a.b',
        'a/x',
        'a/y/z',
        'a0',
        'b/c',
        'b-c',
        'b.c/d',
        'c',
      ];

      setUp(() async {
        for (final key in keys) {
          await store.write(key, _bytes(key.length, 1));
        }
      });

      Future<List<String>> inOrder({
        String prefix = '',
        String? after,
      }) async => [
        await for (final e in store.listInOrder(prefix: prefix, after: after))
          e.key,
      ];

      List<String> sorted(Iterable<String> found) => found.toList()..sort();

      test('lists every object in the order of the keys, with sizes', () async {
        expect(await inOrder(), sorted(keys));
        await for (final e in store.listInOrder()) {
          expect(e.size, e.key.length);
          expect(e.modified.isUtc, isTrue);
        }
      });

      test('starts after a key, wherever it falls', () async {
        // A key that is there, one that is a folder's name, one inside a folder, one
        // between two, one before all and one after all.
        for (final after in [
          'a',
          'a-b',
          'a.b',
          'a/',
          'a/x',
          'a/y',
          'a/y/z',
          'a0',
          'a00',
          'b',
          'b.c',
          '',
          'zz',
        ]) {
          expect(
            await inOrder(after: after),
            sorted(keys.where((k) => k.compareTo(after) > 0)),
            reason: 'after "$after"',
          );
        }
      });

      test('lists what list lists for a prefix, in order', () async {
        for (final prefix in ['', 'a', 'a/', 'a/y/', 'b', 'b.c/', 'none/']) {
          expect(
            await inOrder(prefix: prefix),
            sorted([for (final e in await store.list(prefix)) e.key]),
            reason: 'prefix "$prefix"',
          );
        }
        expect(await inOrder(prefix: 'a/', after: 'a/x'), ['a/y/z']);
      });

      test(
        'a folder removed while the listing walks is empty, not an error',
        () async {
          // The walk has read the root's names (b.c among them) when b.c/ goes.
          final found = <String>[];
          await for (final e in store.listInOrder()) {
            found.add(e.key);
            if (e.key == 'a0') await store.deletePrefix('b.c/');
          }
          expect(found, sorted(keys.where((k) => !k.startsWith('b.c/'))));
        },
      );

      test('a folder of many, in order', () async {
        final many = [
          for (var i = 0; i < 70; i++) 'many/k${(i * 37 % 70).toString()}',
        ];
        for (final key in many) {
          await store.write(key, _bytes(1, 0));
        }
        expect(await inOrder(prefix: 'many/'), sorted(many));
      });
    });

    group('list', () {
      setUp(() async {
        await store.write('photos/a', _bytes(10, 1));
        await store.write('photos/b/c', _bytes(20, 1));
        await store.write('photos_old/d', _bytes(30, 1));
        await store.write('other', _bytes(40, 1));
      });

      Future<Map<String, int>> sizes(String prefix) async => {
        for (final e in await store.list(prefix)) e.key: e.size,
      };

      test('an empty prefix lists everything, with sizes', () async {
        expect(await sizes(''), {
          'photos/a': 10,
          'photos/b/c': 20,
          'photos_old/d': 30,
          'other': 40,
        });
      });

      test('a prefix ending in a slash is a subtree', () async {
        expect(await sizes('photos/'), {'photos/a': 10, 'photos/b/c': 20});
      });

      test('a bare prefix is a raw string prefix', () async {
        expect(await sizes('photos'), {
          'photos/a': 10,
          'photos/b/c': 20,
          'photos_old/d': 30,
        });
        expect(await sizes('photos/b'), {'photos/b/c': 20});
        expect(await sizes('oth'), {'other': 40});
      });

      test('a prefix nothing has is empty', () async {
        expect(await store.list('nothing/'), isEmpty);
        expect(await store.list('zzz'), isEmpty);
      });

      test('each entry says when it was written, in UTC', () async {
        for (final entry in await store.list('')) {
          expect(entry.modified.isUtc, isTrue);
          expect(
            entry.modified.difference(DateTime.now().toUtc()).inMinutes.abs(),
            lessThan(2),
          );
        }
      });

      test('a listing of many objects stats every one', () async {
        for (var i = 0; i < 60; i++) {
          await store.write('many/k$i', _bytes(i + 1, 0));
        }

        final listed = await sizes('many/');

        expect(listed.length, 60);
        expect(listed['many/k59'], 60);
      });
    });

    group('delete', () {
      setUp(() async {
        await store.write('photos/a', _bytes(10, 1));
        await store.write('photos/b/c', _bytes(20, 1));
        await store.write('photos_old/d', _bytes(30, 1));
        await store.write('other', _bytes(40, 1));
      });

      test(
        'delete removes the one object, and is harmless when there is none',
        () async {
          await store.delete('other');
          await store.delete('other');

          expect(await store.exists('other'), isFalse);
          expect(await store.exists('photos/a'), isTrue);
        },
      );

      test('a slash-terminated prefix removes the subtree only', () async {
        await store.deletePrefix('photos/');

        expect((await store.list('')).map((e) => e.key).toSet(), {
          'photos_old/d',
          'other',
        });
      });

      test(
        'a bare prefix removes siblings that share the partial segment',
        () async {
          await store.deletePrefix('photos');

          expect((await store.list('')).map((e) => e.key), ['other']);
        },
      );

      test('a prefix nothing has removes nothing', () async {
        await store.deletePrefix('nothing/');
        await store.deletePrefix('zzz');

        expect(await store.list(''), hasLength(4));
      });

      test('an empty prefix removes every object, and the store is still '
          'usable', () async {
        await store.deletePrefix('');

        expect(await store.list(''), isEmpty);
        await store.write('again', _bytes(5, 1));
        expect(await store.read('again'), _bytes(5, 1));
      });
    });

    group('two instances over one storage', () {
      late DataStore other;

      setUp(() async => other = await fixture.open());
      tearDown(() async => other.dispose());

      test('what one writes the other reads, lists and removes', () async {
        await store.write('a/k', _bytes(10, 1));

        expect(await other.read('a/k'), _bytes(10, 1));
        expect((await other.list('a/')).map((e) => e.key), ['a/k']);

        await other.write('a/k', _bytes(20, 2));
        expect(await store.read('a/k'), _bytes(20, 2));

        await other.delete('a/k');
        expect(await store.exists('a/k'), isFalse);
      });

      test(
        'writes to one key at once leave one whole object and no temp',
        () async {
          final a = _bytes(5000, 1);
          final b = _bytes(7000, 2);

          await Future.wait([
            for (var i = 0; i < 5; i++) store.write('k', a),
            for (var i = 0; i < 5; i++) other.write('k', b),
          ]);

          final read = await store.read('k');
          expect(read, anyOf(equals(a), equals(b)), reason: 'never a mixture');
          expect(await fixture.leftovers(), isEmpty);
        },
      );

      test('writes to different keys at once all land', () async {
        await Future.wait([
          for (var i = 0; i < 10; i++) store.write('s$i', _bytes(i + 1, i)),
          for (var i = 0; i < 10; i++) other.write('o$i', _bytes(i + 1, i)),
        ]);

        expect(await store.list(''), hasLength(20));
        expect(await other.read('s9'), _bytes(10, 9));
        expect(await store.read('o9'), _bytes(10, 9));
      });
    });

    group('a write in two steps', () {
      test('a staged object is not an object until it is promoted', () async {
        final staged = await store.stageBytes(_bytes(100, 1));

        expect(staged.size, 100);
        expect(await store.isStaged(staged.id), isTrue);
        expect(await store.exists('k'), isFalse);
        expect(await store.list(''), isEmpty, reason: 'nothing lists it');

        expect(await store.promote(staged.id, 'a/k'), isTrue);

        expect(await store.read('a/k'), _bytes(100, 1));
        expect((await store.stat('a/k'))!.size, 100);
        expect(await store.isStaged(staged.id), isFalse);
        expect(await store.listStaged(), isEmpty);
        expect((await store.list('')).map((e) => e.key), ['a/k']);
      });

      test('a stream is staged whole, and its progress is told', () async {
        final progress = <int>[];
        final staged = await store.stage(
          Stream.fromIterable([_bytes(10, 1), _bytes(20, 2)]),
          onProgress: progress.add,
        );

        expect(staged.size, 30);
        expect(progress, [10, 30]);
        expect(await store.promote(staged.id, 'k'), isTrue);
        expect(await store.read('k'), [..._bytes(10, 1), ..._bytes(20, 2)]);
      });

      test('a stream that fails leaves nothing staged', () async {
        final failing = Stream<List<int>>.fromFutures([
          Future.value(_bytes(10, 1)),
          Future.error(StateError('boom')),
        ]);

        await expectLater(store.stage(failing), throwsA(isA<StateError>()));

        expect(await store.listStaged(), isEmpty);
      });

      test('a promotion replaces the object that is there', () async {
        await store.write('k', _bytes(10, 1));
        final staged = await store.stageBytes(_bytes(20, 2));

        expect(await store.read('k'), _bytes(10, 1), reason: 'not yet');
        expect(await store.promote(staged.id, 'k'), isTrue);

        expect(await store.read('k'), _bytes(20, 2));
        expect(await store.list(''), hasLength(1));
      });

      test(
        'a promotion can be repeated: the second finds nothing to do',
        () async {
          final staged = await store.stageBytes(_bytes(10, 1));

          expect(await store.promote(staged.id, 'k'), isTrue);
          expect(await store.promote(staged.id, 'k'), isFalse);
          expect(await store.promote(staged.id, 'other'), isFalse);

          expect(await store.read('k'), _bytes(10, 1));
          expect(await store.exists('other'), isFalse);
        },
      );

      test('promoting what was never staged does nothing', () async {
        await store.write('k', _bytes(10, 1));

        expect(await store.promote('1-abc', 'k'), isFalse);

        expect(await store.read('k'), _bytes(10, 1));
      });

      test('an id that is not one is refused', () async {
        expect(() => store.promote('../k', 'k'), throwsArgumentError);
        expect(() => store.isStaged('a/b'), throwsArgumentError);
        expect(() => store.discardStaged(''), throwsArgumentError);
      });

      test(
        'a discarded staged object is gone, and discarding again is harmless',
        () async {
          final staged = await store.stageBytes(_bytes(10, 1));

          await store.discardStaged(staged.id);
          await store.discardStaged(staged.id);

          expect(await store.isStaged(staged.id), isFalse);
          expect(await store.promote(staged.id, 'k'), isFalse);
          expect(await store.exists('k'), isFalse);
        },
      );

      test('listStaged says what is staged, and how large', () async {
        final a = await store.stageBytes(_bytes(10, 1));
        final b = await store.stageBytes(_bytes(20, 2));

        final listed = await store.listStaged();

        expect(listed.map((s) => s.id).toSet(), {a.id, b.id});
        expect({for (final s in listed) s.id: s.size}, {a.id: 10, b.id: 20});
      });

      test('deleting every object leaves what is staged', () async {
        await store.write('a/1', _bytes(1, 1));
        final staged = await store.stageBytes(_bytes(10, 1));

        await store.deletePrefix('');

        expect(await store.list(''), isEmpty);
        expect(await store.isStaged(staged.id), isTrue);
        expect(await store.promote(staged.id, 'k'), isTrue);
        expect(await store.read('k'), _bytes(10, 1));
      });

      test('the sweep of interrupted writes leaves what is staged', () async {
        final staged = await store.stageBytes(_bytes(10, 1));

        await store.sweepLeftovers(olderThan: Duration.zero);

        expect(await store.isStaged(staged.id), isTrue);
      });

      test('one instance stages and another promotes', () async {
        final other = await fixture.open();
        addTearDown(other.dispose);
        final staged = await store.stageBytes(_bytes(10, 1));

        expect((await other.listStaged()).single.id, staged.id);
        expect(await other.promote(staged.id, 'k'), isTrue);

        expect(await store.read('k'), _bytes(10, 1));
        expect(await store.promote(staged.id, 'k'), isFalse);
      });

      test(
        'two promotions of one staged object at once: one does it',
        () async {
          final other = await fixture.open();
          addTearDown(other.dispose);
          final staged = await store.stageBytes(_bytes(10, 1));

          final done = await Future.wait([
            store.promote(staged.id, 'k'),
            other.promote(staged.id, 'k'),
          ]);

          expect(done.where((d) => d), hasLength(1));
          expect(await store.read('k'), _bytes(10, 1));
        },
      );
    });
  });
}
