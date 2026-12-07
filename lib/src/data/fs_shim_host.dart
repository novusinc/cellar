// Conditional re-export: the file system `FsShimDataStore` uses on this platform, `dart:io`'s
// on phones and desktops and the origin-private file system in a browser.

export 'fs_shim_host_stub.dart'
    if (dart.library.io) 'fs_shim_host_native.dart'
    if (dart.library.js_interop) 'fs_shim_host_web.dart';
