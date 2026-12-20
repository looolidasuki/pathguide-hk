import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'navigation_models.dart';
import 'navigation_services.dart';

typedef OsmHttpGet =
    Future<({int statusCode, String body})> Function(
      Uri uri,
      Map<String, String> headers,
    );

/// Free, zero-API-key outdoor place search (OpenStreetMap Nominatim) and
/// pedestrian turn-by-turn routing (FOSSGIS OSRM Foot), paired with the device's
/// native GPS [LocationService]. Uses Dart's built-in [HttpClient] so zero new
/// pub dependencies are introduced.
class OsmNavigationServices
    implements PlaceSearchService, WalkingRouteService, LocationService {
  OsmNavigationServices({
    required this._location,
    this._httpGet,
    this.timeout = const Duration(seconds: 12),
  });

  static const _headers = <String, String>{
    'User-Agent': 'PathGuide-HK/1.12.2 (accessible-walking-navigation)',
    'Accept-Language': 'zh-HK,zh-TW,en',
    'Accept': 'application/json',
  };

  final LocationService _location;
  final OsmHttpGet? _httpGet;
  final Duration timeout;

  int _searchGen = 0;
  int _routeGen = 0;

  @override
  MapProvider get provider => MapProvider.osm;

  Future<({int statusCode, String body})> _get(Uri uri) async {
    final override = _httpGet;
    if (override != null) {
      return override(uri, _headers).timeout(timeout);
    }
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await client.getUrl(uri).timeout(timeout);
      _headers.forEach(request.headers.set);
      final response = await request.close().timeout(timeout);
      final body = await response
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(timeout);
      return (statusCode: response.statusCode, body: body);
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<List<Place>> search(String text) async {
    final query = text.trim();
    if (query.isEmpty || query.length > 200) {
      throw const NavigationFailure('invalid_argument', '請輸入目的地名稱。');
    }
    final gen = ++_searchGen;
    // Do not set countrycodes=hk because OSM sometimes indexes HK places under cn.
    final uri = Uri.https('nominatim.openstreetmap.org', '/search', {
      'q': query,
      'format': 'jsonv2',
      'viewbox': '113.80,22.58,114.45,22.15',
      'bounded': '1',
      'limit': '10',
      'addressdetails': '1',
    });
    final ({int statusCode, String body}) res;
    try {
      res = await _get(uri);
    } on TimeoutException {
      if (gen != _searchGen) {
        throw const NavigationFailure('cancelled', '搜尋已取消。');
      }
      throw const NavigationFailure(
        'unavailable',
        'OpenStreetMap 搜尋逾時，請檢查網絡後重試。',
      );
    } catch (_) {
      if (gen != _searchGen) {
        throw const NavigationFailure('cancelled', '搜尋已取消。');
      }
      throw const NavigationFailure(
        'unavailable',
        '未能連線至 OpenStreetMap 搜尋服務，請檢查網絡後重試。',
      );
    }
    if (gen != _searchGen) {
      throw const NavigationFailure('cancelled', '搜尋已取消。');
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw const NavigationFailure(
        'unavailable',
        'OpenStreetMap 搜尋服務暫時未能回應，請稍後重試。',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(res.body);
    } catch (_) {
      throw const NavigationFailure('invalid_data', '搜尋結果格式無效，請重試。');
    }
    if (decoded is! List) {
      throw const NavigationFailure('invalid_data', '搜尋結果格式無效，請重試。');
    }
    final places = <Place>[];
    for (final raw in decoded) {
      if (raw is! Map) continue;
      final lat = double.tryParse('${raw['lat']}');
      final lon = double.tryParse('${raw['lon']}');
      if (lat == null || lon == null) continue;
      final coord = Coordinate(lat, lon);
      if (!coord.valid) continue;
      final displayName = (raw['display_name'] as String? ?? '').trim();
      final explicitName = (raw['name'] as String? ?? '').trim();
      final name = explicitName.isNotEmpty
          ? explicitName
          : (displayName.isNotEmpty
                ? displayName.split(',').first.trim()
                : query);
      final osmType = (raw['osm_type'] as String? ?? 'n').trim();
      final osmId = '${raw['osm_id'] ?? raw['place_id'] ?? '$lat,$lon'}';
      places.add(
        Place(
          provider: MapProvider.osm,
          id: 'osm:$osmType:$osmId',
          name: name,
          address: displayName,
          coordinate: coord,
        ),
      );
    }
    return places;
  }

  @override
  Future<Place> resolve(SavedDestination destination) async {
    if (destination.provider != MapProvider.osm ||
        destination.applePlace == null) {
      throw const NavigationFailure('unsupported', '請在此平台重新搜尋目的地。');
    }
    return destination.applePlace!;
  }

  @override
  Future<void> cancelSearch() async {
    _searchGen++;
  }

  @override
  Future<WalkingRoute> calculate(Coordinate origin, Place destination) async {
    if (!origin.valid || !destination.coordinate.valid) {
      throw const NavigationFailure('invalid_data', '起點或目的地座標無效。');
    }
    final gen = ++_routeGen;
    final path =
        '/routed-foot/route/v1/foot/'
        '${origin.longitude},${origin.latitude};'
        '${destination.coordinate.longitude},${destination.coordinate.latitude}';
    final uri = Uri.https('routing.openstreetmap.de', path, {
      'overview': 'full',
      'geometries': 'geojson',
      'steps': 'true',
    });
    final ({int statusCode, String body}) res;
    try {
      res = await _get(uri);
    } on TimeoutException {
      if (gen != _routeGen) {
        throw const NavigationFailure('cancelled', '路線查詢已取消。');
      }
      throw const NavigationFailure('unavailable', '路線查詢逾時，請檢查網絡後重試。');
    } catch (_) {
      if (gen != _routeGen) {
        throw const NavigationFailure('cancelled', '路線查詢已取消。');
      }
      throw const NavigationFailure(
        'unavailable',
        '未能取得 OpenStreetMap 步行路線，請檢查網絡後重試。',
      );
    }
    if (gen != _routeGen) {
      throw const NavigationFailure('cancelled', '路線查詢已取消。');
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw const NavigationFailure('unavailable', '步行路線服務暫時未能回應，請稍後重試。');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(res.body);
    } catch (_) {
      throw const NavigationFailure('invalid_data', '步行路線格式無效，請重試。');
    }
    if (decoded is! Map || decoded['code'] != 'Ok') {
      throw const NavigationFailure('not_found', '未找到可用的步行路線。');
    }
    final routes = decoded['routes'];
    if (routes is! List || routes.isEmpty || routes.first is! Map) {
      throw const NavigationFailure('not_found', '未找到可用的步行路線。');
    }
    final routeMap = routes.first as Map;
    final polyline = _parseGeoJsonLine(
      (routeMap['geometry'] as Map?)?['coordinates'],
    );
    final distance = (routeMap['distance'] as num?)?.toDouble() ?? 0;
    final duration = (routeMap['duration'] as num?)?.toDouble() ?? 0;
    final legs = routeMap['legs'];
    final rawSteps = (legs is List && legs.isNotEmpty && legs.first is Map)
        ? (legs.first as Map)['steps']
        : null;
    final steps = <RouteStep>[];
    if (rawSteps is List) {
      for (final item in rawSteps) {
        if (item is! Map) continue;
        final maneuverMap = item['maneuver'] as Map?;
        final type = (maneuverMap?['type'] as String? ?? '').trim();
        final modifier = (maneuverMap?['modifier'] as String? ?? '').trim();
        final streetName = (item['name'] as String? ?? '').trim();
        final stepDist = (item['distance'] as num?)?.toDouble() ?? 0;
        var stepPoly = _parseGeoJsonLine(
          (item['geometry'] as Map?)?['coordinates'],
        );
        if (stepPoly.isEmpty) {
          final loc = maneuverMap?['location'];
          if (loc is List && loc.length >= 2) {
            final lon = (loc[0] as num?)?.toDouble();
            final lat = (loc[1] as num?)?.toDouble();
            if (lat != null && lon != null) {
              final c = Coordinate(lat, lon);
              if (c.valid) stepPoly = [c];
            }
          }
        }
        if (stepPoly.isEmpty) continue;
        steps.add(
          RouteStep(
            instructions: formatOsrmInstruction(
              type,
              modifier,
              streetName,
              stepDist,
            ),
            maneuver: normalizeOsrmManeuver(type, modifier),
            polyline: stepPoly,
          ),
        );
      }
    }
    if (polyline.length < 2 || steps.isEmpty || distance <= 0) {
      throw const NavigationFailure('not_found', '未找到可用的步行路線。');
    }
    return WalkingRoute(
      provider: MapProvider.osm,
      id: 'osm-${DateTime.now().millisecondsSinceEpoch}-$gen',
      polyline: polyline,
      steps: steps,
      distance: distance,
      duration: duration,
      notices: const [
        '路線資料來自 OpenStreetMap（OSRM 步行引擎），未必標示樓梯、天橋或無障礙入口，請配合白杖及現場觀察。',
      ],
    );
  }

  @override
  Future<void> cancelRoute() async {
    _routeGen++;
  }

  static List<Coordinate> _parseGeoJsonLine(Object? raw) {
    if (raw is! List) return const [];
    final out = <Coordinate>[];
    for (final pt in raw) {
      if (pt is! List || pt.length < 2) continue;
      final lon = (pt[0] as num?)?.toDouble();
      final lat = (pt[1] as num?)?.toDouble();
      if (lat == null || lon == null) continue;
      final c = Coordinate(lat, lon);
      if (c.valid) out.add(c);
    }
    return out;
  }

  static String normalizeOsrmManeuver(String type, String modifier) {
    if (type == 'depart') return 'depart';
    if (type == 'arrive') return 'arrive';
    if (type == 'roundabout' || type == 'rotary') return 'roundabout';
    switch (modifier) {
      case 'left':
        return 'left';
      case 'right':
        return 'right';
      case 'slight left':
        return 'slight_left';
      case 'slight right':
        return 'slight_right';
      case 'sharp left':
        return 'sharp_left';
      case 'sharp right':
        return 'sharp_right';
      case 'uturn':
        return 'uturn';
      case 'straight':
        return 'straight';
      default:
        return type == 'continue' || type == 'new name'
            ? 'straight'
            : 'unknown';
    }
  }

  static String formatOsrmInstruction(
    String type,
    String modifier,
    String streetName,
    double distanceMeters,
  ) {
    final dist = distanceMeters.round();
    final hasStreet = streetName.isNotEmpty;
    final distSuffix = dist > 0 ? '，約 $dist 米' : '';
    if (type == 'arrive') {
      return hasStreet ? '到達「$streetName」附近目的地' : '到達目的地';
    }
    if (type == 'depart') {
      return hasStreet ? '出發，沿「$streetName」行$distSuffix' : '出發前進$distSuffix';
    }
    if (type == 'roundabout' || type == 'rotary') {
      return hasStreet ? '經迴旋處進入「$streetName」$distSuffix' : '經迴旋處前進$distSuffix';
    }
    final action = switch (modifier) {
      'left' => '左轉',
      'right' => '右轉',
      'slight left' => '向左微轉',
      'slight right' => '向右微轉',
      'sharp left' => '向左急轉',
      'sharp right' => '向右急轉',
      'uturn' => '掉頭',
      _ => '直行',
    };
    if (hasStreet) {
      final verb = modifier == 'straight' || modifier.isEmpty ? '沿' : '進入';
      return '$action$verb「$streetName」$distSuffix';
    }
    return '$action$distSuffix';
  }

  // Native GPS delegation.
  @override
  Future<LocationFix> current() => _location.current();
  @override
  Stream<LocationFix> get updates => _location.updates;
  @override
  Future<void> start() => _location.start();
  @override
  Future<void> stop() => _location.stop();
  @override
  Future<String?> address(Coordinate coordinate) =>
      _location.address(coordinate);
  @override
  Future<void> keepAwake(bool enabled) => _location.keepAwake(enabled);
}
