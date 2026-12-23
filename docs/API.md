# API reference

[English](API.md) · [简体中文](API.zh-CN.md) · [README](../README.md)

Public API for **0.3.1**. Sizes are in points. `Required` means there is no default argument. Run presentation and UIKit operations on the main actor. Swift signatures below describe the API; they are not a single executable example.

## Controller

Create `AnchoredOverlayController()` before editing starts and retain it for the owner’s lifetime.

```swift
@discardableResult
func present(content: UIView, anchoredTo anchor: UIView, layout: OverlayLayout,
             appearance: OverlayAppearance = .standard,
             dismissLabel: String, allowsKeyboardOverlap: Bool = true)
  -> OverlayPresentationResult

@discardableResult
func present(content: UIView, anchoredTo anchor: UIView, preferredSize: CGSize,
             appearance: OverlayAppearance = .standard,
             dismissLabel: String, allowsKeyboardOverlap: Bool = true)
  -> OverlayPresentationResult
```

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `content` | Required | Content view; the library supplies the outer shell. |
| `anchoredTo` | Required | Visible anchor in an active source window. |
| `layout / preferredSize` | Required | Dynamic layout, or fixed width and height. |
| `appearance` | .standard | Container corners and background. |
| `dismissLabel` | Required | Localized accessibility label for closing the overlay. |
| `allowsKeyboardOverlap` | true | Try keyboard hosting; false keeps the surface in the app window. |
| `anchorTransition` | .none | `.none` or `.fade`; fade hides the original trigger and restores its captured alpha on cleanup. |
| `followsKeyboardAnimation` | false | While the keyboard animates, per-frame geometry follows its on-screen progress, so a panel docked on the keyboard (or anchored to a view moving with it) lands with it. Adds a 1 pt invisible view, pinned to the keyboard layout guide, to the source window's root view while presented. Not needed for editing transitions on iOS 26+. |
| `debugTrace` (static) | false | Diagnostics: on-screen frame counters for the app and keyboard windows with recent events (focus timing, stalls, window moves), also logged under subsystem `anchored-overlay-kit`. Costs frames; never ship it on. |
| `isPresented` | Read-only | Whether a surface exists, including during dismissal. |
| `resolvedFrame` | nil / read-only | Destination frame in source-window coordinates, not the intermediate animation frame. |
| `placement` | nil / read-only | Actual `OverlayPlacement`; inspect while presented. |
| `placementState` | nil / read-only | `OverlayPlacementState` containing placement and an optional fallbackReason. |
| `onLayout` | nil | `((CGRect) -> Void)?`; coalesced destination changes, not a per-frame animation callback. |
| `onPlacementChange` | nil | `((OverlayPlacementState) -> Void)?`; actual hosting changes. |
| `onDismiss` | nil | `(() -> Void)?`; whole-surface cleanup, not page navigation. |

```swift
func updateLayout(_ layout: OverlayLayout, transition: OverlayTransition = .spring)
func updateAppearance(_ appearance: OverlayAppearance, transition: OverlayTransition = .spring)
func update(layout: OverlayLayout, appearance: OverlayAppearance,
            allowsKeyboardOverlap: Bool? = nil, transition: OverlayTransition = .spring)
func invalidateContentSize(transition: OverlayTransition = .spring)
```

All layout/appearance arguments are required. Updates retain mounted content. `update` changes geometry and appearance together; its optional keyboard policy leaves the previous value unchanged when `nil`. `.spring` preserves current motion when interrupted; `.immediate` snaps geometry. Call `invalidateContentSize` after UIKit fitting changes. With `followsKeyboardAnimation` on, while the keyboard is moving the panel's frame follows the keyboard's progress instead of the spring, so a panel docked on it, or anchored to something that moves with it, arrives with it. After a main-thread stall the motion resumes by one frame, so a stall reads as a pause rather than a jump. On iOS 26 and later, `beginEditing` / `endEditing` hand their motion to Core Animation before the focus change runs, on the keyboard's own duration and curve when it moves in the same turn, so the focus change's main-thread work does not freeze it; hit testing uses the destination frame during that motion. Reduce Motion snaps geometry and retains a fade.

### Editing inside the panel

