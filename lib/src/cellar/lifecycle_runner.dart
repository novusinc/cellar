import 'dart:async';

import 'package:cellar/src/cellar/eviction_policy.dart';
import 'package:cellar/src/cellar/lifecycle.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/metadata/eviction_order.dart';
import 'package:cellar/src/metadata/usage_source.dart';

/// Callback for eviction failures. [key] is the victim that could not be
/// deleted, or null when the partition pass itself failed (e.g. the
/// listing errored). Without an observer, a permanently failing delete
/// retries forever with zero visibility.
typedef EvictionErrorCallback =
    void Function(String partition, String? key, Object error);

/// Background runner that evaluates partition lifecycle policies and
/// evicts items.
///
/// One runner per `Cellar` instance. Holds a Map of partition → scope
/// + lifecycle, fires a single periodic timer at the shortest configured
/// `runInterval`, walks each partition with rules and evicts.
///
/// A partition that enforces its cap on write ([Lifecycle.enforceOnWrite]) is also
/// driven by its [UsageSource]: a write that takes it over the cap starts a pass at
/// once, from what the source knows, with no listing. One pass runs at a time for each
/// partition, whether the timer or a write started it.
///
/// Eviction is best-effort and resilient: a victim that fails to delete
/// is reported via [onEvictionError] and SKIPPED — one stuck object must
/// not shield everything newer from the size cap. Failed victims retry
/// on the next tick.
class LifecycleRunner {
  /// [now] injects the clock for age-eviction tests; production uses the
  /// real one.
  LifecycleRunner({
    DateTime Function() now = DateTime.now,
    this.onEvictionError,
  }) : _now = now;

  final Map<String, _PartitionLifecycle> _partitions = {};

  /// Passes a write started, by what they enforce, and the tasks in flight.
  final Map<String, _PassState> _passes = {};
  final Set<Future<void>> _inFlight = {};
  bool _disposed = false;

  /// Injectable clock — age eviction is testable at exact boundaries
  /// without real waits.
  final DateTime Function() _now;

  /// Invoked once per eviction failure. Null = failures are silent
  /// (still retried next tick).
  final EvictionErrorCallback? onEvictionError;

  Timer? _timer;
  Duration? _interval;

  /// Register a partition for lifecycle evaluation. Called by `Cellar`
  /// on each partition that has a non-null [Lifecycle].
  ///
  /// [usage] is what the partition's stack offers to say what it holds without
  /// listing ([usageSourceOf]), or null for a stack that offers nothing: the runner
  /// then lists, as it always did. Every question about size and order goes to it
  /// when there is one. A partition that enforces its cap on write also has the
  /// source brought up to date (in the background) and is told when it grows.
  void register(
    String name,
    StorageScope scope,
    Lifecycle lifecycle, {
    UsageSource? usage,
  }) {
    final p = _PartitionLifecycle(name, scope, lifecycle, usage);
    _partitions[name] = p;
    if (usage != null &&
        lifecycle.enforceOnWrite &&
        lifecycle.maxBytes != null) {
      p.unsubscribe = usage.addGrowthListener(
        scope.prefix(''),
        (bytes) => _onGrowth(p, bytes),
      );
      _track(_load(p, usage));
    }
    _restartTimer();
  }

