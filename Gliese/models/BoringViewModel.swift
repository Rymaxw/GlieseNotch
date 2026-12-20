import Combine
import Defaults
import SwiftUI

class BoringViewModel: NSObject, ObservableObject {
    let coordinator = BoringViewCoordinator.shared
    let detector = FullscreenMediaDetector.shared

    let animationLibrary: BoringAnimations = .init()
    let animation: Animation?

    @Published private(set) var notchState: NotchState = .closed

    @Published var dragDetectorTargeting: Bool = false
    @Published var generalDropTargeting: Bool = false
    @Published var dropZoneTargeting: Bool = false
    @Published var dropEvent: Bool = false
    @Published var anyDropZoneTargeting: Bool = false
    var cancellables: Set<AnyCancellable> = []
    
    @Published var hideOnClosed: Bool = false

    @Published var screenUUID: String?

    @Published var notchSize: CGSize = .zero
    @Published var closedNotchSize: CGSize = .zero
    
    let mirrorOwnerID = UUID()
    
    deinit {
        destroy()
    }

    func destroy() {
        stopCameraPreview()
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    @MainActor
    init(screenUUID: String? = nil) {
        animation = animationLibrary.animation

        super.init()
        
        self.screenUUID = screenUUID
        notchSize = getClosedNotchSize(screenUUID: screenUUID)
        closedNotchSize = notchSize

        Publishers.CombineLatest3($dropZoneTargeting, $dragDetectorTargeting, $generalDropTargeting)
            .map { shelf, drag, general in
                shelf || drag || general
            }
            .sink { [weak self] value in
                self?.anyDropZoneTargeting = value
            }
            .store(in: &cancellables)
        
        setupDetectorObserver()
    }
    
    @MainActor
    private func setupDetectorObserver() {
        let enabledPublisher = Defaults
            .publisher(.hideNotchOption)
            .map(\.newValue)
            .map { $0 != .never }
            .removeDuplicates()

        let screenPublisher = $screenUUID
            .compactMap { $0 }
            .removeDuplicates()

        let fullscreenStatusPublisher = detector.$fullscreenStatus
            .removeDuplicates()

        Publishers.CombineLatest3(screenPublisher, fullscreenStatusPublisher, enabledPublisher)
            .map { screenUUID, fullscreenStatus, enabled in
                let isFullscreen = fullscreenStatus[screenUUID] ?? false
                return enabled && isFullscreen
            }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] shouldHide in
                withAnimation(.smooth) {
                    self?.hideOnClosed = shouldHide
                }
            }
            .store(in: &cancellables)
    }

    @MainActor
    var effectiveClosedNotchHeight: CGFloat {
        let currentScreen = screenUUID.flatMap { NSScreen.screen(withUUID: $0) }
        let noNotchAndFullscreen = hideOnClosed && (currentScreen?.safeAreaInsets.top ?? 0 <= 0 || currentScreen == nil)
        return noNotchAndFullscreen ? 0 : closedNotchSize.height
    }

    @MainActor
    var chinHeight: CGFloat {
        if !Defaults[.hideTitleBar] {
            return 0
        }

        guard let currentScreen = screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }) else {
            return 0
        }

        if notchState == .open { return 0 }

        let menuBarHeight = currentScreen.frame.maxY - currentScreen.visibleFrame.maxY
        let currentHeight = effectiveClosedNotchHeight

        if currentHeight == 0 { return 0 }

        return max(0, menuBarHeight - currentHeight)
    }

    @MainActor
    func setCameraPreviewEnabled(_ enabled: Bool) {
        if enabled {
            startCameraPreview()
        } else {
            stopCameraPreview()
        }
    }

    @MainActor
    func startCameraPreview() {
        guard notchState == .open, coordinator.currentView == .camera else {
            return
        }
        WebcamManager.shared.start(ownerID: mirrorOwnerID)
    }

    @MainActor
    func toggleCameraPreview() {
        guard notchState == .open, coordinator.currentView == .camera else {
            return
        }
        WebcamManager.shared.toggle(ownerID: mirrorOwnerID)
    }

    @MainActor
    func retryCameraPreview() {
        guard notchState == .open, coordinator.currentView == .camera else {
            return
        }
        WebcamManager.shared.retry(ownerID: mirrorOwnerID)
    }

    func stopCameraPreview() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                WebcamManager.shared.stop(ownerID: mirrorOwnerID)
            }
        } else {
            WebcamManager.shared.stopFromDeinit(ownerID: mirrorOwnerID)
        }
    }
    
    @MainActor
    func open() {
        self.notchSize = openNotchSize
        self.notchState = .open
        
        MusicManager.shared.forceUpdate()
    }

    @MainActor
    func close() {
        if SharingStateManager.shared.preventNotchClose {
            return
        }
        stopCameraPreview()
        self.notchSize = getClosedNotchSize(screenUUID: self.screenUUID)
        self.closedNotchSize = self.notchSize
        self.notchState = .closed
        self.coordinator.hideSneakPeek()

        if Defaults[.boringShelf] && !ShelfStateViewModel.shared.isEmpty && Defaults[.openShelfByDefault] {
            coordinator.currentView = .shelf
        } else if !coordinator.openLastTabByDefault {
            coordinator.currentView = .home
        }
    }
}
