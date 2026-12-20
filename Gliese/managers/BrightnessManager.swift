import AppKit

final class BrightnessManager: ObservableObject {
	static let shared = BrightnessManager()

	@Published private(set) var rawBrightness: Float = 0
	@Published private(set) var lastChangeAt: Date = .distantPast

	private let client = XPCHelperClient.shared
	private var activeTask: Task<Void, Never>?
	private var pendingDelta: Float = 0
	private var pendingAbsolute: Float?

	private init() { refresh() }

	func refresh() {
		Task { @MainActor in
			if let current = await client.currentScreenBrightness() {
				publish(brightness: current, touchDate: false)
			}
		}
	}

	@MainActor func setRelative(delta: Float) {
		pendingAbsolute = nil
		pendingDelta += delta
		drainUpdatesIfNeeded(showHUD: true)
	}

	@MainActor func setAbsolute(value: Float) {
		pendingDelta = 0
		pendingAbsolute = max(0, min(1, value))
		drainUpdatesIfNeeded(showHUD: false)
	}

	@MainActor private func drainUpdatesIfNeeded(showHUD: Bool) {
		guard activeTask == nil else { return }
		activeTask = Task { @MainActor [weak self] in
			while let self {
				if let absVal = self.pendingAbsolute {
					self.pendingAbsolute = nil
					let ok = await self.client.setScreenBrightness(absVal)
					if ok {
						self.publish(brightness: absVal, touchDate: true)
					} else {
						self.refresh()
					}
				} else if self.pendingDelta != 0 {
					let delta = self.pendingDelta
					self.pendingDelta = 0
					let starting = await self.client.currentScreenBrightness() ?? self.rawBrightness
					let target = max(0, min(1, starting + delta))
					let ok = await self.client.setScreenBrightness(target)
					if ok {
						self.publish(brightness: target, touchDate: true)
					} else {
						self.refresh()
					}
					if showHUD {
						BoringViewCoordinator.shared.toggleSneakPeek(status: true, type: .brightness, value: CGFloat(target))
					}
				} else {
					break
				}
			}
			self?.activeTask = nil
		}
	}

	@MainActor private func publish(brightness: Float, touchDate: Bool) {
		if self.rawBrightness != brightness || touchDate {
			if touchDate { self.lastChangeAt = Date() }
			self.rawBrightness = brightness
		}
	}
}

final class KeyboardBacklightManager: ObservableObject {
	static let shared = KeyboardBacklightManager()

	@Published private(set) var rawBrightness: Float = 0
	@Published private(set) var lastChangeAt: Date = .distantPast

	private let client = XPCHelperClient.shared
	private var activeTask: Task<Void, Never>?
	private var pendingDelta: Float = 0

	private init() { refresh() }

	func refresh() {
		Task { @MainActor in
			if let current = await client.currentKeyboardBrightness() {
				publish(brightness: current, touchDate: false)
			}
		}
	}

	@MainActor func setRelative(delta: Float) {
		pendingDelta += delta
		guard activeTask == nil else { return }
		activeTask = Task { @MainActor [weak self] in
			while let self, self.pendingDelta != 0 {
				let stepDelta = self.pendingDelta
				self.pendingDelta = 0
				let starting = await self.client.currentKeyboardBrightness() ?? self.rawBrightness
				let target = max(0, min(1, starting + stepDelta))
				let ok = await self.client.setKeyboardBrightness(target)
				if ok {
					self.publish(brightness: target, touchDate: true)
				} else {
					self.refresh()
				}
				BoringViewCoordinator.shared.toggleSneakPeek(
					status: true,
					type: .backlight,
					value: CGFloat(target)
				)
			}
			self?.activeTask = nil
		}
	}

	@MainActor private func publish(brightness: Float, touchDate: Bool) {
		if self.rawBrightness != brightness || touchDate {
			if touchDate { self.lastChangeAt = Date() }
			self.rawBrightness = brightness
		}
	}
}

