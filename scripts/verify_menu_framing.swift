import Foundation
import CoreGraphics

@main
enum VerifyMenuFraming {
  static func main() {
    let center = CGRect(x: 0.2, y: 0.3, width: 0.6, height: 0.4)
    let cases: [([CGRect], MenuFraming.Cue)] = [
      ([], .noText), ([CGRect.null, .zero], .noText),
      ([CGRect(x: 0.02, y: 0.3, width: 0.7, height: 0.3)], .left),
      ([CGRect(x: 0.3, y: 0.3, width: 0.68, height: 0.3)], .right),
      ([CGRect(x: 0.3, y: 0.02, width: 0.4, height: 0.3)], .up),
      ([CGRect(x: 0.3, y: 0.7, width: 0.4, height: 0.28)], .down),
      ([CGRect(x: 0.02, y: 0.2, width: 0.25, height: 0.2),
        CGRect(x: 0.7, y: 0.6, width: 0.28, height: 0.1)], .farther),
      ([CGRect(x: 0.43, y: 0.46, width: 0.14, height: 0.08)], .closer),
      ([center], .centered),
    ]
    for (boxes, expected) in cases {
      var f = MenuFraming()
      f.observe(boxes: boxes, captured: 1, now: 1.1)
      f.observe(boxes: boxes, captured: 1, now: 1.2)
      precondition(f.cue == .looking)
      f.observe(boxes: boxes, captured: 1.5, now: 1.6)
      precondition(f.cue == expected)
      precondition(f.cue.message(english: true) != f.cue.message(english: false))
      f.expire(now: 3.6)
      precondition(f.cue == .stale)
      f.observe(boxes: boxes, captured: 1.55, now: 3.7)
      precondition(f.cue == .stale)
      f.observe(boxes: boxes, captured: 4, now: 4)
      precondition(f.cue == .looking)
    }
    var f = MenuFraming()
    f.observe(boxes: [center], captured: 1, now: 1)
    f.observe(boxes: [center.offsetBy(dx: 0.1, dy: 0)], captured: 2, now: 2)
    precondition(f.cue == .steady)
    f.observe(boxes: [center.offsetBy(dx: 0.1, dy: 0)], captured: 3, now: 3)
    precondition(f.cue == .centered)
    f.observe(boxes: [], captured: 4, now: 4)
    precondition(f.cue == .looking)
    var stalled = MenuFraming()
    stalled.expire(now: 3, started: 0)
    precondition(stalled.cue == .stale)
    stalled.observe(boxes: [center], captured: .nan, now: 3)
    stalled.observe(boxes: [center], captured: 4, now: 3)
    precondition(stalled.cue == .stale)
    var speech = MenuHintSpeech()
    precondition(speech.shouldSpeak(.looking, now: 0))
    precondition(!speech.shouldSpeak(.left, now: 1))
    precondition(speech.shouldSpeak(.right, now: 2.5))
    precondition(!speech.shouldSpeak(.right, now: 6))
    precondition(speech.shouldSpeak(.right, now: 6, force: true))
    precondition(!speech.shouldSpeak(.looking, now: 7))
    precondition(speech.shouldSpeak(.right, now: 9))
    precondition(speech.shouldSpeak(.stale, now: 12))
    print("Menu framing checks passed: direction, distance, motion, expiry, recovery and speech timing")
  }
}
