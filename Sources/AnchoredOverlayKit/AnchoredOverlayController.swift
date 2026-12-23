import UIKit

/// Actual placement, not a promise that the current OS exposes a keyboard host.
public enum OverlayPlacement: String, Sendable {
  case overKeyboard, aboveKeyboard, inAppWindow
}

public enum OverlayPresentationResult: Equatable, Sendable {
  case presented, anchorUnavailable, inactiveScene, superseded, unavailable
}

public enum OverlayDismissalResult: Equatable, Sendable {
  case dismissed, superseded, cancelled, notPresented
}

public enum OverlayDestinationVisibility: Sendable { case unchanged, hideDuringTransition }

/// A scene-bound transient surface. The caller owns content and business actions.
/// Initialize before editing begins so keyboard-window notifications are observed.
@MainActor public final class AnchoredOverlayController: NSObject {
  public private(set) var placement: OverlayPlacement?
  public var isPresented: Bool { surface != nil }
  public private(set) var placementState: OverlayPlacementState?
  public var onPlacementChange: ((OverlayPlacementState) -> Void)?
  public var onDismiss: (() -> Void)?
  public var anchorTransition: OverlayAnchorTransition = .none
  /// Geometry motion for presentation, page changes and dismissal.
  public var spring: OverlaySpringParameters = .smooth
  private var anchorAlpha: CGFloat?
  /// Resolved destination in source-window coordinates, not the animated frame.
  public private(set) var resolvedFrame: CGRect?
  /// Coalesced after layout, useful for RN/native text measurement at the final
  /// width. Stale notifications are discarded when the presentation changes.
  public var onLayout: ((CGRect) -> Void)?
  private weak var anchor: UIView?
  private weak var source: UIWindow?
  private var surface: OverlaySurface?
  private var contentController: UIViewController?
  private var shield: UIControl?
  private var layout = OverlayLayout(width: .fixed(280), height: .fixed(168))
  private var appearance = OverlayAppearance.standard
  private let cornerReference = OverlayCornerReference()
  private var layoutRevision = 0
  private var expansionTop: CGFloat?
  private var measuredWidth: CGFloat = -1
  private var measuredHeight: CGFloat = 0
  private var measurementDirty = true
  private var motion: [OverlaySpring] = []
  private var target: [CGFloat] = []
  private var lastTick: CFTimeInterval = 0
  private var motionFrameRateRange = CAFrameRateRange.default
  private var closeCompletions: [(OverlayDismissalResult) -> Void] = []
  private var dismissalResult = OverlayDismissalResult.dismissed
  private var refreshNeeded = true
  private var geometrySnapshot: GeometrySnapshot?
  private var finishingGeneration = 0
  private var displayLink: CADisplayLink?
  private var closing = false
  private weak var closingDestination: UIView?
  private var followsClosingDestination = false
  private var closingCornerRadius: CGFloat = 8
  private var restoreDestination: (() -> Void)?
  private var continuation: OverlayContinuation?
  private var generation = 0
  private weak var editor: UIResponder?
  private weak var editorReturnFocus: UIResponder?
  private var editorFocusPending = false
  private var editorSavedOverlap: Bool?
  /// Leaving the keyboard window waits until the panel is clear of the keyboard and nearly at rest:
  /// moving glass between windows mid-motion costs frames and would cover the panel.
  private var rehostPending = false
  private var rehostReady = false
  /// Diagnostics only (`debugTrace`): per-frame counters drawn in the app and keyboard windows.
  private var trace: OverlayDebugTrace?
  /// Diagnostics, default off. Draws two frame counters (app window, keyboard window) with the
  /// panel's host, placement and recent events (focus timing, main-thread stalls, window moves),
  /// and logs the events (subsystem "anchored-overlay-kit", category "trace"). For diagnosing
  /// presentation glitches from a screen recording; it costs frames itself, so never ship it on.
  public static var debugTrace = false
  /// Adds a caller event to the trace (no-op when `debugTrace` is off).
  public func traceEvent(_ text: String) { trace?.event(text) }
  private let host = KeyboardOverlayHost.shared
  /// Opt-in (default off): while the keyboard animates, per-frame geometry follows its on-screen
  /// progress instead of the spring, so a panel docked on the keyboard, or anchored to a view that
  /// moves with it, travels and lands with it. To read that progress the controller adds a 1 pt
  /// invisible view to the source window's root view, pinned to its keyboard layout guide, for
  /// as long as the overlay is presented. Not needed for `beginEditing` / `endEditing` on iOS 26
  /// and later, which commit their motion to Core Animation on the keyboard's own curve.
  public var followsKeyboardAnimation = false {
    didSet {
      guard followsKeyboardAnimation != oldValue else { return }
      if followsKeyboardAnimation, surface != nil, let source { keyboardProbe.install(in: source) }
      if !followsKeyboardAnimation { keyboardProbe.remove(); ride = nil }
    }
  }
  private let keyboardProbe = OverlayKeyboardProbe()
  private struct KeyboardRide { var from: [CGFloat]; var to: [CGFloat]; var start: CGFloat; var end: CGFloat }
  private var ride: KeyboardRide?
  private var traceProbeFrames = 0
  /// Geometry handed to Core Animation for an editing transition (see `commitEditingMotion`).
  private var committedGoal: [CGFloat]?
  private var committedGeneration = 0

