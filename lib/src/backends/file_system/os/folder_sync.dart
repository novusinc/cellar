/// Flushing a folder: the one durability call `dart:io` does not offer.
///
/// A file's flush (`RandomAccessFile.flush`, an `fsync`) makes its bytes durable, not its
/// name: a file created in a folder, or renamed into or out of it, is an entry of the
/// folder, and survives a power cut only once the folder itself is flushed. `dart:io`
/// cannot do that: `File.open` refuses a folder before it reaches the system (`EISDIR`,
/// `runtime/bin/file_macos.cc` and `file_linux.cc` in the Dart SDK). So the folder is
/// opened read only with the C library, through `dart:ffi`, and synced.
///
/// POSIX only: Linux, Android, macOS and iOS. Windows has no such call and needs none
/// for a rename (see `WindowsFileSystemOs`). The functions are looked up on first use
/// (a top-level variable is initialized when first read), so importing this file on any
/// OS is harmless.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _OpenC = Int32 Function(Pointer<Utf8> path, Int32 flags);
typedef _OpenDart = int Function(Pointer<Utf8> path, int flags);
typedef _FdC = Int32 Function(Int32 fd);
typedef _FdDart = int Function(int fd);
// fcntl is variadic; F_BARRIERFSYNC takes no third argument, so only the two named
// ones are passed, in registers, as for any call.
typedef _FcntlC = Int32 Function(Int32 fd, Int32 command);
typedef _FcntlDart = int Function(int fd, int command);

/// `O_RDONLY`: the same value on every POSIX system this runs on.
const int _readOnly = 0;

/// Darwin's `F_BARRIERFSYNC` (`sys/fcntl.h`): "fsync + issue barrier to drive".
const int _barrierFsync = 85;

DynamicLibrary _openLibc() {
  if (Platform.isAndroid) return DynamicLibrary.open('libc.so');
  if (Platform.isLinux) {
    try {
      return DynamicLibrary.open('libc.so.6');
    } on ArgumentError {
      return DynamicLibrary.process();
    }
  }
  return DynamicLibrary.process();
}

final DynamicLibrary _libc = _openLibc();
final _OpenDart _open = _libc.lookupFunction<_OpenC, _OpenDart>('open');
final _FdDart _fsync = _libc.lookupFunction<_FdC, _FdDart>('fsync');
final _FdDart _close = _libc.lookupFunction<_FdC, _FdDart>('close');
final _FcntlDart _fcntl = _libc.lookupFunction<_FcntlC, _FcntlDart>('fcntl');

/// Flushes the folder at [path], so that its entries (files created in it, renamed into
/// or out of it) survive a power cut.
///
/// With [barrier] (Apple platforms) it asks for `F_BARRIERFSYNC`: on those platforms an
/// `fsync` does not stop the drive from writing later data before earlier data (Apple's
/// `fsync(2)`: the drive "may also re-order the data so that later writes may be
/// present, while earlier writes are not"), and the barrier does. A file system that
/// does not support the barrier gets an `fsync`.
///
/// Throws a [FileSystemException] when the folder cannot be opened or flushed. It is a
/// blocking call: measured on macOS, about 0.02 ms for an `fsync` of a folder and 0.5 ms
/// for a barrier.
void syncFolder(String path, {required bool barrier}) {
  final name = path.toNativeUtf8();
  try {
    final fd = _open(name, _readOnly);
    if (fd < 0) {
      throw FileSystemException('Cannot open the folder to flush it', path);
    }
    try {
      // Each call a statement of its own (see the barrier's fallback).
      var flushed = false;
      if (barrier) flushed = _fcntl(fd, _barrierFsync) == 0;
      if (!flushed) flushed = _fsync(fd) == 0;
      if (!flushed) throw FileSystemException('Cannot flush the folder', path);
    } finally {
      _close(fd);
    }
  } finally {
    malloc.free(name);
  }
}
