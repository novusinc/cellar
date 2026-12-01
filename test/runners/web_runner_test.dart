/// Runs the IDENTICAL batteries as native_runner_test.dart, in a real
/// Chrome — plus the two suites only a browser can host: conformance
/// over real IndexedDB and Blob-URL materialization.
///
/// Run with `dart test -p chrome test/runners/web_runner_test.dart`
/// (never `flutter test --platform chrome` — see dart_test.yaml).
@TestOn('browser')
library;

import 'package:test/test.dart';

import '../batteries/cellar_battery.dart';
import '../batteries/access_tracking_battery.dart';
import '../batteries/free_bytes_battery.dart';
import '../batteries/chunked_battery.dart';
import '../batteries/core_battery.dart';
import '../batteries/encrypted_battery.dart';
import '../batteries/eviction_battery.dart';
import '../batteries/forwarding_battery.dart';
import '../batteries/hooks_battery.dart';
import '../batteries/ledger_battery.dart';
import '../batteries/metadata_keys_battery.dart';
import '../batteries/reserved_prefix_battery.dart';
import '../batteries/scope_battery.dart';
import '../batteries/usage_source_battery.dart';
import '../batteries/stack_battery.dart';
import '../batteries/verifying_battery.dart';
import '../harness/fake_encryptor.dart';
import '../harness/in_memory_backend.dart';
import '../platform/web/indexed_db_blob_battery.dart';
import '../platform/web/indexed_db_list_battery.dart';
import '../platform/web/indexed_db_patch_battery.dart';
import '../platform/web/indexed_db_quota_battery.dart';
import '../platform/web/opfs_data_store_battery.dart';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar_test/cellar_test.dart';

void main() {
  // ── The same contract runs, byte-identical to the VM ──
  runStorageBackendConformance('InMemoryBackend', create: InMemoryBackend.new);
  runStorageBackendConformance(
    'ForwardingBackend over InMemory',
    create: () => ForwardingBackend(InMemoryBackend()),
  );
  runStorageBackendConformance(
    'ChunkedBackend over InMemory',
    create: () =>
        ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64 * 1024),
  );
  runStorageBackendConformance(
    'LedgerBackend over InMemory',
    create: () => LedgerBackend(InMemoryBackend()),
  );
  runStorageBackendConformance(
    'LedgerBackend over ChunkedBackend over InMemory',
    create: () => LedgerBackend(
      ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64 * 1024),
    ),
  );
  runStorageBackendConformance(
    'EncryptedBackend over InMemory',
    create: () => EncryptedBackend(
      inner: InMemoryBackend(),
      encryptor: FakeEncryptor(),
      keyResolver: const FixedKeyResolver('conformance-key'),
    ),
  );

  // ── The same feature batteries ──
  runCoreBattery();
  runScopeBattery();
  runChunkedBattery();
  runEncryptedBattery();
  runForwardingBattery();
  runCellarBattery();
  runEvictionBattery();
  runFreeBytesBattery();
  runLedgerBattery();
  runUsageSourceBattery();
  runMetadataKeysBattery();
  runReservedPrefixBattery();

  // ── AccessTrackingBackend over each stack the runner can host ──
  runAccessTrackingBattery('InMemoryBackend', create: InMemoryBackend.new);
  runAccessTrackingBattery(
    'ChunkedBackend over InMemory',
    create: () =>
        ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64 * 1024),
  );

  // ── HookedBackend over each stack the runner can host ──
  runHooksBattery('InMemoryBackend', create: InMemoryBackend.new);
  runHooksBattery(
    'ChunkedBackend over InMemory',
    create: () =>
        ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64 * 1024),
  );

  // ── VerifyingBackend over each stack the runner can host ──
  runVerifyingBattery('InMemoryBackend', create: InMemoryBackend.new);
  runVerifyingBattery(
    'ChunkedBackend over InMemory',
    create: () =>
        ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64 * 1024),
  );
  runVerifyingBattery(
    'EncryptedBackend over ChunkedBackend over InMemory',
    create: () => EncryptedBackend(
      inner: ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64),
      encryptor: FakeEncryptor(),
      keyResolver: const FixedKeyResolver('verify-key'),
    ),
  );
  runStackBattery();

  // ── Browser-only: the substrate a VM cannot host ──
  var dbCounter = 0;
  runStorageBackendConformance(
    'IndexedDbBackend',
    create: () => IndexedDbBackend(dbName: 'cellar_conformance_${dbCounter++}'),
    supportsMaterialize: true,
  );
  runStorageBackendConformance(
    'LedgerBackend over IndexedDbBackend',
    create: () => LedgerBackend(
      IndexedDbBackend(dbName: 'cellar_ledger_conformance_${dbCounter++}'),
    ),
    supportsMaterialize: true,
  );
  runIndexedDbBlobBattery();
  runHooksBattery(
    'IndexedDbBackend',
    create: () => IndexedDbBackend(dbName: 'cellar_hooks_${dbCounter++}'),
  );
  runAccessTrackingBattery(
    'IndexedDbBackend',
    create: () => IndexedDbBackend(dbName: 'cellar_access_${dbCounter++}'),
  );
  runVerifyingBattery(
    'IndexedDbBackend',
    create: () => IndexedDbBackend(dbName: 'cellar_verifying_${dbCounter++}'),
  );
  runIndexedDbListBattery();
  runIndexedDbPatchBattery();
  runIndexedDbQuotaBattery();
  runOpfsDataStoreBattery();
}
