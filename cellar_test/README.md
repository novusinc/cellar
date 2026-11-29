# cellar_test

The `StorageBackend` contract as an executable specification: one function,
`runStorageBackendConformance`, that every backend must pass identically (the
shipped ones and any custom one).

Not published. cellar uses it as a dev dependency by `path`; a backend in another
repository uses it by `git` with a `path:`:

```yaml
dev_dependencies:
  cellar_test:
    git:
      url: https://github.com/novusinc/cellar
      ref: <a commit of the novus branch>
      path: cellar_test
```

```dart
import 'package:cellar_test/cellar_test.dart';

void main() {
  runStorageBackendConformance('MyBackend', create: () => MyBackend());
}
```

It lives in cellar's repository, not in `package:cellar`, because it imports
`package:test`, which would make `test` a dependency of every app that uses cellar.
