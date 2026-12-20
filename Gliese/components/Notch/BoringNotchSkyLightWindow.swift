import Cocoa
import SkyLightWindow
import Defaults
import Combine

private enum SkyLightLibrary {
    static let removeWindowsFromSpaces: (@convention(c) (Int32, CFArray, CFArray) -> Int32)? = {
        guard let handler = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW),
              let sym = dlsym(handler, "SLSRemoveWindowsFromSpaces") else {
            return nil
        }
        return unsafeBitCast(sym, to: (@convention(c) (Int32, CFArray, CFArray) -> Int32).self)
    }()
}

extension SkyLightOperator {
    func undelegateWindow(_ window: NSWindow) {
        guard let removeFn = SkyLightLibrary.removeWindowsFromSpaces else {
            return
        }
        _ = removeFn(
            connection,
            [window.windowNumber] as CFArray,
            [space] as CFArray
        )
    }
}

typealias GlieseSkyLightWindow = BoringNotchSkyLightWindow

class BoringNotchSkyLightWindow: NSPanel {
    private var isSkyLightEnabled: Bool = false
    
    override init(
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask,
        backing: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: backing,
            defer: flag
        )
        
        configureWindow()
        setupObservers()
    }
    
    private func configureWindow() {
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = .clear
        isMovable = false
        level = .mainMenu + 3
        hasShadow = false
        isReleasedWhenClosed = false
        
        appearance = NSAppearance(named: .darkAqua)
        
        collectionBehavior = [
            .fullScreenAuxiliary,
            .stationary,
            .canJoinAllSpaces,
            .ignoresCycle,
        ]
        
        updateSharingType()
    }
    
    private func setupObservers() {
        Defaults.publisher(.hideFromScreenRecording)
            .sink { [weak self] _ in
                self?.updateSharingType()
            }
            .store(in: &observers)
    }
    
    private func updateSharingType() {
        if Defaults[.hideFromScreenRecording] {
            sharingType = .none
        } else {
            sharingType = .readWrite
        }
    }
    
    func enableSkyLight() {
        if !isSkyLightEnabled {
            SkyLightOperator.shared.delegateWindow(self)
            isSkyLightEnabled = true
        }
    }
    
    func disableSkyLight() {
        if isSkyLightEnabled {
            SkyLightOperator.shared.undelegateWindow(self)
            isSkyLightEnabled = false
        }
    }
    
    private var observers: Set<AnyCancellable> = []
    
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        NotificationCenter.default.post(name: Notification.Name("GlieseEscapeCloseNotch"), object: nil)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            NotificationCenter.default.post(name: Notification.Name("GlieseEscapeCloseNotch"), object: nil)
            return
        }
        super.keyDown(with: event)
    }
}
