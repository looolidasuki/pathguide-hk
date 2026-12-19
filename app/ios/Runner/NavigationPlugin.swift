import Flutter
import UIKit
import MapKit
import CoreLocation
import CoreMotion

struct OutdoorHeadingWindow {
  private var first: (time: Double, degrees: Double)?
  private var last: Double?

  mutating func add(matrix m: CMRotationMatrix, gravity g: CMAcceleration,
                    calibrated: Bool, still: Bool, time: Double, now: Double) -> Double? {
    // True-north reference axes are north, west, up. Check the vertical
    // column against gravity before projecting the rear camera (device -Z).
    guard calibrated, still, (0...0.3).contains(now - time),
          g.y < -0.8, abs(g.z) < 0.45,
          abs(g.x + m.m13) < 0.05, abs(g.y + m.m23) < 0.05, abs(g.z + m.m33) < 0.05,
          hypot(m.m31, m.m32) > 0.85 else {
      first = nil
      return nil
    }
    let degrees = (atan2(m.m32, -m.m31) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    guard degrees.isFinite else { first = nil; return nil }
    defer { last = time }
    guard let origin = first, let previous = last, time > previous, time - previous <= 0.25,
          abs((degrees - origin.degrees + 540).truncatingRemainder(dividingBy: 360) - 180) <= 8 else {
      first = (time, degrees)
      return nil
    }
    return time - origin.time >= 0.6 ? degrees : nil
  }
}

final class NavigationPlugin: NSObject, FlutterPlugin, FlutterStreamHandler, CLLocationManagerDelegate {
  private let channel: FlutterMethodChannel
  private let events: FlutterEventChannel
  private let manager: CLLocationManager
  private let locationServicesEnabled: () -> Bool
  private let geocoder = CLGeocoder()
  private var sink: FlutterEventSink?
  private var search: MKLocalSearch?
  private var searchReply: FlutterResult?
  private var directions: MKDirections?
  private var routeReply: FlutterResult?
  private var fixReply: FlutterResult?
  private var fixTimeout: DispatchWorkItem?
  private var tracking = false
  private var awaitingTrackAuthorization = false
  private var recordedTracking = false
  private var headingMotion: CMMotionManager?
  private var headingReply: FlutterResult?

  private func finishHeading(_ value: Any? = nil) {
    headingMotion?.stopDeviceMotionUpdates()
    headingMotion = nil
    let reply = headingReply
    headingReply = nil
    reply?(value)
  }

  private func checkStartHeading(_ result: @escaping FlutterResult) {
    guard tracking, recordedTracking, !awaitingTrackAuthorization, authorized,
          manager.accuracyAuthorization == .fullAccuracy, headingReply == nil,
          CMMotionManager.availableAttitudeReferenceFrames().contains(.xTrueNorthZVertical)
    else { result(nil); return }
    let motion = CMMotionManager()
    guard motion.isDeviceMotionAvailable else { result(nil); return }
    headingMotion = motion
    headingReply = result
    motion.deviceMotionUpdateInterval = 0.1
    var window = OutdoorHeadingWindow()
    let start = ProcessInfo.processInfo.systemUptime
    motion.startDeviceMotionUpdates(using: .xTrueNorthZVertical, to: .main) { [weak self, weak motion] data, error in
      guard let self, let motion, self.headingMotion === motion else { return }
      guard let data, error == nil, motion.attitudeReferenceFrame == .xTrueNorthZVertical else {
        self.finishHeading(); return
      }
      let r = data.rotationRate, a = data.userAcceleration
      let still = r.x*r.x + r.y*r.y + r.z*r.z < 0.04 && a.x*a.x + a.y*a.y + a.z*a.z < 0.01
      var calibrated = data.magneticField.accuracy == .high && data.heading >= 0
      #if compiler(>=6.4)
      if #available(iOS 27.0, *) { calibrated = calibrated && (0...20).contains(data.headingAccuracy) }
      #endif
      let now = ProcessInfo.processInfo.systemUptime
      if data.timestamp >= start, let degrees = window.add(matrix: data.attitude.rotationMatrix,
          gravity: data.gravity, calibrated: calibrated, still: still, time: data.timestamp, now: now) {
        let sampled = Date().timeIntervalSince1970 - (now - data.timestamp)
        self.finishHeading(["degrees": degrees, "sampledAtMillis": Int64(sampled * 1000)])
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak motion] in
      guard let self, let motion, self.headingMotion === motion else { return }
      self.finishHeading()
    }
  }
  private var idleBefore: Bool?
  private weak var map: MKMapView? { didSet { positionPin = nil; if let lastLocation { updateMap(lastLocation) } } }
  private var positionPin: MKPointAnnotation?
  private var lastLocation: CLLocation?

