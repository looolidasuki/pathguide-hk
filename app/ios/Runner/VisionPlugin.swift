import AVFoundation
import CoreVideo
import CoreImage
import CoreMotion
import Flutter
import TensorFlowLiteC
import UIKit

/// iOS camera + TensorFlow Lite implementation of lib/vision/platform_contract.dart.
final class VisionPlugin: NSObject, FlutterPlugin, FlutterStreamHandler,
  AVCaptureVideoDataOutputSampleBufferDelegate
{
  static weak var active: VisionPlugin?
  private enum Channel {
    static let method = "hk.pathguide/vision"
    static let frames = "hk.pathguide/vision/frame"
    static let scene = "hk.pathguide/vision/scene"
    static let preview = "hk.pathguide/vision/preview"
  }

  private let methodChannel: FlutterMethodChannel
  private let frameChannel: FlutterEventChannel
  private let sceneChannel: FlutterEventChannel
  private var sceneRelay: VisionSceneRelay?
  private var sceneSink: FlutterEventSink?
  private let captureQueue = DispatchQueue(label: "hk.pathguide.vision.capture")
  private let motionQueue: OperationQueue = {
    let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
    queue.name = "hk.pathguide.vision.motion"; return queue
  }()
  private let motionAvailability: (() -> Bool)?
  private let recognitionWork: ((CVPixelBuffer) -> Void)?
  // Capture-queue state. At most one recognition job and one scene encoder.
  private var capturing = false, recognitionPending = false, sceneEncoding = false
  private var activeCaptureGeneration = 0
  private var motionTicket: UUID?
  private var latestSceneMotion: (attitude: [Double], rate: Double, time: Double)?
  private var lastSceneSample = -Double.infinity
  private var sceneMotionAvailable = false, sceneMotionResolved = false

  private let captureSession = AVCaptureSession()
  private let sessionQueue = DispatchQueue(label: "hk.pathguide.vision.session")
  private let inferenceQueue = DispatchQueue(label: "hk.pathguide.vision.inference")
  private let cameraAuthorizationStatus: () -> AVAuthorizationStatus
  private let requestCameraAccess: (@escaping (Bool) -> Void) -> Void
  private let captureStart: (() throws -> Bool)?
  private let captureStop: (() -> Void)?

  private var sessionConfigured = false
  // Main-queue generation invalidates permission and handoff completions.
  private var cameraGeneration = 0
  private var cameraAccess: CameraLeaseClient?
  private let cameraCoordinator: CameraCoordinator
  private weak var previewView: VisionPreviewUIView?
  private var eventSink: FlutterEventSink?
  private var interpreter: TFLiteModelRunner?
  private var modelPath: String?
  private var inputSize = 0
  private var modelClassCount = 0
  private var anchorCount = 0
  private var channels = 0
  private var transposed = false
  private var classIds: [Int] = []
  private var threshold: Float = 0.30
  private var busy = false
  private let photoQueue = DispatchQueue(label: "hk.pathguide.vision.photos")
  private let photoContext = CIContext(options: [.cacheIntermediates: false])
  private var pendingPhoto: (id: UUID, result: FlutterResult, trigger: String, deadline: CFAbsoluteTime)?
  private let sceneMotion = CMMotionManager()
  private var sceneObservation = false // captureQueue
  private var pendingScene: (id: UUID, result: FlutterResult)? // captureQueue
  private var sceneEpoch = 0 // captureQueue; fences encoders after stop
  private var sceneSequence: Int64 = 0
  private var lowCandidate: IOSDetection?
  private var lowSince: CFAbsoluteTime?


  // Diagnostics mirror Android so the existing Flutter HUD can inspect either platform.
  private var analyzedFrames: Int64 = 0
  private var analyzeErrors: Int64 = 0
  private var skippedReason = "尚未收到任何幀"
  private var analyzeError = ""
  private var frameWidth = 0
  private var frameHeight = 0
  private var frameFormat = ""
  private var frameMaxScore: Float = 0
  private var frameMinScore: Float = 0
  private var detectionCount = 0
  private var invalidDetections: Int64 = 0
  private var invalidSample = ""
  private var invalidByReason: [String: Int64] = [:]
  private var inputStats = ""
  private var outputStats = ""
  private var decodeStats = ""
  private var bufferState = ""

  init(messenger: FlutterBinaryMessenger,
       cameraAuthorizationStatus: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .video) },
       requestCameraAccess: @escaping (@escaping (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .video, completionHandler: $0) },
       cameraCoordinator: CameraCoordinator = .shared,
       captureStart: (() throws -> Bool)? = nil,
       captureStop: (() -> Void)? = nil,
       motionAvailability: (() -> Bool)? = nil,
       recognitionWork: ((CVPixelBuffer) -> Void)? = nil) {
    self.motionAvailability = motionAvailability
    self.recognitionWork = recognitionWork
    self.captureStart = captureStart
    self.captureStop = captureStop
    self.cameraCoordinator = cameraCoordinator
    self.cameraAuthorizationStatus = cameraAuthorizationStatus
    self.requestCameraAccess = requestCameraAccess
    methodChannel = FlutterMethodChannel(name: Channel.method, binaryMessenger: messenger)
    frameChannel = FlutterEventChannel(name: Channel.frames, binaryMessenger: messenger)
    sceneChannel = FlutterEventChannel(name: Channel.scene, binaryMessenger: messenger)
    super.init()
    Self.active = self
    NotificationCenter.default.addObserver(self, selector: #selector(enteredBackground),
      name: UIApplication.didEnterBackgroundNotification, object: nil)
    methodChannel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    frameChannel.setStreamHandler(self)
    let relay = VisionSceneRelay { [weak self] sink in self?.sceneSink = sink }
    sceneRelay = relay; sceneChannel.setStreamHandler(relay)
  }

  deinit { sceneMotion.stopDeviceMotionUpdates(); NotificationCenter.default.removeObserver(self) }

  @objc private func enteredBackground() { release { _ in } }

  static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = VisionPlugin(messenger: registrar.messenger())
    registrar.register(
      VisionPreviewFactory(plugin: plugin),
      withId: Channel.preview
    )
  }

  // MARK: Flutter channels

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "setSceneObservation":
      let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool ?? false
      guard !enabled || cameraAccess?.isCurrent == true else {
        result(FlutterError(code: "not_running", message: "請先開始即時辨識", details: nil)); return
      }
      let ticket = UUID()
      captureQueue.async { [weak self] in
        guard let self else { DispatchQueue.main.async { result(nil) }; return }
        self.sceneObservation = enabled
        self.sceneMotionAvailable = false; self.sceneMotionResolved = false
        self.motionTicket = ticket
        self.latestSceneMotion = nil
        self.sceneEpoch += 1
        self.lastSceneSample = -Double.infinity
        if let pending = self.pendingScene {
          self.pendingScene = nil
          DispatchQueue.main.async { pending.result(nil) }
        }
        let acknowledgement: [String: Any] = ["enabled": enabled, "epoch": self.sceneEpoch]
        // Preparation never queues behind model inference or diagnostics.
        DispatchQueue.main.async { result(acknowledgement) }
      }
      motionQueue.addOperation { [weak self] in
        guard let self else { return }
        let available = enabled && (self.motionAvailability?() ?? self.sceneMotion.isDeviceMotionAvailable)
        self.captureQueue.async {
          guard self.motionTicket == ticket else { return }
          self.sceneMotionAvailable = available; self.sceneMotionResolved = true
        }
        if available {
          self.sceneMotion.stopDeviceMotionUpdates()
          self.sceneMotion.deviceMotionUpdateInterval = 0.1
          self.sceneMotion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: self.motionQueue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let q = motion.attitude.quaternion, rate = motion.rotationRate
            let sample = ([q.x, q.y, q.z, q.w], sqrt(rate.x*rate.x + rate.y*rate.y + rate.z*rate.z), motion.timestamp)
            self.captureQueue.async {
              guard self.sceneObservation, self.motionTicket == ticket else { return }
              self.latestSceneMotion = sample
            }
          }
        } else { self.sceneMotion.stopDeviceMotionUpdates() }
      }
    case "captureSceneFrame":
      let id = UUID(), reply = CameraOnceReply<Any?>(result)
      // The deadline includes time waiting for the shared photo encoder.
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { reply.finish(nil) }
      captureQueue.async { [weak self] in
        guard let self, self.sceneObservation, self.capturing, !self.sceneEncoding,
          self.pendingScene == nil else {
          DispatchQueue.main.async { reply.finish(nil) }; return
        }
        self.pendingScene = (id, { reply.finish($0) })
        self.captureQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
          guard let self, let pending = self.pendingScene, pending.id == id else { return }
          self.pendingScene = nil
          DispatchQueue.main.async { pending.result(nil) }
        }
      }
    case "captureFrame":
      guard let args = call.arguments as? [String: Any],
        let trigger = args["trigger"] as? String,
        ["manual_report", "low_confidence", "scene_sample"].contains(trigger) else {
        result(FlutterError(code: "bad_args", message: "擷取來源無效", details: nil)); return
      }
      let id = UUID()
      inferenceQueue.async { [weak self] in
        guard let self, self.interpreter != nil, self.captureSession.isRunning else {
          DispatchQueue.main.async { result(FlutterError(code: "not_running", message: "請先開始即時辨識", details: nil)) }; return
        }
        guard self.pendingPhoto == nil else {
          DispatchQueue.main.async { result(FlutterError(code: "busy", message: "正在擷取照片", details: nil)) }; return
        }
        self.lowSince = nil; self.lowCandidate = nil
        self.pendingPhoto = (id, result, trigger, CFAbsoluteTimeGetCurrent() + 4)
        self.inferenceQueue.asyncAfter(deadline: .now() + 4.1) { [weak self] in
          guard let self, let pending = self.pendingPhoto, pending.id == id else { return }
          self.pendingPhoto = nil
          DispatchQueue.main.async { pending.result(nil) }
        }
      }
    case "cancelCapture":
      inferenceQueue.async { [weak self] in
        if let pending = self?.pendingPhoto {
          self?.pendingPhoto = nil
          DispatchQueue.main.async { pending.result(nil) }
        }
        DispatchQueue.main.async { result(nil) }
      }
    case "startPreview":
      requestPermissionAndStart(result)
    case "loadModel":
      loadModel(call.arguments, result: result)
    case "setThreshold":
      guard let args = call.arguments as? [String: Any],
        let value = args["threshold"] as? NSNumber
      else {
        result(FlutterError(code: "bad_args", message: "缺少 threshold", details: nil))
        return
      }
      inferenceQueue.async { [weak self] in
        self?.threshold = min(1, max(0, value.floatValue))
        DispatchQueue.main.async { result(nil) }
      }
    case "modelDir":
      do {
        let url = try modelDirectory()
        result(url.path)
      } catch {
        result(FlutterError(code: "model_dir_failed", message: error.localizedDescription, details: nil))
      }
    case "writeFile":
      writeFile(call.arguments, result: result)
    case "fileSize":
      guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
        result(-1)
        return
      }
      let attributes = try? FileManager.default.attributesOfItem(atPath: path)
      result((attributes?[.size] as? NSNumber)?.int64Value ?? -1)
    case "status":
      inferenceQueue.async { [weak self] in
        guard let self else { DispatchQueue.main.async { result([:]) }; return }
        let model = self.statusSnapshot()
        self.captureQueue.async {
          var snapshot = model
          snapshot["sceneObservationEnabled"] = self.sceneObservation
          snapshot["sceneMotionAvailable"] = self.sceneMotionAvailable
          snapshot["sceneSignalSequence"] = self.sceneSequence
          DispatchQueue.main.async { result(snapshot) }
        }
      }
    case "release":
      release(result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func onListen(withArguments _: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    eventSink = events
    return nil
  }

  func onCancel(withArguments _: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }

  func attach(preview: VisionPreviewUIView) {
    previewView = preview
    preview.session = captureSession
  }

  // MARK: Camera

  private func requestPermissionAndStart(_ result: @escaping FlutterResult) {
    cameraAccess?.cancel()
    cameraGeneration += 1
    let expected = cameraGeneration
    let reply = CameraOnceReply<Any?>(result)
    let access = CameraLeaseClient(owner: .vision, coordinator: cameraCoordinator) {
      reply.finish(["started": false, "error": "辨識已取消，請重新開始"])
    }
    cameraAccess = access
    func begin(_ granted: Bool) {
      guard expected == self.cameraGeneration, access.isCurrent else {
        reply.finish(["started": false, "error": "辨識已取消，請重新開始"]); return
      }
      if granted {
        self.startSession({ value in
          reply.finish(value)
          if (value as? [String: Any])?["started"] as? Bool != true { access.cancel() }
        }, expected: expected)
      } else {
        reply.finish(["started": false, "error": "相機權限已被拒絕；可在設定的私隱與保安中重新允許"])
        access.cancel()
      }
    }
    access.acquire(stop: { [weak self] acknowledge in
      guard let self else { acknowledge(true); return }
      self.stopCaptureHardware { acknowledge(true) }
    }) { [weak self] acquired in
      guard let self, acquired, access.isCurrent else { return }
      switch self.cameraAuthorizationStatus() {
      case .authorized:
        begin(true)
      case .notDetermined:
        self.requestCameraAccess { [weak self] granted in
          guard self != nil else { return }
          DispatchQueue.main.async { begin(granted) }
        }
      case .denied, .restricted:
        begin(false)
      @unknown default:
        begin(false)
      }
    }
  }

  private func startSession(_ result: @escaping FlutterResult, expected: Int) {
    guard expected == self.cameraGeneration, self.cameraAccess?.isCurrent == true else {
      result(["started": false, "error": "辨識已取消，請重新開始"]); return
    }
    self.startCaptureSession(result)
  }

  private func startCaptureSession(_ result: @escaping FlutterResult) {
    let access = cameraAccess
    sessionQueue.async { [weak self] in
      guard let self else { return }
      let authorized = DispatchQueue.main.sync { access?.isCurrent == true }
      guard authorized else {
        DispatchQueue.main.async { result(["started": false, "error": "辨識已取消，請重新開始"]) }
        return
      }
      do {
        let started: Bool
        if let captureStart = self.captureStart { started = try captureStart() }
        else {
          try self.configureSessionIfNeeded()
          if !self.captureSession.isRunning { self.captureSession.startRunning() }
          started = self.captureSession.isRunning
        }
        DispatchQueue.main.async {
          let valid = started && access?.isCurrent == true
          let generation = self.cameraGeneration
          self.captureQueue.async { self.capturing = valid; self.activeCaptureGeneration = generation }
          result(["started": valid])
        }
      } catch {
        DispatchQueue.main.async {
          result(["started": false, "error": error.localizedDescription])
        }
      }
    }
  }

  private func configureSessionIfNeeded() throws {
    if sessionConfigured { return }
    captureSession.beginConfiguration()
    defer { captureSession.commitConfiguration() }
    captureSession.sessionPreset = .hd1280x720

    guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    else { throw VisionError.cameraUnavailable }
    let input = try AVCaptureDeviceInput(device: camera)
    guard captureSession.canAddInput(input) else { throw VisionError.cameraInputRejected }
    captureSession.addInput(input)

    let output = AVCaptureVideoDataOutput()
    output.alwaysDiscardsLateVideoFrames = true
    output.videoSettings = [
      kCVPixelBufferPixelFormatTypeKey as String:
        Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    ]
    output.setSampleBufferDelegate(self, queue: captureQueue)
    guard captureSession.canAddOutput(output) else { throw VisionError.cameraOutputRejected }
    captureSession.addOutput(output)

    // Keep analysis buffers in the sensor's landscape coordinate system. The
    // preprocessor rotates them clockwise into portrait; Flutter uses the same 90° contract.
    if let connection = output.connection(with: .video), connection.isVideoOrientationSupported {
      connection.videoOrientation = .landscapeRight
    }
    sessionConfigured = true
  }

  func release(_ result: @escaping FlutterResult) {
    cameraGeneration += 1
    if let access = cameraAccess {
      cameraAccess = nil
      access.cancel { confirmed in
        result(confirmed ? nil : FlutterError(code: "camera_stop_unconfirmed", message: "相機停止尚未確認", details: nil))
      }
    } else {
      stopCaptureHardware { result(nil) }
    }
  }

  private func stopCaptureHardware(_ completion: @escaping () -> Void) {
    motionQueue.addOperation { [weak self] in self?.sceneMotion.stopDeviceMotionUpdates() }
    let group = DispatchGroup()
    group.enter()
    sessionQueue.async { [weak self] in
      if let captureStop = self?.captureStop { captureStop() }
      else if self?.captureSession.isRunning == true { self?.captureSession.stopRunning() }
      group.leave()
    }
    group.enter()
    inferenceQueue.async { [weak self] in
      if let pending = self?.pendingPhoto {
        self?.pendingPhoto = nil
        DispatchQueue.main.async { pending.result(nil) }
      }
      self?.interpreter = nil
      self?.modelPath = nil
      self?.busy = false
      self?.analyzedFrames = 0
      self?.analyzeErrors = 0
      self?.skippedReason = "相機已停止"
      group.leave()
    }
    group.enter()
    captureQueue.async { [weak self] in
      self?.capturing = false
      self?.sceneObservation = false
      self?.sceneEpoch += 1
      self?.motionTicket = nil; self?.latestSceneMotion = nil
      if let pending = self?.pendingScene {
        self?.pendingScene = nil
        DispatchQueue.main.async { pending.result(nil) }
      }
      group.leave()
    }
    group.notify(queue: .main, execute: completion)
  }

  // MARK: Model and files

  private func loadModel(_ arguments: Any?, result: @escaping FlutterResult) {
    guard let args = arguments as? [String: Any], let path = args["model"] as? String else {
      result(["loaded": false, "error": "缺少模型路徑"])
      return
    }
    let ids = (args["classIds"] as? [NSNumber])?.map(\.intValue) ?? []
    inferenceQueue.async { [weak self] in
      guard let self else { return }
      do {
        let next = try TFLiteModelRunner(modelPath: path, threadCount: 4)
        let inShape = next.inputShape
        let outShape = next.outputShape
        let inputLayout = try IOSModelInputLayout(shape: inShape)
        guard outShape.count == 3 else {
          throw VisionError.badOutputShape(outShape)
        }
        let inferredInputSize = inputLayout.side
        let isTransposed = outShape[1] > outShape[2]
        let inferredChannels = min(outShape[1], outShape[2])
        let inferredAnchors = max(outShape[1], outShape[2])
        let inferredClasses = inferredChannels - 4
        guard inferredClasses > 0 else { throw VisionError.badOutputShape(outShape) }
        guard ids.isEmpty || ids.count == inferredClasses else {
          throw VisionError.badClassMap(expected: inferredClasses, actual: ids.count)
        }

        self.interpreter = next
        self.modelPath = path
        self.inputSize = inferredInputSize
        self.modelClassCount = inferredClasses
        self.anchorCount = inferredAnchors
        self.channels = inferredChannels
        self.transposed = isTransposed
        self.classIds = ids
        self.skippedReason = "等待相機畫面"
        self.bufferState = "input=\(next.inputByteCount)B output=\(next.outputByteCount)B"
        let reply: [String: Any] = [
          "loaded": true,
          "classes": inferredClasses,
          "inputSize": inferredInputSize,
        ]
        DispatchQueue.main.async { result(reply) }
      } catch {
        self.interpreter = nil
        self.modelPath = nil
        DispatchQueue.main.async {
          result(["loaded": false, "error": error.localizedDescription])
        }
      }
    }
  }

  private func writeFile(_ arguments: Any?, result: @escaping FlutterResult) {
    guard let args = arguments as? [String: Any], let path = args["path"] as? String else {
      result(FlutterError(code: "bad_args", message: "缺少 path", details: nil))
      return
    }
    let data: Data?
    if let typed = args["bytes"] as? FlutterStandardTypedData {
      data = typed.data
    } else {
      data = args["bytes"] as? Data
    }
    guard let data else {
      result(FlutterError(code: "bad_args", message: "缺少 bytes", details: nil))
      return
    }
    do {
      try FileManager.default.createDirectory(
        at: URL(fileURLWithPath: path).deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try data.write(to: URL(fileURLWithPath: path), options: .atomic)
      result(nil)
    } catch {
      result(FlutterError(code: "write_failed", message: error.localizedDescription, details: nil))
    }
  }

  private func modelDirectory() throws -> URL {
    let root = try FileManager.default.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true
    )
    let directory = root.appendingPathComponent("PathGuideModels", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  // MARK: Frame analysis

  func captureOutput(
    _: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from _: AVCaptureConnection
  ) {
    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    enqueueCameraFrame(pixelBuffer)
  }

  func enqueueCameraFrame(_ pixels: CVPixelBuffer) {
    let observedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
    captureQueue.async { [weak self] in
      self?.processCameraFrame(pixels, observedAtMs: observedAtMs)
    }
  }

  /// Called on captureQueue. Scene sampling does not wait for an interpreter,
  /// detection, or an earlier model invocation to complete.
  func processCameraFrame(_ pixelBuffer: CVPixelBuffer, observedAtMs: Int64) {
    guard capturing else { return }
    if sceneObservation {
      let now = ProcessInfo.processInfo.systemUptime
      if now - lastSceneSample >= 0.15 {
        lastSceneSample = now; sceneSequence += 1
        var event: [String: Any] = ["epoch": sceneEpoch, "sequence": sceneSequence]
        if let luma = IOSSceneSignal.luminance(pixelBuffer), let motion = latestSceneMotion {
          let age = now - motion.time
          event.merge(["luma": luma, "attitude": motion.attitude, "rotationRate": motion.rate,
            "motionFresh": age >= 0 && age <= 0.5,
            "issue": age >= 0 && age <= 0.5 ? "none" : "motion-stale"]) { _, new in new }
        } else { event["issue"] = sceneMotionResolved && !sceneMotionAvailable ? "motion-unavailable" : "waiting-motion" }
        let sample = event
        DispatchQueue.main.async { [weak self] in self?.sceneSink?(sample) }
      }
      if let pending = pendingScene, !sceneEncoding {
        pendingScene = nil; sceneEncoding = true
        let epoch = sceneEpoch
        photoQueue.async { [weak self] in
          guard let self else { DispatchQueue.main.async { pending.result(nil) }; return }
          let jpeg = IOSSceneSignal.jpeg(pixelBuffer, context: self.photoContext)
          self.captureQueue.async {
            self.sceneEncoding = false
            let valid = self.capturing && self.sceneObservation && self.sceneEpoch == epoch
            DispatchQueue.main.async { pending.result(valid ? jpeg.map { FlutterStandardTypedData(bytes: $0) } : nil) }
          }
        }
      }
    }
    guard !recognitionPending else { return }
    recognitionPending = true
    let generation = activeCaptureGeneration
    inferenceQueue.async { [weak self] in
      guard let self else { return }
      defer { self.captureQueue.async { self.recognitionPending = false } }
      guard DispatchQueue.main.sync(execute: { self.cameraGeneration == generation }) else { return }
      if let work = self.recognitionWork { work(pixelBuffer) }
      else { self.processRecognition(pixelBuffer, generation: generation, observedAtMs: observedAtMs) }
    }
  }

  private func processRecognition(
    _ pixelBuffer: CVPixelBuffer, generation: Int, observedAtMs: Int64
  ) {
    analyzedFrames += 1
    guard !busy else { skippedReason = "上一幀仍在推理"; return }
    guard let interpreter else { skippedReason = "模型未就緒"; return }
    busy = true
    defer { busy = false }

    do {
      let prepared = try IOSFramePreprocessor.prepare(
        pixelBuffer: pixelBuffer,
        inputSize: inputSize,
        rotationDegrees: 90
      )
      inputStats = prepared.stats
      let start = CFAbsoluteTimeGetCurrent()
      let values = try interpreter.invoke(input: prepared.values)
      let inferenceMs = (CFAbsoluteTimeGetCurrent() - start) * 1_000
      guard values.count == anchorCount * channels else {
        throw VisionError.outputSize(expected: anchorCount * channels, actual: values.count)
      }
      let decoded = IOSYoloDecoder.decode(
        values: values,
        anchors: anchorCount,
        classes: modelClassCount,
        transposed: transposed,
        threshold: pendingPhoto == nil ? threshold : min(threshold, 0.20),
        inputSize: inputSize,
        sourceWidth: prepared.uprightWidth,
        sourceHeight: prepared.uprightHeight,
        scaledWidth: prepared.scaledWidth,
        scaledHeight: prepared.scaledHeight,
        padX: prepared.padX,
        padY: prepared.padY,
        classIds: classIds
      )
      let candidates = IOSYoloDecoder.nonMaximumSuppression(
        decoded.detections,
        iouThreshold: 0.45,
        maximum: 100
      )

      let detections = candidates.filter { $0.score >= threshold }
      if let pending = pendingPhoto {
        let now = CFAbsoluteTimeGetCurrent()
        var ready = pending.trigger != "low_confidence"
        if pending.trigger == "low_confidence" {
          if let low = candidates.first(where: { $0.score >= 0.20 && $0.score <= 0.60 }) {
            if let previous = lowCandidate, previous.id == low.id,
              abs(previous.cx - low.cx) < 0.1, abs(previous.cy - low.cy) < 0.1 {
              if let start = lowSince { ready = now - start >= 1 }
            } else { lowSince = now }
            lowCandidate = low
          } else { lowCandidate = nil; lowSince = nil }
        }
        if now > pending.deadline {
          pendingPhoto = nil
          DispatchQueue.main.async { pending.result(nil) }
        } else if ready {
          pendingPhoto = nil
          // Rotate the full camera frame clockwise exactly as the inference's
          // sourcePoint transform. Re-encode a CGImage; no camera EXIF/GPS is copied.
          let capturedAt = ISO8601DateFormatter().string(from: Date())
          photoQueue.async { [weak self] in
            guard let self else { DispatchQueue.main.async { pending.result(nil) }; return }
            let image = CIImage(cvPixelBuffer: pixelBuffer).oriented(.right)
            if let cg = self.photoContext.createCGImage(image, from: image.extent),
              let data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.85), data.count <= 2 * 1024 * 1024 {
              var gray = [UInt8](repeating: 0, count: 72)
              gray.withUnsafeMutableBytes { buffer in
                if let ctx = CGContext(data: buffer.baseAddress, width: 9, height: 8, bitsPerComponent: 8,
                  bytesPerRow: 9, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) {
                  ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 9, height: 8))
                }
              }
              let mean = gray.reduce(0) { $0 + Int($1) } / 72
              if pending.trigger != "manual_report" && (mean < 8 || mean > 247) {
                DispatchQueue.main.async { pending.result(nil) }; return
              }
              var fingerprint: UInt64 = 0
              for y in 0..<8 { for x in 0..<8 {
                fingerprint = (fingerprint << 1) | (gray[y * 9 + x] > gray[y * 9 + x + 1] ? 1 : 0)
              } }
              let payload: [String: Any] = ["jpeg": FlutterStandardTypedData(bytes: data),
                "width": cg.width, "height": cg.height, "capturedAtClient": capturedAt,
                "perceptualHash": String(format: "%016llx", fingerprint),
                "predictions": candidates.map { d in ["projectClassId": d.id,
                  "score": Double(d.score), "cx": Double(d.cx), "cy": Double(d.cy),
                  "w": Double(d.width), "h": Double(d.height)] as [String: Any] }]
              DispatchQueue.main.async { pending.result(payload) }
            } else {
              DispatchQueue.main.async { pending.result(FlutterError(code: "jpeg_failed", message: "未能編碼照片", details: nil)) }
            }
          }
        }
      }

      frameWidth = prepared.rawWidth
      frameHeight = prepared.rawHeight
      frameFormat = prepared.format
      frameMaxScore = decoded.maximumScore
      frameMinScore = decoded.minimumScore
      detectionCount = detections.count
      invalidDetections += Int64(decoded.invalidCount)
      if let sample = decoded.invalidSample { invalidSample = sample }
      for (reason, count) in decoded.invalidByReason {
        invalidByReason[reason, default: 0] += Int64(count)
      }
      outputStats = IOSYoloDecoder.stats(values)
      decodeStats = decoded.stats
      analyzeError = ""
      skippedReason = ""

      let payload: [String: Any] = [
        "detections": detections.map(\.dictionary),
        "inferenceMs": inferenceMs,
        "observedAtMs": observedAtMs,
        "frameWidth": prepared.rawWidth,
        "frameHeight": prepared.rawHeight,
        "analyzedFrames": analyzedFrames,
        "analyzeErrors": analyzeErrors,
        "skippedReason": skippedReason,
        "frameMaxScore": Double(frameMaxScore),
        "frameFormat": frameFormat,
      ]
      let event = payload
      DispatchQueue.main.async { [weak self] in
        guard let self, self.cameraGeneration == generation else { return }
        self.eventSink?(event)
      }
    } catch {
      analyzeErrors += 1
      analyzeError = "\(type(of: error)): \(error.localizedDescription)"
      skippedReason = analyzeError
    }
  }

  private func statusSnapshot() -> [String: Any] {
    [
      "ready": interpreter != nil,
      "modelPath": modelPath ?? NSNull(),
      "inputSize": inputSize,
      "classes": modelClassCount,
      "analyzedFrames": analyzedFrames,
      "analyzeErrors": analyzeErrors,
      "skippedReason": skippedReason,
      "analyzeError": analyzeError,
      "frameWidth": frameWidth,
      "frameHeight": frameHeight,
      "frameFormat": frameFormat,
      "frameMaxScore": Double(frameMaxScore),
      "frameMinScore": Double(frameMinScore),
      "detectionCount": detectionCount,
      "invalidDetections": invalidDetections,
      "invalidSample": invalidSample,
      "invalidByReason": invalidByReason,
      "inputStats": inputStats,
      "outputStats": outputStats,
      "decodeStats": decodeStats,
      "bufferState": bufferState,
      "anchors": anchorCount,
      "channels": channels,
      "transposed": transposed,
    ]
  }
}

