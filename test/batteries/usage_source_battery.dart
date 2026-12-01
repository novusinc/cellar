/// `UsageSource`, `usageSourceOf`, the named `EvictionOrder` of a policy, and the
/// lifecycle's use of a source — pure, runs on every platform.
///
/// The lifecycle's use of a source is shown through two: the `LedgerBackend`, which
/// ships, and a source written for these tests (`_Indexed`) that is not a ledger, so
/// that nothing the runner does depends on how a source keeps its tally. cellar's core
/// has no source that is a database; the package that has one runs its own lifecycle
/// tests.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';

/// Counts the listings it is asked for: what a source exists to avoid.
class _Counting extends ForwardingBackend {
  _Counting(super.inner);

  int lists = 0;

  @override
  Future<List<ObjectInfo>> list(String prefix) {
    lists++;
    return super.list(prefix);
  }
}

/// A source that is not a ledger: it keeps nothing of its own, answers each question
/// from the backend it wraps, and records what it was asked. [ready] false makes it
/// answer "not yet".
class _Indexed extends ForwardingBackend implements UsageSource {
  _Indexed(super.inner);

  bool ready = true;

  /// Keys it still counts although they are gone from the backend: a stale entry, as a
  /// source that was not told of a delete would hold.
  final Set<String> ghosts = {};

  /// What the lifecycle asked of it.
  final List<({EvictionOrder order, int? limit, int skip})> candidateCalls = [];
  int reconciles = 0;

  /// How often the lifecycle asked how many bytes it holds.
  int bytesAsked = 0;
  final List<String> forgotten = [];
  final List<({String prefix, UsageGrowthListener listener})> _listeners = [];

  int get listeners => _listeners.length;

  @override
  Future<int?> bytesUnder(String prefix) async {
    bytesAsked++;
    return ready ? _sum(prefix) : null;
  }

  Future<int> _sum(String prefix) async => [
    for (final info in await _everything(prefix)) info.size,
  ].fold<int>(0, (a, b) => a + b);

  /// What is held under [prefix]: the backend's objects, and the ghosts.
  Future<List<ObjectInfo>> _everything(String prefix) async => [
    ...await inner.list(prefix),
    for (final key in ghosts)
      if (key.startsWith(prefix))
        ObjectInfo(key: key, size: 10, lastModified: DateTime.utc(2019)),
  ];

  @override
  Future<List<ObjectInfo>?> candidates(
    String prefix, {
    required EvictionOrder order,
    int? limit,
    int skip = 0,
  }) async {
    candidateCalls.add((order: order, limit: limit, skip: skip));
    if (!ready) return null;
    final policy = EvictionPolicy.of(order);
    final ordered = [...await _everything(prefix)]
      ..sort((a, b) {
        final byPolicy = policy.compare(a, b);
        return byPolicy != 0 ? byPolicy : a.key.compareTo(b.key);
      });
    final rest = ordered.skip(skip);
    return (limit == null ? rest : rest.take(limit)).toList();
  }

  @override
  void Function() addGrowthListener(
    String prefix,
    UsageGrowthListener listener,
  ) {
    final entry = (prefix: prefix, listener: listener);
    _listeners.add(entry);
    return () => _listeners.remove(entry);
  }

  @override
  Future<void> reconcile(String prefix) async {
    reconciles++;
  }

  @override
  Future<void> forget(String key) async {
    forgotten.add(key);
    ghosts.remove(key);
  }

  Future<void> _grew() async {
    for (final entry in [..._listeners]) {
      if (ready) entry.listener(await _sum(entry.prefix));
    }
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await super.write(key, bytes, options);
    await _grew();
  }
}