  init(messenger: FlutterBinaryMessenger,
       locationManager: CLLocationManager = CLLocationManager(),
       locationServicesEnabled: @escaping () -> Bool = { CLLocationManager.locationServicesEnabled() }) {
    manager = locationManager
    self.locationServicesEnabled = locationServicesEnabled
    channel = FlutterMethodChannel(name: "hk.pathguide/navigation", binaryMessenger: messenger)
    events = FlutterEventChannel(name: "hk.pathguide/navigation/location", binaryMessenger: messenger)
    super.init()
    manager.delegate = self
    manager.desiredAccuracy = kCLLocationAccuracyBest
    manager.distanceFilter = 2
    manager.activityType = .fitness
    events.setStreamHandler(self)
    NotificationCenter.default.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
  }
  static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = NavigationPlugin(messenger: registrar.messenger())
    registrar.addMethodCallDelegate(plugin, channel: plugin.channel)
    registrar.register(OutdoorRecordingMapFactory(messenger: registrar.messenger()),
                       withId: "hk.pathguide/outdoor-recording/map")
    registrar.register(NavigationMapFactory { [weak plugin] map in plugin?.map = map }, withId: "hk.pathguide/navigation/map")
  }
  deinit { NotificationCenter.default.removeObserver(self) }
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? { sink = events; return nil }
  func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; stop(); return nil }
  private func error(_ code: String, _ text: String) -> FlutterError { FlutterError(code: code, message: text, details: nil) }
  private func coordinate(_ value: Any?) -> CLLocationCoordinate2D? {
    guard let m = value as? [String: Any], let lat = m["latitude"] as? Double, let lng = m["longitude"] as? Double else { return nil }
    let c = CLLocationCoordinate2D(latitude: lat, longitude: lng)
    return CLLocationCoordinate2DIsValid(c) ? c : nil
  }
  private func point(_ c: CLLocationCoordinate2D) -> [String: Double] { ["latitude": c.latitude, "longitude": c.longitude] }
  private func points(_ line: MKPolyline) -> [[String: Double]] { (0..<line.pointCount).map { point(line.points()[$0].coordinate) } }
  private func cancelSearch() { search?.cancel(); search = nil; let reply = searchReply; searchReply = nil; reply?(error("cancelled", "已取消搜尋。")) }
  private func cancelRoute() { directions?.cancel(); directions = nil; let reply = routeReply; routeReply = nil; reply?(error("cancelled", "已取消路線查詢。")) }
  private func awake(_ enabled: Bool) {
    if enabled { if idleBefore == nil { idleBefore = UIApplication.shared.isIdleTimerDisabled }; UIApplication.shared.isIdleTimerDisabled = true }
    else if let old = idleBefore { UIApplication.shared.isIdleTimerDisabled = old; idleBefore = nil }
  }
  private func stop() {
    finishHeading()
    tracking = false; awaitingTrackAuthorization = false; recordedTracking = false
    manager.stopUpdatingLocation()
    manager.distanceFilter = 2
    manager.pausesLocationUpdatesAutomatically = true
    fixTimeout?.cancel(); fixTimeout = nil
    let reply = fixReply; fixReply = nil; reply?(error("cancelled", "已停止定位。")); awake(false)
  }
  @objc private func background() { stop(); cancelSearch(); cancelRoute(); geocoder.cancelGeocode() }
  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "checkStartHeading": checkStartHeading(result)
    case "cancelStartHeading": finishHeading(); result(nil)
    case "searchPlaces":
      guard let query = args["query"] as? String, !query.isEmpty, query.count <= 200 else { result(error("invalid_argument", "請輸入目的地名稱。")); return }
      cancelSearch()
      let request = MKLocalSearch.Request(); request.naturalLanguageQuery = query
      request.region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 22.32, longitude: 114.17), span: MKCoordinateSpan(latitudeDelta: 0.65, longitudeDelta: 0.9))
      let operation = MKLocalSearch(request: request); search = operation; searchReply = result
      operation.start { [weak self, weak operation] response, failure in
        guard let self, let operation, self.search === operation else { return }
        self.search = nil; let reply = self.searchReply; self.searchReply = nil
        reply?(Self.placesResult(response?.mapItems, failure: failure))
      }
    case "cancelSearch": cancelSearch(); result(nil)
    case "calculateRoute":
      guard let origin = coordinate(args["origin"]), let destination = args["destination"] as? [String: Any], let end = coordinate(destination["coordinate"]), destination["provider"] as? String == "apple" else { result(error("invalid_argument", "路線資料無效。")); return }
      cancelRoute()
      let request = MKDirections.Request()
      request.source = MKMapItem(placemark: MKPlacemark(coordinate: origin)); request.destination = MKMapItem(placemark: MKPlacemark(coordinate: end))
      request.transportType = .walking; request.requestsAlternateRoutes = false
      let operation = MKDirections(request: request); directions = operation; routeReply = result
      operation.calculate { [weak self, weak operation] response, failure in
        guard let self, let operation, self.directions === operation else { return }
        self.directions = nil; let reply = self.routeReply; self.routeReply = nil
        guard let route = response?.routes.first, failure == nil else { reply?(self.error("no_route", "未能取得步行路線，請檢查網絡或修改目的地。")); return }
        reply?(["provider": "apple", "id": UUID().uuidString, "polyline": self.points(route.polyline), "distance": route.distance, "duration": route.expectedTravelTime, "notices": route.advisoryNotices, "steps": route.steps.map { step -> [String: Any] in
          ["instructions": step.instructions, "notice": step.notice ?? "", "polyline": self.points(step.polyline), "maneuver": "unknown"]
        }])
      }
    case "cancelRoute": cancelRoute(); result(nil)
    case "currentLocation":
      guard fixReply == nil else { result(error("busy", "正在定位，請稍候。")); return }
      guard locationServicesEnabled() else { result(error("location_disabled", "請先在系統設定開啟定位服務。")); return }
      fixReply = result
      let timeout = DispatchWorkItem { [weak self] in self?.finishFix(nil, failure: self?.error("location_poor", "未能取得精確位置，請到開揚位置重試。")) }
      fixTimeout = timeout; DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
      if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() } else { requestFix() }
    case "startLocation":
      let recorded = args["recordedTrack"] as? Bool == true
      if recorded && manager.authorizationStatus == .notDetermined {
        configureTracking(recorded: true)
        awaitingTrackAuthorization = true
        manager.requestWhenInUseAuthorization()
        result(nil)
        return
      }
      guard authorized && manager.accuracyAuthorization == .fullAccuracy else { result(error("location_denied", "請開啟使用 App 期間的精確定位。")); return }
      configureTracking(recorded: recorded)
      manager.startUpdatingLocation(); result(nil)
    case "stopLocation": stop(); result(nil)
    case "keepAwake": awake(args["enabled"] as? Bool == true); result(nil)
    case "address":
      guard let c = coordinate(args["coordinate"]) else { result(nil); return }
      geocoder.cancelGeocode()
      geocoder.reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude), preferredLocale: Locale(identifier: "zh_Hant_HK")) { places, _ in result(places?.first.map { [$0.name, $0.locality].compactMap { $0 }.joined(separator: "，") }) }
    default: result(FlutterMethodNotImplemented)
    }
  }
  static func placesResult(_ items: [MKMapItem]?, failure: Error?) -> Any {
    if let failure {
      let code = (failure as? MKError)?.code
      if code == .placemarkNotFound { return [[String: Any]]() }
      if code == .loadingThrottled {
        return FlutterError(code: "quota", message: "搜尋次數暫時過多，請稍後重試。", details: nil)
      }
      return FlutterError(code: "unavailable", message: "搜尋服務暫時不可用，請檢查網絡後重試。", details: nil)
    }
    guard let items else {
      return FlutterError(code: "unavailable", message: "搜尋服務暫時不可用，請稍後重試。", details: nil)
    }
    return items.filter { $0.placemark.isoCountryCode == "HK" }.prefix(10).map { item -> [String: Any] in
      let c = item.placemark.coordinate
      return ["provider": "apple", "id": "\(c.latitude),\(c.longitude):\(item.name ?? "")",
              "name": item.name ?? "目的地", "address": item.placemark.title ?? "",
              "coordinate": ["latitude": c.latitude, "longitude": c.longitude]]
    }
  }
  private func configureTracking(recorded: Bool) {
    recordedTracking = recorded
    tracking = true
    manager.distanceFilter = recorded ? kCLDistanceFilterNone : 2
    manager.pausesLocationUpdatesAutomatically = !recorded
  }
  private var authorized: Bool { manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways }
  private func requestFix() {
    guard fixReply != nil else { return }
    guard authorized else { finishFix(nil, failure: error("location_denied", "未獲定位權限，可在設定開啟使用 App 期間的定位。")); return }
    guard manager.accuracyAuthorization == .fullAccuracy else { finishFix(nil, failure: error("location_poor", "請在系統設定為領路通開啟精確定位。")); return }
    manager.startUpdatingLocation()
  }
  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    if fixReply != nil && manager.authorizationStatus != .notDetermined { requestFix() }
    if awaitingTrackAuthorization {
      guard manager.authorizationStatus != .notDetermined else { return }
      awaitingTrackAuthorization = false
      if authorized && manager.accuracyAuthorization == .fullAccuracy {
        manager.startUpdatingLocation()
      }
    }
    if tracking && (!authorized || manager.accuracyAuthorization != .fullAccuracy) {
      sink?(error(authorized ? (recordedTracking ? "location_permission_changed" : "location_poor") : "location_denied", "定位權限已變更，請重新開啟精確定位後繼續。"))
      stop()
    }
  }
  private func data(_ location: CLLocation) -> [String: Any] {
    var value: [String: Any] = ["coordinate": point(location.coordinate), "accuracy": location.horizontalAccuracy, "ageSeconds": max(0, -location.timestamp.timeIntervalSinceNow),
      "sampledAtMillis": Int64((location.timestamp.timeIntervalSince1970 * 1000).rounded())]
    if location.speed >= 0 && location.speedAccuracy >= 0 {
      value["speed"] = location.speed
      value["speedAccuracy"] = location.speedAccuracy
    }
    if location.course >= 0 && location.speed > 0.8 { value["course"] = location.course }
    return value
  }
  private func updateMap(_ location: CLLocation) {
    guard let map else { return }
    if positionPin == nil { let pin = MKPointAnnotation(); pin.title = "目前位置"; map.addAnnotation(pin); positionPin = pin }
    positionPin?.coordinate = location.coordinate
  }
  private func finishFix(_ location: CLLocation?, failure: FlutterError? = nil) {
    fixTimeout?.cancel(); fixTimeout = nil; let reply = fixReply; fixReply = nil
    if !tracking { manager.stopUpdatingLocation() }
    if let location { reply?(data(location)) }
    else { reply?(failure ?? error("location_poor", "定位暫時不足。")) }
  }
  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    guard let latest = locations.last else { return }
    lastLocation = latest; updateMap(latest)
    if fixReply != nil && latest.horizontalAccuracy >= 0 && latest.horizontalAccuracy <= 25 && abs(latest.timestamp.timeIntervalSinceNow) <= 10 { finishFix(latest) }
    if tracking && !awaitingTrackAuthorization && authorized { sink?(data(latest)) }
  }
  func locationManager(_ manager: CLLocationManager, didFailWithError failure: Error) {
    let code = (failure as? CLError)?.code
    if code == .locationUnknown { return }
    if tracking && recordedTracking && code == .denied {
      sink?(error("location_denied", "定位服務已停止，請檢查系統設定。"))
      stop()
      return
    }
    finishFix(nil, failure: error("location_poor", "定位暫時不可用，請檢查權限或重試。"))
    if tracking { sink?(error("location_poor", "定位暫時不可用。")) }
  }
}