  /// Stop the timer and clear state. Called by `Cellar.close`. A pass that is
  /// running finishes its current eviction and stops; [stop] also waits for it.
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    for (final p in _partitions.values) {
      p.unsubscribe?.call();
    }
    _partitions.clear();
  }

  /// [dispose], then wait until no pass is still running, so the backends can be
  /// disposed without a pass reaching into them.
  Future<void> stop() async {
    dispose();
    await idle();
  }

  /// Completes when every pass that is running, and every one a write has asked
  /// for, has finished. A write does not wait for the pass it starts; a caller that
  /// must see its effect (a test, a shutdown) waits here.
  Future<void> idle() async {
    while (_inFlight.isNotEmpty) {
      await Future.wait(_inFlight.toList());
    }
  }

  /// Run evaluation immediately: every registered partition, or, with [partition],
  /// only that one. Waits for the passes writes started first, so the two never run
  /// over each other.
  Future<void> evaluateNow({String? partition}) async {
    await idle();
    if (partition != null) {
      final only = _partitions[partition];
      if (only != null) await only.serial.run(() => _evaluate(only));
      return;
    }
    for (final p in _partitions.values) {
      await p.serial.run(() => _evaluate(p));
    }
  }

  /// Free at least [bytes] from the partition [name], evicting in that partition's own
  /// policy order and through its `canEvict`, `evictionGuard` and `onEvicted`; returns
  /// the bytes freed, which is less than [bytes] when what is left is kept.
  ///
  /// This is not "get under the cap": it frees [bytes] whether or not the partition is
  /// full, for a caller whose write failed because the device or browser ran out of
  /// room that the partition's cap does not know about. A pass of its own, run after
  /// any other pass of the partition.
  Future<int> freeBytes(String name, int bytes) async {
    final p = _partitions[name];
    if (p == null) {
      throw StateError('partition "$name" has no lifecycle to free bytes from');
    }
    if (bytes <= 0) return 0;
    return p.serial.run(
      () => _evictWhile(
        p,
        EvictionReason.freeBytes,
        (victims, freed) async => freed < bytes,
      ),
    );
  }

  /// Reduce the partition [name] to at most [maxBytes], evicting in that partition's
  /// own policy order and through its `canEvict`, `evictionGuard` and `onEvicted`;
  /// returns the bytes freed, which falls short of what the target needs when what is
  /// left is kept. A pass of its own, run after any other pass of the partition.
  Future<int> shrinkTo(String name, int maxBytes) async {
    final p = _partitions[name];
    if (p == null) {
      throw StateError('partition "$name" has no lifecycle to shrink it by');
    }
    return p.serial.run(
      () => _evictDownTo(p, maxBytes, EvictionReason.shrinkTo),
    );
  }

  /// Run wipeOnOpen across all partitions whose lifecycle requests it.
  /// Called by `Cellar.open` before any user calls happen.
  Future<void> runWipeOnOpen() async {
    for (final p in _partitions.values) {
      if (p.lifecycle.wipeOnOpen) {
        await p.scope.deletePrefix('');
      }
    }
  }

  void _restartTimer() {
    _timer?.cancel();
    _timer = null;

    Duration? shortest;
    for (final p in _partitions.values) {
      if (!p.lifecycle.hasRules) continue;
      final candidate = p.lifecycle.runInterval;
      if (shortest == null || candidate < shortest) shortest = candidate;
    }
    if (shortest == null) return;

    _interval = shortest;
    _timer = Timer.periodic(shortest, (_) => _tick());
  }

  Future<void> _tick() async {
    for (final p in _partitions.values.toList()) {
      try {
        await p.serial.run(() => _evaluate(p));
      } catch (e) {
        // The pass itself failed (listing errored, backend down). Report
        // and move to the next partition; this one retries next tick.
        onEvictionError?.call(p.name, null, e);
      }
    }
  }

  // ── Eviction on write ───────────────────────────────────────────────────────

  /// Brings [usage] up to date for [p], in the background: a source that has not been
  /// loaded is loaded by it. Then asks what the partition holds: a partition that was
  /// already over its cap when it opened is brought under it now, whether or not the
  /// source tells of its own load as growth.
  Future<void> _load(_PartitionLifecycle p, UsageSource usage) async {
    try {
      final prefix = p.scope.prefix('');
      await usage.reconcile(prefix);
      final bytes = await usage.bytesUnder(prefix);
      if (bytes != null) _onGrowth(p, bytes);
    } catch (e) {
      onEvictionError?.call(p.name, null, e);
    }
  }

  void _track(Future<void> task) {
    _inFlight.add(task);
    unawaited(
      task.whenComplete(() {
        _inFlight.remove(task);
      }),
    );
  }

  /// The source of [p] says the partition now holds [bytes], more than it did: if that
  /// is over the cap, a pass is started. Runs inside the write that grew it, so it
  /// starts work and returns, and it does not throw.
  void _onGrowth(_PartitionLifecycle p, int bytes) {
    if (_disposed) return;
    try {
      final maxBytes = p.lifecycle.maxBytes;
      if (maxBytes != null && bytes > maxBytes) {
        _schedule(
          'partition:${p.name}',
          p.name,
          p.serial,
          () => _evictDownTo(p, maxBytes, EvictionReason.partitionCap),
        );
      }
    } catch (e) {
      onEvictionError?.call(p.name, null, e);
    }
  }

  /// Runs [run] under [serial], and again once more if something asks for it while
  /// it runs: writes that arrive during a pass are covered by one more pass, not by
  /// one each, and never by two at once.
  void _schedule(
    String id,
    String reportAs,
    _Serial serial,
    Future<void> Function() run,
  ) {
    final state = _passes.putIfAbsent(id, _PassState.new);
    if (state.running) {
      state.again = true;
      return;
    }
    state.running = true;
    _track(_repeat(state, reportAs, serial, run));
  }

  Future<void> _repeat(
    _PassState state,
    String reportAs,
    _Serial serial,
    Future<void> Function() run,
  ) async {
    try {
      do {
        state.again = false;
        if (_disposed) break;
        await serial.run(run);
      } while (state.again && !_disposed);
    } catch (e) {
      onEvictionError?.call(reportAs, null, e);
    } finally {
      state.running = false;
    }
  }

  /// Evict from [p], in its policy's order, until it holds at most [maxBytes]: the
  /// bytes are read again after each eviction, so a pass stops as soon as the
  /// partition fits, whatever else was written or freed meanwhile. Returns the bytes
  /// this pass freed.
  Future<int> _evictDownTo(
    _PartitionLifecycle p,
    int maxBytes,
    EvictionReason reason,
  ) => _evictWhile(
    p,
    reason,
    (victims, freed) async => await victims.remaining(freed) > maxBytes,
  );

  /// Evict [p]'s objects one at a time, in its policy's order, for as long as [more]
  /// says to. A victim that is kept, or fails to delete, is skipped WITHOUT counting
  /// toward what was freed: it still occupies the partition, so the pass goes on to
  /// the next one. Returns the bytes freed.
  Future<int> _evictWhile(
    _PartitionLifecycle p,
    EvictionReason reason,
    Future<bool> Function(_Victims victims, int freed) more, {
    List<ObjectInfo>? listed,
  }) async {
    final victims = await _Victims.open(p, listed: listed);
    var freed = 0;
    while (!_disposed && await more(victims, freed)) {
      final victim = await victims.next();
      if (victim == null) break;
      if (await _evictTracked(p, victim, reason)) {
        freed += victim.size;
      } else {
        victims.kept();
      }
    }
    return freed;
  }

  /// Evict what [p] holds that was written before [cutoff], oldest first, and return
  /// the keys evicted. An object the application keeps stays, expired or not.
  /// [listed] is a listing the caller already has, which is used instead of asking
  /// again.
  Future<Set<String>> _expire(
    _PartitionLifecycle p,
    DateTime cutoff,
    List<ObjectInfo>? listed,
  ) async {
    final evicted = <String>{};
    final victims = await _Victims.open(
      p,
      policy: EvictionPolicy.oldestWritten,
      listed: listed,
    );
    // Oldest first, so the first object that is not expired ends the walk.
    for (var v = await victims.next(); v != null; v = await victims.next()) {
      if (_disposed || !v.lastModified.isBefore(cutoff)) break;
      if (await _evictTracked(p, v, EvictionReason.expired)) {
        evicted.add(v.key);
      } else {
        victims.kept();
      }
    }
    return evicted;
  }

  /// [_evict], and when an eviction guard declined: if the object is in fact gone, the
  /// partition's usage source holds a stale entry (it was removed behind the cellar's
  /// back), which would count against the cap and be tried by every pass; it is
  /// dropped.
  Future<bool> _evictTracked(
    _PartitionLifecycle p,
    ObjectInfo info,
    EvictionReason reason,
  ) async {
    final evicted = await _evict(p, info, reason);
    final usage = p.usage;
    if (!evicted && usage != null && p.lifecycle.evictionGuard != null) {
      try {
        if (await p.scope.head(info.key) == null) {
          await usage.forget(p.scope.key(info.key));
        }
      } catch (_) {
        // The entry stays until the next reconcile puts the source right.
      }
    }
    return evicted;
  }

  Future<void> _evaluate(_PartitionLifecycle p) async {
    if (!p.lifecycle.hasRules || p.lifecycle.wipeOnOpen) {
      // wipeOnOpen handled at open time, not on every tick.
      if (p.lifecycle.maxBytes == null && p.lifecycle.maxAge == null) return;
    }

    // A source that can be wrong about the storage beneath it is put right first, so
    // that what the pass decides from is as true as a listing would be.
    final usage = p.usage;
    if (usage != null) await usage.reconcile(p.scope.prefix(''));

    // Without a source the pass lists, once, for both rules.
    final listed = usage == null ? await p.scope.list('') : null;
    if (listed != null && listed.isEmpty) return;

    final maxAge = p.lifecycle.maxAge;
    final maxBytes = p.lifecycle.maxBytes;

    // Pass 1: age-based eviction.
    var remaining = listed;
    if (maxAge != null) {
      final cutoff = _now().toUtc().subtract(maxAge);
      final expired = await _expire(p, cutoff, listed);
      if (listed != null) {
        remaining = [
          for (final info in listed)
            if (!expired.contains(info.key)) info,
        ];
      }
    }

    // Pass 2: size-based eviction in the policy's order.
    if (maxBytes != null) {
      await _evictWhile(
        p,
        EvictionReason.partitionCap,
        (victims, freed) async => await victims.remaining(freed) > maxBytes,
        listed: remaining,
      );
    }
  }

  /// Evict [info] from [p], honoring the partition's `canEvict` and
  /// `evictionGuard`. Returns whether the object was deleted: false when the
  /// application kept it, the guard skipped it, or the delete failed (reported to
  /// [onEvictionError] and retried next tick).
  Future<bool> _evict(
    _PartitionLifecycle p,
    ObjectInfo info,
    EvictionReason reason,
  ) async {
    final lifecycle = p.lifecycle;
    final bool evicted;
    try {
      final canEvict = lifecycle.canEvict;
      if (canEvict != null && !await canEvict(info)) return false;
      final guard = lifecycle.evictionGuard;
      if (guard == null) {
        await p.scope.delete(info.key);
        evicted = true;
      } else {
        final action = _GuardedEviction(p.scope, info.key);
        await guard(info, action);
        evicted = action.evicted;
      }
    } catch (e) {
      onEvictionError?.call(p.name, info.key, e);
      return false;
    }
    if (evicted) {
      try {
        lifecycle.onEvicted?.call(p.name, info, reason);
      } catch (e) {
        // An observer that throws must not stop the pass or undo the eviction.
        onEvictionError?.call(p.name, info.key, e);
      }
    }
    return evicted;
  }

  /// Whether any partition is registered with the runner.
  bool get hasPartitions => _partitions.isNotEmpty;

  /// The currently-active timer interval, for diagnostics. Null if no
  /// partition has rules.
  Duration? get currentInterval => _interval;
}

