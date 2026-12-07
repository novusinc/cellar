import 'package:cellar/src/data/fs_shim_platform.dart';
import 'package:fs_shim/fs.dart' show FileSystem;

/// Neither files nor a browser: there is nothing to store in.
bool get fsShimSupported => false;

/// Throws [UnsupportedError].
FsShimHost fsShimHost() => throw UnsupportedError(
  'FsShimDataStore needs dart:io or a browser (dart:js_interop)',
);

/// There is no browser file system here.
FsShimPlatform fsShimBrowserPlatform(FileSystem fileSystem) =>
    throw UnsupportedError('FsShimDataStore.inBrowser needs a browser');
