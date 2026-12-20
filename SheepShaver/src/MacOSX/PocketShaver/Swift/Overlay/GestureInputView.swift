//
//  GestureInputView.swift
//  SheepShaver_Xcode8
//
//  Created by Carl Björkman on 2025-07-26.
//

import UIKit

class GestureInputView: UIView {
	enum DraggingMode {
		case none
		case twoFingers
		case threeFingers
	}

	enum TwoFingerGestureFingerRelease {
		case firstFinger
		case secondFinger
		case both
	}

	private var touchDictionary = [UITouch: CGPoint]()
	private var draggingMode: DraggingMode = .none
	private var secondFingerTouch: UITouch?
	private var state: OverlayState

	var isDragging: Bool {
		draggingMode != .none
	}

	var reportTwoFingerDragProgress: ((CGFloat) -> Void)?
	var reportThreeFingerDragProgress: ((CGVector) -> Void)?
	var reportSecondFingerDragProgress: ((CGVector) -> Void)?
	var didBeginThreeFingerGesture: (() -> Void)?
	var didReleaseThreeFingerGesture: (() -> Void)?
	var didBeginTwoFingerGesture: (() -> Void)?
	var didReleaseTwoFingerGesture: (() -> Void)?
	var didReleaseOneFingerDuringTwoFingerGesture: ((TwoFingerGestureFingerRelease) -> Void)?

	init(state: OverlayState) {
		self.state = state

		super.init(frame: .zero)

		isMultipleTouchEnabled = true
		backgroundColor = .darkGray.withAlphaComponent(0)

	}

#if targetEnvironment(macCatalyst)
	// Catalyst: SDL's window transposes on refocus and clamps mouse-x, so the
	// guest cursor follows the UIKit pointer instead. Buttons still go through
	// SDL. Hover covers button-up moves; touchesMoved covers drags.
	private weak var catalystHover: UIHoverGestureRecognizer?

	override func didMoveToWindow() {
		super.didMoveToWindow()
		// Attach to the window, not this view: SDL's transposed view geometry
		// can shrink this view and clip the pointer at the wrong edge.
		if let window, catalystHover == nil {
			let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleCatalystPointerHover(_:)))
			window.addGestureRecognizer(hover)
			catalystHover = hover
		}
		if let window {
			installCatalystScrollRecognizer(on: window)
		}
	}

	@objc private func handleCatalystPointerHover(_ recognizer: UIHoverGestureRecognizer) {
		guard state != .editingGamepad, let window else { return }
		let p = recognizer.location(in: window)
		objc_ADBMouseMovedFromWindowPoint(p.x, p.y)
	}

	// Catalyst: SDL takes wheel input from GCMouse, which gets no scroll events
	// here. A pan recognizer that accepts only scroll input (no touch types)
	// sees mouse wheel and trackpad scrolling without taking clicks or drags.
	private weak var catalystScroll: UIPanGestureRecognizer?
	private var catalystScrollRemainder: CGFloat = 0
	// Points of scroll per wheel step.
	private static let catalystScrollStep: CGFloat = 12

	private func installCatalystScrollRecognizer(on window: UIWindow) {
		guard catalystScroll == nil else { return }
		let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleCatalystScroll(_:)))
		scroll.allowedScrollTypesMask = .all
		scroll.allowedTouchTypes = []
		scroll.cancelsTouchesInView = false
		window.addGestureRecognizer(scroll)
		catalystScroll = scroll
	}

	@objc private func handleCatalystScroll(_ recognizer: UIPanGestureRecognizer) {
		switch recognizer.state {
		case .began:
			catalystScrollRemainder = 0
		case .changed:
			break
		default:
			catalystScrollRemainder = 0
			return
		}
		guard state != .editingGamepad else { return }
		// Translation follows the content, already adjusted for the user's
		// natural scrolling setting: positive y shows content above, which is
		// a wheel-up step.
		let dy = recognizer.translation(in: recognizer.view).y
		recognizer.setTranslation(.zero, in: recognizer.view)
		catalystScrollRemainder += dy
		let steps = Int(catalystScrollRemainder / Self.catalystScrollStep)
		guard steps != 0 else { return }
		catalystScrollRemainder -= CGFloat(steps) * Self.catalystScrollStep
		objc_ADBMouseWheelSteps(steps)
	}