  public override init() {
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(sceneDeactivated), name: UIScene.willDeactivateNotification, object: nil)
  }

  isolated deinit {
    continuation?.cancel()
    restoreDestination?()
    displayLink?.invalidate()
    restoreAnchor()
    cornerReference.removeFromSuperview()
    surface?.removeFromSuperview()
    contentController = nil
    shield?.removeFromSuperview()
    keyboardProbe.remove()
    trace?.tearDown()
    (surface?.content as? OverlayPresentationLifecycle)?.overlayDidDismiss()
    NotificationCenter.default.removeObserver(self)
    for completion in closeCompletions { completion(.cancelled) }
  }

  /// Fixed-size convenience with the same system appearance as dynamic overlays.
  /// Pass .transparent when content intentionally supplies its own background.
  @discardableResult public func present(content: UIView, anchoredTo anchor: UIView, preferredSize: CGSize,
                      appearance: OverlayAppearance = .standard, dismissLabel: String, allowsKeyboardOverlap: Bool = true) -> OverlayPresentationResult {
    present(content: content, anchoredTo: anchor,
            layout: OverlayLayout(width: .fixed(preferredSize.width), height: .fixed(preferredSize.height)),
            appearance: appearance, dismissLabel: dismissLabel, allowsKeyboardOverlap: allowsKeyboardOverlap)
  }

  @discardableResult public func present(content: UIView, anchoredTo anchor: UIView, layout: OverlayLayout,
                      appearance: OverlayAppearance = .standard,
                      dismissLabel: String, allowsKeyboardOverlap: Bool = true) -> OverlayPresentationResult {
    continuation?.cancel()
    guard let window = anchor.window, !window.isHidden, !anchor.isHidden else { return .anchorUnavailable }
    guard window.windowScene?.activationState == .foregroundActive else { return .inactiveScene }
    let expectedGeneration = generation + (surface != nil && !closing ? 1 : 0)
    dismissWithResult(animated: false, reason: .superseded)
    guard generation == expectedGeneration else { return .superseded }
    guard anchor.window === window else { return .anchorUnavailable }
    generation += 1
    self.anchor = anchor
    if anchorTransition == .fade { anchorAlpha = anchor.alpha }
    source = window
    expansionTop = nil
    self.layout = layout
    self.appearance = appearance
    measurementDirty = true
    measuredWidth = -1
    closing = false
    let view = OverlaySurface(content: content, appearance: appearance, dismissLabel: dismissLabel) { [weak self] in self?.dismiss() }
    view.allowsKeyboardOverlap = allowsKeyboardOverlap
    if let dim = appearance.dim { view.dim.backgroundColor = dim }
    surface = view
    // Content can move into the keyboard window without losing its controller
    // responder chain. UIKit menus need an owning controller to present. Do not
    // parent this to the app controller: its view may be in a different window,
    // which violates UIKit containment. The overlay owns this window-local root.
    let controller = UIViewController()
    controller.definesPresentationContext = true
    controller.view = view
    contentController = controller
    if Self.debugTrace { trace = trace ?? OverlayDebugTrace(); trace?.event("present") }
    if followsKeyboardAnimation { keyboardProbe.install(in: window) }
    refresh()
    guard surface === view else { return .unavailable }
    let origin = anchor.convert(anchor.bounds, to: window)
    let initial = UIAccessibility.isReduceMotionEnabled ? view.menuFrame : origin
    motion = values(initial, radius: min(origin.width, origin.height) / 2, alpha: 0).map { OverlaySpring(value: $0) }
    if UIAccessibility.isReduceMotionEnabled {
      for index in motion.indices where index != 5 { motion[index].value = target[index] }
    }
    applyMotion()
    lastTick = 0
    let link = CADisplayLink(target: OverlayTick(self), selector: #selector(OverlayTick.tick(_:)))
    let maximumFPS = Float(window.screen.maximumFramesPerSecond)
    motionFrameRateRange = CAFrameRateRange(minimum: min(60, maximumFPS), maximum: maximumFPS, preferred: maximumFPS)
    link.preferredFrameRateRange = motionFrameRateRange
    link.add(to: .main, forMode: .common)
    displayLink = link
    UIAccessibility.post(notification: .screenChanged, argument: content)
    return .presented
  }

  /// Preserves the mounted content, editing state and spring velocity.
  public func updateLayout(_ layout: OverlayLayout, transition: OverlayTransition = .spring) {
    guard surface != nil, !closing else { return }
    if self.layout.position != layout.position { expansionTop = resolvedFrame?.minY }
    self.layout = layout
    measurementDirty = true
    requestRefresh(transition: transition)
  }

  /// Atomic page update: geometry, corners and background share one destination.
  public func update(layout: OverlayLayout, appearance: OverlayAppearance,
                     allowsKeyboardOverlap: Bool? = nil, transition: OverlayTransition = .spring) {
    guard surface != nil, !closing else { return }
    if self.layout.position != layout.position { expansionTop = resolvedFrame?.minY }
    self.layout = layout
    if let allowsKeyboardOverlap { surface?.allowsKeyboardOverlap = allowsKeyboardOverlap }
    if !self.appearance.background.matches(appearance.background) {
      surface?.panel.setBackground(appearance.background, animated: transition == .spring)
      if motion.count == Self.components { motion[8] = OverlaySpring(value: transition == .immediate ? 1 : 0) }
    }
    // Keep the last color so a removed scrim fades out instead of vanishing.
    if let dim = appearance.dim { surface?.dim.backgroundColor = dim }
    self.appearance = appearance
    measurementDirty = true
    requestRefresh(transition: transition)
  }

  /// True between `beginEditing` and `endEditing` (or the close that ends it).
  public var isEditing: Bool { editorSavedOverlap != nil }

  /// Edit inside the panel, e.g. a search field. The panel moves to `layout` above the
  /// keyboard (keyboard overlap is off while editing), and `responder` becomes first
  /// responder once the surface is in the app window. A panel hosted over a visible keyboard finishes its motion there first, so
  /// the move is never covered or interrupted by the window change and focus transfer.
  /// `returningFocusTo` gets focus back when editing ends or the overlay closes, keeping
  /// the keyboard up for that editor; without it, the field resigns.
  public func beginEditing(_ responder: UIResponder, layout: OverlayLayout, appearance: OverlayAppearance? = nil,
                           returningFocusTo returnFocus: UIResponder? = nil, transition: OverlayTransition = .spring) {
    guard let view = surface, !closing else { return }
    if editorSavedOverlap == nil { editorSavedOverlap = view.allowsKeyboardOverlap }
    editor = responder
    editorReturnFocus = returnFocus
    editorFocusPending = true
    trace?.event("beginEditing")
    if let appearance {
      update(layout: layout, appearance: appearance, allowsKeyboardOverlap: false, transition: transition)
    } else {
      view.allowsKeyboardOverlap = false
      updateLayout(layout, transition: transition)
    }
    // In the app window already: focus now, so a keyboard it raises shapes this motion.
    focusEditorIfReady()
    if transition == .spring { commitEditingMotion() }
  }

  /// Hands focus back (see `beginEditing`), restores the keyboard policy and moves to `layout`.
  public func endEditing(layout: OverlayLayout, appearance: OverlayAppearance? = nil,
                         transition: OverlayTransition = .spring) {
    guard surface != nil, !closing, isEditing else { return }
    trace?.event("endEditing")
    stopEditing()
    if let appearance { update(layout: layout, appearance: appearance, transition: transition) }
    else { updateLayout(layout, transition: transition) }
    if transition == .spring { commitEditingMotion() }
  }

  /// Restores focus and the keyboard policy without moving the panel.
  func stopEditing() {
    guard isEditing else { return }
    let responder = editor
    let returnFocus = editorReturnFocus
    editor = nil; editorReturnFocus = nil; editorFocusPending = false
    if let overlap = editorSavedOverlap { surface?.allowsKeyboardOverlap = overlap }
    editorSavedOverlap = nil
    // Transfer first responder directly so a shared keyboard stays up between editors.
    guard let responder, responder.isFirstResponder else { trace?.event("stopEditing (no focus)"); return }
    let start = CACurrentMediaTime()
    if let returnFocus, returnFocus.becomeFirstResponder() {
      trace?.event("focus returned \(Int((CACurrentMediaTime() - start) * 1000))ms")
      return
    }
    responder.resignFirstResponder()
    trace?.event("editor resigned \(Int((CACurrentMediaTime() - start) * 1000))ms")
  }

  private func focusEditorIfReady() {
    guard editorFocusPending, !closing, !rehostPending, let view = surface, let source,
          view.superview === source, let editor else { return }
    editorFocusPending = false
    let start = CACurrentMediaTime()
    if !editor.isFirstResponder {
      let focused = editor.becomeFirstResponder()
      trace?.event("focus editor \(focused ? "ok" : "failed") \(Int((CACurrentMediaTime() - start) * 1000))ms")
    }
  }

  public func invalidateContentSize(transition: OverlayTransition = .spring) {
    guard surface != nil, !closing else { return }
    measurementDirty = true
    requestRefresh(transition: transition)
  }

  private func restoreAnchor() {
    if let anchorAlpha { anchor?.alpha = anchorAlpha }
    anchorAlpha = nil
  }

  func owns(content: UIView) -> Bool { surface?.content === content }

  func canUpdate(content: UIView) -> Bool { owns(content: content) && !closing }

  func updateKeyboardPolicy(allowsOverlap: Bool) {
    surface?.allowsKeyboardOverlap = allowsOverlap
    requestRefresh()
  }

  public func updateAppearance(_ appearance: OverlayAppearance, transition: OverlayTransition = .spring) {
    guard surface != nil, !closing else { return }
    if !self.appearance.background.matches(appearance.background) {
      surface?.panel.setBackground(appearance.background, animated: transition == .spring)
      if motion.count == Self.components { motion[8] = OverlaySpring(value: transition == .immediate ? 1 : 0) }
    }
    if let dim = appearance.dim { surface?.dim.backgroundColor = dim }
    self.appearance = appearance
    requestRefresh(transition: transition)
  }

  /// Runs after cleanup unless a newer presentation supersedes this dismissal.
  /// Repeated calls join the same close operation. Use dismissWithResult to observe cancellation.
  public func dismiss(animated: Bool = true, completion: (() -> Void)? = nil) {
    continuation?.cancel()
    dismissWithResult(animated: animated) { result in
      if result == .dismissed || result == .notPresented { completion?() }
    }
  }

  public func dismissWithResult(animated: Bool = true,
                                completion: @escaping (OverlayDismissalResult) -> Void) {
    continuation?.cancel()
    dismissWithResult(animated: animated, reason: .dismissed, completion: completion)
  }

  /// Closes into a caller-owned destination using a transient visual representation.
  /// The representation must be detached and lay itself out within its bounds.
  /// Business state must already belong to the caller before starting this transition.
  /// Follows destination layout changes until completion. Missing/offscreen
  /// destinations and Reduce Motion use an in-place fade.
  /// Completion follows the same cancellation/replacement rules as dismissWithResult.
  public func dismiss(to destination: UIView?, representation: UIView, cornerRadius: CGFloat = 8,
                      destinationVisibility: OverlayDestinationVisibility = .unchanged,
                      completion: @escaping (OverlayDismissalResult) -> Void) {
    guard let view = surface, !closing else {
      dismissWithResult(animated: true, completion: completion)
      return
    }
    if destinationVisibility == .hideDuringTransition, let destination {
      let alpha = destination === anchor ? (anchorAlpha ?? destination.alpha) : destination.alpha
      destination.alpha = 0
      restoreDestination = { [weak destination] in destination?.alpha = alpha }
    }
    view.panel.setClosingRepresentation(representation)
    view.isUserInteractionEnabled = false
    // Enter the standard close lifecycle first; only its geometry destination differs.
    dismissWithResult(animated: true, completion: completion)
    guard closing, motion.count == Self.components else { return }
    closingDestination = destination
    closingCornerRadius = max(0, cornerRadius)
    followsClosingDestination = true
    updateClosingDestination()
  }

  private func updateClosingDestination() {
    guard followsClosingDestination else { return }
    if !UIAccessibility.isReduceMotionEnabled, let destination = closingDestination, let source,
       destination.window?.windowScene === source.windowScene, !destination.isHidden,
       destination.bounds.width > 0, destination.bounds.height > 0 {
      let rect = destination.convert(destination.bounds, to: source)
      if source.bounds.contains(rect), rect.width.isFinite, rect.height.isFinite {
        target = values(rect, radius: closingCornerRadius, alpha: 1)
        return
      }
    }
    // Once the target disappears, finish fading without resurrecting the transition.
    followsClosingDestination = false
    closingDestination = nil
    target = motion.map(\.value)
    target[5] = 0
  }

  /// Owner teardown cancels pending actions and immediately removes both shields.
  public func cancel() {
    continuation?.cancel()
    dismissWithResult(animated: false, reason: .cancelled)
  }

  /// Dismisses before invoking system UI. Only the original owner/scene may resume.
  /// Call complete once the operation finishes; false means an external app failed
  /// to open, so waiting for reactivation is unnecessary. New present/cancel/dismiss
  /// invalidates the operation. Captures in validate/resume should be weak.
  @discardableResult public func performExternalInteraction(
      from presenter: UIViewController, interaction: OverlayExternalInteraction = .inApp,
      isValid: @escaping () -> Bool, operation: @escaping (UIViewController, @escaping @MainActor (Bool) -> Void) -> Void,
      resume: @escaping () -> Void) -> Bool {
    guard continuation == nil, let anchor, let source, !closing,
          presenter.viewIfLoaded?.window === source else { return false }
    let request = OverlayContinuation(anchor: anchor, presenter: presenter, interaction: interaction,
                                      validate: isValid, resume: resume)
    continuation = request
    request.onFinish = { [weak self, weak request] in
      guard let self, self.continuation === request else { return }
      self.continuation = nil
    }
    dismissWithResult(animated: true, reason: .dismissed) { [weak request] result in
      guard let request else { return }
      guard result == .dismissed, request.isValid, let presenter = request.presenter else {
        request.cancel(); return
      }
      operation(presenter) { [weak request] expectsReturn in request?.complete(expectsReturn) }
    }
    return true
  }

  private func dismissWithResult(animated: Bool, reason: OverlayDismissalResult,
                                 completion: ((OverlayDismissalResult) -> Void)? = nil) {
    guard let view = surface else { completion?(.notPresented); return }
    if let completion { closeCompletions.append(completion) }
    if reason != .dismissed { dismissalResult = reason }
    if closing {
      if !animated { finishDismiss() }
      return
    }
    generation += 1
    finishingGeneration = generation
    closing = true
    dismissalResult = reason
    // Hand focus back first so the keyboard stays with the caller's editor.
    stopEditing()
    guard animated else { finishDismiss(); return }
    let rect = anchor.flatMap { a in source.map { a.convert(a.bounds, to: $0) } } ?? view.menuFrame
    if UIAccessibility.isReduceMotionEnabled {
      target = motion.map(\.value)
      if target.count > 5 { target[5] = 0 }
    } else {
      target = values(rect, radius: min(rect.width, rect.height) / 2, alpha: 0)
    }
    beginMotionClock()
  }

  private func finishDismiss() {
    let current = finishingGeneration
    let completions = closeCompletions
    let result = dismissalResult
    let previousAnchor = anchor
    let removedSurface = surface
    let removedController = contentController
    let dismissed = onDismiss
    displayLink?.invalidate()
    displayLink = nil
    trace?.event("dismissed")
    trace?.tearDown(); trace = nil
    cornerReference.removeFromSuperview()
    surface?.removeFromSuperview()
    contentController = nil
    shield?.removeFromSuperview()
    restoreAnchor()
    restoreDestination?(); restoreDestination = nil
    surface = nil; shield = nil; anchor = nil; source = nil; placement = nil; placementState = nil
    closeCompletions = []
    geometrySnapshot = nil
    refreshNeeded = true
    resolvedFrame = nil
    motion = []; target = []
    closing = false
    closingDestination = nil
    followsClosingDestination = false
    rehostPending = false
    rehostReady = false
    ride = nil
    keyboardProbe.remove()
    // Client lifecycle callbacks may present a replacement. Finish clearing the
    // old presentation first so it cannot remove or mutate the new surface.
    removedController?.presentedViewController?.dismiss(animated: false)
    (removedSurface?.content as? OverlayPresentationLifecycle)?.overlayDidDismiss()
    dismissed?()
    if generation == current {
      UIAccessibility.post(notification: .screenChanged, argument: previousAnchor)
    }
    let settledResult = generation == current ? result : .superseded
    for completion in completions { completion(settledResult) }
  }

  // x, y, width, height, top radius, presence, bottom concentric weight,
  // bottom radius, background progress, top concentric weight, dim progress.
  private static let components = 11

  private func values(_ rect: CGRect, radius: CGFloat, alpha: CGFloat, concentric: CGFloat = 0,
                      bottomRadius: CGFloat? = nil, topConcentric: CGFloat = 0, dim: CGFloat = 0) -> [CGFloat] {
    [rect.minX, rect.minY, rect.width, rect.height, radius, alpha, concentric, bottomRadius ?? radius, 1, topConcentric, dim]
  }

  private func settleGeometry(includingContent: Bool = true) {
    guard motion.count == Self.components, target.count == Self.components else { return }
    for index in motion.indices where index != 5 && (includingContent || index != 8) { motion[index] = OverlaySpring(value: target[index]) }
    applyMotion()
  }

  fileprivate func tick(_ link: CADisplayLink) {
    if let trace, lastTick != 0, link.timestamp - lastTick > max(0.025, 1.5 * (link.targetTimestamp - link.timestamp)) {
      trace.event("stall \(Int((link.timestamp - lastTick) * 1000))ms")
    }
    if let trace, let source {
      let hostName = Self.windowName(surface?.superview, source)
      let state = "\(hostName) \(placement?.rawValue ?? "-")\(rehostPending ? " pend" : "")\(isEditing ? " edit" : "")"
      trace.tick(source: source, keyboardWindow: host.visibleKeyboardWindow(for: source), state: state)
    }
    if !closing {
      // Focus first: a keyboard it raises is then part of this frame's geometry.
      focusEditorIfReady()
      let snapshot = captureGeometry()
      if let trace, snapshot?.keyboardFrame != geometrySnapshot?.keyboardFrame { traceProbeFrames = 3; trace.event("kb \(snapshot?.keyboardFrame.map { Int($0.minY) } ?? -1)") }
      if traceProbeFrames > 0, let trace { traceProbeFrames -= 1; if followsKeyboardAnimation { trace.event(keyboardProbe.state) } }
      if refreshNeeded || snapshot != geometrySnapshot {
        geometrySnapshot = snapshot
        refresh()
      }
    }
    // UIKit may reinsert keyboard content into the same host after system UI.
    // Geometry and window identity can remain unchanged, so ordering must be
    // checked independently of geometry invalidation.
    if !closing, UIApplication.shared.applicationState == .active,
       source?.windowScene?.activationState == .foregroundActive,
       // UIKit presentations owned by the surface (e.g. UIMenu) must stay above it.
       contentController?.presentedViewController == nil,
       placement == .overKeyboard, let view = surface,
       let destination = view.superview, destination.subviews.last !== view {
      // The remote keyboard window can ignore bringSubviewToFront. Adding an
      // existing child to the same parent reorders it without unmounting it.
      destination.addSubview(view)
    }
    guard surface != nil, motion.count == Self.components, target.count == Self.components else { return }
    if closing { updateClosingDestination() }
    if let goal = committedGoal, closing || Array(target[0...3]) != goal { interruptCommittedMotion() }
    let contentMoving = (surface?.content as? OverlayContentTransition)?.overlayTransitionActive == true
    if !contentMoving && zip(motion, target).allSatisfy({ $0.value == $1 && $0.velocity == 0 }) {
      ride = nil
      releaseKeyboardHostIfSettled()
      surface?.panel.renderBoundaryHighlights()
      lastTick = link.timestamp
      let idle = idleFrameRateRange
      if link.preferredFrameRateRange.preferred != idle.preferred || link.preferredFrameRateRange.maximum != idle.maximum {
        link.preferredFrameRateRange = idle
      }
      if closing { finishDismiss() }
      return
    }
    if link.preferredFrameRateRange.preferred != motionFrameRateRange.preferred { beginMotionClock() }
    // A newly requested rate may not apply until the following callback. Start
    // the clock at this frame rather than integrating the previous idle interval.
    let gap = lastTick == 0 ? 0 : link.timestamp - lastTick
    // After a main-thread stall (a focus or keyboard change) the motion resumes by one frame,
    // so the stall reads as a pause rather than a jump. Sustained low frame rates stay real time.
    let frame = min(1.0 / 60, max(1.0 / 240, link.targetTimestamp - link.timestamp))
    let elapsed = gap > 0.05 ? frame : gap
    lastTick = link.timestamp
    if UIAccessibility.isReduceMotionEnabled && !closing { settleGeometry(includingContent: false) }
    let riding = rideKeyboard(elapsed: elapsed)
    for index in motion.indices where !(riding && index <= 3) {
      motion[index].advance(to: target[index], elapsed: elapsed, parameters: spring)
    }
    applyMotion(elapsed: elapsed)
    releaseKeyboardHostIfSettled()
    if closing && zip(motion, target).allSatisfy({ $0.value == $1 }) { finishDismiss() }
  }

  /// A pending move to the app window happens once the panel is clear of the keyboard and in
  /// the last few points of its motion: the window change (and the focus after it) is then
  /// invisible, without waiting out the spring's long, nearly still tail.
  private func releaseKeyboardHostIfSettled() {
    guard rehostPending, !rehostReady, !closing, committedGoal == nil,
          motion.count == Self.components, target.count == Self.components, let source,
          (0...3).allSatisfy({ abs(motion[$0].value - target[$0]) < 6 && abs(motion[$0].velocity) < 150 }) else { return }
    if let keyboard = host.keyboardFrame(in: source), motion[1].value + motion[3].value > keyboard.minY + 0.5 { return }
    rehostReady = true
    refreshNeeded = true
    trace?.event("settled, release keyboard host")
  }

  /// Editing transitions hand their geometry to Core Animation (iOS 26+): the motion plays in
  /// the render server, so the main-thread stall of the focus change around it (tens to hundreds
  /// of milliseconds of keyboard work) no longer freezes it. It is committed and flushed before
  /// that work runs. A keyboard animating in this same turn sets the duration and curve, so
  /// the panel moves with it; otherwise the geometry spring's. Retargeting or closing reads the
  /// on-screen frame back and resumes per-frame motion.
  private func commitEditingMotion() {
    guard #available(iOS 26.0, *), !UIAccessibility.isReduceMotionEnabled, surface != nil, !closing,
          motion.count == Self.components else { return }
    if committedGoal != nil { interruptCommittedMotion() }
    geometrySnapshot = captureGeometry()
    refresh()
    guard let view = surface, !closing, target.count == Self.components,
          motion[5].value >= 0.99, (0...3).contains(where: { abs(motion[$0].value - target[$0]) > 0.5 }) else { return }
    ride = nil
    for index in [0, 1, 2, 3, 4, 6, 7, 9] { motion[index] = OverlaySpring(value: target[index]) }
    let goal = Array(target[0...3])
    committedGoal = goal
    committedGeneration += 1
    let generation = committedGeneration
    // Content takes its destination allocation now, unanimated (as per-frame motion does), and
    // pending content layout (a header that just changed) settles first: only the panel's frame,
    // glass and clip move.
    UIView.performWithoutAnimation {
      view.panel.layoutIfNeeded()
      view.content.layoutIfNeeded()
    }
    let animations = { [self] in applyMotion(animatingGeometry: true) }
    let completion: (Bool) -> Void = { [weak self] _ in
      guard let self, self.committedGeneration == generation, self.committedGoal != nil else { return }
      self.committedGoal = nil
      self.refreshNeeded = true
      self.surface?.panel.renderBoundaryHighlights()
      self.trace?.event("committed motion done")
    }
    if let keyboard = host.lastAnimation, keyboard.moved, keyboard.duration > 0.05,
       CACurrentMediaTime() - keyboard.time < 0.1 {
      trace?.event("commit keyboard \(Int(keyboard.duration * 1000))ms c\(keyboard.curve)")
      UIView.animate(withDuration: keyboard.duration, delay: 0,
                     options: [UIView.AnimationOptions(rawValue: keyboard.curve << 16), .allowUserInteraction],
                     animations: animations, completion: completion)
    } else {
      trace?.event("commit spring")
      UIView.animate(springDuration: spring.response, bounce: max(0, 1 - spring.dampingFraction),
                     initialSpringVelocity: 0, delay: 0, options: [.allowUserInteraction],
                     animations: animations, completion: completion)
    }
    // Hand it to the render server before the focus change's queued work runs.
    CATransaction.flush()
  }

  /// Per-frame motion takes over from where the committed motion is on screen.
  private func interruptCommittedMotion() {
    guard committedGoal != nil else { return }
    committedGoal = nil
    committedGeneration += 1
    guard let view = surface, motion.count == Self.components else { return }
    if let shown = view.panel.layer.presentation()?.frame, shown.width.isFinite, shown.height.isFinite {
      let values = [shown.minX, shown.minY, shown.width, shown.height]
      for index in 0...3 { motion[index] = OverlaySpring(value: values[index]) }
    }
    view.panel.removeGeometryAnimations()
    trace?.event("committed motion interrupted")
    beginMotionClock()
  }

  /// Idle callbacks only watch geometry. Over the keyboard they also keep the surface above
  /// content UIKit reinserts, and pending focus or rehosting needs the next frame promptly.
  private var idleFrameRateRange: CAFrameRateRange {
    if placement == .overKeyboard || editorFocusPending || rehostPending { return .default }
    return CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
  }

  /// While the keyboard is moving, x/y/width/height follow its progress instead of the spring:
  /// a panel docked on the keyboard, or anchored to something that moves with it, travels with
  /// it as one piece and arrives with it. Other components keep the spring. Returns whether
  /// geometry was driven this frame.
  private func rideKeyboard(elapsed: CGFloat) -> Bool {
    guard !closing, committedGoal == nil, !UIAccessibility.isReduceMotionEnabled, motion.count == Self.components,
          target.count == Self.components, motion[5].value >= 0.99, let flight = keyboardProbe.flight else {
      if let ride, motion.count == Self.components, target.count == Self.components,
         Array(target[0...3]) == ride.to {
        // The keyboard landed: so does the panel.
        for index in 0...3 { motion[index] = OverlaySpring(value: ride.to[index]) }
      }
      ride = nil
      return false
    }
    let goal = Array(target[0...3])
    if ride == nil || ride?.to != goal || ride?.end != flight.end {
      let from = (0...3).map { motion[$0].value }
      // Too short a keyboard move to carry the panel (or nothing to move): use the spring.
      guard abs(flight.end - flight.now) > 8, zip(from, goal).contains(where: { abs($0 - $1) > 0.5 }) else {
        ride = nil
        return false
      }
      ride = KeyboardRide(from: from, to: goal, start: flight.now, end: flight.end)
      trace?.event("ride keyboard \(Int(flight.end - flight.now))pt")
    }
    guard let ride else { return false }
    let progress = min(1, max(0, (flight.now - ride.start) / (ride.end - ride.start)))
    for index in 0...3 {
      let value = ride.from[index] + (ride.to[index] - ride.from[index]) * progress
      motion[index].velocity = elapsed > 0 ? (value - motion[index].value) / elapsed : 0
      motion[index].value = value
    }
    return true
  }

  private func applyMotion(elapsed: CGFloat = 0, animatingGeometry: Bool = false) {
    guard let view = surface, motion.count == Self.components else { return }
    let rect = CGRect(x: motion[0].value, y: motion[1].value,
                      width: max(0, motion[2].value), height: max(0, motion[3].value))
    // No Core Animation geometry interpolation (except committed editing motion): visible and
    // hit-test bounds are identical at every tick, including interruptions and shrinking panels.
    let presence = min(1, max(0, motion[5].value))
    var clearance: CGFloat = 0
    var topClearance: CGFloat = 0
    // Committed motion runs this inside an animation block so the frame, glass and clip animate
    // in the render server; everything else here is unchanged then and so does not animate.
    let geometry: () -> Void = { [self] in
      view.panel.frame = rect
      var radii = OverlayRadii(top: motion[4].value, bottomLeft: motion[7].value, bottomRight: motion[7].value)
      let weight = min(1, max(0, motion[6].value))
      let topWeight = min(1, max(0, motion[9].value))
      if weight > 0 || topWeight > 0, let source {
        let reference = cornerReference.radii(in: source, frame: rect)
        radii.bottomLeft += (reference.bottomLeft - radii.bottomLeft) * weight
        radii.bottomRight += (reference.bottomRight - radii.bottomRight) * weight
        radii.top += (reference.top - radii.top) * topWeight
      }
      view.panel.setRadii(radii.clamped(to: rect.size))
      view.panel.alpha = overlayBlend(presence, from: 0, to: 0.18)
      view.dim.alpha = min(1, max(0, motion[10].value)) * presence
      view.panel.layoutIfNeeded()
      if let source {
        clearance = min(rect.height, max(0, rect.maxY - (source.bounds.maxY - source.safeAreaInsets.bottom)))
        if case .fullScreen = layout.position {
          topClearance = min(rect.height, max(0, source.bounds.minY + source.safeAreaInsets.top - rect.minY))
        }
      }

      if let anchorAlpha {
        anchor?.alpha = anchorAlpha * (1 - overlayBlend(presence, from: 0, to: 0.25))
      }
    }
    if animatingGeometry { geometry() } else { UIView.performWithoutAnimation(geometry) }
    // Geometry writes must be synchronous, but effect adapters need UIKit's
    // animation environment to interpolate their externally driven progress.
    view.panel.renderContent(presence: presence, elapsed: elapsed,
                             safeAreaInsets: UIEdgeInsets(top: topClearance, left: 0, bottom: clearance, right: 0),
                             backgroundProgress: motion[8].value,
                             reducingMotion: UIAccessibility.isReduceMotionEnabled)
    view.panel.renderBoundaryHighlights()
  }

  @objc private func background() {
    if continuation?.allowsBackground != true { continuation?.cancel() }
    dismissWithResult(animated: false, reason: .cancelled)
  }

  @objc private func sceneDeactivated(_ notification: Notification) {
    guard let scene = notification.object as? UIWindowScene, scene === source?.windowScene else { return }
    dismissWithResult(animated: false, reason: .cancelled)
  }

  private func requestRefresh(transition: OverlayTransition = .spring) {
    refreshNeeded = true
    // The next frame starts a new target. Time before this request belongs to
    // the previous target, even if UIKit delayed its idle display callbacks.
    // Keep spring values and velocities so interrupted motion stays continuous.
    if transition == .spring { beginMotionClock() }
    if transition == .immediate { refresh(); settleGeometry() }
  }

  private func beginMotionClock() {
    lastTick = 0
    displayLink?.preferredFrameRateRange = motionFrameRateRange
  }

  private struct GeometrySnapshot: Equatable {
    var anchorFrame: CGRect
    var windowBounds: CGRect
    var screenFrame: CGRect
    var safeArea: UIEdgeInsets
    var style: Int
    var valid: Bool
    var keyboardRevision: UInt
    var keyboardFrame: CGRect?
  }

  private func captureGeometry() -> GeometrySnapshot? {
    guard let anchor, let source else { return nil }
    return GeometrySnapshot(anchorFrame: anchor.convert(anchor.bounds, to: source),
      windowBounds: source.bounds, screenFrame: source.convert(source.bounds, to: source.screen.coordinateSpace), safeArea: source.safeAreaInsets,
      style: anchor.traitCollection.userInterfaceStyle.rawValue,
      valid: anchor.window === source && !anchor.isHidden && !source.isHidden &&
        source.windowScene?.activationState == .foregroundActive,
      keyboardRevision: host.revision, keyboardFrame: host.keyboardFrame(in: source))
  }

  fileprivate func refresh() {
    refreshNeeded = false
    guard let view = surface, let anchor, let source, anchor.window === source,
          !source.isHidden, !anchor.isHidden,
          source.windowScene?.activationState == .foregroundActive else {
      cancel()
      return
    }
    if closing { return }
    var destination = source
    let keyboard = host.keyboardFrame(in: source)
    var reason: OverlayFallbackReason?
    if keyboard != nil {
      if view.allowsKeyboardOverlap {
        let resolution = host.destination(for: source)
        if let keyboardWindow = resolution.window {
          destination = keyboardWindow
          placement = .overKeyboard
        } else {
          placement = .aboveKeyboard
          reason = resolution.reason
        }
      } else {
        placement = .aboveKeyboard
        reason = .overlapDisabled
      }
    } else { placement = .inAppWindow }
    // Geometry follows the requested placement; hosting may lag it (see below).
    let avoidsKeyboard = placement == .aboveKeyboard
    rehostPending = false
    if destination === source, !rehostReady, keyboard != nil, motion.count == Self.components,
       let current = view.superview as? UIWindow, current !== source, !current.isHidden {
      // Leaving the keyboard host now would cover the still-overlapping panel and hitch
      // its motion. Stay over the keyboard until tick sees the panel settle.
      destination = current
      placement = .overKeyboard
      reason = nil
      rehostPending = true
    }
    rehostReady = false
    if let placement {
      let state = OverlayPlacementState(placement: placement, fallbackReason: reason)
      if placementState != state {
        placementState = state
        let current = generation
        Task { @MainActor [weak self] in
          guard let self, self.generation == current, self.placementState == state else { return }
          self.onPlacementChange?(state)
        }
      }
    }
    if destination !== source {
      if shield == nil {
        let control = UIControl()
        control.addAction(UIAction { [weak self] _ in self?.dismiss() }, for: .touchUpInside)
        source.addSubview(control)
        shield = control
      }
      shield?.frame = source.bounds
    } else {
      shield?.removeFromSuperview()
      shield = nil
    }
    if view.superview !== destination {
      trace?.event("host \(Self.windowName(view.superview, source)) → \(Self.windowName(destination, source))")
      destination.addSubview(view)
    }
    // Remote hosts can belong to a different scene. Convert via display-space,
    // never UIView.convert between unrelated windows (which can return infinity).
    let screenRect = source.convert(source.bounds, to: source.screen.coordinateSpace)
    let frame = screenRect.offsetBy(dx: -destination.frame.minX, dy: -destination.frame.minY)
    guard frame.minX.isFinite, frame.minY.isFinite else { cancel(); return }
    view.frame = frame
    view.overrideUserInterfaceStyle = anchor.traitCollection.userInterfaceStyle
    let origin = anchor.convert(anchor.bounds, to: source)
    var top = source.bounds.minY + source.safeAreaInsets.top + 8
    if case .fullScreen(let margin) = layout.position { top = source.bounds.minY + max(0, finite(margin)) }
    var bottom = source.bounds.maxY - max(16, source.safeAreaInsets.bottom)
    if let margin = layout.position.edgeInset {
      bottom = source.bounds.maxY - max(0, finite(margin))
    }
    if avoidsKeyboard, let keyboard { bottom = min(bottom, keyboard.minY - 8) }
    var inset: CGFloat = 16
    var desiredWidth: CGFloat
    switch layout.width {
    case .fixed(let width): desiredWidth = width
    case .available(let margin, let maximum):
      inset = max(0, finite(margin))
      desiredWidth = min(finite(maximum), source.bounds.width - 2 * inset)
    }
    let width = max(0, min(finite(desiredWidth), source.bounds.width - 2 * inset))
    (view.content as? OverlayContentEnvironment)?.configure(layout: layout) { [weak self, weak content = view.content] in
      guard let self, let content, self.owns(content: content) else { return }
      self.invalidateContentSize()
    }
    (view.content as? OverlayWidthReceiving)?.propose(width: width)
    if abs(measuredWidth - width) > 0.5 { measurementDirty = true }
    var desiredHeight: CGFloat
    switch layout.height {
    case .fixed(let height): desiredHeight = height
    case .viewportFraction(let fraction): desiredHeight = source.bounds.height * min(1, max(0, finite(fraction)))
    case .content(let maximum):
      if measurementDirty {
        measuredWidth = width
        if let sizing = view.content as? OverlayContentSizing {
          measuredHeight = sizing.overlayHeight(forWidth: width)
        } else {
          measuredHeight = view.content.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        }
        measurementDirty = false
      }
      desiredHeight = min(finite(measuredHeight), finite(maximum))
    }
    if case .bottom(let margin) = layout.position {
      bottom = max(top, bottom - max(0, finite(margin)))
    }
    bottom = max(top, bottom)
    if layout.position.edgeInset != nil, case .content(let maximum) = layout.height {
      let clearance = max(0, bottom - (source.bounds.maxY - source.safeAreaInsets.bottom))
      desiredHeight = min(finite(maximum), max(0, finite(measuredHeight)) + clearance)
    }
    if case .expandingToBottom = layout.position {
      desiredHeight = bottom - max(top, expansionTop ?? top)
    }
    if case .fullScreen = layout.position { desiredHeight = bottom - top }
    let height = max(0, min(finite(desiredHeight), bottom - top))
    let x: CGFloat
    let y: CGFloat
    switch layout.position {
    case .anchored:
      x = min(max(source.bounds.minX + inset, origin.minX), source.bounds.maxX - width - inset)
      y = min(max(top, origin.midY - height / 2), bottom - height)
    case .anchoredLeading(let offset):
      // The caller chose the edge explicitly: only keep the panel on screen.
      x = min(max(source.bounds.minX, origin.minX + finite(offset)), source.bounds.maxX - width)
      y = min(max(top, origin.midY - height / 2), bottom - height)
    case .bottom, .bottomEdge, .expandingToBottom, .fullScreen:
      x = source.bounds.midX - width / 2
      y = bottom - height
    }
    let rect = CGRect(x: x, y: y, width: width, height: height)
    view.menuFrame = rect
    var clearance: CGFloat = 0
    var topClearance: CGFloat = 0
    if layout.position.edgeInset != nil {
      clearance = max(0, rect.maxY - (source.bounds.maxY - source.safeAreaInsets.bottom))
    }
    if case .fullScreen = layout.position {
      topClearance = max(0, source.bounds.minY + source.safeAreaInsets.top - rect.minY)
    }
    // The background reaches the window edge, but controls stay above the home
    // indicator. Content keeps its destination allocation throughout animation.
    let contentInsets = view.content as? OverlayContentSafeArea
    let extends = contentInsets?.overlayExtendsToEdges == true
    contentInsets?.overlaySafeAreaInsetsDidChange(UIEdgeInsets(top: topClearance, left: 0, bottom: clearance, right: 0))
    view.panel.contentSize = CGSize(width: rect.width, height: max(0, rect.height - (extends ? 0 : clearance)))
    var topRadius: CGFloat
    var bottomRadius: CGFloat
    var concentric: CGFloat = 0
    var topConcentric: CGFloat = 0
    switch appearance.corners {
    case .fixed(let radius): topRadius = radius; bottomRadius = radius
    case .concentric(let fallback):
      topRadius = fallback; bottomRadius = fallback
      if #available(iOS 26.0, *), let margin = layout.position.edgeInset,
         !avoidsKeyboard,
         abs(rect.minX - source.bounds.minX - max(0, finite(margin))) < 0.5,
         abs(source.bounds.maxX - rect.maxX - max(0, finite(margin))) < 0.5 {
        concentric = 1
        if case .fullScreen = layout.position { topConcentric = 1 }
      }
    case .bottomConcentric(let top, let fallback):
      topRadius = top; bottomRadius = fallback
      if #available(iOS 26.0, *), let margin = layout.position.edgeInset,
         !avoidsKeyboard,
         abs(rect.minX - source.bounds.minX - max(0, finite(margin))) < 0.5,
         abs(source.bounds.maxX - rect.maxX - max(0, finite(margin))) < 0.5 {
        concentric = 1
      }
    }
    target = values(rect, radius: max(0, finite(topRadius)), alpha: 1,
                    concentric: concentric, bottomRadius: max(0, finite(bottomRadius)), topConcentric: topConcentric,
                    dim: appearance.dim == nil ? 0 : 1)
    if resolvedFrame != rect {
      resolvedFrame = rect
      layoutRevision += 1
      let revision = layoutRevision
      let current = generation
      Task { @MainActor [weak self] in
        guard let self, self.generation == current, self.layoutRevision == revision, !self.closing, self.resolvedFrame == rect else { return }
        self.onLayout?(rect)
      }
    }
  }

  private static func windowName(_ view: UIView?, _ source: UIWindow?) -> String {
    guard let view else { return "none" }
    if view === source { return "APP" }
    return String(describing: type(of: view)).contains("Keyboard") ? "KB" : String(describing: type(of: view))
  }

  private func finite(_ value: CGFloat) -> CGFloat { value.isFinite ? value : 0 }
}