// MARK: Native preview

final class VisionPreviewUIView: UIView {
  override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
  private var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

  var session: AVCaptureSession? {
    get { previewLayer.session }
    set {
      previewLayer.session = newValue
      previewLayer.videoGravity = .resizeAspect
      backgroundColor = .black
      if let connection = previewLayer.connection, connection.isVideoOrientationSupported {
        connection.videoOrientation = .portrait
      }
    }
  }
}

private final class VisionPlatformView: NSObject, FlutterPlatformView {
  let nativeView: VisionPreviewUIView

  init(frame: CGRect, plugin: VisionPlugin) {
    nativeView = VisionPreviewUIView(frame: frame)
    super.init()
    plugin.attach(preview: nativeView)
  }

  func view() -> UIView { nativeView }
}

private final class VisionPreviewFactory: NSObject, FlutterPlatformViewFactory {
  private let plugin: VisionPlugin

  init(plugin: VisionPlugin) { self.plugin = plugin }

  func create(
    withFrame frame: CGRect,
    viewIdentifier _: Int64,
    arguments _: Any?
  ) -> FlutterPlatformView {
    VisionPlatformView(frame: frame, plugin: plugin)
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

// MARK: Preprocessing

struct IOSPreparedFrame {
  let values: [Float32]
  let rawWidth: Int
  let rawHeight: Int
  let uprightWidth: Int
  let uprightHeight: Int
  let scaledWidth: Int
  let scaledHeight: Int
  let padX: Int
  let padY: Int
  let format: String
  let stats: String
}

enum IOSFramePreprocessor {
  static func rotatedSize(width: Int, height: Int, degrees: Int) -> (Int, Int) {
    let rotation = ((degrees % 360) + 360) % 360
    return rotation == 90 || rotation == 270 ? (height, width) : (width, height)
  }

  static func sourcePoint(
    uprightX: Int,
    uprightY: Int,
    rawWidth: Int,
    rawHeight: Int,
    degrees: Int
  ) -> (Int, Int) {
    switch ((degrees % 360) + 360) % 360 {
    case 90: return (uprightY, rawHeight - 1 - uprightX)
    case 180: return (rawWidth - 1 - uprightX, rawHeight - 1 - uprightY)
    case 270: return (rawWidth - 1 - uprightY, uprightX)
    default: return (uprightX, uprightY)
    }
  }

  static func prepare(
    pixelBuffer: CVPixelBuffer,
    inputSize: Int,
    rotationDegrees: Int
  ) throws -> IOSPreparedFrame {
    guard inputSize > 0 else { throw VisionError.inputSize }
    let rotation = ((rotationDegrees % 360) + 360) % 360
    guard [0, 90, 180, 270].contains(rotation) else { throw VisionError.pixelFormat }
    guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { throw VisionError.pixelFormat }
    let formatType = CVPixelBufferGetPixelFormatType(pixelBuffer)
    guard formatType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
      formatType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { throw VisionError.pixelFormat }
    let fullRange = formatType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    let matrix = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
    // ARKit normally supplies an explicit matrix; reject unknown matrices
    // rather than silently applying a different colour conversion.
    guard matrix == nil || matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String ||
      matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String else { throw VisionError.pixelFormat }
    let bt709 = matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    let (uprightWidth, uprightHeight) = rotatedSize(
      width: width,
      height: height,
      degrees: rotationDegrees
    )
    guard width > 0, height > 0, uprightWidth > 0, uprightHeight > 0,
      let yAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
      let uvAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)
    else { throw VisionError.pixelFormat }

    let y = yAddress.assumingMemoryBound(to: UInt8.self)
    let uv = uvAddress.assumingMemoryBound(to: UInt8.self)
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
    // Match the export/evaluation letterbox: rounded dimensions and a bilinear
    // resize with half-pixel centres. Picking only the top-left source pixel
    // aliases fine structures, especially in ARKit's larger camera frames.
    let scale = min(Double(inputSize) / Double(uprightWidth), Double(inputSize) / Double(uprightHeight))
    let scaledWidth = max(1, Int((Double(uprightWidth) * scale).rounded(.toNearestOrEven)))
    let scaledHeight = max(1, Int((Double(uprightHeight) * scale).rounded(.toNearestOrEven)))
    let padX = (inputSize - scaledWidth) / 2
    let padY = (inputSize - scaledHeight) / 2
    let pad = Float32(114.0 / 255.0)
    var values = [Float32](repeating: pad, count: inputSize * inputSize * 3)

    func sample(_ ux: Int, _ uy: Int) -> (Float32, Float32, Float32) {
      let (sx, sy) = sourcePoint(uprightX: ux, uprightY: uy,
        rawWidth: width, rawHeight: height, degrees: rotation)
      let chroma = (sy / 2) * uvStride + (sx / 2) * 2
      return CameraImageMath.rgb(y: Double(y[sy * yStride + sx]), cb: Double(uv[chroma]),
        cr: Double(uv[chroma + 1]), fullRange: fullRange, bt709: bt709)
    }
    func position(_ index: Int, _ source: Int, _ destination: Int) -> (Int, Int, Float32) {
      let coordinate = max(0, min(Double(source - 1),
        (Double(index) + 0.5) * Double(source) / Double(destination) - 0.5))
      let lower = Int(coordinate)
      return (lower, min(source - 1, lower + 1), Float32(coordinate - Double(lower)))
    }
    let columns = (0..<scaledWidth).map { position($0, uprightWidth, scaledWidth) }
    var minimum = Float32.greatestFiniteMagnitude
    var maximum = -Float32.greatestFiniteMagnitude
    for dy in 0..<scaledHeight {
      let (y0, y1, ty) = position(dy, uprightHeight, scaledHeight)
      for dx in 0..<scaledWidth {
        let (x0, x1, tx) = columns[dx]
        let a = sample(x0, y0), b = sample(x1, y0)
        let c = sample(x0, y1), d = sample(x1, y1)
        func interpolate(_ a: Float32, _ b: Float32, _ c: Float32, _ d: Float32) -> Float32 {
          let top = a + (b - a) * tx
          let bottom = c + (d - c) * tx
          return top + (bottom - top) * ty
        }
        let r = interpolate(a.0, b.0, c.0, d.0)
        let g = interpolate(a.1, b.1, c.1, d.1)
        let bValue = interpolate(a.2, b.2, c.2, d.2)
        let index = ((padY + dy) * inputSize + padX + dx) * 3
        values[index] = r
        values[index + 1] = g
        values[index + 2] = bValue
        minimum = min(minimum, min(r, min(g, bValue)))
        maximum = max(maximum, max(r, max(g, bValue)))
      }
    }
    if minimum == Float32.greatestFiniteMagnitude { minimum = pad; maximum = pad }
    let format = "NV12 \(width)x\(height) rot=\(rotation) full=\(fullRange) 709=\(bt709) resize=bilinear yStride=\(yStride) uvStride=\(uvStride)"
    let stats = String(format: "count=%d [%.3f,%.3f]", values.count, minimum, maximum)
    return IOSPreparedFrame(
      values: values,
      rawWidth: width,
      rawHeight: height,
      uprightWidth: uprightWidth,
      uprightHeight: uprightHeight,
      scaledWidth: scaledWidth,
      scaledHeight: scaledHeight,
      padX: padX,
      padY: padY,
      format: format,
      stats: stats
    )
  }

  private static func clamp01(_ value: Float32) -> Float32 { min(1, max(0, value)) }
}

// MARK: YOLO decode and NMS

struct IOSDetection {
  let id: Int
  let score: Float32
  let cx: Float32
  let cy: Float32
  let width: Float32
  let height: Float32

