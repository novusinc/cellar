/// The `StorageBackend` contract as an executable specification, for a backend that
/// lives outside cellar: add this package as a dev dependency and call
/// `runStorageBackendConformance` once from a test file.
///
/// It is a package of its own, and not part of `package:cellar`, because the battery
/// imports `package:test`, which would make `test` a dependency of every app that uses
/// cellar. It is not published.
library;

export 'src/storage_backend_conformance.dart' show runStorageBackendConformance;
