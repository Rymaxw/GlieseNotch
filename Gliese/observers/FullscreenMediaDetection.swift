import Foundation
import Combine
import Defaults
import MacroVisionKit

@MainActor
final class FullscreenMediaDetector: ObservableObject {
    static let shared = FullscreenMediaDetector()
    
    @Published var fullscreenStatus: [String: Bool] = [:]
    
    private var monitorTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var lastSpaces: [MacroVisionKit.FullScreenMonitor.SpaceInfo] = []
    
    private init() {
        startMonitoring()
        Defaults.publisher(.hideNotchOption)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateStatus(with: self.lastSpaces)
            }
            .store(in: &cancellables)
        MusicManager.shared.$bundleIdentifier
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateStatus(with: self.lastSpaces)
            }
            .store(in: &cancellables)
    }
    
    deinit {
        monitorTask?.cancel()
    }
    
    private func startMonitoring() {
        monitorTask = Task { @MainActor in
            let stream = await FullScreenMonitor.shared.spaceChanges()
            for await spaces in stream {
                self.lastSpaces = spaces
                self.updateStatus(with: spaces)
            }
        }
    }
    
    private func updateStatus(with spaces: [MacroVisionKit.FullScreenMonitor.SpaceInfo]) {
        var newStatus: [String: Bool] = [:]
        let option = Defaults[.hideNotchOption]
        let musicSourceBundle = MusicManager.shared.bundleIdentifier
        
        for space in spaces {
            guard let uuid = space.screenUUID else { continue }
            let shouldDetect: Bool
            switch option {
            case .always:
                shouldDetect = true
            case .nowPlayingOnly:
                if let musicSourceBundle, !musicSourceBundle.isEmpty {
                    shouldDetect = space.runningApps.contains(musicSourceBundle)
                } else {
                    shouldDetect = false
                }
            case .never:
                shouldDetect = false
            }
            newStatus[uuid] = shouldDetect
        }
        
        self.fullscreenStatus = newStatus
    }
}