  var dictionary: [String: Any] {
    [
      "id": id, "score": Double(score), "cx": Double(cx), "cy": Double(cy),
      "w": Double(width), "h": Double(height),
    ]
  }
}

struct IOSDecodeResult {
  let detections: [IOSDetection]
  let maximumScore: Float32
  let minimumScore: Float32
  let invalidCount: Int
  let invalidSample: String?
  let invalidByReason: [String: Int]
  let stats: String
}

enum IOSYoloDecoder {
  static func decode(
    values: [Float32],
    anchors: Int,
    classes: Int,
    transposed: Bool,
    threshold: Float32,
    inputSize: Int,
    sourceWidth: Int,
    sourceHeight: Int,
    scaledWidth: Int,
    scaledHeight: Int,
    padX: Int,
    padY: Int,
    classIds: [Int]
  ) -> IOSDecodeResult {
    var detections: [IOSDetection] = []
    var topScore: Float32 = 0
    var minimumScore: Float32 = 1
    var invalid = 0
    var invalidSample: String?
    var reasons: [String: Int] = [:]
    let stride = classes + 4

    func value(anchor: Int, channel: Int) -> Float32 {
      transposed ? values[anchor * stride + channel] : values[channel * anchors + anchor]
    }

    for anchor in 0..<anchors {
      var bestClass = -1
      var bestScore = -Float32.greatestFiniteMagnitude
      for classIndex in 0..<classes {
        let score = value(anchor: anchor, channel: 4 + classIndex)
        if score > topScore { topScore = score }
        if score < minimumScore { minimumScore = score }
        if score > bestScore { bestScore = score; bestClass = classIndex }
      }
      if bestScore < threshold { continue }
      let cx = value(anchor: anchor, channel: 0)
      let cy = value(anchor: anchor, channel: 1)
      let width = value(anchor: anchor, channel: 2)
      let height = value(anchor: anchor, channel: 3)
      let reason: String?
      if !bestScore.isFinite || bestScore < 0 || bestScore > 1 {
        reason = "score_out_of_range"
      } else if !cx.isFinite || !cy.isFinite || !width.isFinite || !height.isFinite {
        reason = "non_finite_coord"
      } else if width <= 0 || height <= 0 {
        reason = "non_positive_wh"
      } else {
        reason = nil
      }
      if let reason {
        invalid += 1
        reasons[reason, default: 0] += 1
        if invalidSample == nil {
          invalidSample = "[\(reason)] score=\(bestScore) cx=\(cx) cy=\(cy) w=\(width) h=\(height) anchor=\(anchor)"
        }
        continue
      }

      let side = Float32(inputSize)
      let x1 = min(1, max(0, ((cx - width / 2) * side - Float32(padX)) / Float32(scaledWidth)))
      let y1 = min(1, max(0, ((cy - height / 2) * side - Float32(padY)) / Float32(scaledHeight)))
      let x2 = min(1, max(0, ((cx + width / 2) * side - Float32(padX)) / Float32(scaledWidth)))
      let y2 = min(1, max(0, ((cy + height / 2) * side - Float32(padY)) / Float32(scaledHeight)))
      if x2 <= x1 || y2 <= y1 { continue }
      let appId = classIds.isEmpty ? bestClass : classIds[bestClass]
      detections.append(IOSDetection(
        id: appId,
        score: bestScore,
        cx: (x1 + x2) / 2,
        cy: (y1 + y2) / 2,
        width: x2 - x1,
        height: y2 - y1
      ))
    }

    if minimumScore == 1, topScore == 0 { minimumScore = 0 }
    let details = String(
      format: "topAll=%.3f transposed=%@ stride=%d anchors=%d classes=%d geo=%dx%d->%dx%d pad=%d,%d",
      topScore, transposed.description, stride, anchors, classes,
      sourceWidth, sourceHeight, scaledWidth, scaledHeight, padX, padY
    )
    return IOSDecodeResult(
      detections: detections,
      maximumScore: topScore,
      minimumScore: minimumScore,
      invalidCount: invalid,
      invalidSample: invalidSample,
      invalidByReason: reasons,
      stats: details
    )
  }

