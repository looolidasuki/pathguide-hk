import Foundation
import CoreGraphics

/// Coordinates are fractions of the unmirrored upright image, measured from
/// the top left. Visible lines cannot establish that an entire page is present.
struct MenuFraming {
  enum Cue: Equatable {
    case looking, noText, left, right, up, down, farther, closer, steady, centered, stale

    func message(english: Bool) -> String {
      let pair: (String, String)
      switch self {
      case .looking: pair = ("請直放手機，將後置鏡頭對住文字。", "Hold your phone upright. Aim the rear camera at the text.")
      case .noText: pair = ("未見到文字。請檢查光線同鏡頭有冇遮擋。", "No text detected. Check the light and uncover the camera.")
      case .left: pair = ("鏡頭向左移少少。", "Move the camera slightly left.")
      case .right: pair = ("鏡頭向右移少少。", "Move the camera slightly right.")
      case .up: pair = ("鏡頭向上移少少。", "Move the camera slightly up.")
      case .down: pair = ("鏡頭向下移少少。", "Move the camera slightly down.")
      case .farther: pair = ("文字貼近兩邊，請將鏡頭移遠少少。", "Text is near opposite edges. Move the camera farther away.")
      case .closer: pair = ("文字太細，請將鏡頭移近少少。", "Text is small. Move the camera closer.")
      case .steady: pair = ("請保持手機平穩。", "Hold the phone steady.")
      case .centered: pair = ("見到嘅文字已對準，可以按拍攝。", "Visible text is centered. Tap Capture when ready.")
      case .stale: pair = ("暫時未能更新取景。可手動拍攝，或取消再試。", "Framing is unavailable. Capture manually or cancel and retry.")
      }
      return english ? pair.1 : pair.0
    }
  }

  static let freshness = 2.0
  private var lastSample: Double?
  private var previous: CGRect?
  private var candidate: Cue?
  private(set) var cue = Cue.looking

  private static func classify(_ box: CGRect) -> Cue {
    let l = box.minX < 0.055, r = box.maxX > 0.945
    let t = box.minY < 0.055, b = box.maxY > 0.945
    if (l && r) || (t && b) { return .farther }
    if l { return .left }
    if r { return .right }
    if t { return .up }
    if b { return .down }
    let dx = box.midX - 0.5, dy = box.midY - 0.5
    if abs(dx) > 0.16 && abs(dx) >= abs(dy) { return dx < 0 ? .left : .right }
    if abs(dy) > 0.16 { return dy < 0 ? .up : .down }
    if box.width < 0.26 && box.height < 0.12 { return .closer }
    return .centered
  }

  mutating func observe(boxes: [CGRect], captured: Double, now: Double) {
    guard captured.isFinite, now.isFinite, captured <= now, now - captured <= Self.freshness,
          lastSample.map({ captured > $0 }) ?? true else { return }
    expire(now: now)
    lastSample = captured
    let valid = boxes.filter { box in
      !box.isNull && !box.isEmpty && box.minX >= 0 && box.minY >= 0 &&
        box.maxX <= 1 && box.maxY <= 1 && box.width > 0 && box.height > 0
    }
    let bounds = valid.reduce(CGRect.null) { $0.union($1) }
    let next: Cue = bounds.isNull ? .noText : Self.classify(bounds)
    let stable = previous.map {
      abs($0.midX - bounds.midX) < 0.055 && abs($0.midY - bounds.midY) < 0.055 &&
        abs($0.width - bounds.width) < 0.10 && abs($0.height - bounds.height) < 0.10
    } ?? false
    if candidate == next {
      cue = next == .centered && !stable ? .steady : next
    } else {
      // Immediately withdraw a contradicted instruction, then wait for a
      // second independent observation before announcing its replacement.
      cue = .looking
    }
    previous = bounds.isNull ? nil : bounds
    candidate = next
  }

  mutating func expire(now: Double, started: Double? = nil) {
    guard let time = lastSample ?? started, now - time > Self.freshness else { return }
    previous = nil
    candidate = nil
    cue = .stale
  }
}

/// Poll the current hint instead of enqueueing speech for past frames.
struct MenuHintSpeech {
  private var spokenAt = -Double.infinity
  private var last: MenuFraming.Cue?

  mutating func shouldSpeak(_ cue: MenuFraming.Cue, now: Double, force: Bool = false) -> Bool {
    if !force {
      if cue == .looking && last != nil {
        // A change interrupted the old instruction. Allow it again if it
        // becomes reliable, without repeating the initial prompt on each move.
        last = .looking
        return false
      }
      guard last != cue, now - spokenAt >= 2.5 else { return false }
    }
    last = cue
    spokenAt = now
    return true
  }
}
