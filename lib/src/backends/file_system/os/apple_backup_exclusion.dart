/// Backup exclusion on Apple platforms, one call for both: everything under an
/// iOS app's sandbox is uploaded to iCloud backup, and Time Machine backs up a
/// Mac, unless the item carries the exclusion resource property. The supported
/// mechanism is `NSURLIsExcludedFromBackupKey`, set here through its C face —
/// `CFURLSetResourcePropertyForKey` with `kCFURLIsExcludedFromBackupKey` — via
/// dart:ffi (the iOS sandbox forbids spawning an `xattr` CLI, and the raw
/// `com.apple.MobileBackup` xattr was deprecated in iOS 5.1 with an explicit
/// removal warning; do not regress to it).
///
/// On macOS it writes the same attribute, byte for byte, as `tmutil addexclusion`
/// (`com.apple.metadata:com_apple_backup_excludeItem`), and `tmutil isexcluded`
/// reports the folder and what is in it as excluded. It takes about 0.1 ms and
/// spawns nothing; `tmutil` was measured at 11 seconds a call, which the first
/// write into an excluded folder waited for.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';

typedef _CFURLCreateC =
    Pointer<Void> Function(
      Pointer<Void> allocator,
      Pointer<Utf8> buffer,
      Long bufLen,
      Uint8 isDirectory,
    );
typedef _CFURLCreateDart =
    Pointer<Void> Function(
      Pointer<Void> allocator,
      Pointer<Utf8> buffer,
      int bufLen,
      int isDirectory,
    );

typedef _CFURLSetPropC =
    Uint8 Function(
      Pointer<Void> url,
      Pointer<Void> key,
      Pointer<Void> value,
      Pointer<Void> errorOut,
    );
typedef _CFURLSetPropDart =
    int Function(
      Pointer<Void> url,
      Pointer<Void> key,
      Pointer<Void> value,
      Pointer<Void> errorOut,
    );

typedef _CFURLCopyPropC =
    Uint8 Function(
      Pointer<Void> url,
      Pointer<Void> key,
      Pointer<Pointer<Void>> valueOut,
      Pointer<Void> errorOut,
    );
typedef _CFURLCopyPropDart =
    int Function(
      Pointer<Void> url,
      Pointer<Void> key,
      Pointer<Pointer<Void>> valueOut,
      Pointer<Void> errorOut,
    );

typedef _CFBooleanGetC = Uint8 Function(Pointer<Void> boolean);
typedef _CFBooleanGetDart = int Function(Pointer<Void> boolean);

typedef _CFReleaseC = Void Function(Pointer<Void> cf);
typedef _CFReleaseDart = void Function(Pointer<Void> cf);

/// Lazy lookups in the process image (CoreFoundation is always loaded
/// on Apple platforms) — top-level finals initialize on first read, so
/// merely importing this file on an OS without the symbols can never
/// fail; the lookups only run when an Apple class is actually selected.
final DynamicLibrary _process = DynamicLibrary.process();

final _CFURLCreateDart _cfUrlCreate = _process
    .lookupFunction<_CFURLCreateC, _CFURLCreateDart>(
      'CFURLCreateFromFileSystemRepresentation',
    );

final _CFURLSetPropDart _cfUrlSetProperty = _process
    .lookupFunction<_CFURLSetPropC, _CFURLSetPropDart>(
      'CFURLSetResourcePropertyForKey',
    );

final _CFURLCopyPropDart _cfUrlCopyProperty = _process
    .lookupFunction<_CFURLCopyPropC, _CFURLCopyPropDart>(
      'CFURLCopyResourcePropertyForKey',
    );

final _CFBooleanGetDart _cfBooleanGetValue = _process
    .lookupFunction<_CFBooleanGetC, _CFBooleanGetDart>('CFBooleanGetValue');

final _CFReleaseDart _cfRelease = _process
    .lookupFunction<_CFReleaseC, _CFReleaseDart>('CFRelease');

/// Exported CFStringRef constants — the symbols are variables holding
/// a pointer, so the lookup dereferences one level.
final Pointer<Void> _kIsExcludedFromBackupKey = _process
    .lookup<Pointer<Void>>('kCFURLIsExcludedFromBackupKey')
    .value;

final Pointer<Void> _kCFBooleanTrue = _process
    .lookup<Pointer<Void>>('kCFBooleanTrue')
    .value;

final Pointer<Void> _kCFBooleanFalse = _process
    .lookup<Pointer<Void>>('kCFBooleanFalse')
    .value;

/// The backup-exclusion override of the Apple platforms.
mixin AppleBackupExclusion on DefaultFileSystemOs {
  /// Run [body] with a CFURL for [directoryPath], releasing it after.
  /// Returns null (callers degrade to the safe backed-up state) when
  /// the URL can't be created.
  T? _withUrl<T>(String directoryPath, T Function(Pointer<Void> url) body) {
    final pathPtr = directoryPath.toNativeUtf8();
    try {
      final url = _cfUrlCreate(nullptr, pathPtr, pathPtr.length, 1);
      if (url == nullptr) return null;
      try {
        return body(url);
      } finally {
        _cfRelease(url);
      }
    } finally {
      calloc.free(pathPtr);
    }
  }

  @override
  Future<bool> excludeFromBackup(String directoryPath) async =>
      _setExcluded(directoryPath, _kCFBooleanTrue);

  @override
  Future<bool> includeInBackup(String directoryPath) async =>
      _setExcluded(directoryPath, _kCFBooleanFalse);

  bool _setExcluded(String directoryPath, Pointer<Void> value) =>
      _withUrl(
        directoryPath,
        (url) =>
            _cfUrlSetProperty(url, _kIsExcludedFromBackupKey, value, nullptr) !=
            0,
      ) ??
      false;

  /// Read the exclusion state back through the system's own resource
  /// layer — the observation half of the mechanism.
  Future<bool> isExcludedFromBackup(String directoryPath) async =>
      _withUrl(directoryPath, (url) {
        final valueOut = calloc<Pointer<Void>>();
        try {
          final ok = _cfUrlCopyProperty(
            url,
            _kIsExcludedFromBackupKey,
            valueOut,
            nullptr,
          );
          final value = valueOut.value;
          if (ok == 0 || value == nullptr) return false;
          final excluded = _cfBooleanGetValue(value) != 0;
          _cfRelease(value);
          return excluded;
        } finally {
          calloc.free(valueOut);
        }
      }) ??
      false;
}
