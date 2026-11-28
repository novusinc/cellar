/// `Cellar.freeBytes` — pure, runs on every platform.
library;

import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

void runFreeBytesBattery() {
  group('Cellar.freeBytes', () {
    late InMemoryBackend files;
    late InMemoryBackend avatars;

    setUp(() {
      files = InMemoryBackend();
      avatars = InMemoryBackend();
    });

    /// A cellar over two partitions, `files` (the default) and `avatars`. A partition
    /// with no entry in [lifecycles] has no lifecycle, so it is permanent.
    Future<Cellar> open({
      Map<String, Lifecycle> lifecycles = const {
        'files': Lifecycle(),
        'avatars': Lifecycle(),
      },
    }) async {
      final cellar = Cellar.withBackends(
        {'files': files, 'avatars': avatars},
        defaultPartition: 'files',
        lifecycles: lifecycles,
      );
      await cellar.open();
      return cellar;
    }

    /// Writes 10-byte objects, written one second apart in the order given.
    Future<void> seed(
      InMemoryBackend backing,
      Cellar cellar,
      String partition,
      Map<String, int> secondsByKey,
    ) async {
      for (final entry in secondsByKey.entries) {
        await cellar.write(entry.key, Uint8List(10), partition: partition);
        backing.setLastModified(
          entry.key,
          DateTime.utc(2020, 1, 1, 0, 0, entry.value),
        );
      }
    }

    Future<Set<String>> keys(Cellar cellar, String partition) async => {
      for (final info in await cellar.list('', partition: partition)) info.key,
    };

    test('frees at least the bytes asked for, oldest written first, and stops '
        '(the default partition when none is named)', () async {
      final cellar = await open();
      await seed(files, cellar, 'files', {'f1': 1, 'f2': 3, 'f3': 2});

      final freed = await cellar.freeBytes(15);

      // 10 is not enough; 20 is (two objects), and it stops there.
      expect(freed, 20);
      expect(await keys(cellar, 'files'), {'f2'});
      await cellar.close();
    });

    test('frees from the partition named, and from no other', () async {
      final cellar = await open();
      await seed(files, cellar, 'files', {'f1': 1});
      await seed(avatars, cellar, 'avatars', {'a1': 2, 'a2': 3});

      expect(await cellar.freeBytes(10, partition: 'avatars'), 10);

      expect(await keys(cellar, 'avatars'), {'a2'});
      expect(await keys(cellar, 'files'), {'f1'});
      await cellar.close();
    });

    test("uses the partition's own policy", () async {
      final cellar = await open(
        lifecycles: {
          'files': const Lifecycle(
            evictionPolicy: EvictionPolicy.leastRecentlyUsed,
          ),
        },
      );
      await seed(files, cellar, 'files', {'f1': 1, 'f2': 2});
      // f1 was written first but read since: it is the more recently used.
      await files.patchMetadata('f1', {
        accessedAtMetadataKey: '${DateTime.utc(2021).microsecondsSinceEpoch}',
      });

      expect(await cellar.freeBytes(10), 10);

      expect(await keys(cellar, 'files'), {'f1'});
      await cellar.close();
    });

    test('frees space even when the partition is far under its cap', () async {
      final cellar = await open(
        lifecycles: {'files': const Lifecycle(maxBytes: 1000)},
      );
      await seed(files, cellar, 'files', {'f1': 1, 'f2': 2});

      expect(await cellar.freeBytes(10), 10);
      expect(await keys(cellar, 'files'), {'f2'});
      await cellar.close();
    });

    test(
      'frees less when the rest is kept, and reports what it freed',
      () async {
        final cellar = await open(
          lifecycles: {
            'files': Lifecycle(canEvict: (info) => info.key != 'pinned'),
          },
        );
        await seed(files, cellar, 'files', {'pinned': 1, 'f2': 2});

        final freed = await cellar.freeBytes(100);

        expect(freed, 10);
        expect(await keys(cellar, 'files'), {'pinned'});
        await cellar.close();
      },
    );

    test('goes through the guard, and tells onEvicted freeBytes', () async {
      final told = <EvictionReason>[];
      var guarded = 0;
      final cellar = await open(
        lifecycles: {
          'files': Lifecycle(
            onEvicted: (_, _, reason) => told.add(reason),
            evictionGuard: (info, action) async {
              guarded++;
              await action.evict();
            },
          ),
        },
      );
      await seed(files, cellar, 'files', {'f1': 1});

      await cellar.freeBytes(5);

      expect(told, [EvictionReason.freeBytes]);
      expect(guarded, 1);
      await cellar.close();
    });

    test('nothing to free, or nothing asked, is 0', () async {
      final cellar = await open();
      expect(await cellar.freeBytes(10), 0);
      await seed(files, cellar, 'files', {'f1': 1});
      expect(await cellar.freeBytes(0), 0);
      expect(await cellar.freeBytes(-5), 0);
      expect(await keys(cellar, 'files'), {'f1'});
      await cellar.close();
    });

    test('an unknown partition is an ArgumentError', () async {
      final cellar = await open();
      await expectLater(
        cellar.freeBytes(5, partition: 'nope'),
        throwsArgumentError,
      );
      await cellar.close();
    });

    test(
      'a partition with no lifecycle is permanent: nothing is freed from it',
      () async {
        final cellar = await open(lifecycles: {'files': const Lifecycle()});
        await cellar.write('a1', Uint8List(10), partition: 'avatars');

        await expectLater(
          cellar.freeBytes(5, partition: 'avatars'),
          throwsStateError,
        );
        expect(await keys(cellar, 'avatars'), {'a1'});
        await cellar.close();
      },
    );
  });
}