class _PartitionLifecycle {
  _PartitionLifecycle(this.name, this.scope, this.lifecycle, this.usage);
  final String name;
  final StorageScope scope;
  final Lifecycle lifecycle;

  /// What the partition's stack offers to say what it holds without listing, or null
  /// for a stack that offers nothing.
  final UsageSource? usage;

  /// Runs this partition's passes one at a time, whoever starts them.
  final _Serial serial = _Serial();

  /// Stops listening to [usage].
  void Function()? unsubscribe;
}

/// A partition's objects in the order they are evicted, handed out one at a time.
///
/// From a [UsageSource] with a named order they are read a page at a time, so a pass
/// that frees a few objects reads a few, however many the partition holds; from a
/// listing (a stack with no source, a source that cannot answer yet, a policy of
/// your own) they are all in hand and sorted.
class _Victims {
  _Victims.paged(this._p, this._usage, this._order, this._total)
    : _objects = null;

  _Victims.listed(this._p, this._objects, this._total, {UsageSource? usage})
    : _usage = usage,
      _order = null;

  /// How many objects a page holds.
  static const int _pageSize = 64;

  final _PartitionLifecycle _p;

  /// The source asked for the bytes the partition holds now, when there is one.
  final UsageSource? _usage;

  /// The named order read a page at a time, or null when [_objects] is in hand.
  final EvictionOrder? _order;
  final List<ObjectInfo>? _objects;

