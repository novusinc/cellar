import 'package:cellar/src/data/file_data_store_native.dart';

import 'native_data_store_battery.dart';

void main() => runNativeDataStoreBattery(
  'FileDataStore',
  (root, {os, osBackup = true}) =>
      FileDataStore(root, os: os, osBackup: osBackup),
);
