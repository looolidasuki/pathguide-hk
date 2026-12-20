import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pathguide/navigation/navigation_controller.dart';
import 'package:pathguide/navigation/navigation_models.dart';
import 'package:pathguide/navigation/navigation_services.dart';
import 'package:pathguide/navigation/osm_navigation_service.dart';
import 'package:pathguide/navigation/osm_route_map.dart';
import 'package:pathguide/navigation/osm_tile_cache.dart';

class _FakeLocation implements LocationService {
  _FakeLocation(this.origin);
  final Coordinate origin;
  final _controller = StreamController<LocationFix>.broadcast();

  void emit(Coordinate c, {Duration at = Duration.zero}) {
    _controller.add(
      LocationFix(coordinate: c, accuracy: 5, receivedAt: at, ageSeconds: 0),
    );
  }

  @override
  Future<String?> address(Coordinate coordinate) async => '旺角亞皆老街';

  @override
  Future<LocationFix> current() async => LocationFix(
    coordinate: origin,
    accuracy: 5,
    receivedAt: Duration.zero,
    ageSeconds: 0,
  );

  @override
  Future<void> keepAwake(bool enabled) async {}

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {}

  @override
  Stream<LocationFix> get updates => _controller.stream;

  void close() => _controller.close();
}

class _MemoryDestinationStore implements DestinationStore {
  List<SavedDestination> _fav = [];
  List<SavedDestination> _rec = [];

  @override
  Future<({List<SavedDestination> favorites, List<SavedDestination> recent})>
  load() async => (favorites: _fav, recent: _rec);

  @override
  Future<void> save(
    List<SavedDestination> favorites,
    List<SavedDestination> recent,
  ) async {
    _fav = List.of(favorites);
    _rec = List.of(recent);
  }
}

final _transparentPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

class _TransparentTileProvider extends TileProvider {
  _TransparentTileProvider();

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) =>
      MemoryImage(Uint8List.fromList(_transparentPng));
}