  static func nonMaximumSuppression(
    _ input: [IOSDetection],
    iouThreshold: Float32,
    maximum: Int
  ) -> [IOSDetection] {
    let sorted = input.sorted { $0.score > $1.score }
    var kept: [IOSDetection] = []
    for candidate in sorted {
      if kept.count >= maximum { break }
      let overlaps = kept.contains { other in
        other.id == candidate.id && intersectionOverUnion(other, candidate) > iouThreshold
      }
      if !overlaps { kept.append(candidate) }
    }
    return kept
  }

  static func intersectionOverUnion(_ a: IOSDetection, _ b: IOSDetection) -> Float32 {
    let ax1 = a.cx - a.width / 2, ay1 = a.cy - a.height / 2
    let ax2 = a.cx + a.width / 2, ay2 = a.cy + a.height / 2
    let bx1 = b.cx - b.width / 2, by1 = b.cy - b.height / 2
    let bx2 = b.cx + b.width / 2, by2 = b.cy + b.height / 2
    let intersectionWidth = min(ax2, bx2) - max(ax1, bx1)
    let intersectionHeight = min(ay2, by2) - max(ay1, by1)
    if intersectionWidth <= 0 || intersectionHeight <= 0 { return 0 }
    let intersection = intersectionWidth * intersectionHeight
    let union = a.width * a.height + b.width * b.height - intersection
    return union > 0 ? intersection / union : 0
  }

