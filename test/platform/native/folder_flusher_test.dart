// White-box test of the native folder flusher: it runs flushes on a helper isolate and
// shares one among the writes that ask for the same folder at the same moment.
import 'dart:io';

import 'package:cellar/src/backends/file_system/os/folder_flusher.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';

void main() {
  final flusher = FolderFlusher.shared;

  test('flushes a folder, on this platform', () async {
    final dir = await makeTempDir();
    addTearDown(() => dir.delete(recursive: true));
    await flusher.flush(dir.path, barrier: Platform.isMacOS || Platform.isIOS);
  });

  test('a folder that cannot be opened is a FileSystemException', () async {
    final dir = await makeTempDir();
    addTearDown(() => dir.delete(recursive: true));
    await expectLater(
      flusher.flush('${dir.path}/missing', barrier: false),
      throwsA(isA<FileSystemException>()),
    );
  });

  test(
    'writes that ask for one folder at the same moment share a flush: the first is sent, the rest wait for one after it',
    () async {
      final dir = await makeTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final before = flusher.flushesSent;
      await Future.wait([
        for (var i = 0; i < 50; i++) flusher.flush(dir.path, barrier: false),
      ]);
      expect(flusher.flushesSent - before, 2);
    },
  );

  test(
    'each folder is flushed on its own: asks for two folders are not shared',
    () async {
      final a = await makeTempDir();
      final b = await makeTempDir();
      addTearDown(() => a.delete(recursive: true));
      addTearDown(() => b.delete(recursive: true));
      final before = flusher.flushesSent;
      await Future.wait([
        flusher.flush(a.path, barrier: false),
        flusher.flush(b.path, barrier: false),
      ]);
      expect(flusher.flushesSent - before, 2);
    },
  );

  test(
    'one that asks after a flush of its folder began waits for the next, which begins after it asked',
    () async {
      final dir = await makeTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final before = flusher.flushesSent;
      final first = flusher.flush(dir.path, barrier: false);
      // The first was sent at once; this one must not share it.
      final second = flusher.flush(dir.path, barrier: false);
      var firstDone = false;
      first.then((_) => firstDone = true).ignore();
      await second;
      expect(firstDone, isTrue, reason: 'the second ends after the first');
      expect(flusher.flushesSent - before, 2);
    },
  );
}