void main() {
  const origin = Coordinate(22.3186, 114.1686);
  const destCoord = Coordinate(22.3168, 114.1705);

  final sampleNominatim = jsonEncode([
    {
      'place_id': 12345,
      'osm_type': 'way',
      'osm_id': 987654,
      'name': '朗豪坊',
      'display_name': '朗豪坊, 旺角, 油尖旺區, 九龍, 香港',
      'lat': '22.3182538',
      'lon': '114.1686084',
    },
    {
      'place_id': 67890,
      'osm_type': 'node',
      'osm_id': 111222,
      'name': '',
      'display_name': 'Mong Kok Station, Nathan Road, Hong Kong',
      'lat': '22.3193',
      'lon': '114.1693',
    },
  ]);

  final sampleOsrm = jsonEncode({
    'code': 'Ok',
    'routes': [
      {
        'distance': 320.5,
        'duration': 256.4,
        'geometry': {
          'type': 'LineString',
          'coordinates': [
            [114.1686, 22.3186],
            [114.1689, 22.3180],
            [114.1705, 22.3168],
          ],
        },
        'legs': [
          {
            'steps': [
              {
                'name': '砵蘭街 Portland Street',
                'distance': 80.2,
                'maneuver': {
                  'type': 'depart',
                  'modifier': 'right',
                  'location': [114.1686, 22.3186],
                },
                'geometry': {
                  'coordinates': [
                    [114.1686, 22.3186],
                    [114.1689, 22.3180],
                  ],
                },
              },
              {
                'name': '亞皆老街',
                'distance': 240.3,
                'maneuver': {
                  'type': 'turn',
                  'modifier': 'left',
                  'location': [114.1689, 22.3180],
                },
                'geometry': {
                  'coordinates': [
                    [114.1689, 22.3180],
                    [114.1705, 22.3168],
                  ],
                },
              },
              {
                'name': '',
                'distance': 0.0,
                'maneuver': {
                  'type': 'arrive',
                  'location': [114.1705, 22.3168],
                },
                'geometry': {
                  'coordinates': [
                    [114.1705, 22.3168],
                  ],
                },
              },
            ],
          },
        ],
      },
    ],
  });

  test('Nominatim search parses HK places, validates query, and honors cancelSearch', () async {
    final loc = _FakeLocation(origin);
    addTearDown(loc.close);
    Uri? seenUri;
    Map<String, String>? seenHeaders;
    final osm = OsmNavigationServices(
      location: loc,
      httpGet: (uri, headers) async {
        seenUri = uri;
        seenHeaders = headers;
        return (statusCode: 200, body: sampleNominatim);
      },
    );

    final places = await osm.search('朗豪坊');
    expect(places.length, 2);
    expect(places[0].provider, MapProvider.osm);
    expect(places[0].id, 'osm:way:987654');
    expect(places[0].name, '朗豪坊');
    expect(places[0].coordinate.latitude, closeTo(22.3182538, 1e-6));
    expect(places[1].name, 'Mong Kok Station');
    expect(seenUri?.queryParameters.containsKey('countrycodes'), isFalse);
    expect(seenUri?.queryParameters['bounded'], '1');
    expect(seenHeaders?['User-Agent'], contains('PathGuide-HK'));

    await expectLater(
      osm.search('   '),
      throwsA(
        isA<NavigationFailure>().having((e) => e.code, 'code', 'invalid_argument'),
      ),
    );

    // HTTP failure surfaces explicit unavailable error
    final failingOsm = OsmNavigationServices(
      location: loc,
      httpGet: (_, _) async => (statusCode: 503, body: 'unavailable'),
    );
    await expectLater(
      failingOsm.search('旺角'),
      throwsA(
        isA<NavigationFailure>().having((e) => e.code, 'code', 'unavailable'),
      ),
    );

    // cancelSearch discards in-flight response
    final gate = Completer<({int statusCode, String body})>();
    final slowOsm = OsmNavigationServices(
      location: loc,
      httpGet: (_, _) => gate.future,
    );
    final pending = slowOsm.search('尖沙咀');
    await slowOsm.cancelSearch();
    gate.complete((statusCode: 200, body: sampleNominatim));
    await expectLater(
      pending,
      throwsA(
        isA<NavigationFailure>().having((e) => e.code, 'code', 'cancelled'),
      ),
    );
  });

  test('OSRM Foot parses GeoJSON [lon, lat], Chinese maneuvers, and empty route errors', () async {
    final loc = _FakeLocation(origin);
    addTearDown(loc.close);
    final osm = OsmNavigationServices(
      location: loc,
      httpGet: (_, _) async => (statusCode: 200, body: sampleOsrm),
    );
    const dest = Place(
      provider: MapProvider.osm,
      id: 'osm:node:1',
      name: '朗豪坊',
      address: '旺角',
      coordinate: destCoord,
    );

    final route = await osm.calculate(origin, dest);
    expect(route.provider, MapProvider.osm);
    expect(route.distance, closeTo(320.5, 1e-4));
    expect(route.polyline.first.latitude, closeTo(22.3186, 1e-6));
    expect(route.polyline.first.longitude, closeTo(114.1686, 1e-6));
    expect(route.steps.length, 3);
    expect(route.steps[0].maneuver, 'depart');
    expect(route.steps[0].instructions, contains('出發，沿「砵蘭街 Portland Street」'));
    expect(route.steps[1].maneuver, 'left');
    expect(route.steps[1].instructions, contains('左轉進入「亞皆老街」'));
    expect(route.steps[2].maneuver, 'arrive');
    expect(route.notices.single, contains('OpenStreetMap'));

    expect(
      OsmNavigationServices.formatOsrmInstruction('turn', 'slight left', '彌敦道', 30),
      '向左微轉進入「彌敦道」，約 30 米',
    );
    expect(
      OsmNavigationServices.formatOsrmInstruction('turn', 'uturn', '', 10),
      '掉頭，約 10 米',
    );
    expect(
      OsmNavigationServices.formatOsrmInstruction('roundabout', 'right', '海傍道', 45),
      '經迴旋處進入「海傍道」，約 45 米',
    );

    final noRouteOsm = OsmNavigationServices(
      location: loc,
      httpGet: (_, _) async => (
        statusCode: 200,
        body: jsonEncode({'code': 'NoRoute', 'routes': []}),
      ),
    );
    await expectLater(
      noRouteOsm.calculate(origin, dest),
      throwsA(
        isA<NavigationFailure>().having((e) => e.code, 'code', 'not_found'),
      ),
    );
  });

  test('SavedDestination round-trips OSM places offline without re-fetching', () async {
    const place = Place(
      provider: MapProvider.osm,
      id: 'osm:way:987654',
      name: '朗豪坊',
      address: '旺角',
      coordinate: destCoord,
    );
    final saved = SavedDestination.fromPlace(place, '朗豪坊');
    final roundTripped = SavedDestination.fromMap(saved.toMap());
    expect(roundTripped.provider, MapProvider.osm);
    expect(roundTripped.applePlace?.coordinate.latitude, closeTo(22.3168, 1e-6));

    final loc = _FakeLocation(origin);
    addTearDown(loc.close);
    final osm = OsmNavigationServices(location: loc);
    final resolved = await osm.resolve(roundTripped);
    expect(resolved.id, place.id);
    expect(resolved.name, '朗豪坊');
  });

  test('NavigationController completes search -> preview -> start -> GPS arrival with OSM', () async {
    var now = Duration.zero;
    const selectedDest = Coordinate(22.3182538, 114.1686084);
    final loc = _FakeLocation(origin);
    addTearDown(loc.close);
    final matchingOsrm = jsonEncode({
      'code': 'Ok',
      'routes': [
        {
          'distance': 40.0,
          'duration': 32.0,
          'geometry': {
            'type': 'LineString',
            'coordinates': [
              [origin.longitude, origin.latitude],
              [selectedDest.longitude, selectedDest.latitude],
            ],
          },
          'legs': [
            {
              'steps': [
                {
                  'name': '亞皆老街',
                  'distance': 40.0,
                  'maneuver': {
                    'type': 'depart',
                    'location': [origin.longitude, origin.latitude],
                  },
                  'geometry': {
                    'coordinates': [
                      [origin.longitude, origin.latitude],
                      [selectedDest.longitude, selectedDest.latitude],
                    ],
                  },
                },
                {
                  'name': '',
                  'distance': 0.0,
                  'maneuver': {
                    'type': 'arrive',
                    'location': [selectedDest.longitude, selectedDest.latitude],
                  },
                  'geometry': {
                    'coordinates': [
                      [selectedDest.longitude, selectedDest.latitude],
                    ],
                  },
                },
              ],
            },
          ],
        },
      ],
    });
    final osm = OsmNavigationServices(
      location: loc,
      httpGet: (uri, _) async {
        if (uri.host.contains('nominatim')) {
          return (statusCode: 200, body: sampleNominatim);
        }
        return (statusCode: 200, body: matchingOsrm);
      },
    );
    final controller = NavigationController(
      searchService: osm,
      routeService: osm,
      location: osm,
      store: _MemoryDestinationStore(),
      clock: () => now,
    );
    await controller.initialize();
    await controller.search('朗豪坊');
    expect(controller.results.length, 2);

    await controller.select(controller.results.first);
    expect(controller.state, NavigationState.preview);
    expect(controller.route?.provider, MapProvider.osm);

    await controller.start();
    expect(controller.state, NavigationState.navigating);

    const midpoint = Coordinate(22.3184269, 114.1686042);
    now += const Duration(seconds: 15);
    loc.emit(midpoint, at: now);
    await Future<void>.delayed(Duration.zero);
    now += const Duration(seconds: 15);
    loc.emit(selectedDest, at: now);
    await Future<void>.delayed(Duration.zero);
    now += const Duration(seconds: 2);
    loc.emit(selectedDest, at: now);
    await Future<void>.delayed(Duration.zero);
    expect(controller.state, NavigationState.nearby);
    controller.dispose();
  });

  testWidgets('OsmRouteMap renders FlutterMap with OSM tiles, polyline, live GPS dot, and semantics', (tester) async {
    const dest = Place(
      provider: MapProvider.osm,
      id: 'osm:node:1',
      name: '朗豪坊',
      address: '旺角',
      coordinate: destCoord,
    );
    const route = WalkingRoute(
      provider: MapProvider.osm,
      id: 'osm-test',
      polyline: [origin, Coordinate(22.3180, 114.1689), destCoord],
      steps: [
        RouteStep(instructions: '出發', polyline: [origin, destCoord]),
      ],
      distance: 320,
      duration: 256,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OsmRouteMap(
            route: route,
            destination: dest,
            currentPosition: const Coordinate(22.3180, 114.1689),
            currentAccuracyMeters: 12,
            tileProvider: _TransparentTileProvider(),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(OsmRouteMap), findsOneWidget);
    expect(find.byType(FlutterMap), findsOneWidget);
    expect(find.byType(PolylineLayer), findsOneWidget);
    expect(find.byType(CircleLayer), findsOneWidget);
    expect(find.byType(MarkerLayer), findsOneWidget);
    expect(find.text('© OpenStreetMap'), findsOneWidget);
    expect(
      find.bySemanticsLabel('OpenStreetMap 步行路線預覽；文字指示及操作在地圖下方。'),
      findsOneWidget,
    );
  });

  testWidgets('OsmRouteMap renders offline fallback canvas with live GPS position', (tester) async {
    const dest = Place(
      provider: MapProvider.osm,
      id: 'osm:node:1',
      name: '朗豪坊',
      address: '旺角',
      coordinate: destCoord,
    );
    const route = WalkingRoute(
      provider: MapProvider.osm,
      id: 'osm-test-fallback',
      polyline: [origin, Coordinate(22.3180, 114.1689), destCoord],
      steps: [
        RouteStep(instructions: '出發', polyline: [origin, destCoord]),
      ],
      distance: 320,
      duration: 256,
    );

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: OsmRouteMap(
            route: route,
            destination: dest,
            currentPosition: Coordinate(22.3180, 114.1689),
            useFallbackCanvas: true,
          ),
        ),
      ),
    );
    expect(find.byType(FlutterMap), findsNothing);
    expect(find.byType(CustomPaint), findsWidgets);
    expect(find.text('© OpenStreetMap'), findsOneWidget);
  });

  test('DiskCachedOsmTileProvider caches PNGs, serves offline, falls back on stale, and rejects non-PNG', () async {
    final dir = Directory.systemTemp.createTempSync('osm_tile_cache_test_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    var fetches = 0;
    var failNetwork = false;
    final provider = DiskCachedOsmTileProvider(
      cacheDir: dir,
      ttl: const Duration(hours: 1),
      fetcher: (uri) async {
        fetches++;
        if (failNetwork) throw const SocketException('offline');
        return Uint8List.fromList(_transparentPng);
      },
    );
    const coords = TileCoordinates(1676, 898, 11);
    final uri = Uri.parse('https://tile.openstreetmap.org/11/1676/898.png');

    // First load: miss -> fetches and writes to disk
    final b1 = await provider.loadTileBytes(coords, uri);
    expect(DiskCachedOsmTileProvider.isValidPng(b1), isTrue);
    expect(fetches, 1);

    // Second load: fresh hit -> zero network calls
    final b2 = await provider.loadTileBytes(coords, uri);
    expect(b2, b1);
    expect(fetches, 1);

    // Stale cache + network failure -> falls back to stale PNG
    failNetwork = true;
    final b3 = await provider.loadTileBytes(
      coords,
      uri,
      now: DateTime.now().add(const Duration(hours: 5)),
    );
    expect(b3, b1);
    expect(fetches, 2);

    // Non-PNG payload rejected on uncached tile
    final badProvider = DiskCachedOsmTileProvider(
      cacheDir: dir,
      fetcher: (_) async => Uint8List.fromList(utf8.encode('<html>err</html>')),
    );
    await expectLater(
      badProvider.loadTileBytes(
        const TileCoordinates(1, 2, 3),
        Uri.parse('https://tile.openstreetmap.org/3/1/2.png'),
      ),
      throwsA(isA<FormatException>()),
    );
  });
}