  static func stats(_ values: [Float32]) -> String {
    guard let minimum = values.min(), let maximum = values.max() else { return "empty" }
    let nonFinite = values.reduce(0) { $0 + ($1.isFinite ? 0 : 1) }
    return String(format: "count=%d nonFinite=%d [%.3f,%.3f]", values.count, nonFinite, minimum, maximum)
  }
}

/// Small Swift owner for the official TensorFlow Lite C runtime. Keeping all
/// native pointers in one object makes destruction order explicit: interpreter
/// first, then delegate/options, and model last.
/// Camera preprocessing produces interleaved RGB; newer LiteRT exports use planar RGB.
struct IOSModelInputLayout {
  let side: Int
  let channelsFirst: Bool

  init(shape: [Int]) throws {
    guard shape.count == 4, shape[0] == 1 else { throw VisionError.badInputShape(shape) }
    if shape[3] == 3, shape[1] > 0, shape[1] == shape[2] {
      side = shape[1]
      channelsFirst = false
    } else if shape[1] == 3, shape[2] > 0, shape[2] == shape[3] {
      side = shape[2]
      channelsFirst = true
    } else {
      throw VisionError.badInputShape(shape)
    }
  }

  func packRGB(_ values: [Float32]) throws -> [Float32] {
    let pixels = side * side
    guard values.count == pixels * 3 else {
      throw VisionError.outputSize(expected: pixels * 3, actual: values.count)
    }
    guard channelsFirst else { return values }
    var packed = [Float32](repeating: 0, count: values.count)
    for pixel in 0..<pixels {
      packed[pixel] = values[pixel * 3]
      packed[pixels + pixel] = values[pixel * 3 + 1]
      packed[2 * pixels + pixel] = values[pixel * 3 + 2]
    }
    return packed
  }
}

final class TFLiteModelRunner {
  private let model: OpaquePointer
  private let options: OpaquePointer
  private let interpreter: OpaquePointer
  private let xnnpackDelegate: UnsafeMutablePointer<TfLiteDelegate>?

