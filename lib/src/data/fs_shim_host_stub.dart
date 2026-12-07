import 'package:cellar/src/data/fs_shim_platform.dart';

/// Neither files nor a browser: there is nothing to store in.
bool get fsShimSupported => false;

/// Throws [UnsupportedError].
FsShimHost fsShimHost() => throw UnsupportedError(
  'FsShimDataStore needs dart:io or a browser (dart:js_interop)',
);
