/// `UsageSource`, `usageSourceOf`, the named `EvictionOrder` of a policy, and the
/// lifecycle's use of a source — pure, runs on every platform.
///
/// The lifecycle's use of a source is shown through one written for these tests
/// (`_Indexed`), so that nothing the runner does depends on how a source keeps its tally.
/// cellar's core has no source of its own: the package that has one (a metadata
/// database) runs its own tests of what a source must answer, and the lifecycle's use of
/// it is held to the contract here.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../harness/fake_encryptor.dart';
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

/// A source for these tests: it keeps nothing of its own, answers each question from
/// the backend it wraps, and records what it was asked. [ready] false makes it answer
/// "not yet".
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
      final source = _Indexed(InMemoryBackend());
      final stack = _Counting(_Counting(source));

      expect(usageSourceOf(stack), same(source));
      expect(usageSourceOf(InMemoryBackend()), isNull);
      expect(usageSourceOf(_Counting(InMemoryBackend())), isNull);
    });

    test('the one nearest the top wins', () {
      final inner = _Indexed(InMemoryBackend());
      final outer = _Indexed(inner);

      expect(usageSourceOf(outer), same(outer));
    });
  });

  group('the lifecycle through a source', () {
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
        final askedAtOpen =
            source.bytesAsked; // the load asks once what it holds

        await seed(cellar, 50);
        await cellar.settle();

        expect(source.bytesAsked, askedAtOpen);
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

    /// Ten bytes at each of [names], in order. Written in order, so an eviction that goes
    /// oldest first goes in this order (a tie in time breaks by key).
    Future<void> put(Cellar cellar, List<String> names) async {
      for (final name in names) {
        await cellar.write(name, Uint8List(10));
      }
    }

    test('a write that takes the partition over its cap evicts at once, with '
        'no timer and no call to run the lifecycle', () async {
      final cellar = await open(maxBytes: 40);

      await put(cellar, ['k1', 'k2', 'k3', 'k4', 'k5']); // 50 bytes, cap 40
      await cellar.settle();

      expect(await keys(), {'k2', 'k3', 'k4', 'k5'});
      await cellar.close();
    });

    test(
      'without the switch, nothing is evicted until the timer\'s pass',
      () async {
        final cellar = await open(maxBytes: 40, enforce: false);

        await put(cellar, ['k1', 'k2', 'k3', 'k4', 'k5']);
        await cellar.settle();
        expect(await keys(), hasLength(5));

        await cellar.runLifecycleNow();
        expect(await keys(), {'k2', 'k3', 'k4', 'k5'});
        await cellar.close();
      },
    );

    test('passes of one partition never overlap, however many writes come '
        'at once, and the partition ends under its cap', () async {
      var inGuard = 0;
      var mostAtOnce = 0;
      final cellar = await open(
        maxBytes: 40,
        guard: (info, action) async {
          mostAtOnce = ++inGuard > mostAtOnce ? inGuard : mostAtOnce;
          await Future<void>.delayed(const Duration(milliseconds: 1));
          await action.evict();
          inGuard--;
        },
      );

      await Future.wait([
        for (var i = 0; i < 30; i++)
          cellar.write('k${i.toString().padLeft(2, '0')}', Uint8List(10)),
      ]);
      await cellar.settle();

      expect(mostAtOnce, 1);
      expect(await keys(), hasLength(4));
      await cellar.close();
    });

    test(
      'a guard that declines leaves the object, and the pass goes on',
      () async {
        final cellar = await open(
          maxBytes: 40,
          guard: (info, action) async {
            if (info.key != 'k1') await action.evict();
          },
        );

        await put(cellar, ['k1', 'k2', 'k3', 'k4', 'k5']);
        await cellar.settle();

        expect(await keys(), {'k1', 'k3', 'k4', 'k5'});
        await cellar.close();
      },
    );

    test('keeping everything leaves the partition over its cap and ends the '
        'pass, rather than looping', () async {
      final cellar = await open(maxBytes: 40, canEvict: (info) => false);

      await put(cellar, ['k1', 'k2', 'k3', 'k4', 'k5']);
      await cellar.settle();

      expect(await keys(), hasLength(5));
      await cellar.close();
    });

    test(
      'a partition already over its cap is brought under it when the '
      'cellar opens, though the source says nothing of its own load',
      () async {
        for (var i = 1; i <= 6; i++) {
          await backing.write('k$i', Uint8List(10));
          backing.setLastModified('k$i', DateTime.utc(2020, 1, 1, 0, 0, i));
        }

        final cellar = await open(maxBytes: 40);
        await cellar.settle();

        expect(await keys(), {'k3', 'k4', 'k5', 'k6'});
        await cellar.close();
      },
    );

    test(
      'the order a policy names is the order the source is asked for',
      () async {
        final cellar = await open(
          maxBytes: 40,
          policy: EvictionPolicy.leastRecentlyUsed,
        );

        await put(cellar, ['k1', 'k2', 'k3', 'k4', 'k5']);
        await cellar.settle();

        expect(source.candidateCalls, isNotEmpty);
        expect(
          source.candidateCalls.every(
            (c) => c.order == EvictionOrder.leastRecentlyUsed,
          ),
          isTrue,
        );
        await cellar.close();
      },
    );

    test('close waits for a pass that is running', () async {
      final release = Completer<void>();
      var evicted = false;
      final cellar = await open(
        maxBytes: 40,
        guard: (info, action) async {
          await release.future;
          await action.evict();
          evicted = true;
        },
      );
      await put(cellar, ['k1', 'k2', 'k3', 'k4', 'k5']);
      await Future<void>.delayed(const Duration(milliseconds: 5));

      final closing = cellar.close();
      release.complete();
      await closing;

      expect(
        evicted,
        isTrue,
        reason: 'the pass finished before close returned',
      );
    });

    test('a source beneath the cellar\'s own encryption is found, and the cap '
        'is kept in the bytes that are stored', () async {
      final cellar = Cellar.withBackends(
        {'main': stack},
        defaultPartition: 'main',
        encryption: CellarEncryption(
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('test-key'),
        ),
        lifecycles: {
          'main': const Lifecycle.cache(maxBytes: 120, enforceOnWrite: true),
        },
      );
      await cellar.open();
      await cellar.settle();

      await put(cellar, ['k1', 'k2', 'k3', 'k4', 'k5']);
      await cellar.settle();

      // Each object is stored with a header and a check, so it is larger than the ten
      // bytes written, and the cap counts what is stored.
      expect(backing.objectCount, lessThan(5), reason: 'it evicted');
      expect(backing.totalBytes, lessThanOrEqualTo(120));
      await cellar.close();
    });

    test('a partition that enforces its cap on write and has no source in its '
        'stack is refused at open, and one that does not is not', () async {
      final bare = Cellar.withBackends(
        {'main': InMemoryBackend()},
        defaultPartition: 'main',
        lifecycles: {
          'main': const Lifecycle.cache(maxBytes: 100, enforceOnWrite: true),
        },
      );
      await expectLater(
        bare.open(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('main'), contains('UsageSource')),
          ),
        ),
      );

      final lax = Cellar.withBackends(
        {'main': InMemoryBackend()},
        defaultPartition: 'main',
        lifecycles: {'main': const Lifecycle.cache(maxBytes: 100)},
      );
      await lax.open();
      await lax.close();
    });
  });
}

/// A policy of your own: the shortest key is evicted first.
class _ByKeyLength extends EvictionPolicy {
  @override
  int compare(ObjectInfo a, ObjectInfo b) =>
      a.key.length.compareTo(b.key.length);
}