  let inputShape: [Int]
  let outputShape: [Int]
  let inputByteCount: Int
  let outputByteCount: Int

  init(modelPath: String, threadCount: Int32) throws {
    guard let createdModel = modelPath.withCString({ TfLiteModelCreateFromFile($0) }) else {
      throw VisionError.runtime("無法讀取 TFLite 模型：\(modelPath)")
    }
    model = createdModel

    guard let createdOptions = TfLiteInterpreterOptionsCreate() else {
      TfLiteModelDelete(createdModel)
      throw VisionError.runtime("無法建立 TFLite InterpreterOptions")
    }
    options = createdOptions
    TfLiteInterpreterOptionsSetNumThreads(createdOptions, threadCount)

    var xnnOptions = TfLiteXNNPackDelegateOptionsDefault()
    xnnOptions.num_threads = threadCount
    let delegate = withUnsafePointer(to: &xnnOptions) { pointer in
      TfLiteXNNPackDelegateCreate(pointer)
    }
    xnnpackDelegate = delegate
    if let delegate {
      TfLiteInterpreterOptionsAddDelegate(createdOptions, delegate)
    }

    guard let createdInterpreter = TfLiteInterpreterCreate(createdModel, createdOptions) else {
      if let delegate { TfLiteXNNPackDelegateDelete(delegate) }
      TfLiteInterpreterOptionsDelete(createdOptions)
      TfLiteModelDelete(createdModel)
      throw VisionError.runtime("無法建立 TFLite Interpreter")
    }
    interpreter = createdInterpreter
    guard TfLiteInterpreterAllocateTensors(createdInterpreter) == kTfLiteOk else {
      TfLiteInterpreterDelete(createdInterpreter)
      if let delegate { TfLiteXNNPackDelegateDelete(delegate) }
      TfLiteInterpreterOptionsDelete(createdOptions)
      TfLiteModelDelete(createdModel)
      throw VisionError.runtime("TFLite 無法配置張量")
    }
    guard let input = TfLiteInterpreterGetInputTensor(createdInterpreter, 0),
      let output = TfLiteInterpreterGetOutputTensor(createdInterpreter, 0)
    else {
      TfLiteInterpreterDelete(createdInterpreter)
      if let delegate { TfLiteXNNPackDelegateDelete(delegate) }
      TfLiteInterpreterOptionsDelete(createdOptions)
      TfLiteModelDelete(createdModel)
      throw VisionError.runtime("TFLite 模型缺少輸入或輸出張量")
    }
    guard TfLiteTensorType(input) == kTfLiteFloat32,
      TfLiteTensorType(output) == kTfLiteFloat32
    else {
      TfLiteInterpreterDelete(createdInterpreter)
      if let delegate { TfLiteXNNPackDelegateDelete(delegate) }
      TfLiteInterpreterOptionsDelete(createdOptions)
      TfLiteModelDelete(createdModel)
      throw VisionError.runtime("目前只支援 Float32 輸入與輸出張量")
    }
    inputShape = Self.shape(of: UnsafePointer(input))
    outputShape = Self.shape(of: output)
    inputByteCount = TfLiteTensorByteSize(input)
    outputByteCount = TfLiteTensorByteSize(output)
  }

