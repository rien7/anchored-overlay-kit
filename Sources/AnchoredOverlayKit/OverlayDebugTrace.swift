import OSLog
import UIKit

/// Diagnostics for `AnchoredOverlayController.debugTrace`. Two labels show the same frame number:
/// one in the source (app) window, one in the keyboard host window. In a screen recording, frames
/// where they differ are frames where the two windows were not updated together.
@MainActor final class OverlayDebugTrace {
  private static let log = Logger(subsystem: "anchored-overlay-kit", category: "trace")
  private let appLabel = OverlayDebugTrace.makeLabel(.systemGreen)
  private let keyboardLabel = OverlayDebugTrace.makeLabel(.systemOrange)
  private var frame = 0
  private var events: [String] = []

  private static func makeLabel(_ color: UIColor) -> UILabel {
    let label = UILabel()
    label.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
    label.textColor = color
    label.backgroundColor = UIColor.black.withAlphaComponent(0.75)
    label.numberOfLines = 0
    label.isUserInteractionEnabled = false
    label.accessibilityElementsHidden = true
    return label
  }

  func event(_ text: String) {
    events.append("\(frame) \(text)")
    if events.count > 4 { events.removeFirst(events.count - 4) }
    Self.log.notice("f\(self.frame, privacy: .public) t=\(CACurrentMediaTime(), privacy: .public) \(text, privacy: .public)")
  }

  func tick(source: UIWindow, keyboardWindow: UIWindow?, state: String) {
    frame += 1
    let top = source.safeAreaInsets.top
    appLabel.text = "APP f\(frame) \(state)\n" + events.joined(separator: "\n")
    place(appLabel, in: source, origin: CGPoint(x: 4, y: top))
    if let keyboardWindow {
      keyboardLabel.text = "KB f\(frame)"
      let x = min(source.bounds.width - 70, 4 + appLabel.bounds.width + 6)
      place(keyboardLabel, in: keyboardWindow, origin: CGPoint(x: x, y: top))
    } else {
      keyboardLabel.removeFromSuperview()
    }
  }

  private func place(_ label: UILabel, in window: UIWindow, origin: CGPoint) {
    // Add once; never reorder. Reordering every frame fought the overlay's keep-on-top check in
    // the keyboard window and itself cost frames.
    if label.superview !== window { window.addSubview(label) }
    let size = label.sizeThatFits(CGSize(width: window.bounds.width * 0.62, height: .greatestFiniteMagnitude))
    UIView.performWithoutAnimation { label.frame = CGRect(origin: origin, size: size) }
  }

  func tearDown() {
    appLabel.removeFromSuperview()
    keyboardLabel.removeFromSuperview()
  }
}