#endif
	
	required init?(coder: NSCoder) { fatalError() }

	// MARK: - Pinch zoom (iOS)

	/// Whether the Mac screen is currently zoomed in. While it is, moving two fingers
	/// together pans the zoomed screen even without pinching.
	var isZoomedIn: (() -> Bool)?
	var didBeginZoomGesture: (() -> Void)?
	/// Scale factor since the last report, and where the fingers' midpoint was and is now
	/// (in this view's coordinates, which are the screen's: the overlay is never zoomed).
	var reportZoomGesture: ((_ factor: CGFloat, _ from: CGPoint, _ to: CGPoint) -> Void)?
	var didEndZoomGesture: (() -> Void)?
	/// The view whose coordinates SDL uses (the SDL container). Steering positions are
	/// taken in it so they stay right while the container is zoomed or shifted.
	weak var sdlCoordinateView: UIView?

	private var isZooming = false
	private var zoomStartDistance: CGFloat = 0
	private var zoomStartFocal: CGPoint = .zero
	private var zoomLastDistance: CGFloat = 0
	private var zoomLastFocal: CGPoint = .zero

	/// A pinch begins when the finger distance changes by this fraction...
	private static let zoomScaleThreshold: CGFloat = 0.12
	/// ...or, while zoomed in, when both fingers move together this far (a pan).
	private static let zoomPanThreshold: CGFloat = 24

	// MARK: - Touch forwarding to SDL

	// Touches are handed straight to SDL's view (sdlCoordinateView), not up the responder
	// chain: UIKit drops a touch forwarded up the chain outside its own delivery, and a
	// held touch is forwarded later, from a timer or once the finger has lifted.
	//
	// SDL turns the first finger into the mouse, and in direct touch mode it presses the
	// button the moment the finger lands. A pinch would then start with a click and drag
	// at the first finger. So a single direct touch is held back for a moment: if a second
	// finger follows within that time, SDL never sees the gesture. A touch that moves,
	// lifts or outlasts the hold is handed on unchanged, so taps, double-clicks and drags
	// still reach the Mac, just up to holdInterval later.
	private var forwardedTouches = Set<UITouch>()
	private var heldTouch: UITouch?
	private var heldTouchStart: CGPoint = .zero
	private var heldEvent: UIEvent?
	private var heldWork: DispatchWorkItem?
	/// Set for a touch sequence (first finger down to last finger up) that SDL must not see.
	private var sequenceHiddenFromSDL = false

	private static let holdInterval: TimeInterval = 0.12
	/// How long a quick tap's press lasts once it is handed on (see touchesEnded).
	private static let tapReleaseDelay: TimeInterval = 0.05
	private static let holdMoveTolerance: CGFloat = 10

	private func forwardBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
		guard !touches.isEmpty else { return }
		forwardedTouches.formUnion(touches)
		if let sdlView = sdlCoordinateView {
			sdlView.touchesBegan(touches, with: event)
		} else {
			super.touchesBegan(touches, with: event)
		}
	}

	private func forwardMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
		let forwarded = touches.intersection(forwardedTouches)
		guard !forwarded.isEmpty else { return }
		if let sdlView = sdlCoordinateView {
			sdlView.touchesMoved(forwarded, with: event)
		} else {
			super.touchesMoved(forwarded, with: event)
		}
	}

	private func forwardEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
		let forwarded = touches.intersection(forwardedTouches)
		guard !forwarded.isEmpty else { return }
		forwardedTouches.subtract(forwarded)
		if let sdlView = sdlCoordinateView {
			sdlView.touchesEnded(forwarded, with: event)
		} else {
			super.touchesEnded(forwarded, with: event)
		}
	}

	private func forwardCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
		let forwarded = touches.intersection(forwardedTouches)
		guard !forwarded.isEmpty else { return }
		forwardedTouches.subtract(forwarded)
		if let sdlView = sdlCoordinateView {
			sdlView.touchesCancelled(forwarded, with: event)
		} else {
			super.touchesCancelled(forwarded, with: event)
		}
	}

	/// Hands the held touch on to SDL, as it would have gone without the hold.
	private func releaseHeldTouch() {
		guard let touch = heldTouch else { return }
		let event = heldEvent
		dropHeldTouch()
		forwardBegan([touch], with: event)
	}

	private func dropHeldTouch() {
		heldWork?.cancel()
		heldWork = nil
		heldTouch = nil
		heldEvent = nil
	}

	/// No zoom while the on-screen keyboard is open: two fingers then shift the screen
	/// up above the keyboard, as before, and the first finger is not held back.
	private var zoomAllowed: Bool {
		state == .normal || state == .showingGamepad
	}

	/// Landing fingers are held back in every state but gamepad editing, the open keyboard
	/// included: there a three-finger swipe closes the keyboard, and without the hold its
	/// first finger clicked the Mac where it landed (taking the focus from the window one
	/// was typing into). Only zooming needs zoomAllowed.
	private var holdAllowed: Bool {
		state != .editingGamepad
	}

	private func shouldHold(_ touches: Set<UITouch>) -> Bool {
#if targetEnvironment(macCatalyst)
		return false
#else
		guard holdAllowed else { return false }
		// Only plain finger touches that SDL turns into a mouse press. In steering
		// (hover) and relative mode the first finger only moves the cursor.
		guard touches.count == 1,
			  let touch = touches.first,
			  touch.type == .direct else {
			return false
		}
		return !objc_ADBHoversOnMouseDown()
#endif
	}

	private func hold(_ touch: UITouch, with event: UIEvent?) {
		heldTouch = touch
		heldTouchStart = touch.location(in: self)
		heldEvent = event
		let work = DispatchWorkItem { [weak self] in
			self?.releaseHeldTouch()
		}
		heldWork = work
		DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdInterval, execute: work)
	}

	private func twoFingerGeometry() -> (distance: CGFloat, focal: CGPoint)? {
		guard touchDictionary.count == 2 else { return nil }
		let points = touchDictionary.keys.map { $0.location(in: self) }
		let a = points[0], b = points[1]
		return (hypot(b.x - a.x, b.y - a.y), CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
	}

	private func beginZoom(with event: UIEvent?, distance: CGFloat, focal: CGPoint) {
		isZooming = true
		sequenceHiddenFromSDL = true
		dropHeldTouch()
		// A touch SDL already has (it outlasted the hold) is withdrawn: SDL then
		// releases the button where the finger is.
		forwardCancelled(forwardedTouches, with: event)
		didBeginZoomGesture?()
		if zoomStartDistance > 0 {
			reportZoomGesture?(distance / zoomStartDistance, zoomStartFocal, focal)
		}
		zoomLastDistance = distance
		zoomLastFocal = focal
	}

	/// Returns true while a zoom gesture owns the touches.
	private func handleZoomMove(with event: UIEvent?) -> Bool {
#if targetEnvironment(macCatalyst)
		return false
#else
		if !isZooming {
			guard zoomAllowed else { return false }
			guard draggingMode == .twoFingers,
				  zoomStartDistance > 0,
				  let (distance, focal) = twoFingerGeometry() else {
				return false
			}
			let scaleChange = abs(distance / zoomStartDistance - 1)
			let focalMove = hypot(focal.x - zoomStartFocal.x, focal.y - zoomStartFocal.y)
			let isPan = (isZoomedIn?() ?? false) && focalMove > Self.zoomPanThreshold
			guard scaleChange > Self.zoomScaleThreshold || isPan else {
				return false
			}
			beginZoom(with: event, distance: distance, focal: focal)
			return true
		}
		if let (distance, focal) = twoFingerGeometry(), zoomLastDistance > 0 {
			reportZoomGesture?(distance / zoomLastDistance, zoomLastFocal, focal)
			zoomLastDistance = distance
			zoomLastFocal = focal
		}
		return true
#endif
	}

	private func endZoomIfFinished() {
		guard isZooming, touchDictionary.isEmpty else { return }
		isZooming = false
		draggingMode = .none
		secondFingerTouch = nil
		zoomStartDistance = 0
		didEndZoomGesture?()
	}

	// MARK: - Touches

	override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
		let sequenceStarts = touchDictionary.isEmpty
		if sequenceStarts {
			sequenceHiddenFromSDL = false
		}

		if state != .editingGamepad {
			if isZooming || sequenceHiddenFromSDL {
				// SDL is not part of this gesture.
			} else if heldTouch != nil {
				// A second finger while the first is still held: a two-finger
				// gesture, which SDL does not see at all.
				dropHeldTouch()
				sequenceHiddenFromSDL = true
			} else if sequenceStarts && shouldHold(touches) {
				hold(touches.first!, with: event)
			} else if sequenceStarts && touches.count > 1 && shouldHoldAny(touches) {
				// Two fingers landing together in direct touch mode.
				sequenceHiddenFromSDL = true
			} else {
				forwardBegan(touches, with: event)
			}
		}

		if touchDictionary.count == 1,
		   secondFingerTouch == nil {
			secondFingerTouch = Array(touches).first!
		}

		for touch in touches {
			touchDictionary[touch] = touch.location(in: self)
		}

		if isZooming {
			return
		}

		if touchDictionary.count >= 3 {
			draggingMode = .threeFingers
			zoomStartDistance = 0
			didBeginThreeFingerGesture?()
		} else if touchDictionary.count >= 2 {
			draggingMode = .twoFingers
			if let (distance, focal) = twoFingerGeometry() {
				zoomStartDistance = distance
				zoomStartFocal = focal
			}
			didBeginTwoFingerGesture?()
		 }

#if !targetEnvironment(macCatalyst)
		// iOS: snap the cursor to the steering finger as it lands. draggingMode
		// must be set first for the three-finger guard. No-op outside hover mode.
		forwardSteeringTouchPosition(from: touches)
#endif
	}

	private func shouldHoldAny(_ touches: Set<UITouch>) -> Bool {
#if targetEnvironment(macCatalyst)
		return false
#else
		return holdAllowed && touches.allSatisfy { $0.type == .direct } && !objc_ADBHoversOnMouseDown()
#endif
	}