  deinit {
    TfLiteInterpreterDelete(interpreter)
    if let xnnpackDelegate { TfLiteXNNPackDelegateDelete(xnnpackDelegate) }
    TfLiteInterpreterOptionsDelete(options)
    TfLiteModelDelete(model)
  }

  func invoke(input values: [Float32]) throws -> [Float32] {
    guard values.count * MemoryLayout<Float32>.size == inputByteCount,
      let inputTensor = TfLiteInterpreterGetInputTensor(interpreter, 0)
    else {
      throw VisionError.outputSize(
        expected: inputByteCount / MemoryLayout<Float32>.size,
        actual: values.count
      )
    }
    let inputValues = try IOSModelInputLayout(shape: inputShape).packRGB(values)
    let copied = inputValues.withUnsafeBytes { bytes in
      TfLiteTensorCopyFromBuffer(inputTensor, bytes.baseAddress, bytes.count)
    }
    guard copied == kTfLiteOk else { throw VisionError.runtime("複製模型輸入失敗") }
    guard TfLiteInterpreterInvoke(interpreter) == kTfLiteOk else {
      throw VisionError.runtime("TFLite 推理失敗")
    }
    guard let outputTensor = TfLiteInterpreterGetOutputTensor(interpreter, 0) else {
      throw VisionError.runtime("推理後找不到輸出張量")
    }
    var output = [Float32](
      repeating: 0,
      count: outputByteCount / MemoryLayout<Float32>.size
    )
    let outputStatus = output.withUnsafeMutableBytes { bytes in
      TfLiteTensorCopyToBuffer(outputTensor, bytes.baseAddress, bytes.count)
    }
    guard outputStatus == kTfLiteOk else { throw VisionError.runtime("複製模型輸出失敗") }
    return output
  }

