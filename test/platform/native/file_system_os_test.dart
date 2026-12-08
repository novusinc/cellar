import 'dart:typed_data';

// White-box test of the NATIVE impl: imports the suffixed file directly
// (the switch's analyzer view resolves to the web stub, which cannot
// carry the io-typed `os:` parameter).
import 'dart:io';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/ios_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/apple_backup_exclusion.dart';
import 'package:cellar/src/data/backup_setting_native.dart';
import 'package:cellar/src/data/file_data_store_native.dart';
import 'package:cellar/src/data/fs_shim_data_store.dart';
import 'package:cellar/src/backends/file_system/os/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/windows_file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';

// The seam's payoff: any OS's code paths run on any machine by
// injection. (POSIX can't simulate Windows' sharing violations, so
// these prove the happy paths and the wiring — the violation branch is
// covered by the Windows CI leg.)
/// macOS may apply an exclusion again a moment after it was set when it is undone
/// at once, so a test that undoes one waits first, as separate launches do.
Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 100));

void main() {
  group('FileSystemOs injection', () {
    test('Windows tombstone delete executes anywhere and leaves no '
        'residue when nothing holds the file', () async {
      final dir = await makeTempDir('os_seam_');
      addTearDown(() => dir.delete(recursive: true));
      final backend = FileSystemBackend(dir.path, os: WindowsFileSystemOs());

      await backend.write('doc', Uint8List.fromList([1, 2, 3]));
      await backend.delete('doc');

      expect(await backend.exists('doc'), isFalse);
      // The rename→delete dance completed: no tombstone left behind.
      final leftovers = await dir
          .list(recursive: true)
          .where((e) => e.path.contains(WindowsFileSystemOs.tombstoneSuffix))
          .toList();
      expect(leftovers, isEmpty);
    });

    test('Windows renameOver replaces an existing object on write', () async {
      final dir = await makeTempDir('os_seam_');
      addTearDown(() => dir.delete(recursive: true));
      final backend = FileSystemBackend(dir.path, os: WindowsFileSystemOs());

      await backend.write('k', Uint8List.fromList([1]));
      await backend.writeStream('k', Stream.value(Uint8List.fromList([9, 9])));
      expect(await backend.read('k'), Uint8List.fromList([9, 9]));
    });

    test(
      'Windows renameOver replaces in one rename when nothing holds the old file',
      () async {
        // Clearing the old file first is the fallback, not the way: a rename over it
        // is atomic, and the replace is never seen half done.
        final dir = await makeTempDir('os_seam_');
        addTearDown(() => dir.delete(recursive: true));
        final os = _CountingWindowsOs();
        final from = File('${dir.path}/new')..writeAsBytesSync([2]);
        final to = File('${dir.path}/old')..writeAsBytesSync([1]);

        await os.renameOver(from, to.path);

        expect(to.readAsBytesSync(), [2]);
        expect(from.existsSync(), isFalse);
        expect(os.deletes, 0);
      },
    );

    test(
      'iOS and macOS exclusion round-trips through the CFURL resource layer',
      () async {
        for (final AppleBackupExclusion os in [
          IosFileSystemOs(),
          MacosFileSystemOs(),
        ]) {
          final dir = await makeTempDir('os_seam_apple_');
          addTearDown(() => dir.delete(recursive: true));

          // Before: the system reports not-excluded.
          expect(await os.isExcludedFromBackup(dir.path), isFalse);

          // Set through CFURLSetResourcePropertyForKey (the modern
          // NSURLIsExcludedFromBackupKey face — the deprecated raw
          // com.apple.MobileBackup xattr must never come back)...
          expect(await os.excludeFromBackup(dir.path), isTrue);

          // ...and the system's own resource layer reports it back.
          expect(await os.isExcludedFromBackup(dir.path), isTrue);

          // And it can be undone, once and again.
          await _settle();
          expect(await os.includeInBackup(dir.path), isTrue);
          expect(await os.isExcludedFromBackup(dir.path), isFalse);
          expect(await os.includeInBackup(dir.path), isTrue);
        }
      },
      skip: !Platform.isMacOS
          ? 'CoreFoundation round-trip needs an Apple host'
          : false,
    );

    test(
      'setExcludedFromBackup makes a folder to exclude it, none to let it back',
      () async {
        final dir = await makeTempDir('os_seam_make_');
        addTearDown(() => dir.delete(recursive: true));
        final folder = '${dir.path}/records';

        await setExcludedFromBackup(folder, excluded: false);
        expect(Directory(folder).existsSync(), isFalse);

        await setExcludedFromBackup(folder, excluded: true);
        expect(Directory(folder).existsSync(), isTrue);
      },
    );

    test(
      'setExcludedFromBackup makes the folder, excludes it and lets it back',
      () async {
        final dir = await makeTempDir('os_seam_set_');
        addTearDown(() => dir.delete(recursive: true));
        final folder = '${dir.path}/records';
        final os = MacosFileSystemOs();

        await setExcludedFromBackup(folder, excluded: true);
        expect(await os.isExcludedFromBackup(folder), isTrue);

        await _settle();
        await setExcludedFromBackup(folder, excluded: false);
        expect(await os.isExcludedFromBackup(folder), isFalse);
      },
      skip: !Platform.isMacOS ? 'needs an Apple host' : false,
    );

    group(
      'turning backups back on',
      () {
        final os = MacosFileSystemOs();

        // The property list `com.apple.backupd`, in hex.
        const tmutilValue =
            '62706C69737430305F1011636F6D2E6170706C652E6261636B757064'
            '08000000000000010100000000000000010000000000000000'
            '000000000000001C';

        // A store of each kind that keeps files, opened as a metadata database
        // or the cellar opens it.
        final stores = <String, Future<void> Function(String, bool)>{
          'FileSystemBackend': (root, osBackup) => FileSystemBackend(
            root,
            osBackup: osBackup,
          ).recoverInterruptedWrites(),
          'FileDataStore': (root, osBackup) =>
              FileDataStore(root, osBackup: osBackup).listStaged(),
          'FsShimDataStore': (root, osBackup) =>
              FsShimDataStore(root, osBackup: osBackup).listStaged(),
        };

        for (final MapEntry(key: name, value: open) in stores.entries) {
          test('takes off the exclusion $name set', () async {
            final dir = await makeTempDir('os_seam_restore_');
            addTearDown(() => dir.delete(recursive: true));
            final root = '${dir.path}/partition';
            await Directory(root).create();

            await open(root, false);
            expect(await os.isExcludedFromBackup(root), isTrue);
            // Again, as a second launch does, before the setting changes.
            await open(root, false);

            await _settle();
            await open(root, true);
            expect(await os.isExcludedFromBackup(root), isFalse);
          });

          test('leaves an exclusion $name did not set', () async {
            final dir = await makeTempDir('os_seam_theirs_');
            addTearDown(() => dir.delete(recursive: true));
            final root = '${dir.path}/partition';
            await Directory(root).create();
            // Set as `tmutil addexclusion` writes it, with no note of ours.
            await Process.run('xattr', [
              '-wx',
              'com.apple.metadata:com_apple_backup_excludeItem',
              tmutilValue,
              root,
            ]);
            expect(await os.isExcludedFromBackup(root), isTrue);

            await open(root, true);
            expect(await os.isExcludedFromBackup(root), isTrue);

            // Also after a spell of being excluded by the store as well.
            await open(root, false);
            await _settle();
            await open(root, true);
            expect(await os.isExcludedFromBackup(root), isTrue);
          });
        }
      },
      skip: !Platform.isMacOS ? 'needs an Apple host' : false,
    );

    test(
      'backup exclusion survives a full-prefix wipe (the wipePartition '
      'path) — the partition root keeps its attribute',
      () async {
        final dir = await makeTempDir('os_seam_wipe_');
        addTearDown(() => dir.delete(recursive: true));
        final os = IosFileSystemOs();
        final backend = FileSystemBackend(dir.path, osBackup: false, os: os);

        // First write applies the exclusion lazily.
        await backend.write('a/b', Uint8List.fromList([1]));
        expect(await os.isExcludedFromBackup(dir.path), isTrue);

        // Wiping everything must NOT delete the attributed root itself.
        await backend.deletePrefix('');
        expect(await backend.list(''), isEmpty);
        expect(
          await os.isExcludedFromBackup(dir.path),
          isTrue,
          reason: 'wipe must never cost the partition its backup exclusion',
        );

        // And the store still works after.
        await backend.write('c', Uint8List.fromList([2]));
        expect(await backend.read('c'), Uint8List.fromList([2]));
      },
      skip: !Platform.isMacOS
          ? 'CoreFoundation round-trip needs an Apple host'
          : false,
    );

    group('a folder flushed, so that what is in it survives a power cut', () {
      test(
        'syncFolder flushes a folder that exists, and refuses one that does not',
        () async {
          final dir = await makeTempDir('os_sync_');
          addTearDown(() => dir.delete(recursive: true));
          final os = FileSystemOs.current();
          await os.syncFolder(dir.path);
          await expectLater(
            os.syncFolder('${dir.path}/missing'),
            throwsA(isA<FileSystemException>()),
          );
        },
        skip: Platform.isWindows ? 'Windows has no flush of a folder' : false,
      );

      test(
        'with a barrier on macOS',
        () async {
          final dir = await makeTempDir('os_sync_');
          addTearDown(() => dir.delete(recursive: true));
          await MacosFileSystemOs().syncFolder(dir.path);
        },
        skip: !Platform.isMacOS ? 'F_BARRIERFSYNC needs an Apple host' : false,
      );

      test(
        'createFolder makes each new folder durable in its parent',
        () async {
          final dir = await makeTempDir('os_sync_');
          addTearDown(() => dir.delete(recursive: true));
          final os = _RecordingOs();
          await os.createFolder('${dir.path}/a/b/c');
          expect(Directory('${dir.path}/a/b/c').existsSync(), isTrue);
          expect(os.synced, ['${dir.path}/a/b', '${dir.path}/a', dir.path]);
          os.synced.clear();
          await os.createFolder('${dir.path}/a/b');
          expect(os.synced, isEmpty, reason: 'nothing new');
        },
      );

      test('renameOver flushes the folder it renames into', () async {
        final dir = await makeTempDir('os_sync_');
        addTearDown(() => dir.delete(recursive: true));
        Directory('${dir.path}/to').createSync();
        final os = _RecordingOs();
        final from = File('${dir.path}/from')..writeAsBytesSync([1]);
        await os.renameOver(from, '${dir.path}/to/k');
        expect(File('${dir.path}/to/k').readAsBytesSync(), [1]);
        expect(os.synced, ['${dir.path}/to']);
      });
    });

    test('current() returns the default on Linux-like fallthrough', () {
      // On the machine running this suite, current() must return SOME
      // implementation without throwing.
      expect(FileSystemOs.current(), isA<FileSystemOs>());
    });
  });
}

/// Counts the deletes the fallback of `renameOver` would make.
class _CountingWindowsOs extends WindowsFileSystemOs {
  int deletes = 0;

  @override
  Future<void> deleteFile(File file) {
    deletes++;
    return super.deleteFile(file);
  }
}

/// The default seam, recording the folders it flushes.
class _RecordingOs extends DefaultFileSystemOs {
  final List<String> synced = [];

  @override
  Future<void> syncFolder(String path) async {
    synced.add(path);
    await super.syncFolder(path);
  }
}
