/// Folder flushes, done off the calling isolate and shared by the writes that ask for
/// the same folder at the same moment.
///
/// A folder flush ([syncFolder]) is a blocking call to the system: about 0.02 ms for an
/// `fsync` and 0.5 ms for Apple's barrier, a few of them each write, which on the UI
/// isolate is time a frame does not get. And when many writes land in one folder at
/// once (a screen of thumbnails, all staged in one folder, all in one partition's
/// folder), one flush after the last of them does for all: a flush makes durable every
/// entry the folder has when it runs.
///
/// So the flushes run on a helper isolate, one at a time, and a write that asks for a
/// folder already waiting to be flushed shares that flush. One that asks while a flush
/// of the folder is under way waits for the next one, which starts after it asked: a
/// flush that began before the write's rename would not cover it.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:cellar/src/backends/file_system/os/folder_sync.dart';
import 'package:meta/meta.dart';

/// Flushes folders on a helper isolate ([flush]). One a process: [shared].
class FolderFlusher {
  FolderFlusher._();

  /// The flusher of this process, its helper isolate started at the first flush.
  static final FolderFlusher shared = FolderFlusher._();

  /// The flushes asked for and not sent yet, by folder: each starts when the one under
  /// way for its folder ends, and is shared by every write that asks meanwhile.
  final Map<String, _Flush> _waiting = {};

  /// The flushes sent to the helper, by folder.
  final Map<String, _Flush> _sent = {};

  /// The flushes sent, by the id the helper answers with.
  final Map<int, _Flush> _byId = {};
  int _nextId = 0;

  /// How many flushes have been sent to the helper since this process began: what the
  /// sharing saves shows here.
  @visibleForTesting
  int get flushesSent => _nextId;

  RawReceivePort? _answers;
  Future<SendPort>? _helper;

  /// Flushes the folder at [path] (with Apple's barrier when [barrier]), so that its
  /// entries survive a power cut. Completes once a flush that began after this call
  /// has ended; throws a [FileSystemException] when the folder cannot be flushed.
  Future<void> flush(String path, {required bool barrier}) {
    final waiting = _waiting[path];
    if (waiting != null) {
      // Not begun yet, so it begins after this asked: shared. (A process asks with
      // one kind only; were both to ask, the barrier would cover both.)
      waiting.barrier = waiting.barrier || barrier;
      return waiting.done.future;
    }
    final next = _Flush(path, barrier: barrier);
    if (_sent.containsKey(path)) {
      // One is under way, and may have begun before this asked: this needs the next.
      _waiting[path] = next;
    } else {
      unawaited(_send(next));
    }
    return next.done.future;
  }

  Future<void> _send(_Flush flush) async {
    _sent[flush.path] = flush;
    final id = _nextId++;
    _byId[id] = flush;
    _keepAlive();
    try {
      final helper = await _start();
      helper.send([id, flush.path, flush.barrier]);
    } on Object {
      // No helper isolate here: the flush is done on this one, as it was before.
      _answer([id, _syncHere(flush.path, flush.barrier)]);
    }
  }

  /// Starts the helper the first time, and gives the port its flushes go to.
  Future<SendPort> _start() => _helper ??= () async {
    final answers = RawReceivePort();
    _answers = answers;
    final ready = Completer<SendPort>();
    answers.handler = (Object? message) {
      if (message is SendPort) {
        ready.complete(message);
      } else {
        _answer(message! as List<Object?>);
      }
    };
    await Isolate.spawn(
      _helperMain,
      answers.sendPort,
      debugName: 'cellar folder flusher',
    );
    return ready.future;
  }();

  void _answer(List<Object?> message) {
    final flush = _byId.remove(message[0]! as int)!;
    final error = message[1] as String?;
    _sent.remove(flush.path);
    if (error == null) {
      flush.done.complete();
    } else {
      flush.done.completeError(FileSystemException(error, flush.path));
    }
    final next = _waiting.remove(flush.path);
    if (next != null) unawaited(_send(next));
    _keepAlive();
  }

  /// The port keeps this isolate alive while a flush is out, and not otherwise: a
  /// program that is done does not wait for a helper with nothing to do, and one that
  /// waits for a flush is not ended before its answer comes.
  void _keepAlive() => _answers?.keepIsolateAlive = _byId.isNotEmpty;
}

/// A flush of one folder, and the writes waiting for it.
class _Flush {
  _Flush(this.path, {required this.barrier});

  final String path;
  bool barrier;
  final Completer<void> done = Completer<void>();
}

/// Flushes [path] here, returning the error's message, or null.
String? _syncHere(String path, bool barrier) {
  try {
    syncFolder(path, barrier: barrier);
    return null;
  } on FileSystemException catch (e) {
    return e.message;
  }
}

/// The helper isolate: flushes each folder it is sent, one at a time, and answers.
void _helperMain(SendPort answers) {
  final requests = RawReceivePort();
  requests.handler = (Object? message) {
    final [id as int, path as String, barrier as bool] =
        message! as List<Object?>;
    answers.send([id, _syncHere(path, barrier)]);
  };
  answers.send(requests.sendPort);
}
