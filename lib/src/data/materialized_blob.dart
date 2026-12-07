// What the data stores over the origin-private file system share (a browser only).

import 'package:cellar/src/core/materialized_file.dart';
import 'package:web/web.dart' as web;

/// A handle to the stored [file] of [key]: the `Blob` itself and an object URL of it,
/// revoked on release. Neither reads the bytes.
MaterializedFile materializedBlob(web.Blob file, String key) {
  final url = web.URL.createObjectURL(file);
  var released = false;
  return MaterializedFile(
    localPath: url,
    key: key,
    release: () async {
      if (released) return;
      released = true;
      web.URL.revokeObjectURL(url);
    },
    blob: file,
  );
}