  /// The bytes the partition held when the pass began.
  final int _total;

  /// The page in hand, and where in it the next object is.
  List<ObjectInfo> _page = const [];
  int _at = 0;

  /// Objects handed out that were not evicted: they keep their place in the order,
  /// and the next page starts after them.
  int _skip = 0;

  /// Whether the last page was the last one.
  bool _exhausted = false;

  /// The objects of [p] in the order of [policy] (its own by default). [listed] is a
  /// listing the caller already has, used when this has to list.
  static Future<_Victims> open(
    _PartitionLifecycle p, {
    EvictionPolicy? policy,
    List<ObjectInfo>? listed,
  }) async {
    policy ??= p.lifecycle.evictionPolicy;
    final usage = p.usage;
    final prefix = p.scope.prefix('');
    if (usage != null && listed == null) {
      final total = await usage.bytesUnder(prefix);
      if (total != null) {
        final order = policy.order;
        if (order != null) return _Victims.paged(p, usage, order, total);
        // A policy of your own has no index to read it by: every candidate, and the
        // policy ranks them.
        final every = await usage.candidates(
          prefix,
          order: EvictionOrder.oldestWritten,
        );
        if (every != null) {
          return _Victims.listed(
            p,
            _inOrder(policy, p.scope.scoped(every)),
            total,
            usage: usage,
          );
        }
      }
    }
    final objects = listed ?? await p.scope.list('');
    return _Victims.listed(
      p,
      _inOrder(policy, objects),
      objects.fold<int>(0, (a, o) => a + o.size),
    );
  }

