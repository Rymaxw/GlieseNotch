import AppKit
import Combine
import Defaults
import SwiftUI

enum SneakContentType {
    case brightness
    case volume
    case backlight
    case music
}

struct SneakPeekState {
    var show: Bool = false
    var type: SneakContentType = .music
    var value: CGFloat = 0
    var icon: String = ""
}

struct ExpandedItem {
    var show: Bool = false
    var type: SneakContentType = .music
    var value: CGFloat = 0
}

typealias GlieseViewCoordinator = BoringViewCoordinator

@MainActor
class BoringViewCoordinator: ObservableObject {
    static let shared = BoringViewCoordinator()

    @Published var currentView: NotchViews = .home {
        didSet {
            if currentView != .camera {
                WebcamManager.shared.stopAll()
            }
        }
    }
    private var hudEnableTask: Task<Void, Never>?

    @AppStorage("musicLiveActivityEnabled") var musicLiveActivityEnabled: Bool = true
    @AppStorage("openLastTabByDefault") var openLastTabByDefault: Bool = false
    
    @Default(.hudReplacement) var hudReplacement: Bool
    
    @AppStorage("preferred_screen_name") private var legacyPreferredScreenName: String?
    
    @AppStorage("preferred_screen_uuid") var preferredScreenUUID: String? {
        didSet {
            if let uuid = preferredScreenUUID {
                selectedScreenUUID = uuid
            }
            NotificationCenter.default.post(name: Notification.Name.selectedScreenChanged, object: nil)
        }
    }

    @Published var selectedScreenUUID: String = NSScreen.main?.displayUUID ?? ""

    private var accessibilityObserver: Any?
    private var hudReplacementCancellable: AnyCancellable?

    private init() {
        if preferredScreenUUID == nil, let legacyName = legacyPreferredScreenName {
            if let screen = NSScreen.screens.first(where: { $0.localizedName == legacyName }),
               let uuid = screen.displayUUID {
                preferredScreenUUID = uuid
                NSLog("%@", "✅ Migrated display preference from name '\(legacyName)' to UUID '\(uuid)'")
            } else {
                preferredScreenUUID = NSScreen.main?.displayUUID
                NSLog("%@", "⚠️ Could not find display named '\(legacyName)', falling back to main screen")
            }
            legacyPreferredScreenName = nil
        } else if preferredScreenUUID == nil {
            preferredScreenUUID = NSScreen.main?.displayUUID
        }
        
        selectedScreenUUID = preferredScreenUUID ?? NSScreen.main?.displayUUID ?? ""
        accessibilityObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.accessibilityAuthorizationChanged,
            object: nil,
            queue: .main
        ) { notification in
            Task { @MainActor in
                let granted = (notification.userInfo?["granted"] as? Bool) ?? AXIsProcessTrusted()
                if granted && Defaults[.hudReplacement] {
                    await MediaKeyInterceptor.shared.start(promptIfNeeded: false)
                } else if !granted {
                    MediaKeyInterceptor.shared.stop()
                }
            }
        }

        hudReplacementCancellable = Defaults.publisher(.hudReplacement)
            .sink { [weak self] change in
                Task { @MainActor in
                    guard let self = self else { return }

                    self.hudEnableTask?.cancel()
                    self.hudEnableTask = nil

                    if change.newValue {
                        self.hudEnableTask = Task { @MainActor in
                            let granted = await XPCHelperClient.shared.ensureAccessibilityAuthorization(promptIfNeeded: true)
                            if Task.isCancelled { return }

                            if granted {
                                await MediaKeyInterceptor.shared.start()
                            }
                        }
                    } else {
                        MediaKeyInterceptor.shared.stop()
                    }
                }
            }

        Task { @MainActor in
            if Defaults[.hudReplacement] {
                let authorized = await XPCHelperClient.shared.isAccessibilityAuthorized()
                if authorized {
                    await MediaKeyInterceptor.shared.start(promptIfNeeded: false)
                }
            }
        }
    }

    func toggleSneakPeek(
        status: Bool,
        type: SneakContentType,
        duration: TimeInterval = 1.5,
        value: CGFloat = 0,
        icon: String = ""
    ) {
        if type != .music && !Defaults[.hudReplacement] {
            return
        }
        let targetType = status ? type : self.sneakPeek.type
        self.sneakPeekDuration = status ? duration : 1.5
        withAnimation(.smooth) {
            self.sneakPeek = SneakPeekState(show: status, type: targetType, value: value, icon: icon)
        }
    }

    func hideSneakPeek() {
        sneakPeekTask?.cancel()
        sneakPeekTask = nil
        sneakPeekDuration = 1.5
        if sneakPeek.show {
            withAnimation(.smooth) {
                self.sneakPeek = SneakPeekState(show: false, type: self.sneakPeek.type, value: self.sneakPeek.value, icon: self.sneakPeek.icon)
            }
        }
    }

    private var sneakPeekDuration: TimeInterval = 1.5
    private var sneakPeekTask: Task<Void, Never>?

    private func scheduleSneakPeekHide(after duration: TimeInterval) {
        sneakPeekTask?.cancel()
        let activeType = sneakPeek.type
        sneakPeekTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(duration))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            guard self.sneakPeek.show && self.sneakPeek.type == activeType else { return }
            self.hideSneakPeek()
        }
    }

    @Published var sneakPeek: SneakPeekState = .init() {
        didSet {
            if sneakPeek.show {
                scheduleSneakPeekHide(after: sneakPeekDuration)
            } else {
                sneakPeekTask?.cancel()
                sneakPeekTask = nil
            }
        }
    }

    func toggleExpandingView(
        status: Bool,
        type: SneakContentType,
        value: CGFloat = 0
    ) {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.82, blendDuration: 0.1)) {
            self.expandingView = ExpandedItem(show: status, type: type, value: value)
        }
    }

    private var expandingViewTask: Task<Void, Never>?

    @Published var expandingView: ExpandedItem = .init() {
        didSet {
            if expandingView.show {
                expandingViewTask?.cancel()
                let duration: TimeInterval = (expandingView.type == .music ? 3.5 : 3.0)
                let currentType = expandingView.type
                expandingViewTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: .seconds(duration))
                    } catch {
                        return
                    }
                    guard let self, !Task.isCancelled else { return }
                    self.toggleExpandingView(status: false, type: currentType)
                }
            } else {
                expandingViewTask?.cancel()
                expandingViewTask = nil
            }
        }
    }
}