void runUsageSourceBattery() {
  group('EvictionOrder', () {
    test('each built-in policy names its order, and of() gives it back', () {
      expect(EvictionPolicy.oldestWritten.order, EvictionOrder.oldestWritten);
      expect(
        EvictionPolicy.leastRecentlyUsed.order,
        EvictionOrder.leastRecentlyUsed,
      );
      expect(
        EvictionPolicy.leastFrequentlyUsed.order,
        EvictionOrder.leastFrequentlyUsed,
      );
      for (final order in EvictionOrder.values) {
        expect(EvictionPolicy.of(order).order, order);
      }
    });

    test('a policy of your own has no named order', () {
      expect(_ByKeyLength().order, isNull);
    });
  });

  group('usageSourceOf', () {
    test('finds a source down through decorators, and null when none', () {
      final ledger = LedgerBackend(InMemoryBackend());
      final stack = _Counting(_Counting(ledger));

      expect(usageSourceOf(stack), same(ledger));
      expect(usageSourceOf(InMemoryBackend()), isNull);
      expect(usageSourceOf(_Counting(InMemoryBackend())), isNull);
    });

    test('the one nearest the top wins', () {
      final inner = LedgerBackend(InMemoryBackend());
      final outer = LedgerBackend(inner);

      expect(usageSourceOf(outer), same(outer));
    });
  });

  group('LedgerBackend as a UsageSource', () {
    late InMemoryBackend backing;
    late LedgerBackend ledger;

    setUp(() {
      backing = InMemoryBackend();
      ledger = LedgerBackend(backing);
    });

    Future<void> put(String key, int size, {DateTime? at}) async {
      await backing.write(key, Uint8List(size));
      if (at != null) backing.setLastModified(key, at);
    }

    test('cannot answer until it has been loaded, and then can', () async {
      await put('a', 10);
      expect(await ledger.bytesUnder(''), isNull);
      expect(
        await ledger.candidates('', order: EvictionOrder.oldestWritten),
        isNull,
      );

      await ledger.reconcile('');

      expect(await ledger.bytesUnder(''), 10);
      expect(await ledger.candidates('', order: EvictionOrder.oldestWritten), [
        isA<ObjectInfo>().having((i) => i.key, 'key', 'a'),
      ]);
    });

    test(
      'candidates come in the order asked, ties by key, then skip and limit',
      () async {
        await put('c', 1, at: DateTime.utc(2020, 1, 1));
        await put('a', 1, at: DateTime.utc(2020, 1, 1));
        await put('b', 1, at: DateTime.utc(2019, 1, 1));
        await put('d', 1, at: DateTime.utc(2021, 1, 1));
        await ledger.reconcile('');

        Future<List<String>> keys({int? limit, int skip = 0}) async => [
          for (final i in (await ledger.candidates(
            '',
            order: EvictionOrder.oldestWritten,
            limit: limit,
            skip: skip,
          ))!)
            i.key,
        ];

        expect(await keys(), ['b', 'a', 'c', 'd']);
        expect(await keys(limit: 2), ['b', 'a']);
        expect(await keys(limit: 2, skip: 1), ['a', 'c']);
        expect(await keys(skip: 3), ['d']);
        expect(await keys(skip: 9), isEmpty);
        expect(await keys(limit: 0), isEmpty);
      },
    );

    test('the other two orders rank by use', () async {
      await ledger.write('old', Uint8List(1));
      await ledger.write('mid', Uint8List(1));
      await ledger.write('new', Uint8List(1));
      backing.setLastModified('old', DateTime.utc(2020, 1, 1));
      backing.setLastModified('mid', DateTime.utc(2020, 1, 2));
      backing.setLastModified('new', DateTime.utc(2020, 1, 3));
      // "old" was read a lot, long after it was written; "mid" once.
      await ledger.patchMetadata('old', {
        accessedAtMetadataKey: '${DateTime.utc(2022).microsecondsSinceEpoch}',
        accessCountMetadataKey: '9',
      });
      await ledger.patchMetadata('mid', {
        accessedAtMetadataKey: '${DateTime.utc(2021).microsecondsSinceEpoch}',
        accessCountMetadataKey: '1',
      });
      await ledger.reconcile('');

      Future<List<String>> keys(EvictionOrder order) async => [
        for (final i in (await ledger.candidates('', order: order))!) i.key,
      ];

      expect(await keys(EvictionOrder.oldestWritten), ['old', 'mid', 'new']);
      expect(await keys(EvictionOrder.leastRecentlyUsed), [
        'new',
        'mid',
        'old',
      ]);
      expect(await keys(EvictionOrder.leastFrequentlyUsed), [
        'new',
        'mid',
        'old',
      ]);
    });

    test('bytes and candidates are of the prefix asked', () async {
      await put('a/1', 10);
      await put('a/2', 20);
      await put('b/1', 40);
      await ledger.reconcile('');

      expect(await ledger.bytesUnder('a/'), 30);
      expect(await ledger.bytesUnder(''), 70);
      expect(
        [
          for (final i in (await ledger.candidates(
            'b/',
            order: EvictionOrder.oldestWritten,
          ))!)
            i.key,
        ],
        ['b/1'],
      );
    });

    test('growth is told with the bytes now, once loaded, and not after '
        'unsubscribing', () async {
      final told = <int>[];
      final stop = ledger.addGrowthListener('', told.add);

      await ledger.write('a', Uint8List(10)); // not loaded: nothing to say
      expect(told, isEmpty);

      await ledger.reconcile(''); // the load itself is news
      expect(told, [10]);

      await ledger.write('b', Uint8List(5));
      expect(told, [10, 15]);

      stop();
      await ledger.write('c', Uint8List(5));
      expect(told, [10, 15]);
    });

    test(
      'reconcile puts the ledger right for what changed behind it',
      () async {
        await put('a', 10);
        await ledger.reconcile('');
        await put('b', 7); // behind the ledger's back
        await backing.delete('a');
        expect(
          await ledger.bytesUnder(''),
          10,
          reason: 'it has not seen either',
        );

        await ledger.reconcile('');

        expect(await ledger.bytesUnder(''), 7);
      },
    );

    test('forget drops what it held for a key', () async {
      await put('a', 10);
      await put('b', 7);
      await ledger.reconcile('');

      await ledger.forget('a');

      expect(await ledger.bytesUnder(''), 7);
      expect(
        [
          for (final i in (await ledger.candidates(
            '',
            order: EvictionOrder.oldestWritten,
          ))!)
            i.key,
        ],
        ['b'],
      );
    });
  });

  group('the lifecycle through a source that is not a ledger', () {
    late InMemoryBackend backing;
    late _Indexed source;
    late _Counting stack;

    setUp(() {
      backing = InMemoryBackend();
      source = _Indexed(backing);
      stack = _Counting(source);
    });

    Future<Cellar> open({
      int? maxBytes,
      Duration? maxAge,
      bool enforce = true,
      EvictionPolicy policy = EvictionPolicy.oldestWritten,
      CanEvict? canEvict,
      EvictionGuard? guard,
    }) async {
      final cellar = Cellar.withBackends(
        {'main': stack},
        defaultPartition: 'main',
        lifecycles: {
          'main': Lifecycle.cache(
            maxBytes: maxBytes,
            maxAge: maxAge,
            enforceOnWrite: enforce,
            evictionPolicy: policy,
            canEvict: canEvict,
            evictionGuard: guard,
          ),
        },
      );
      await cellar.open();
      await cellar.settle();
      return cellar;
    }

    /// [count] objects of ten bytes, `k000`, `k001`, ... written in that order.
    Future<void> seed(Cellar cellar, int count) async {
      for (var i = 0; i < count; i++) {
        final key = 'k${i.toString().padLeft(3, '0')}';
        await cellar.write(key, Uint8List(10));
        backing.setLastModified(key, DateTime.utc(2020, 1, 1, 0, 0, i));
      }
    }

    Future<Set<String>> keys() async => {
      for (final info in await backing.list('')) info.key,
    };

    test('a write over the cap evicts in pages, with no listing', () async {
      final cellar = await open(maxBytes: 1900);

      await seed(cellar, 200); // 2000 bytes, cap 1900
      await cellar.settle();

      expect(stack.lists, 0, reason: 'nothing was listed');
      expect(await keys(), hasLength(190));
      expect(
        await keys(),
        isNot(contains('k000')),
        reason: 'the oldest went first',
      );
      for (final call in source.candidateCalls) {
        expect(call.limit, isNotNull, reason: 'a page, never every object');
        expect(call.limit, lessThanOrEqualTo(64));
      }
      await cellar.close();
    });

    test(
      'a write that leaves it under the cap starts no pass: nothing is asked '
      'of the source',
      () async {
        final cellar = await open(maxBytes: 1000);

        await seed(cellar, 50);
        await cellar.settle();

        expect(source.bytesAsked, 0);
        expect(source.candidateCalls, isEmpty);
        expect(await keys(), hasLength(50));
        await cellar.close();
      },
    );

    test('the pass walks past what the application keeps, page by page, and '
        'does not read it again', () async {
      // The first 70 are kept: more than a page of 64.
      final cellar = await open(
        maxBytes: 1950,
        canEvict: (info) => int.parse(info.key.substring(1)) >= 70,
      );

      await seed(cellar, 200); // over by 50 bytes: five objects
      await cellar.settle();

      expect(await keys(), hasLength(195));
      expect(
        {for (var i = 70; i < 75; i++) 'k${i.toString().padLeft(3, '0')}'},
        everyElement(isNot(isIn(await keys()))),
        reason: 'the five after the kept ones',
      );
      expect(await keys(), contains('k069'));
      expect(
        [for (final call in source.candidateCalls) call.skip],
        containsAllInOrder([0, 64]),
        reason: 'the second page starts after the 64 that were kept',
      );
      await cellar.close();
    });

    test(
      'a policy of your own gets every candidate and ranks them itself',
      () async {
        final cellar = await open(
          maxBytes: 100000,
          enforce: false,
          policy: _ByKeyLength(),
        );
        for (final key in ['ccc', 'a', 'bb']) {
          await cellar.write(key, Uint8List(60));
        }

        expect(await cellar.shrinkTo(100), 120);

        // Shortest key first: 'a' goes, then 'bb', and 'ccc' fits.
        expect(await keys(), {'ccc'});
        expect(
          source.candidateCalls.where((c) => c.limit == null),
          isNotEmpty,
          reason: 'it needed all of them',
        );
        await cellar.close();
      },
    );

    test('shrinkTo and freeBytes ask the source, and list nothing', () async {
      final cellar = await open(maxBytes: 100000, enforce: false);
      await seed(cellar, 20);

      expect(await cellar.shrinkTo(120), 80);
      expect(await keys(), hasLength(12));
      expect(await cellar.freeBytes(25), 30, reason: 'whole objects: three');
      expect(await keys(), hasLength(9));
      expect(stack.lists, 0);
      expect(
        await keys(),
        isNot(contains('k000')),
        reason: 'oldest written first',
      );
      await cellar.close();
    });

    test(
      'the timer\'s pass reconciles first, expires by age in pages and stops '
      'at the first object that is not expired',
      () async {
        final cellar = await open(
          maxBytes: 100000,
          maxAge: const Duration(days: 365),
          enforce: false,
        );
        await seed(cellar, 100);
        // Ten are old; the rest are from now.
        for (var i = 0; i < 90; i++) {
          backing.setLastModified(
            'k${i.toString().padLeft(3, '0')}',
            DateTime.now(),
          );
        }
        source.candidateCalls.clear();

        await cellar.runLifecycleNow();

        expect(source.reconciles, greaterThanOrEqualTo(1));
        expect(await keys(), hasLength(90));
        expect(stack.lists, 0);
        expect(
          source.candidateCalls.where(
            (c) => c.order == EvictionOrder.oldestWritten,
          ),
          isNotEmpty,
        );
        expect(
          source.candidateCalls.every((c) => c.limit != null),
          isTrue,
          reason: 'it did not read them all to find ten',
        );
        await cellar.close();
      },
    );

    test(
      'a source that cannot answer yet is listed past, and answers later',
      () async {
        final cellar = await open(maxBytes: 100000, enforce: false);
        await seed(cellar, 5);
        source.ready = false;

        expect(await cellar.shrinkTo(20), 30);
        expect(stack.lists, greaterThan(0), reason: 'it fell back to listing');
        expect(await keys(), hasLength(2));

        source.ready = true;
        stack.lists = 0;
        expect(await cellar.shrinkTo(10), 10);
        expect(stack.lists, 0);
        await cellar.close();
      },
    );

    test('an object found gone when a guard declines is forgotten', () async {
      final cellar = await open(
        maxBytes: 100000,
        enforce: false,
        guard: (info, action) async {
          if (await action.head() != null) await action.evict();
        },
      );
      await seed(cellar, 3);
      source.ghosts.add(
        'ghost',
      ); // the source counts an object that is not there

      await cellar.shrinkTo(0);

      expect(source.forgotten, ['ghost']);
      expect(await keys(), isEmpty, reason: 'and the real ones went');
      await cellar.close();
    });

    test(
      'a partition that enforces its cap on write is told when it grows, and '
      'one that does not is not',
      () async {
        final enforcing = await open(maxBytes: 100);
        expect(source.listeners, 1);
        await enforcing.close();
        expect(source.listeners, 0, reason: 'closing stops listening');

        final other = _Indexed(InMemoryBackend());
        final lax = Cellar.withBackends(
          {'main': other},
          defaultPartition: 'main',
          lifecycles: {'main': const Lifecycle.cache(maxBytes: 100)},
        );
        await lax.open();
        expect(other.listeners, 0);
        await lax.close();
      },
    );
  });
}

/// A policy of your own: the shortest key is evicted first.
class _ByKeyLength extends EvictionPolicy {
  @override
  int compare(ObjectInfo a, ObjectInfo b) =>
      a.key.length.compareTo(b.key.length);
}