private final class NavigationMapFactory: NSObject, FlutterPlatformViewFactory {
  let created: (MKMapView) -> Void
  init(_ created: @escaping (MKMapView) -> Void) { self.created = created }
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol { FlutterStandardMessageCodec.sharedInstance() }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView { NavigationMapView(frame, args as? [String: Any] ?? [:], created) }
}
private final class NavigationMapView: NSObject, FlutterPlatformView, MKMapViewDelegate {
  private let map: MKMapView
  init(_ frame: CGRect, _ args: [String: Any], _ created: (MKMapView) -> Void) {
    map = MKMapView(frame: frame); super.init(); map.delegate = self
    // No implicit location subscription: the navigation task owns location lifetime.
    map.showsUserLocation = false
    if let route = args["route"] as? [String: Any], route["provider"] as? String == "apple", let points = route["polyline"] as? [[String: Double]], !points.isEmpty {
      var coords = points.compactMap { p -> CLLocationCoordinate2D? in guard let lat = p["latitude"], let lng = p["longitude"] else { return nil }; return CLLocationCoordinate2D(latitude: lat, longitude: lng) }
      let line = MKPolyline(coordinates: &coords, count: coords.count); map.addOverlay(line)
      map.setVisibleMapRect(line.boundingMapRect, edgePadding: UIEdgeInsets(top: 25, left: 25, bottom: 25, right: 25), animated: false)
    }
    if let place = args["destination"] as? [String: Any], let c = place["coordinate"] as? [String: Double], let lat = c["latitude"], let lng = c["longitude"] {
      let pin = MKPointAnnotation(); pin.coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lng); pin.title = place["name"] as? String; map.addAnnotation(pin)
    }
    created(map)
  }
  func view() -> UIView { map }
  func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer { let renderer = MKPolylineRenderer(overlay: overlay); renderer.strokeColor = .systemBlue; renderer.lineWidth = 5; return renderer }
}