@MainActor private final class OverlayTick: NSObject {
  weak var owner: AnchoredOverlayController?
  init(_ owner: AnchoredOverlayController) { self.owner = owner }
  @objc func tick(_ link: CADisplayLink) { owner?.tick(link) }
}

@MainActor private final class OverlaySurface: UIView {
  let content: UIView
  let panel: OverlayPanel
  var menuFrame: CGRect = .zero
  var allowsKeyboardOverlap = true
  let dim = UIView()
  private let backdrop = UIControl()
  private let close: () -> Void

  init(content: UIView, appearance: OverlayAppearance, dismissLabel: String, close: @escaping () -> Void) {
    self.content = content
    panel = OverlayPanel(content: content, background: appearance.background)
    self.close = close
    super.init(frame: .zero)
    accessibilityViewIsModal = true
    accessibilityIdentifier = "anchored-overlay"
    backdrop.accessibilityLabel = dismissLabel
    backdrop.accessibilityIdentifier = "anchored-overlay-dismiss"
    backdrop.isAccessibilityElement = true
    backdrop.accessibilityTraits = .button
    backdrop.addAction(UIAction { _ in close() }, for: .touchUpInside)
    dim.isUserInteractionEnabled = false
    dim.accessibilityElementsHidden = true
    dim.alpha = 0
    addSubview(dim)
    addSubview(backdrop)
    addSubview(panel)
    accessibilityElements = [content, backdrop]
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override func layoutSubviews() { super.layoutSubviews(); dim.frame = bounds; backdrop.frame = bounds }
  override func accessibilityPerformEscape() -> Bool { close(); return true }
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard bounds.contains(point), !isHidden, alpha > 0.01, isUserInteractionEnabled else { return nil }
    let local = convert(point, to: panel)
    let shape = panel.radii.path(in: panel.bounds)
    if shape.contains(local) { return panel.hitTest(local, with: event) ?? self }
    return backdrop
  }
}