  private static func shape(of tensor: UnsafePointer<TfLiteTensor>) -> [Int] {
    let dimensions = Int(TfLiteTensorNumDims(tensor))
    guard dimensions > 0 else { return [] }
    return (0..<dimensions).map { Int(TfLiteTensorDim(tensor, Int32($0))) }
  }
}

private enum VisionError: LocalizedError {
  case cameraUnavailable
  case cameraInputRejected
  case cameraOutputRejected
  case badInputShape([Int])
  case badOutputShape([Int])
  case badClassMap(expected: Int, actual: Int)
  case outputSize(expected: Int, actual: Int)
  case pixelFormat
  case inputSize
  case runtime(String)

  var errorDescription: String? {
    switch self {
    case .cameraUnavailable: return "找不到後置廣角相機"
    case .cameraInputRejected: return "無法把後置相機加入擷取工作階段"
    case .cameraOutputRejected: return "無法取得相機分析畫面"
    case let .badInputShape(shape): return "模型輸入形狀不支援：\(shape)；預期 [1,N,N,3] 或 [1,3,N,N] Float32"
    case let .badOutputShape(shape): return "模型輸出形狀不支援：\(shape)；預期三維 Float32"
    case let .badClassMap(expected, actual): return "類別映射長度錯誤：模型有 \(expected) 類，映射有 \(actual) 項"
    case let .outputSize(expected, actual): return "模型輸出大小錯誤：預期 \(expected)，實際 \(actual)"
    case .pixelFormat: return "相機沒有提供可用的 NV12 雙平面畫面"
    case .inputSize: return "模型輸入尺寸尚未初始化"
    case let .runtime(message): return message
    }
  }
}


/// Small local-only grid from the uncropped camera luma plane, independent of
/// detections/threshold. Four samples per cell reduce single-pixel aliasing.
enum IOSSceneSignal {
  static func jpeg(_ pixels: CVPixelBuffer, context: CIContext) -> Data? {
    let image = CIImage(cvPixelBuffer: pixels).oriented(.right)
    let factor = min(1, 512 / max(image.extent.width, image.extent.height))
    let resized = image.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
    guard let cg = context.createCGImage(resized, from: resized.extent),
      let bytes = UIImage(cgImage: cg).jpegData(compressionQuality: 0.8),
      bytes.count <= 524288 else { return nil }
    return bytes
  }

  static func luminance(_ pixels: CVPixelBuffer) -> [Int]? {
    guard CVPixelBufferGetPlaneCount(pixels) >= 1 else { return nil }
    CVPixelBufferLockBaseAddress(pixels, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
    guard let address = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return nil }
    let w = CVPixelBufferGetWidthOfPlane(pixels, 0), h = CVPixelBufferGetHeightOfPlane(pixels, 0)
    guard w >= 16, h >= 16 else { return nil }
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
    let bytes = address.assumingMemoryBound(to: UInt8.self)
    return (0..<64).map { cell in
      let x = cell % 8, y = cell / 8
      var sum = 0
      for dy in [1,3] { for dx in [1,3] {
        sum += Int(bytes[min(h-1,(y*4+dy)*h/32)*stride + min(w-1,(x*4+dx)*w/32)])
      } }
      return sum / 4
    }
  }
}


private final class VisionSceneRelay: NSObject, FlutterStreamHandler {
  let sink: (FlutterEventSink?) -> Void
  init(_ sink: @escaping (FlutterEventSink?) -> Void) { self.sink = sink }
  func onListen(withArguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? { sink(events); return nil }
  func onCancel(withArguments: Any?) -> FlutterError? { sink(nil); return nil }
}
