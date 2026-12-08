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
///
/// The exclusion itself does not say who set it, so a folder this package
/// excludes also gets an extended attribute of the package's own
/// ([AppleBackupExclusion.ownMark]). Only a folder that carries it is let back
/// into backups when it is no longer to be excluded.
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

typedef _SetXattrC =
    Int Function(
      Pointer<Utf8> path,
      Pointer<Utf8> name,
      Pointer<Void> value,
      Size size,
      Uint32 position,
      Int options,
    );
typedef _SetXattrDart =
    int Function(
      Pointer<Utf8> path,
      Pointer<Utf8> name,
      Pointer<Void> value,
      int size,
      int position,
      int options,
    );

typedef _GetXattrC =
    IntPtr Function(
      Pointer<Utf8> path,
      Pointer<Utf8> name,
      Pointer<Void> value,
      Size size,
      Uint32 position,
      Int options,
    );
typedef _GetXattrDart =
    int Function(
      Pointer<Utf8> path,
      Pointer<Utf8> name,
      Pointer<Void> value,
      int size,
      int position,
      int options,
    );

typedef _RemoveXattrC =
    Int Function(Pointer<Utf8> path, Pointer<Utf8> name, Int options);
typedef _RemoveXattrDart =
    int Function(Pointer<Utf8> path, Pointer<Utf8> name, int options);

final _SetXattrDart _setXattr = _process
    .lookupFunction<_SetXattrC, _SetXattrDart>('setxattr');

final _GetXattrDart _getXattr = _process
    .lookupFunction<_GetXattrC, _GetXattrDart>('getxattr');

final _RemoveXattrDart _removeXattr = _process
    .lookupFunction<_RemoveXattrC, _RemoveXattrDart>('removexattr');

/// The backup-exclusion override of the Apple platforms.
mixin AppleBackupExclusion on DefaultFileSystemOs {
  /// The extended attribute on a folder whose exclusion this package set.
  static const String ownMark = 'cellar.excluded_from_backup';

  /// The attribute the exclusion property is stored in.
  static const String _exclusion =
      'com.apple.metadata:com_apple_backup_excludeItem';

  /// Run [body] with the C strings of [path] and the attribute [name].
  T _withAttribute<T>(
    String path,
    String name,
    T Function(Pointer<Utf8> path, Pointer<Utf8> name) body,
  ) {
    final pathPtr = path.toNativeUtf8();
    final namePtr = name.toNativeUtf8();
    try {
      return body(pathPtr, namePtr);
    } finally {
      calloc.free(pathPtr);
      calloc.free(namePtr);
    }
  }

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
  Future<bool> excludeFromBackup(String directoryPath) async {
    // One that is excluded already is left as it is: without our mark it is
    // somebody else's, and stays theirs.
    if (await isExcludedFromBackup(directoryPath)) return true;
    if (!_setExcluded(directoryPath)) return false;
    _withAttribute(
      directoryPath,
      ownMark,
      (path, name) => _setXattr(path, name, nullptr, 0, 0, 0),
    );
    return true;
  }

  /// By removing the attribute, not by setting the property to false: that call
  /// now and then took effect a moment after it returned (about once in 400 on
  /// macOS), so a folder excluded again in that moment ended up backed up.
  ///
  /// One limit remains: undone in the same instant as it was excluded, a folder
  /// was about once in 8,000 excluded again by the system (never with 20 ms
  /// between). What undoes it asks again the next time its store opens.
  @override
  Future<bool> includeInBackup(String directoryPath) async {
    for (final attribute in const [_exclusion, ownMark]) {
      _withAttribute(
        directoryPath,
        attribute,
        (path, name) => _removeXattr(path, name, 0),
      );
    }
    return !await isExcludedFromBackup(directoryPath);
  }

  @override
  Future<void> removeOwnExclusion(String directoryPath) async {
    // Its size, 0, where the attribute is there; -1 where it is not.
    final ours = _withAttribute(
      directoryPath,
      ownMark,
      (path, name) => _getXattr(path, name, nullptr, 0, 0, 0) >= 0,
    );
    if (ours) await includeInBackup(directoryPath);
  }

  bool _setExcluded(String directoryPath) =>
      _withUrl(
        directoryPath,
        (url) =>
            _cfUrlSetProperty(
              url,
              _kIsExcludedFromBackupKey,
              _kCFBooleanTrue,
              nullptr,
            ) !=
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