#if !targetEnvironment(macCatalyst)
	// Sole cursor driver during two-finger steering: forwards the steering
	// finger's position. The steering finger is the tracked touch that
	// isn't secondFingerTouch, picked by min hashValue so the choice is stable
	// within a gesture (a simultaneous two-finger landing never sets
	// secondFingerTouch). Three-finger gestures and zooming don't move the cursor.
	private func forwardSteeringTouchPosition(from touches: Set<UITouch>) {
		guard state != .editingGamepad, draggingMode != .threeFingers, !isZooming, let window else {
			return
		}
		let steeringTouch = touchDictionary.keys
			.filter { $0 != secondFingerTouch }
			.min { $0.hashValue < $1.hashValue }
		guard let steeringTouch, touches.contains(steeringTouch) else {
			return
		}
		// SDL's coordinates are the container's own, which differ from the window's
		// while the container is zoomed or shifted up for the keyboard.
		let p = steeringTouch.location(in: sdlCoordinateView ?? window)
		objc_ADBMouseMovedFromWindowPoint(p.x, p.y)
	}
#endif

	override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
		if let held = heldTouch, touches.contains(held) {
			let p = held.location(in: self)
			if hypot(p.x - heldTouchStart.x, p.y - heldTouchStart.y) > Self.holdMoveTolerance {
				releaseHeldTouch()
			}
		}

		if handleZoomMove(with: event) {
			return
		}

		forwardMoved(touches, with: event)

