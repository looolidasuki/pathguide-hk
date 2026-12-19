import AVFoundation
import Flutter
import PhotosUI
import Speech
import UIKit
import Vision
import VisionKit

/// Menu photos and OCR results stay in memory and never enter the training queue.
final class MenuPlugin: NSObject, FlutterPlugin, VNDocumentCameraViewControllerDelegate, PHPickerViewControllerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
  static weak var active: MenuPlugin?
  private let channel: FlutterMethodChannel
  private var pending: FlutterResult?
  private var requestId = ""
  private var includeGeneral = false
  private var operation = UUID()
  private var completingRequest = false
  private weak var picker: UIViewController?
  private let work = DispatchQueue(label: "hk.pathguide.menu.ocr", qos: .userInitiated)
  private var textRequest: VNRecognizeTextRequest?
  private var recognizer: SFSpeechRecognizer?
  private var speechTask: SFSpeechRecognitionTask?
  private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
  private let engine = AVAudioEngine()
  private var tapped = false
  private var recording = false
  private var partial = ""
  private var isSpeechRequest = false
  private var finishing = false
  private var startedAt = 0.0
  private var lastVoiceAt = 0.0
  private var voicedDuration = 0.0
  private var heardVoice = false
  private var timedOut = false
  private var speechTimer: Timer?
  private let cameraCoordinator: CameraCoordinator
  private let cameraAuthorizationStatus: () -> AVAuthorizationStatus
  private let requestCameraAccess: (@escaping (Bool) -> Void) -> Void
  private var cameraAccess: CameraLeaseClient?
  private var finishingCapture = false
  private var pickingFeedbackPhoto = false
  private var dismissingPicker = false
  private var dismissalWaiters: [() -> Void] = []
  // Injectable presentation keeps lifecycle tests independent of camera hardware.
  private let cameraPresenter: ((Bool) -> UIViewController?)?
  private let pickerDismisser: ((UIViewController, @escaping () -> Void) -> Void)?


  init(messenger: FlutterBinaryMessenger,
       cameraCoordinator: CameraCoordinator = .shared,
       cameraAuthorizationStatus: @escaping () -> AVAuthorizationStatus = {
         AVCaptureDevice.authorizationStatus(for: .video)
       },
       requestCameraAccess: @escaping (@escaping (Bool) -> Void) -> Void = {
         AVCaptureDevice.requestAccess(for: .video, completionHandler: $0)
       },
       cameraPresenter: ((Bool) -> UIViewController?)? = nil,
       pickerDismisser: ((UIViewController, @escaping () -> Void) -> Void)? = nil) {
    self.cameraCoordinator = cameraCoordinator
    self.cameraAuthorizationStatus = cameraAuthorizationStatus
    self.requestCameraAccess = requestCameraAccess
    self.cameraPresenter = cameraPresenter
    self.pickerDismisser = pickerDismisser
    channel = FlutterMethodChannel(name: "hk.pathguide/menu", binaryMessenger: messenger)
    super.init()
    Self.active = self
    NotificationCenter.default.addObserver(self, selector: #selector(enteredBackground),
      name: UIApplication.didEnterBackgroundNotification, object: nil)
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result: result) }
  }
  deinit { NotificationCenter.default.removeObserver(self) }
  @objc private func enteredBackground() {
    if pending != nil { cancel() }
  }
  static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = MenuPlugin(messenger: registrar.messenger())
    registrar.addMethodCallDelegate(plugin, channel: plugin.channel)
  }
  private var guided = false
  private var guideEnglish = false
  private var guideRate: Float = 0.45

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "cancelMenu" { releaseCamera { result(nil) }; return }
    if call.method == "finishMenuSpeech" { finishSpeech(); result(nil); return }
    guard ["readMenu", "listenMenuQuery", "pickFeedbackPhoto"].contains(call.method) else { result(FlutterMethodNotImplemented); return }
    guard pending == nil, !dismissingPicker, !completingRequest else { result(FlutterError(code: "busy", message: "請先完成或取消目前操作。", details: nil)); return }
    guard let args = call.arguments as? [String: Any], let id = args["requestId"] as? String else {
      result(FlutterError(code: "bad_args", message: "缺少請求識別碼。", details: nil)); return
    }
    cameraAccess = nil
    operation = UUID()
    finishingCapture = false
    pending = result; requestId = id
    isSpeechRequest = call.method == "listenMenuQuery"
    pickingFeedbackPhoto = call.method == "pickFeedbackPhoto"
    guided = args["source"] as? String == "guided"
    guideEnglish = args["english"] as? Bool == true
    guideRate = (args["speechRate"] as? NSNumber)?.floatValue ?? 0.45
    includeGeneral = args["includeGeneral"] as? Bool == true
    if pickingFeedbackPhoto { openLibrary(); return }
    if isSpeechRequest { authorizeSpeech(id: id, allowNetwork: args["allowNetwork"] as? Bool == true); return }
    guard #available(iOS 16.0, *) else { fail("unsupported", "繁體中文菜單辨識需要 iOS 16 或以上。"); return }
    if args["source"] as? String == "library" { openLibrary() }
    else { openCamera(id: id, scanner: args["source"] as? String == "scanner") }
  }
  private func presenter() -> UIViewController? {
    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }),
      var root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return nil }
    while let presented = root.presentedViewController { root = presented }
    return root
  }
  private func complete(_ value: Any?) {
    guard !completingRequest else { return }
    let callback = pending; pending = nil; requestId = ""; textRequest = nil
    operation = UUID()
    cleanupSpeech(); isSpeechRequest = false
    completingRequest = true
    callback?(value)
    completingRequest = false
  }
  private func fail(_ code: String, _ message: String) { complete(FlutterError(code: code, message: message, details: nil)) }
  private func cancel() {
    releaseCamera {}
  }
  /// Invalidate before dismissal; the next camera waits for completion.
  func releaseCamera(completion: @escaping () -> Void) {
    textRequest?.cancel()
    let access = cameraAccess
    cameraAccess = nil
    if let access {
      complete(isSpeechRequest ? ["outcome": "cancelled", "text": ""] : nil)
      access.cancel { _ in completion() }
    } else {
      // A library picker has no lease. Begin dismissing it before a reentrant
      // reply can open a new picker, and reply to cancel after invalidation.
      dismissPicker { DispatchQueue.main.async(execute: completion) }
      complete(isSpeechRequest ? ["outcome": "cancelled", "text": ""] : nil)
    }
  }

  private func dismissPicker(completion: @escaping () -> Void) {
    dismissalWaiters.append(completion)
    guard !dismissingPicker else { return }
    dismissingPicker = true
    let finish = { [self] in
      picker = nil
      dismissingPicker = false
      let callbacks = dismissalWaiters
      dismissalWaiters = []
      callbacks.forEach { $0() }
    }
    if let controller = picker {
      let dismiss = { [self] in
        if let pickerDismisser { pickerDismisser(controller, finish) }
        else if controller.presentingViewController != nil {
          controller.dismiss(animated: false, completion: finish)
        } else { finish() }
      }
      if let camera = controller as? GuidedMenuCamera { camera.shutdown(completion: dismiss) }
      else { dismiss() }
    } else { finish() }
  }

  private func openCamera(id: String, scanner: Bool = false) {
    let expected = operation
    let access = CameraLeaseClient(owner: .menu, coordinator: cameraCoordinator) { [weak self] in
      guard let self, self.operation == expected, !self.finishingCapture else { return }
      self.complete(nil)
    }
    cameraAccess = access
    func permitted() {
      // The permission sheet may be dismissing when its completion runs.
      presentCamera(id: id, scanner: scanner, attempt: 0)
    }
    access.acquire(stop: { [weak self] acknowledge in
      guard let self else { acknowledge(true); return }
      self.dismissPicker { acknowledge(true) }
    }) { [weak self] acquired in
      guard let self, acquired, access.isCurrent else { return }
      switch self.cameraAuthorizationStatus() {
      case .authorized: permitted()
      case .notDetermined:
        self.requestCameraAccess { [weak self] granted in
          DispatchQueue.main.async {
            guard let self, access.isCurrent, self.requestId == id, self.pending != nil else { return }
            if granted { self.presentCamera(id: id, scanner: scanner, attempt: 0) }
            else { self.fail("camera_denied", "未獲相機權限。請到 iPhone 設定的領路通開啟相機，或選取照片。"); access.cancel() }
          }
        }
      case .restricted: self.fail("camera_restricted", "相機受系統限制，可檢查螢幕使用時間或改為選取照片。"); access.cancel()
      default: self.fail("camera_denied", "未獲相機權限。請到 iPhone 設定的領路通開啟相機，或選取照片。"); access.cancel()
      }
    }
  }
  private func presentCamera(id: String, scanner: Bool, attempt: Int) {
    guard requestId == id, pending != nil, picker == nil,
      let access = cameraAccess, access.isCurrent else { return }
    if let cameraPresenter {
      picker = cameraPresenter(scanner)
      if picker == nil { fail("camera_unavailable", "相機未能開啟，請再試或選取照片。"); access.cancel() }
      return
    }
    guard let host = presenter(), host.viewIfLoaded?.window != nil,
          !host.isBeingDismissed, !host.isBeingPresented else {
      if attempt < 10 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
          guard access.isCurrent else { return }
          self?.presentCamera(id: id, scanner: scanner, attempt: attempt + 1)
        }
      } else { fail("no_presenter", "相機未能開啟，請再試或選取菜單照片。"); access.cancel() }
      return
    }
    if guided {
      let vc = GuidedMenuCamera(english: guideEnglish, rate: guideRate)
      vc.onResult = { [weak self, weak vc] result in
        guard let self, let vc, self.picker === vc, self.requestId == id,
              self.cameraAccess?.isCurrent == true else { return }
        switch result {
        case .cancelled: self.cancel()
        case .captured(let image):
          self.finishCameraCapture { self.recognize([image], truncated: false) }
        case .failed:
          self.finishCameraCapture {
            self.fail("guide_failed", "語音取景暫時未能使用，請改用一般拍攝或選取照片。")
          }
        }
      }
      picker = vc
      host.present(vc, animated: true)
    } else if scanner && VNDocumentCameraViewController.isSupported {
      let vc = VNDocumentCameraViewController(); vc.delegate = self
      vc.modalPresentationStyle = .fullScreen; picker = vc
      host.present(vc, animated: true)
    } else {
      guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
        fail("camera_unavailable", "此裝置無可用相機，可選取菜單照片。"); access.cancel(); return
      }
      let vc = UIImagePickerController()
      vc.sourceType = .camera; vc.cameraDevice = .rear
      vc.cameraCaptureMode = .photo; vc.allowsEditing = false
      vc.delegate = self; vc.modalPresentationStyle = .fullScreen; picker = vc
      host.present(vc, animated: true)
    }
  }
  func imagePickerControllerDidCancel(_ controller: UIImagePickerController) {
    guard picker === controller else { return }
    cancel()
  }
  func imagePickerController(_ controller: UIImagePickerController,
      didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
    guard picker === controller else { return }
    let id = requestId
    guard let image = info[.originalImage] as? UIImage else {
      finishCameraCapture {
        self.fail("capture_failed", "未能取得照片，請重拍或選取照片。")
      }; return
    }
    finishCameraCapture { [weak self] in
      guard let self, self.requestId == id, self.pending != nil else { return }
      self.recognize([image], truncated: false)
    }
  }
  private func openLibrary() {
    guard let host = presenter() else { fail("no_presenter", "未能開啟照片選取，請重試。"); return }
    var config = PHPickerConfiguration(); config.filter = .images; config.selectionLimit = 1
    let vc = PHPickerViewController(configuration: config); vc.delegate = self; picker = vc
    host.present(vc, animated: true)
  }
  func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
    guard picker === controller else { return }
    cancel()
  }
  func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError _: Error) {
    guard picker === controller else { return }
    let id = requestId
    let access = cameraAccess
    dismissPicker { [weak self] in
      guard let self, self.requestId == id, self.pending != nil else { return }
      guard access?.isCurrent == true else { return }
      self.presentCamera(id: id, scanner: false, attempt: 0)
    }
  }
  func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
    guard picker === controller else { return }
    let images = (0..<min(scan.pageCount, 3)).map { scan.imageOfPage(at: $0) }
    finishCameraCapture { self.recognize(images, truncated: scan.pageCount > 3) }
  }

  private func finishCameraCapture(_ completion: @escaping () -> Void) {
    guard pending != nil, cameraAccess?.isCurrent == true else { return }
    let expected = operation
    finishingCapture = true
    cameraAccess?.cancel { [weak self] confirmed in
      guard let self else { return }
      guard self.operation == expected, self.pending != nil else { return }
      self.finishingCapture = false
      if confirmed { completion() }
      else { self.fail("camera_stop_unconfirmed", "相機停止尚未確認，請取消後再試。") }
    }
  }
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    guard self.picker === picker else { return }
    picker.dismiss(animated: true); self.picker = nil
    guard let item = results.first else { complete(nil); return }
    let id = requestId
    guard item.itemProvider.canLoadObject(ofClass: UIImage.self) else { fail("image_failed", "未能讀取這張照片，請選另一張。"); return }
    item.itemProvider.loadObject(ofClass: UIImage.self) { [weak self] value, _ in
      DispatchQueue.main.async {
        guard let self, self.requestId == id, self.pending != nil else { return }
        guard let image = value as? UIImage else { self.fail("image_failed", "照片未能載入，若在 iCloud 可先下載再試。"); return }
        if self.pickingFeedbackPhoto {
          let scale = min(1, 768 / max(1, max(image.size.width, image.size.height)))
          let size = CGSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
          let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
          let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
          }
          guard let data = rendered.jpegData(compressionQuality: 0.65), data.count <= 256 * 1024 else {
            self.fail("image_failed", "未能準備附圖。"); return
          }
          self.complete(FlutterStandardTypedData(bytes: data))
          return
        }
        self.recognize([image], truncated: false)
      }
    }
  }
  private func recognize(_ images: [UIImage], truncated: Bool) {
    let id = requestId, general = includeGeneral
    channel.invokeMethod("recognizing", arguments: ["requestId": id])
    work.async { [weak self] in
      guard let self else { return }
      do {
        var all: [[String: Any]] = [], original: [[String: Any]] = []
        var limited = truncated, readingLimited = truncated, menuUnavailable = false
        for (index, image) in images.enumerated() {
          // Draw UIImage to honour EXIF orientation without saving any temporary file.
          let pixelWidth = image.size.width * image.scale
          let pixelHeight = image.size.height * image.scale
          let factor = min(1, 2400 / max(pixelWidth, pixelHeight))
          let size = CGSize(width: max(1, pixelWidth * factor), height: max(1, pixelHeight * factor))
          let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
          let upright = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
          guard let cg = upright.cgImage else { throw NSError(domain: "MenuOCR", code: 1) }
          func read(general: Bool) throws -> [MenuOCRLine] {
            try MenuOCR.recognize(cg, cancelled: {
              var stale = false
              DispatchQueue.main.sync { stale = self.requestId != id || self.pending == nil }
              return stale
            }, publish: { request in
              DispatchQueue.main.sync {
                if self.requestId == id && self.pending != nil { self.textRequest = request }
                else { request.cancel() }
              }
            }, general: general)
          }
          if general {
            let lines = try read(general: true)
            readingLimited = readingLimited || lines.count > 300
            for line in lines.prefix(300) {
              var value = line.map; value["page"] = index + 1; original.append(value)
            }
          }
          let results: [MenuOCRLine]
          do { results = try read(general: false) }
          catch {
            guard general, !(error is CancellationError) else { throw error }
            menuUnavailable = true
            continue
          }
          if results.count > 300 { limited = true }
          for line in results.prefix(300) {
            var value = line.map; value["page"] = index + 1; all.append(value)
          }
        }
        var output: [String: Any] = ["ocrVersion": MenuOCR.version, "lines": all, "pages": images.count, "truncated": limited,
          "warnings": images.contains(where: { min($0.size.width * $0.scale, $0.size.height * $0.scale) < 700 })
            ? ["圖片解像度偏低，密集細字及價錢可能讀錯；建議近距離分區重拍。"] : []]
        if general {
          output["readingLines"] = original
          output["readingLimited"] = readingLimited
          output["menuUnavailable"] = menuUnavailable
        }
        let reply = output
        DispatchQueue.main.async { if self.requestId == id { self.complete(reply) } }
      } catch {
        DispatchQueue.main.async { if self.requestId == id { self.fail("ocr_failed", "未能辨識照片，請保持文字清晰、減少反光後重拍。") } }
      }
    }
  }

  private func authorizeSpeech(id: String, allowNetwork: Bool) {
    guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-HK")), recognizer.isAvailable else {
      fail("speech_unavailable", "粵語語音辨識暫時不可用，可用文字搜尋。"); return
    }
    if !allowNetwork && !recognizer.supportsOnDeviceRecognition {
      fail("offline_speech_unavailable", "此裝置未提供離線粵語辨識。可選 Apple 線上語音服務，或用文字搜尋。"); return
    }
    SFSpeechRecognizer.requestAuthorization { [weak self] status in
      DispatchQueue.main.async {
        guard let self, self.requestId == id else { return }
        guard status == .authorized else { self.fail("speech_denied", "未獲語音辨識權限，可在設定開啟或改用文字搜尋。"); return }
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
          DispatchQueue.main.async {
            guard self.requestId == id else { return }
            guard granted else { self.fail("microphone_denied", "未獲咪高峰權限，可在設定開啟或改用文字搜尋。"); return }
            self.startSpeech(recognizer, id: id, allowNetwork: allowNetwork)
          }
        }
      }
    }
  }
  private func speechPhase(_ phase: String) {
    channel.invokeMethod("speechPhase", arguments: ["requestId": requestId, "phase": phase])
  }
  private func speechComplete() {
    let outcome = partial.isEmpty ? (timedOut ? "timeout" : "noSpeech") : "finalText"
    complete(["outcome": outcome, "text": partial])
  }
  private func startSpeech(_ recognizer: SFSpeechRecognizer, id: String, allowNetwork: Bool) {
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
      try session.setActive(true)
      self.recognizer = recognizer
      let request = SFSpeechAudioBufferRecognitionRequest()
      request.shouldReportPartialResults = true
      request.requiresOnDeviceRecognition = !allowNetwork
      request.taskHint = .search
      request.contextualStrings = ["我想食", "我想飲", "我想去", "帶我去"]
      speechRequest = request; partial = ""; recording = true; finishing = false
      heardVoice = false; voicedDuration = 0; timedOut = false
      let node = engine.inputNode; let format = node.outputFormat(forBus: 0)
      guard format.channelCount > 0, format.sampleRate > 0 else { throw NSError(domain: "MenuMic", code: 1) }
      speechTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
        DispatchQueue.main.async {
          guard let self, self.requestId == id else { return }
          if let result {
            let next = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            // Empty final updates must never discard a usable partial transcript.
            if !next.isEmpty {
              self.partial = next
              self.channel.invokeMethod("speechPartial", arguments: ["requestId": id, "text": next])
            }
            if result.isFinal { self.speechComplete(); return }
          }
          if error != nil {
            if !self.partial.isEmpty || self.finishing { self.speechComplete() }
            else { self.fail("speech_failed", "未聽清楚，請重試或輸入搜尋文字。") }
          }
        }
      }
      node.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
        request.append(buffer)
        // Measure actual audio rather than gaps between transcription callbacks.
        // A short run above -42 dBFS filters single clicks; device/noise calibration
        // remains part of phone acceptance. No audio is saved.
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        var energy: Float = 0
        for index in 0..<Int(buffer.frameLength) { energy += samples[index] * samples[index] }
        let level = 10 * log10(max(energy / Float(buffer.frameLength), 1e-12))
        let duration = Double(buffer.frameLength) / buffer.format.sampleRate
        let timestamp = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async {
          guard let self, self.requestId == id, !self.finishing else { return }
          if level > -42 {
            self.voicedDuration += duration
            self.lastVoiceAt = timestamp
            if self.voicedDuration >= 0.18 { self.heardVoice = true }
          } else if !self.heardVoice { self.voicedDuration = 0 }
        }
      }
      tapped = true; engine.prepare(); try engine.start()
      startedAt = ProcessInfo.processInfo.systemUptime; lastVoiceAt = startedAt
      speechPhase("listening")
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      speechTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
        guard let self, self.requestId == id, !self.finishing else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - self.startedAt >= 20 {
          self.timedOut = true; self.finishSpeech()
        } else if self.heardVoice && now - self.lastVoiceAt >= 2.2 {
          self.finishSpeech()
        } else if !self.heardVoice && now - self.startedAt >= 8 {
          self.finishSpeech()
        }
      }
    } catch { fail("recording_failed", "未能開始錄音，請檢查咪高峰或重試。") }
  }
  private func finishSpeech() {
    guard recording, !finishing else { return }
    finishing = true; speechTimer?.invalidate(); speechTimer = nil
    speechPhase("finishing")
    engine.stop(); if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
    speechRequest?.endAudio()
    let id = requestId
    // Keep the recognition task alive for delayed final words after endAudio.
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      guard let self, self.requestId == id, self.pending != nil else { return }
      self.timedOut = true
      self.speechComplete()
    }
  }
  private func cleanupSpeech() {
    speechTimer?.invalidate(); speechTimer = nil
    if recording {
      engine.stop(); if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
      if !finishing { speechRequest?.endAudio() }
      speechTask?.cancel(); speechTask = nil; speechRequest = nil
      let session = AVAudioSession.sharedInstance()
      try? session.setActive(false, options: .notifyOthersOnDeactivation)
      // Restore before returning the Flutter result, for both TTS and VoiceOver.
      try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
    }
    recording = false; finishing = false; recognizer = nil
  }
}