@MainActor private final class OverlayPanel: UIView {
  private let content: UIView
  private let contentContainer = UIView()
  /// Clips the content to the panel's shape. The panel itself does not clip on iOS 26,
  /// so the glass backdrop keeps its rim and soft outer shadow like other system glass.
  private let clip = UIView()
  private let boundaryRenderer: OverlayBoundaryRenderer?
  private var closingRepresentation: UIView?
  var contentSize: CGSize = .zero {
    didSet { if oldValue != contentSize { setNeedsLayout() } }
  }
  private var backdrop: UIView?
  private var fadingBackdrops: [(view: UIView, alpha: CGFloat)] = []
  private(set) var radii = OverlayRadii(top: 0, bottomLeft: 0, bottomRight: 0)
  private let shapeMask = CAShapeLayer()
  private var appliedRadii: OverlayRadii?
  private var appliedBounds: CGRect = .null
  init(content: UIView, background: OverlayAppearance.Background) {
    self.content = content
    boundaryRenderer = content is OverlayBoundaryHighlighting ? OverlayBoundaryRenderer() : nil
    super.init(frame: .zero)
    if #available(iOS 26.0, *) { clipsToBounds = false } else { clipsToBounds = true }
    layer.cornerCurve = .continuous
    clip.clipsToBounds = true
    clip.layer.cornerCurve = .continuous
    accessibilityIdentifier = "anchored-overlay-panel"
    setBackground(background)
    addSubview(clip)
    clip.addSubview(contentContainer)
    contentContainer.layer.anchorPoint = .zero
    contentContainer.addSubview(content)
    if let boundaryRenderer { addSubview(boundaryRenderer) }
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  func setBackground(_ background: OverlayAppearance.Background, animated: Bool = false) {
    let previous = backdrop
    let view: UIView
    switch background {
    case .material(let style): view = UIVisualEffectView(effect: UIBlurEffect(style: style))
    case .glass(let style, let tint, let fallback):
      if #available(iOS 26.0, *) {
        let effect = UIGlassEffect(style: style == .regular ? .regular : .clear)
        effect.tintColor = tint
        effect.isInteractive = false
        view = UIVisualEffectView(effect: effect)
      } else {
        view = UIVisualEffectView(effect: UIBlurEffect(style: fallback))
      }
    case .color(let color): view = UIView(); view.backgroundColor = color
    case .custom(let make): view = make()
    }
    view.isUserInteractionEnabled = false
    view.layer.cornerCurve = .continuous
    insertSubview(view, at: 0)
    backdrop = view
    if animated, let previous {
      fadingBackdrops = fadingBackdrops.map { ($0.view, $0.view.alpha) }
      fadingBackdrops.append((previous, previous.alpha))
      view.alpha = 0
    } else {
      previous?.removeFromSuperview()
      for entry in fadingBackdrops { entry.view.removeFromSuperview() }
      fadingBackdrops.removeAll()
    }
    appliedRadii = nil
    setNeedsLayout()
  }
  func setRadii(_ radii: OverlayRadii) {
    self.radii = radii
    guard appliedRadii != radii || appliedBounds != bounds else { return }
    appliedRadii = radii
    appliedBounds = bounds
    if #available(iOS 26.0, *) {
      overlaySetNativeCorners(radii)
      clip.overlaySetNativeCorners(radii)
      backdrop?.overlaySetNativeCorners(radii)
      for entry in fadingBackdrops { entry.view.overlaySetNativeCorners(radii) }
    } else {
      shapeMask.frame = bounds
      shapeMask.path = radii.path(in: bounds).cgPath
      layer.mask = shapeMask
    }
  }
  /// Drops committed (Core Animation) geometry so per-frame motion owns it again.
  func removeGeometryAnimations() {
    for view in [self, clip, backdrop].compactMap({ $0 }) + fadingBackdrops.map(\.view) {
      view.layer.removeAllAnimations()
    }
  }
  func setClosingRepresentation(_ representation: UIView) {
    boundaryRenderer?.isHidden = true
    closingRepresentation?.removeFromSuperview()
    closingRepresentation = representation
    representation.isUserInteractionEnabled = false
    clip.addSubview(representation)
    representation.frame = bounds
    representation.alpha = 0
    UIView.animate(withDuration: 0.12) {
      representation.alpha = 1
    } completion: { [weak self] _ in
      self?.contentContainer.isHidden = true
    }
  }
  override func layoutSubviews() {
    super.layoutSubviews()
    backdrop?.frame = bounds
    clip.frame = bounds
    closingRepresentation?.frame = bounds
    for entry in fadingBackdrops { entry.view.frame = bounds }
    setRadii(radii)
    // Fixed destination allocation preserves fitting, text wrapping and scroll
    // offsets. Only the presentation wrapper scales; never mutate caller transforms.
    contentContainer.bounds = CGRect(origin: .zero, size: contentSize)
    contentContainer.layer.position = .zero
    content.frame = CGRect(origin: .zero, size: contentSize)
  }
  func renderContent(presence: CGFloat, elapsed: CGFloat, safeAreaInsets: UIEdgeInsets, backgroundProgress: CGFloat, reducingMotion: Bool) {
    content.layoutIfNeeded()
    if !fadingBackdrops.isEmpty {
      let blend = overlayBlend(backgroundProgress, from: 0, to: 1)
      backdrop?.alpha = blend
      for entry in fadingBackdrops { entry.view.alpha = entry.alpha * (1 - blend) }
      if blend == 1 {
        for entry in fadingBackdrops { entry.view.removeFromSuperview() }
        fadingBackdrops.removeAll()
      }
    }
    contentContainer.alpha = overlayBlend(presence, from: 0.12, to: 0.65)
    if let pages = content as? OverlayContentTransition {
      contentContainer.transform = .identity
      pages.overlayTransition(elapsed: elapsed, visibleSize: bounds.size, safeAreaInsets: safeAreaInsets, reducingMotion: reducingMotion)
    } else {
      var scale: CGFloat = 1
      if !reducingMotion, contentSize.width > 0, contentSize.height > 0 {
        scale = bounds.width / contentSize.width
        if presence < 0.999 { scale = min(scale, bounds.height / contentSize.height) }
      }
      contentContainer.transform = CGAffineTransform(scaleX: max(0.001, scale), y: max(0.001, scale))
    }
  }

  func renderBoundaryHighlights() {
    guard closingRepresentation == nil else { return }
    if let pages = content as? OverlayBoundaryRendering {
      pages.renderBoundaryHighlights(panel: self, radii: radii)
    } else if let boundaryRenderer {
      content.layoutIfNeeded()
      UIView.performWithoutAnimation {
        boundaryRenderer.frame = bounds
        boundaryRenderer.alpha = contentContainer.alpha
        boundaryRenderer.update(content: content, panel: self, radii: radii)
      }
    }
  }

}
