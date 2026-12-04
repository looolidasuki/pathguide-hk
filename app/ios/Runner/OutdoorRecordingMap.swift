import Flutter
import MapKit

final class OutdoorRecordingMapFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) { self.messenger = messenger }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    OutdoorRecordingMap(frame: frame, channel: FlutterMethodChannel(
      name: "hk.pathguide/outdoor-recording/map/\(viewId)", binaryMessenger: messenger))
  }
}

final class OutdoorRecordingMap: NSObject, FlutterPlatformView, MKMapViewDelegate {
  private let map: MKMapView
  private let channel: FlutterMethodChannel
  private let position = MKPointAnnotation()
  private var accuracyRing: MKCircle?
  private var lines: [MKPolyline] = []
  private var landmarks: [MKPointAnnotation] = []
  private var hasCentered = false

  init(frame: CGRect, channel: FlutterMethodChannel) {
    self.channel = channel
    map = MKMapView(frame: frame)
    super.init()
    map.delegate = self
    // The recorder owns Core Location. Only its accepted samples reach this map.
    map.showsUserLocation = false
    map.isPitchEnabled = false
    map.isRotateEnabled = false
    map.isScrollEnabled = false
    map.showsCompass = false
    map.overrideUserInterfaceStyle = .dark
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "update", let args = call.arguments as? [String: Any] else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.update(args)
      result(nil)
    }
  }

  deinit { channel.setMethodCallHandler(nil) }
  func view() -> UIView { map }

  private func coordinate(_ value: [String: Any]) -> CLLocationCoordinate2D? {
    guard let lat = value["latitude"] as? Double, let lon = value["longitude"] as? Double else { return nil }
    let location = CLLocationCoordinate2D(latitude: lat, longitude: lon)
    return CLLocationCoordinate2DIsValid(location) ? location : nil
  }

  func update(_ args: [String: Any]) {
    if let segments = args["segments"] as? [[[String: Double]]] {
      map.removeOverlays(lines)
      lines = segments.compactMap { segment in
        let points = segment.compactMap(coordinate)
        guard points.count > 1 else { return nil }
        return MKPolyline(coordinates: points, count: points.count)
      }
      map.addOverlays(lines)
      if !hasCentered, let last = segments.last?.last, let location = coordinate(last) {
        follow(location)
      }
    }
    if let marks = args["marks"] as? [[String: Any]] {
      map.removeAnnotations(landmarks)
      landmarks = marks.compactMap { mark in
        guard let location = coordinate(mark) else { return nil }
        let pin = MKPointAnnotation()
        pin.coordinate = location
        pin.title = mark["label"] as? String
        return pin
      }
      map.addAnnotations(landmarks)
    }
    guard args.keys.contains("position") else { return }
    if let ring = accuracyRing { map.removeOverlay(ring) }
    let hadPosition = accuracyRing != nil
    accuracyRing = nil
    guard let point = args["position"] as? [String: Any], let location = coordinate(point),
          let accuracy = point["accuracy"] as? Double, accuracy >= 0 else {
      map.removeAnnotation(position)
      return
    }
    position.coordinate = location
    if !hadPosition { map.addAnnotation(position) }
    let ring = MKCircle(center: location, radius: accuracy)
    accuracyRing = ring
    map.insertOverlay(ring, at: 0)
    follow(location)
  }

  private func follow(_ location: CLLocationCoordinate2D) {
    if hasCentered {
      map.setCenter(location, animated: false)
    } else {
      map.setRegion(MKCoordinateRegion(center: location, latitudinalMeters: 300, longitudinalMeters: 300), animated: false)
      hasCentered = true
    }
  }

  func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
    if annotation === position {
      let dot = mapView.dequeueReusableAnnotationView(withIdentifier: "position")
        ?? MKAnnotationView(annotation: annotation, reuseIdentifier: "position")
      dot.annotation = annotation
      dot.bounds.size = CGSize(width: 18, height: 18)
      dot.layer.cornerRadius = 9
      dot.layer.borderWidth = 3
      dot.layer.borderColor = UIColor.white.cgColor
      dot.backgroundColor = .systemBlue
      dot.displayPriority = .required
      dot.zPriority = .max
      return dot
    }
    let pin = mapView.dequeueReusableAnnotationView(withIdentifier: "landmark") as? MKMarkerAnnotationView
      ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "landmark")
    pin.annotation = annotation
    pin.markerTintColor = .systemIndigo
    pin.glyphImage = UIImage(systemName: "flag.fill")
    return pin
  }

  func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
    if let ring = overlay as? MKCircle {
      let renderer = MKCircleRenderer(circle: ring)
      renderer.fillColor = UIColor.systemBlue.withAlphaComponent(0.18)
      renderer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.7)
      renderer.lineWidth = 1
      return renderer
    }
    let renderer = MKPolylineRenderer(overlay: overlay)
    renderer.strokeColor = .systemCyan
    renderer.lineWidth = 5
    return renderer
  }
}
