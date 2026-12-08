import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/data/fs_shim_host_native.dart';
import 'package:fs_shim/fs_io.dart' show fileSystemIo;

import 'native_data_store_battery.dart';

void main() => runNativeDataStoreBattery(
  'FsShimDataStore',
  (root, {os, osBackup = true}) => FsShimDataStore.over(
    fileSystemIo,
    root,
    platform: FsShimNativePlatform(os: os),
    osBackup: osBackup,
  ),
);