  /// [objects] in [policy]'s order: a tie is broken by key, so it is deterministic.
  static List<ObjectInfo> _inOrder(
    EvictionPolicy policy,
    Iterable<ObjectInfo> objects,
  ) => [...objects]
    ..sort((a, b) {
      final byPolicy = policy.compare(a, b);
      return byPolicy != 0 ? byPolicy : a.key.compareTo(b.key);
    });

  /// The bytes the partition holds, having freed [freed] since the pass began: read
  /// from the source again when there is one, so what was written or freed meanwhile
  /// counts, and worked out from what the pass saw when there is not.
  Future<int> remaining(int freed) async {
    final usage = _usage;
    if (usage != null) {
      final now = await usage.bytesUnder(_p.scope.prefix(''));
      if (now != null) return now;
    }
    return _total - freed;
  }

  /// The next object to evict, or null when there is none left.
  Future<ObjectInfo?> next() async {
    final objects = _objects;
    if (objects != null) {
      return _at < objects.length ? objects[_at++] : null;
    }
    if (_at >= _page.length) {
      if (_exhausted) return null;
      await _fetch();
      if (_page.isEmpty) return null;
    }
    return _page[_at++];
  }

  /// The object [next] last returned was not evicted, so it keeps its place.
  void kept() => _skip++;

  Future<void> _fetch() async {
    final batch = await _usage!.candidates(
      _p.scope.prefix(''),
      order: _order!,
      limit: _pageSize,
      skip: _skip,
    );
    _page = batch == null ? const [] : _p.scope.scoped(batch);
    _at = 0;
    if (batch == null || batch.length < _pageSize) _exhausted = true;
  }
}

/// Whether a pass for something is running, and whether another was asked for
/// while it did.
class _PassState {
  bool running = false;
  bool again = false;
}

/// Runs async functions one after another, in the order they are given.
class _Serial {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() task) {
    final finished = Completer<void>();
    final previous = _tail;
    _tail = finished.future;
    return previous.then((_) => task()).whenComplete(() {
      finished.complete();
    });
  }
}

/// What an [EvictionGuard] is handed: a way to read the guarded object as it is
/// now, and the delete. Remembers whether the delete ran, so the runner does not
/// have to trust a return value.
class _GuardedEviction implements EvictionAction {
  _GuardedEviction(this._scope, this._key);

  final StorageScope _scope;
  final String _key;

  /// Whether [evict] completed.
  bool evicted = false;

  @override
  Future<ObjectInfo?> head() => _scope.head(_key);

  @override
  Future<void> evict() async {
    await _scope.delete(_key);
    evicted = true;
  }
}
