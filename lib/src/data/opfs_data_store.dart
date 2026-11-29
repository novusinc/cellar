// Conditional re-export: the import point for OpfsDataStore. Resolves to the browser
// implementation (dart:js_interop, the origin-private file system) on web and to a
// throwing stub everywhere else.

export 'opfs_data_store_stub.dart'
    if (dart.library.js_interop) 'opfs_data_store_web.dart';