#if targetEnvironment(macCatalyst)
		// A Catalyst mouse drag arrives as a single touch. Route it through the
		// same bypass, since hover only fires with no button pressed.
		if state != .editingGamepad, touchDictionary.count == 1,
		   let touch = touches.first, let window {
			let p = touch.location(in: window)
			objc_ADBMouseMovedFromWindowPoint(p.x, p.y)
		}
#endif

#if !targetEnvironment(macCatalyst)
		// iOS: only the steering finger drives the cursor.
		forwardSteeringTouchPosition(from: touches)
#endif

		if let secondFingerTouch,
		   let prevSecondFingerPos = touchDictionary[secondFingerTouch] {
			let newSecondFingerPos = secondFingerTouch.location(in: self)
			let secondFingerTouchDelta = CGVector(
				dx: newSecondFingerPos.x - prevSecondFingerPos.x,
				dy: newSecondFingerPos.y - prevSecondFingerPos.y
			)
			if secondFingerTouchDelta != .zero {
				reportSecondFingerDragProgress?(secondFingerTouchDelta)
			}
		}

		if draggingMode != .none {
			var totalDeltaXUp: CGFloat = 0
			var totalDeltaXDown: CGFloat = 0
			var totalDeltaYUp: CGFloat = 0
			var totalDeltaYDown: CGFloat = 0

			for touch in touches {
				guard let previousPos = touchDictionary[touch] else {
					print("-- unexpected")
					continue
				}
				let newXPos = touch.location(in: self).x
				let deltaX = newXPos - previousPos.x
				if deltaX < 0 {
					totalDeltaXUp = min(deltaX, totalDeltaXUp)
				} else {
					totalDeltaXDown = max(deltaX, totalDeltaXDown)
				}

				let newYPos = touch.location(in: self).y
				let deltaY = newYPos - previousPos.y
				if deltaY < 0 {
					totalDeltaYUp = min(deltaY, totalDeltaYUp)
				} else {
					totalDeltaYDown = max(deltaY, totalDeltaYDown)
				}

				touchDictionary[touch] = .init(x: newXPos, y: newYPos)
			}
			
			let totalDeltaX = totalDeltaXUp + totalDeltaXDown
			let totalDeltaY = totalDeltaYUp + totalDeltaYDown

			switch draggingMode {
			case .twoFingers:
				reportTwoFingerDragProgress?(totalDeltaY)
			case .threeFingers:
				reportThreeFingerDragProgress?(.init(dx: totalDeltaX, dy: totalDeltaY))
			default:
				fatalError()
			}
		}
	}

	override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
		var endingNow = touches
		if let held = heldTouch, touches.contains(held) {
			// A quick tap, still held back: SDL gets the press now and the release
			// a moment later. Both at once would reach the Mac within one poll of the
			// mouse, and the click would be lost.
			releaseHeldTouch()
			endingNow.remove(held)
			DispatchQueue.main.asyncAfter(deadline: .now() + Self.tapReleaseDelay) { [weak self] in
				self?.forwardEnded([held], with: event)
			}
		}
		forwardEnded(endingNow, with: event)

		for touch in touches {
			touchDictionary[touch] = nil
		}

		if isZooming {
			// The two-finger gesture was taken over by the zoom; its click and
			// swipe handling was cancelled when the zoom began.
			endZoomIfFinished()
			return
		}

		if draggingMode == .twoFingers {
			let fingerRelease: TwoFingerGestureFingerRelease
			if touches.count > 1 || touchDictionary.isEmpty {
				fingerRelease = .both
			} else if touches.first == secondFingerTouch {
				fingerRelease = .secondFinger
			} else {
				fingerRelease = .firstFinger
			}
			didReleaseOneFingerDuringTwoFingerGesture?(fingerRelease)
		}

		if (secondFingerTouch != nil && touches.contains(secondFingerTouch!)) || touchDictionary.isEmpty {
			self.secondFingerTouch = nil
		}

		if touchDictionary.isEmpty {
			let draggingModeAtRelease = draggingMode
			draggingMode = .none
			switch draggingModeAtRelease {
			case .threeFingers:
				didReleaseThreeFingerGesture?()
			case .twoFingers:
				didReleaseTwoFingerGesture?()
			default: break
			}
		}
	}

	override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
		if let held = heldTouch, touches.contains(held) {
			dropHeldTouch()
		}
		forwardCancelled(touches, with: event)

		for touch in touches {
			touchDictionary[touch] = nil
		}
		if isZooming {
			endZoomIfFinished()
			return
		}
		if touchDictionary.count <= 1 {
			secondFingerTouch = nil
		}
		if touchDictionary.isEmpty {
			let wasThreeFingerDragging = draggingMode == .threeFingers
			draggingMode = .none
			if wasThreeFingerDragging {
				didReleaseThreeFingerGesture?()
			}
		}
	}

	func set(state: OverlayState) {
		let previousState = self.state
		self.state = state

		if previousState != .editingGamepad && state == .editingGamepad {
			UIView.animate(withDuration: 0.3) {
				self.backgroundColor = .darkGray.withAlphaComponent(0.8)
			}
		} else if previousState == .editingGamepad && state != .editingGamepad {
			UIView.animate(withDuration: 0.3) {
				self.backgroundColor = .darkGray.withAlphaComponent(0)
			}
		}
	}
}
