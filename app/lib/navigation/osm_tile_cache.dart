import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:path_provider/path_provider.dart';

typedef OsmTileFetcher = Future<Uint8List> Function(Uri uri);

/// Pure-Dart disk-cached [TileProvider] for OpenStreetMap raster tiles.
///
/// Reduces repeated requests to public OSM tile servers and allows previously
/// browsed Hong Kong streets to render offline. Stores only public map PNGs in
/// the temporary cache directory (`osm_tiles_v1`) with TTL and size pruning.
class DiskCachedOsmTileProvider extends TileProvider {
  DiskCachedOsmTileProvider({
    this.cacheDir,
    this.fetcher,
    this.ttl = const Duration(days: 7),
    this.maxBytes = 30 * 1024 * 1024,
  }) : super(
         headers: const {
           'User-Agent': 'PathGuide-HK/1.12.2 (hk.pathguide.pathguide)',
         },
       );

  final Directory? cacheDir;
  final OsmTileFetcher? fetcher;
  final Duration ttl;
  final int maxBytes;

  Future<Directory> _resolveDir() async {
    final override = cacheDir;
    final dir =
        override ??
        Directory(
          '${(await getTemporaryDirectory()).path}'
          '${Platform.pathSeparator}osm_tiles_v1',
        );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static bool isValidPng(Uint8List bytes) =>
      bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A;

  /// Fetches the tile bytes with disk cache, TTL, PNG validation, and stale
  /// cache fallback on network failure.
  @visibleForTesting
  Future<Uint8List> loadTileBytes(
    TileCoordinates coordinates,
    Uri uri, {
    DateTime? now,
  }) async {
    final dir = await _resolveDir();
    final key = '${coordinates.z}_${coordinates.x}_${coordinates.y}.png';
    final file = File('${dir.path}${Platform.pathSeparator}$key');
    final clockNow = now ?? DateTime.now();

    Uint8List? staleBytes;
    if (await file.exists()) {
      try {
        final stat = await file.stat();
        final cached = await file.readAsBytes();
        if (isValidPng(cached)) {
          final age = clockNow.difference(stat.modified);
          if (age <= ttl) {
            return cached;
          }
          staleBytes = cached;
        }
      } catch (_) {
        // Treat unreadable cache entries as a miss.
      }
    }

    try {
      final bytes = await _fetchBytes(uri);
      if (!isValidPng(bytes)) {
        throw const FormatException('Invalid PNG tile response');
      }
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      if (await file.exists()) {
        await file.delete();
      }
      await tmp.rename(file.path);
      unawaited(_pruneIfNeeded(dir));
      return bytes;
    } catch (_) {
      if (staleBytes != null) {
        return staleBytes;
      }
      rethrow;
    }
  }

  Future<Uint8List> _fetchBytes(Uri uri) async {
    final override = fetcher;
    if (override != null) {
      return override(uri);
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 10));
      headers.forEach(request.headers.set);
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException(
          'OSM tile HTTP ${response.statusCode}',
          uri: uri,
        );
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 10))) {
        builder.add(chunk);
      }
      return builder.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _pruneIfNeeded(Directory dir) async {
    try {
      var total = 0;
      final entries = <({File file, int size, DateTime modified})>[];
      await for (final entity in dir.list()) {
        if (entity is! File || !entity.path.endsWith('.png')) continue;
        final stat = await entity.stat();
        total += stat.size;
        entries.add((file: entity, size: stat.size, modified: stat.modified));
      }
      if (total <= maxBytes) return;
      entries.sort((a, b) => a.modified.compareTo(b.modified));
      for (final item in entries) {
        if (total <= maxBytes) break;
        try {
          await item.file.delete();
          total -= item.size;
        } catch (_) {}
      }
    } catch (_) {
      // Cache pruning is strictly best-effort.
    }
  }

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    final url = getTileUrl(coordinates, options);
    return _DiskCachedTileImage(
      provider: this,
      coordinates: coordinates,
      uri: Uri.parse(url),
    );
  }
}

@immutable
class _DiskCachedTileImage extends ImageProvider<_DiskCachedTileImage> {
  const _DiskCachedTileImage({
    required this.provider,
    required this.coordinates,
    required this.uri,
  });

  final DiskCachedOsmTileProvider provider;
  final TileCoordinates coordinates;
  final Uri uri;

  @override
  Future<_DiskCachedTileImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_DiskCachedTileImage>(this);

  @override
  ImageStreamCompleter loadImage(
    _DiskCachedTileImage key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: 1.0,
      debugLabel: uri.toString(),
    );
  }

  Future<ui.Codec> _loadAsync(
    _DiskCachedTileImage key,
    ImageDecoderCallback decode,
  ) async {
    final bytes = await key.provider.loadTileBytes(key.coordinates, key.uri);
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    return decode(buffer);
  }

  @override
  bool operator ==(Object other) =>
      other is _DiskCachedTileImage &&
      other.uri == uri &&
      other.coordinates == coordinates &&
      other.provider == provider;

  @override
  int get hashCode => Object.hash(provider, coordinates, uri);
}
