import UIKit

/// Reads where the keyboard is on screen while it moves. A 1 pt view pinned to the window's
/// keyboard layout guide is laid out inside UIKit's keyboard animation, so its presentation
/// layer travels on the keyboard's own curve; reading it each frame needs no private API.
@MainActor final class OverlayKeyboardProbe {
  private let view = UIView()
  private weak var window: UIWindow?
  private var constraints: [NSLayoutConstraint] = []

  init() {
    view.isUserInteractionEnabled = false
    view.accessibilityElementsHidden = true
    view.alpha = 0
    view.translatesAutoresizingMaskIntoConstraints = false
  }

  func install(in window: UIWindow) {
    // The root view's guide is the one apps (and the keyboard host) already track; fall back to
    // the window's own.
    let host: UIView = window.rootViewController?.viewIfLoaded ?? window
    guard self.window !== window || view.superview !== host else { return }
    remove()
    host.insertSubview(view, at: 0)
    constraints = [
      view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
      view.widthAnchor.constraint(equalToConstant: 1),
      view.heightAnchor.constraint(equalToConstant: 1),
      view.bottomAnchor.constraint(equalTo: host.keyboardLayoutGuide.topAnchor),
    ]
    NSLayoutConstraint.activate(constraints)
    self.window = window
  }

  func remove() {
    NSLayoutConstraint.deactivate(constraints)
    constraints = []
    view.removeFromSuperview()
    window = nil
  }

  /// The keyboard top (window coordinates) now and at the end of its current animation;
  /// nil when the keyboard is not animating.
  var flight: (now: CGFloat, end: CGFloat)? {
    guard let window = view.window, view.layer.animationKeys()?.isEmpty == false,
          let presentation = view.layer.presentation(), let superlayer = view.layer.superlayer else { return nil }
    // Window coordinates (the probe may sit in the root view).
    let now = superlayer.convert(presentation.frame, to: window.layer).maxY
    let end = view.convert(view.bounds, to: window).maxY
    guard now.isFinite, end.isFinite, abs(end - now) > 0.5 else { return nil }
    return (now, end)
  }

  /// Diagnostics for the trace.
  var state: String {
    guard let window = view.window else { return "probe off-window" }
    let model = Int(view.convert(view.bounds, to: window).maxY)
    let shown = view.layer.presentation().map { Int(view.layer.superlayer?.convert($0.frame, to: window.layer).maxY ?? -1) } ?? -1
    return "probe \(model)/\(shown) anim \(view.layer.animationKeys()?.count ?? 0)"
  }
}
