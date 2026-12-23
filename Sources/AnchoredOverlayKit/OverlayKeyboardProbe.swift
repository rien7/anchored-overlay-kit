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
    guard self.window !== window || view.superview !== window else { return }
    remove()
    window.insertSubview(view, at: 0)
    constraints = [
      view.leadingAnchor.constraint(equalTo: window.leadingAnchor),
      view.widthAnchor.constraint(equalToConstant: 1),
      view.heightAnchor.constraint(equalToConstant: 1),
      view.bottomAnchor.constraint(equalTo: window.keyboardLayoutGuide.topAnchor),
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
    guard view.window != nil, view.layer.animationKeys()?.isEmpty == false,
          let presentation = view.layer.presentation() else { return nil }
    let now = presentation.frame.maxY
    let end = view.frame.maxY
    guard now.isFinite, end.isFinite, abs(end - now) > 0.5 else { return nil }
    return (now, end)
  }
}