```swift
var isEditing: Bool { get }
func beginEditing(_ responder: UIResponder, layout: OverlayLayout, appearance: OverlayAppearance? = nil,
                  returningFocusTo: UIResponder? = nil, transition: OverlayTransition = .spring)
func endEditing(layout: OverlayLayout, appearance: OverlayAppearance? = nil,
                transition: OverlayTransition = .spring)
```

For a field inside the content, such as a search field. `beginEditing` turns keyboard overlap off and moves the panel to `layout`, which rests above the keyboard. `responder` becomes first responder once the surface is in the app window. A panel hosted over a visible keyboard moves windows and transfers focus only once it is clear of the keyboard and in the last few points of its motion, so the change is never covered or seen. `returningFocusTo` (usually the editor that owned the keyboard) gets first responder back when editing ends or the overlay closes, so the keyboard stays up; without it the field resigns. `endEditing` restores the keyboard policy and moves to `layout`. A nil appearance leaves the current one.

For ProMotion timing hints, enable the Boolean `CADisableMinimumFrameDurationOnPhone`
in the app's Info.plist, as the example does. Actual refresh rates remain controlled
by the system. See [Apple's ProMotion guidance](https://developer.apple.com/documentation/quartzcore/optimizing-iphone-and-ipad-apps-to-support-promotion-displays).

### Dismissal and cancellation

```swift
func dismiss(animated: Bool = true, completion: (() -> Void)? = nil)
func dismissWithResult(animated: Bool = true,
                       completion: @escaping (OverlayDismissalResult) -> Void)
func dismiss(to destination: UIView?, representation: UIView,
             cornerRadius: CGFloat = 8,
             destinationVisibility: OverlayDestinationVisibility = .unchanged,
             completion: @escaping (OverlayDismissalResult) -> Void)
func cancel()
```

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `animated` | true | Animate ordinary dismissal; false completes immediately. |
| `completion` | nil / Required | Optional for dismiss(animated:completion:), required for result and destination variants. Runs after cleanup. |
| `to` | Required (may be nil) | Mounted destination in the same scene; nil/offscreen targets fall back to fading. |
| `representation` | Required | Detached view that lays itself out within its bounds. Commit app state before starting. |
| `cornerRadius` | 8 | Target thumbnail radius. |
| `destinationVisibility` | .unchanged | `.unchanged` or `.hideDuringTransition`; hidden target alpha is restored before completion. |

Repeated dismissal calls join one close operation. Result callbacks run exactly once. The plain completion runs for `.dismissed` and `.notPresented` only. New presentations supersede pending dismissal actions. `cancel()` removes the surface immediately and cancels pending actions/continuations; call it when the owner is removed. Avoid strongly capturing the owner in retained callbacks.

### Results and placement

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `OverlayPresentationResult` | — | `.presented`, `.anchorUnavailable`, `.inactiveScene`, `.superseded`, `.unavailable`. Started, invalid anchor, inactive scene, replaced by reentrant work, or unavailable surface. |
| `OverlayDismissalResult` | — | `.dismissed`, `.superseded`, `.cancelled`, `.notPresented`. Normal close, replacement, cancellation, or no active surface. |
| `OverlayPlacement` | — | `.overKeyboard`, `.aboveKeyboard`, `.inAppWindow`. Actual placement, not a requested policy. |
| `OverlayFallbackReason` | — | `.overlapDisabled`, `.keyboardHostUnavailable`, `.ambiguousKeyboardHost`, `.sourceNotEditing`, `.unattributedKeyboard`, `.displayIdentityUnverified`. |
| `OverlayPlacementState` | Read-only | `placement: OverlayPlacement`, `fallbackReason: OverlayFallbackReason?`. |

### External interactions

```swift
@discardableResult
func performExternalInteraction(
  from presenter: UIViewController,
  interaction: OverlayExternalInteraction = .inApp,
  isValid: @escaping () -> Bool,
  operation: @escaping (UIViewController, @escaping @MainActor (Bool) -> Void) -> Void,
  resume: @escaping () -> Void
) -> Bool
```

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `from` | Required | Original app presenter; its loaded view must be in the source window. |
| `interaction` | .inApp | `.inApp` for permission/picker UI; `.leavingApp` also waits for original-scene activation after an external app. |
| `isValid` | Required | Check whether the original owner still permits restoration. Use a weak capture. |
| `operation` | Required | Runs after dismissal with presenter and a one-shot complete(Bool). Call on the main actor when finished; false means opening an external app failed, so no return activation is needed. |
| `resume` | Required | Recreate the desired page after completion and valid scene activation; use weak captures. |

Returns `false` if it cannot start (no valid presentation, closing, another interaction pending, or wrong presenter window). This dismisses and releases page views. `.leavingApp` can survive backgrounding; `.inApp` cannot. A new present/dismiss/cancel, owner/window loss or scene disconnection invalidates restoration. The library does not request permissions or own media.

## Layout and appearance

```swift
OverlayLayout(width: Width, height: Height, position: Position = .anchored)
OverlayLayout.bottomEdge(inset: CGFloat = 12, height: Height, maxWidth: CGFloat = 600)
OverlayLayout.expandingToBottom(inset: CGFloat = 12, maxWidth: CGFloat = 600)
OverlayLayout.fullScreen(inset: CGFloat = 12, maxWidth: CGFloat = .greatestFiniteMagnitude)
```

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `Width.fixed(CGFloat)` | Required value | Requested width, clamped to available space. |
| `Width.available(inset:max:)` | 12 / 600 | Use available width with side spacing and a maximum width. |
| `Height.fixed(CGFloat)` | Required value | Outer height, including the library’s bottom clearance. |
| `Height.content(max:)` | Required cap | Fit content at the resolved width, cap the total outer height. |
| `Height.viewportFraction(CGFloat)` | Required fraction | Fraction of source-window height, clamped to available space. |
| `Position.anchored` | Default | Follow the trigger. |
| `Position.anchoredLeading(offset:)` | Required value | Centered vertically on the trigger; leading edge at the trigger's leading edge plus offset (negative moves outward). Only clamped to the window. |
| `Position.bottom(inset:)` | 16 | Clearance above the resolved safe/keyboard bottom boundary. |
| `Position.bottomEdge(inset:)` | 12 | Position against the window bottom edge. |
| `Position.expandingToBottom(inset:)` | 12 | Capture the previous destination top, fill to the window bottom; ignores height. Initial presentation uses the safe top. |
| `Position.fullScreen(inset:)` | 12 | Fill the window with equal spacing on all four sides, independent of safe area; ignores height. Content receives top and bottom clearance. |
| `bottomEdge(inset:height:maxWidth:)` | 12 / Required / 600 | Convenience combining available width and equal window-edge spacing. |
| `expandingToBottom(inset:maxWidth:)` | 12 / 600 | Convenience combining available width and expanding position. |
| `fullScreen(inset:maxWidth:)` | 12 / unbounded | Convenience combining available width and the full-screen position. |
| `OverlayTransition` | .spring in updates | `.spring` or `.immediate`. |
| `controller.spring` | .smooth | Geometry spring `OverlaySpringParameters(response:dampingFraction:)`. `.smooth` is critically damped (the 0.3 behavior); `.snappy` is 0.23 s / 0.8 with a slight overshoot. |

All three layout fields are mutable. Width is resolved before content height. Implement `OverlayContentSizing` or Auto Layout fitting; never derive desired height from the last allocated frame. Scroll views need bounded heights or a wrapper with a meaningful natural height. Insets for edge layouts can extend the background under the Home Indicator; the library reduces normal content bounds by remaining clearance. Do not add it twice.

```swift
OverlayAppearance(corners: Corners, background: Background = .glass(.regular))
OverlayAppearance(cornerRadius: CGFloat = 24, background: Background = .glass(.regular))
```

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `Corners.fixed(CGFloat)` | 24 via cornerRadius init | Uniform corner radius. |
| `Corners.bottomConcentric(top:fallback:)` | 24 / 24 | Fixed top; system-derived bottom radii when eligible on iOS 26+, otherwise fallback bottom radius. |
| `Corners.concentric(fallback:)` | 24 | Like bottomConcentric; with `.fullScreen` the top corners follow the display too. |
| `Background.glass(_:tint:fallback:)` | Required style / nil / .systemMaterial | Style is `.regular` or `.clear`. Native UIGlassEffect on iOS 26+, fallback UIBlurEffect.Style earlier. |
| `Background.material(UIBlurEffect.Style)` | Required style | System blur material. |
| `Background.color(UIColor)` | Required color | Solid/custom UIColor background. |
| `Background.custom(@MainActor () -> UIView)` | Required factory | Noninteractive background view, clipped by the container. |
| `corners / background` | Mutable | Update the value and apply via updateAppearance or update. |
| `cornerRadius` | 24 initially | Compatibility property: reads the top for concentric corners; writing switches to fixed corners. |
| `OverlayAppearance.standard` | Fixed 24 + regular glass | Default appearance; falls back to systemMaterial before iOS 26. |
| `OverlayAppearance.transparent` | Fixed 0 + clear color | Use when content intentionally owns all chrome. |

Device concentricity requires equal horizontal/bottom window-edge spacing without a width cap taking effect, and an eligible bottom-edge placement. Settled radii follow `max(0, outerRadius − inset)` using the source window as the reference. Width caps, unequal edges, anchored/above-keyboard layouts and older systems use fallback; top remains fixed. Small bounds clamp radii. During transitions radii interpolate. Identical built-in backgrounds retain their effect view; changed backgrounds crossfade when animated. Glass is noninteractive and belongs to the container, not each menu row.

## Retained pages

```swift
OverlayPages(controller: AnchoredOverlayController,
             transitionStyle: OverlayPageTransitionStyle = .sequentialFade)
OverlayPage(id: String, layout: OverlayLayout,
            appearance: OverlayAppearance = .standard,
            contentLayout: OverlayPageContentLayout = .stable,
            contentScaling: OverlayContentScaling = .none,
            content: @escaping () -> UIView)
OverlayPage.swiftUI(id: String, layout: OverlayLayout,
                    appearance: OverlayAppearance = .standard,
                    contentLayout: OverlayPageContentLayout = .stable,
                    contentScaling: OverlayContentScaling = .none,
                    @ViewBuilder content: @escaping () -> Content)

@discardableResult
func present(_ page: OverlayPage, anchoredTo anchor: UIView,
             dismissLabel: String, allowsKeyboardOverlap: Bool = true)
  -> OverlayPresentationResult
func push(_ page: OverlayPage, transition: OverlayTransition = .spring)
func back(transition: OverlayTransition = .spring)
func beginEditing(_ responder: UIResponder, layout: OverlayLayout,
                  returningFocusTo: UIResponder? = nil, transition: OverlayTransition = .spring)
func beginEditing(_ responder: UIResponder, width: OverlayLayout.Width? = nil, maxHeight: CGFloat,
                  returningFocusTo: UIResponder? = nil, transition: OverlayTransition = .spring)
func endEditing(transition: OverlayTransition = .spring)
```

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `transitionStyle` | .sequentialFade | Page exchange style; fixed for each OverlayPages instance. |
| `controller` | Required | Retain both the controller and OverlayPages in the owner. Public read-only property on OverlayPages. |
| `id` | Required | Stable logical page ID; read-only. Same ID reuses its cached view until dismissal. |
| `layout` | Required | Page layout; mutable value on OverlayPage. |
| `appearance` | .standard | Page container appearance; mutable. |
| `contentScaling` | .none | `.none` or `.fit`; visual mapping independent of layout. Mutable on OverlayPage. |
| `contentLayout` | .stable | `.stable` lays out at the destination size; `.viewport` follows animated bounds. Mutable. Both initializers accept this policy. |
| `content / makeContent` | Required | Factory runs once per retained ID. Stored as mutable makeContent; business state remains app-owned. |
| `anchoredTo / dismissLabel` | Required | Same meanings as controller.present. |
| `allowsKeyboardOverlap` | true | Presentation keyboard policy. |
| `transition` | .spring | Push/back transition, `.spring` or `.immediate`. |
| `pageID` | nil / read-only | Active page ID. |
| `canGoBack` | Read-only | Whether history contains a previous page. |

`beginEditing` keeps the current page and moves it to `layout`; the `maxHeight` form docks it on the keyboard, centred, sized to its content up to `maxHeight` and the room above the keyboard, independent of the anchor (see [Editing inside the panel](#editing-inside-the-panel)). `endEditing`, push and back end editing and return focus before the page's own layout applies. Use push/back for internal navigation, not another present. Presenting again begins a new retained-page lifetime. Pushing the current ID does nothing; back at the root does nothing. Inactive pages cannot receive touches or accessibility focus. Cached views are released on dismissal, while app models may survive. Page bodies default to no scaling; opt into `contentScaling: .fit` for visual mapping. Container geometry, clipping and content visibility share one animation clock. SwiftUI models update in place; replacing a factory does not recreate a cached ID.

### Page motion

`OverlayPage` and `OverlayPage.swiftUI` both accept `contentLayout` (default `.stable`)
and `contentScaling: OverlayContentScaling` (default `.none`). Layout and visual
mapping are independent: `.stable` keeps the destination allocation, `.viewport`
lays out at the current visible size, and `.fit` uniformly maps that allocation to
the visible bounds, aligned top-leading (including RTL). `.viewport` plus `.fit`
has a scale of one. Scaling affects only the library wrapper, not caller transforms
or `OverlayPageChrome`; chrome stays at its actual point size. Reduce Motion disables
scaling. Reusing a page ID reuses its initial content and presentation policies.

```swift
let pages = OverlayPages(controller: controller, transitionStyle: .blurredCrossfade)
let menu = OverlayPage(id: "menu", layout: .init(width: .fixed(280), height: .fixed(168)),
                       contentScaling: .fit) { makeMenu() }
```

`OverlayPageTransitionStyle` defaults to `.sequentialFade` (the previous behavior).
`.crossfade` overlaps entering and leaving content; `.blurredCrossfade` adds a brief
native defocus. Styles apply only to page exchanges, not initial presentation or
final dismissal. All effects share the geometry clock, preserve current values
on reversal, and release blur resources at rest/cancel. `.immediate` also completes
effects immediately. Reduce Motion or Reduce Transparency disables defocus.
The style is fixed for each `OverlayPages` instance; it never interprets page IDs.

## SwiftUI triggers

```swift
OverlayButton(controller: AnchoredOverlayController, layout: OverlayLayout,
              appearance: OverlayAppearance = .standard,
              accessibilityLabel: String, dismissLabel: String,
              allowsKeyboardOverlap: Bool = true,
              @ViewBuilder label: () -> Label,
              @ViewBuilder content: () -> Content)

OverlayMenuButton(controller: AnchoredOverlayController,
                  systemImage: String = "plus", label: String,
                  dismissLabel: String, preferredSize: CGSize,
                  appearance: OverlayAppearance = .standard,
                  allowsKeyboardOverlap: Bool = true,
                  @ViewBuilder content: @escaping () -> Content)
```

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `controller` | Required | Stable controller shared with this trigger. |
| `layout / preferredSize` | Required | Dynamic layout for OverlayButton; fixed size for OverlayMenuButton. |
| `appearance` | .standard | Outer shell; avoid duplicating a background in the content. |
| `accessibilityLabel / label` | Required | Localized trigger label. OverlayButton also takes a separate label view builder. |
| `systemImage` | "plus" | OverlayMenuButton SF Symbol name. |
| `dismissLabel` | Required | Localized dismissal accessibility label. |
| `allowsKeyboardOverlap` | true | Try to cover the keyboard. |
| `label closure` | Required on OverlayButton | Arbitrary SwiftUI trigger appearance. |
| `content closure` | Required | SwiftUI page content. |

`OverlayButton` updates the same mounted content tree when parent state changes, automatically invalidates natural height, honors `.disabled`, and cancels only the presentation it owns when dismantled. Keep identity stable; changing `.id` resets state. Its UIViewRepresentable lifecycle methods and Coordinator are SwiftUI plumbing, not additional options. OverlayMenuButton is a convenience wrapper around this behavior.

## Controls and content protocols

### Boundary highlights

UIKit content passed to `present` or returned by an `OverlayPage` factory can
conform to `OverlayBoundaryHighlighting`:

```swift
var overlayBoundaryHighlights: [OverlayBoundaryHighlight] {
  selectedVisibleImageViews.map {
    OverlayBoundaryHighlight(view: $0, shape: .roundedRect(radius: 6),
                             clippedTo: collectionView, color: .systemBlue, lineWidth: 2)
  }
}
```

The library completes the selection border **only along the panel boundary**
inside the supplied regions. Keep each item's own border, badge and selection
model in the app. A viewport clips coverage but does not acquire a border.

| Member | Default | Contract |
| --- | --- | --- |
| `view` | Required, weak | Target view in this content's subtree. Detached or hidden targets are ignored. |
| `shape` | `.bounds` | Target-local bounds or `.roundedRect(radius:)` with circular corners; follows 2D affine transforms. |
| `clippedTo` | `nil`, weak | Optional ancestor viewport; intersects coverage with its bounds. Ancestors with `clipsToBounds` also contribute rectangular clipping. Arbitrary layer masks and perspective transforms are not interpreted. |
| `color` | `.systemBlue` | Dynamic UIColor, resolved again for trait changes. |
| `lineWidth` | `2` | Inside stroke width in panel points, unaffected by page content scaling. Nonpositive or nonfinite widths disable the highlight. |

The getter is sampled after layout on the controller's existing display-link
clock, even when panel geometry is stationary. Return only visible selected
items, keep the getter inexpensive and free of side effects. No scroll delegate,
invalidation call, extra timer or panel-radius calculation is required. Unchanged
drawing snapshots do not rewrite layers. Overlapping entries paint in array order.

The renderer shares the panel's live corner geometry: system continuous corners
on iOS 26+, the same path fallback as the panel on iOS 16–25. Each page's renderer
sits above its body and below its chrome, follows body visibility, and is removed
with the page host on dismissal/cancellation. It adds no hit targets or accessibility
elements. SwiftUI-only content requires a UIKit wrapper adopting this protocol.

```swift
OverlayControlMetrics()
OverlayMenuContent(items: [OverlayMenuContent.Item],
                   metrics: OverlayControlMetrics = .init(),
                   accentColor: UIColor = .systemBlue)
OverlayMenuContent.Item(title: String, systemImage: String,
                       accessibilityIdentifier: String? = nil,
                       isSelected: Bool = false, isEnabled: Bool = true,
                       action: @escaping () -> Void)
```

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `diameter` | 40 | Visual control and menu icon-disc diameter. |
| `hitSize` | 44 | Minimum action control hit area; parent must reserve space. |
| `symbolSize` | 16 | SF Symbol point size, medium weight/scale. |
| `symbolBox` | 20 | Menu icon layout box. |
| `menuRadius` | 40 | Menu shell radius used to derive internal spacing; apply it to appearance too. |
| `rowHeight` | 56 | Minimum menu row height. |
| `labelGap` | 12 | Space between icon, label and trailing check area. |
| `menuSideInset` | Derived / read-only | `max(0, menuRadius - diameter / 2)`; 20 by default. |
| `menuVerticalInset` | Derived / read-only | `max(0, menuRadius - rowHeight / 2)`; 12 by default. |
| `symbolConfiguration` | Derived / read-only | UIImage.SymbolConfiguration from symbolSize, medium weight and scale. |
| `items` | Required | Ordered menu actions. |
| `metrics` | .init() | Shared visual metrics. Modify fields on a variable before passing. |
| `accentColor` | .systemBlue | Selected row label, icon and checkmark color. |
| `Item.title / systemImage` | Required | Localized row title and SF Symbol name; read-only. |
| `Item.accessibilityIdentifier` | nil | Optional UI automation identifier. |
| `Item.isSelected` | false | Show accent color, checkmark and selected accessibility trait. |
| `Item.isEnabled` | true | Enable row interaction. |
| `Item.action` | Required | Runs on tap; dismissal/navigation is the caller’s decision. |

Metrics are values captured by each constructed control. Item state is read when constructing `OverlayMenuContent`; it is not a live binding or a public in-place menu update API. Build replacement content or supply your own reactive content when row state needs to change.

```swift
OverlayActionButton(metrics: OverlayControlMetrics = .init())
OverlayActionBar(leading: UIView, trailing: UIView, center: UIView? = nil,
                 centerSize: CGSize = CGSize(width: 74, height: 74),
                 metrics: OverlayControlMetrics = .init(), sideInset: CGFloat = 12,
                 rowHeight: CGFloat = 44, bottomMargin: CGFloat = 12,
                 contentSpacing: CGFloat = 12)
```

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `OverlayActionButton.metrics` | .init() / read-only | Control geometry captured at initialization. |
| `actionStyle` | .neutral | `.neutral` or `.emphasized`; uses native glass on iOS 26+, filled configuration earlier. |
| `accentColor` | .systemBlue | Background tint for emphasized actions. |
| `horizontalPadding` | 0 | Horizontal content padding. |
| `leading / trailing` | Required | Leading fixed-diameter and trailing intrinsic-width controls. |
| `center` | nil | Optional custom center control. |
| `centerSize` | 74 × 74 | Explicit center-control size. |
| `metrics` | .init() | Visual diameter and hit area for side controls. |
| `sideInset` | 12 | Base horizontal margin, plus supplied safe-area side clearance. |
| `rowHeight` | 44 | Actual read-only height is max(requested, metrics.hitSize, center height if present). |
| `bottomMargin` | 12 | Minimum bottom spacing; read-only after initialization. |
| `contentSpacing` | 12 | Space above controls when calculating contentBottomInset; read-only. |
| `safeAreaClearance` | .zero | Mutable UIEdgeInsets supplied by page safe-area callbacks. |
| `controlsGuide` | Read-only | UILayoutGuide for additional app-owned controls. |
| `contentBottomInset` | Derived / read-only | `max(bottomMargin, safeAreaClearance.bottom) + rowHeight + contentSpacing`. |

Set titles/images/loading with the standard UIButton configuration and actions with UIKit APIs. Style changes preserve the existing title, image and activity indicator. Buttons default to white foregrounds; appearance can override them. OverlayActionBar is a full-viewport chrome view; its leading/trailing wrappers reserve the minimum hit area. When used outside it, reserve those hit bounds yourself.

### Action appearance

```swift
OverlayActionAppearance(material: Material = .automatic,
                        backingColor: UIColor? = nil, foregroundColor: UIColor? = nil,
                        fallbackBackgroundColor: UIColor? = nil)
```

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `OverlayActionButton.appearance` | .automatic | Visual treatment independent of actionStyle. |
| `material` | .automatic | `.automatic`, `.clearGlass` or `.regularGlass`. |
| `backingColor` | nil | Paint beneath native glass; nil uses no explicit backing. |
| `foregroundColor` | nil | Overrides the default white foreground. |
| `fallbackBackgroundColor` | nil | Filled fallback; otherwise uses backingColor or style-derived background. |
| `.automatic` | Default appearance | Restores actionStyle/accentColor-derived visuals. |
| `.clearGlass(backingColor:foregroundColor:)` | nil / .white | Convenience appearance; also uses backingColor as its fallback. |

`OverlayActionButton.appearance` defaults to `OverlayActionAppearance.automatic`.
Explicit appearances can set `material` (`.automatic`, `.clearGlass`, `.regularGlass`),
`backingColor`, `foregroundColor` and `fallbackBackgroundColor`. A backing is actual
paint beneath the material, independent of glass tint. Explicit appearance applies
to either action style; reset to `.automatic` when restoring style-derived visuals.
Dynamic UIColors remain supported. Old systems use a filled fallback; Reduce
Transparency resolves the fallback to an opaque color. Native button state handling
and the minimum hit target remain intact. No app-specific backing opacity is default.

```swift
button.appearance = .clearGlass(backingColor: .black.withAlphaComponent(0.6))
button.appearance = .automatic // restore actionStyle/accentColor defaults
```

### Content protocols

| Parameter / member | Default | Meaning |
| --- | --- | --- |
| `OverlayContentSizing` | Optional protocol | `overlayHeight(forWidth: CGFloat) -> CGFloat` overrides UIKit natural-height fitting. |
| `OverlayContentSafeArea` | Optional protocol | `overlayExtendsToEdges: Bool` defaults to true; `overlaySafeAreaInsetsDidChange(_ insets: UIEdgeInsets)` receives additional panel-local clearance. |
| `OverlayPageChrome` | Optional protocol | `overlayChrome: UIView` supplies a retained foreground layer; live viewport sizing, blank space passes touches to content. |
| `OverlayPageActivity` | Optional protocol | `overlayPageActivityDidChange(isActive: Bool)` starts/stops app resources as a page becomes active/inactive. |

Without edge opt-in, content gets reduced safe bounds. With `OverlayContentSafeArea`, imagery can fill the panel while your controls honor the supplied clearance (currently Home Indicator clearance at the bottom). Returning false from overlayExtendsToEdges opts back out. Callbacks can occur during geometry updates; do not recursively mutate overlay layout. Stable pages retain their destination safe-area insets, preventing transient smaller insets from clamping scroll positions. Viewport pages receive live clearance; chrome frames follow visible bounds and stable-page controls reserve final clearance. Inactive resource ownership is still controlled separately by OverlayPageActivity. Stop cameras, playback and subscriptions when inactive, even though the view is retained.
