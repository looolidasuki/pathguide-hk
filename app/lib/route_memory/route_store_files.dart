import 'dart:io';

import 'package:crypto/crypto.dart';

import 'route_file_policy.dart';

String routeSha256(List<int> bytes) => sha256.convert(bytes).toString();

class RouteStoreFiles {
  const RouteStoreFiles(this._policy);
  final RouteFilePolicy? _policy;

  Future<void> write(
    File file,
    List<int> bytes, {
    bool routeVersion = false,
  }) async {
    if (_policy != null) {
      await _policy.write(file, bytes, routeVersion: routeVersion);
    } else {
      await file.writeAsBytes(bytes, flush: true);
    }
  }

  Future<void> rename(File source, String destination) async {
    if (_policy != null) {
      await _policy.rename(source, destination);
    } else {
      await source.rename(destination);
    }
  }

  Future<Directory> createDirectory(Directory dir) async {
    if (_policy != null) {
      await _policy.createDirectory(dir);
      return dir;
    }
    return dir.create();
  }

  Future<List<int>> read(
    File file, {
    int limit = 2 * 1024 * 1024,
    String? expectedSha,
  }) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() > limit) {
      throw const FormatException();
    }
    // Verify and decrypt the same bytes, without reopening the file.
    final bytes = await file.readAsBytes();
    if (bytes.length > limit ||
        (expectedSha != null && routeSha256(bytes) != expectedSha)) {
      throw const FormatException();
    }
    return bytes;
  }
}
