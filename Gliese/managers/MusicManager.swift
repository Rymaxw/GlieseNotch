import AppKit
import Combine
import Defaults
import GlieseCore
import SwiftUI

let defaultImage: NSImage = .init(
    systemSymbolName: "heart.fill",
    accessibilityDescription: "Album Art"
)!

class MusicManager: ObservableObject {
    static let shared = MusicManager()
    private var cancellables = Set<AnyCancellable>()
    private var controllerCancellables = Set<AnyCancellable>()
    private var debounceIdleTask: Task<Void, Never>?

    public private(set) var isNowPlayingDeprecated: Bool = false
    private let mediaChecker = MediaChecker()

    private var activeController: (any MediaControllerProtocol)?
    private let playbackClock = PlaybackClock()
    private var clockSampleDate: Date?
    private var clockSamplePosition: Double?

    @Published var songTitle: String = ""
    @Published var artistName: String = ""
    @Published var albumArt: NSImage = defaultImage
    @Published var isPlaying = false
    @Published var album: String = ""
    @Published var isPlayerIdle: Bool = true
    @Published var avgColor: NSColor = .white
    @Published var bundleIdentifier: String? = nil
    @Published var songDuration: TimeInterval = 0
    @Published var elapsedTime: TimeInterval = 0
    @Published var timestampDate: Date = .init()
    @Published var playbackRate: Double = 1
    @Published var isShuffled: Bool = false
    @Published var repeatMode: RepeatMode = .off
    @Published var volume: Double = 0.5
    @Published var volumeControlSupported: Bool = true
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Published var canFavoriteTrack: Bool = false
    @Published var isFavoriteTrack: Bool = false

    private var artworkData: Data? = nil
    private var artworkGeneration = UUID()

    private var lastArtworkTitle: String = ""
    private var lastArtworkArtist: String = ""
    private var lastArtworkAlbum: String = ""
    private var lastArtworkBundleIdentifier: String? = nil

    init() {
        NotificationCenter.default.publisher(for: Notification.Name.mediaControllerChanged)
            .sink { [weak self] _ in
                self?.setActiveControllerBasedOnPreference()
            }
            .store(in: &cancellables)

        Task { @MainActor in
            do {
                self.isNowPlayingDeprecated = try await self.mediaChecker.checkDeprecationStatus()
                print("Deprecation check completed: \(self.isNowPlayingDeprecated)")
            } catch {
                print("Failed to check deprecation status: \(error). Defaulting to false.")
                self.isNowPlayingDeprecated = false
            }
            
            self.setActiveControllerBasedOnPreference()
        }
    }

    deinit {
        destroy()
    }
    
    public func destroy() {
        debounceIdleTask?.cancel()
        cancellables.removeAll()
        controllerCancellables.removeAll()

        activeController?.stop()
        activeController = nil
    }

    private func createController(for type: MediaControllerType) -> (any MediaControllerProtocol)? {
        if activeController != nil {
            controllerCancellables.removeAll()
            activeController?.stop()
            activeController = nil
        }

        let newController: (any MediaControllerProtocol)?

        switch type {
        case .nowPlaying:
            if !self.isNowPlayingDeprecated {
                newController = NowPlayingController()
            } else {
                return nil
            }
        case .spotify:
            newController = SpotifyController()
        case .youtubeMusic:
            newController = YouTubeMusicController()
        }

        if let controller = newController {
            controller.playbackStatePublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] state in
                    guard let self = self,
                          self.activeController === controller else { return }
                    self.updateFromPlaybackState(state)
                }
                .store(in: &controllerCancellables)
        }

        return newController
    }

    private func setActiveControllerBasedOnPreference() {
        let preferredType = Defaults[.mediaController]
        print("Preferred Media Controller: \(preferredType)")

        let controllerType = (self.isNowPlayingDeprecated && preferredType == .nowPlaying)
            ? .spotify
            : preferredType

        if let controller = createController(for: controllerType) {
            setActiveController(controller)
        } else if controllerType != .spotify, let fallbackController = createController(for: .spotify) {
            setActiveController(fallbackController)
        }
    }

    private func setActiveController(_ controller: any MediaControllerProtocol) {
        activeController = controller
        
        self.canFavoriteTrack = controller.supportsFavorite

        forceUpdate()
    }

    @MainActor
    func applyExternalSourceSnapshot(_ state: PlaybackState) {
        updateFromPlaybackState(state, fromExternalSelection: true)
    }

    @MainActor
    private func updateFromPlaybackState(_ state: PlaybackState, fromExternalSelection: Bool = false) {
        if !fromExternalSelection {
            GlieseMultiSourceMediaManager.shared.ingestPlaybackState(state, isSystemNowPlaying: true)
            if case .manual(let manualSource) = GlieseMultiSourceMediaManager.shared.mode {
                let normalized = MediaControlPolicy.normalizeBundleIdentifier(state.bundleIdentifier)
                let expectedBundle: String = {
                    switch manualSource.provider {
                    case .spotify: return MediaControlPolicy.spotifyBundleID
                    case .brave: return MediaControlPolicy.braveBundleID
                    case .safari: return MediaControlPolicy.safariBundleID
                    }
                }()
                if normalized != expectedBundle {
                    return
                }
            }
        }
        let previousIsPlaying = self.isPlaying
        let previousDuration = self.songDuration
        let previousTimestampDate = self.timestampDate

        if state.isPlaying != self.isPlaying {
            NSLog("%@", "Playback state changed: \(state.isPlaying ? "Playing" : "Paused")")
            withAnimation(.smooth) {
                self.isPlaying = state.isPlaying
                self.updateIdleState(state: state.isPlaying)
            }

            if state.isPlaying && !state.title.isEmpty && !state.artist.isEmpty {
                self.updateSneakPeek()
            }
        }

        let titleChanged = state.title != self.lastArtworkTitle
        let artistChanged = state.artist != self.lastArtworkArtist
        let albumChanged = state.album != self.lastArtworkAlbum
        let bundleChanged = state.bundleIdentifier != self.lastArtworkBundleIdentifier

        let artworkChanged = state.artwork != nil && state.artwork != self.artworkData
        let hasContentChange = titleChanged || artistChanged || albumChanged || artworkChanged || bundleChanged
        let trackChanged = titleChanged || artistChanged || albumChanged || bundleChanged

        if hasContentChange {
            artworkGeneration = UUID()

            if let artwork = state.artwork, let immediateImage = NSImage(data: artwork) {
                withAnimation(.smooth) {
                    self.albumArt = immediateImage
                }
                if Defaults[.coloredSpectrogram] || Defaults[.playerColorTinting] || Defaults[.hudColorMode] == .albumArt {
                    self.calculateAverageColor()
                }
            } else if trackChanged {
                let appIcon = AppIconAsNSImage(for: state.bundleIdentifier)
                if let appIcon {
                    withAnimation(.smooth) {
                        albumArt = appIcon
                    }
                    avgColor = .white
                    if state.artwork == nil && (Defaults[.coloredSpectrogram] || Defaults[.hudColorMode] == .albumArt) {
                        self.calculateAverageColor()
                    }
                } else {
                    albumArt = defaultImage
                    avgColor = .white
                }
            }
            self.artworkData = state.artwork

            if hasContentChange {
                self.lastArtworkTitle = state.title
                self.lastArtworkArtist = state.artist
                self.lastArtworkAlbum = state.album
                self.lastArtworkBundleIdentifier = state.bundleIdentifier
            }

            if !state.title.isEmpty && !state.artist.isEmpty && state.isPlaying {
                self.updateSneakPeek()
            }

        }

        let effectiveRate = state.isPlaying ? max(0.0, state.playbackRate) : 0.0
        let timeChanged = state.currentTime != self.elapsedTime
        let durationChanged = state.duration != self.songDuration
        let playbackRateChanged = effectiveRate != self.playbackRate
        let shuffleChanged = state.isShuffled != self.isShuffled
        let repeatModeChanged = state.repeatMode != self.repeatMode
        let volumeChanged = state.volume != self.volume
        
        if state.title != self.songTitle {
            self.songTitle = state.title
        }

        if state.artist != self.artistName {
            self.artistName = state.artist
        }

        if state.album != self.album {
            self.album = state.album
        }

        if timeChanged {
            self.elapsedTime = state.currentTime
        }

        if durationChanged {
            self.songDuration = state.duration
        }

        if playbackRateChanged {
            self.playbackRate = effectiveRate
        }
        
        if shuffleChanged {
            self.isShuffled = state.isShuffled
        }

        if state.bundleIdentifier != self.bundleIdentifier {
            self.bundleIdentifier = state.bundleIdentifier
            self.volumeControlSupported = activeController?.supportsVolumeControl ?? false
        }

        if repeatModeChanged {
            self.repeatMode = state.repeatMode
        }
        if state.isFavorite != self.isFavoriteTrack {
            self.isFavoriteTrack = state.isFavorite
        }
        
        if volumeChanged {
            self.volume = state.volume
        }
        
        let timestampChanged = state.lastUpdated != previousTimestampDate
        self.timestampDate = state.lastUpdated

        let shouldReanchorClock = trackChanged
            || timeChanged
            || durationChanged
            || playbackRateChanged
            || state.isPlaying != previousIsPlaying
            || timestampChanged
            || playbackClock.position() == nil

        if shouldReanchorClock {
            let validDuration: Double? = state.duration > 0 ? state.duration : nil
            let anchorNow = Date()
            if state.isPlaying && effectiveRate > 0 {
                let anchorLatency = (state.lastUpdated == .distantPast)
                    ? 0.0
                    : max(0.0, anchorNow.timeIntervalSince(state.lastUpdated))
                let adjusted = max(0.0, state.currentTime + anchorLatency * effectiveRate)
                let clamped = validDuration.map { min(adjusted, $0) } ?? adjusted
                playbackClock.apply(PlaybackSnapshot(
                    positionSeconds: clamped,
                    durationSeconds: validDuration,
                    playing: true,
                    rate: effectiveRate
                ))
                clockSampleDate = anchorNow
                clockSamplePosition = playbackClock.position() ?? clamped
            } else {
                let clamped = validDuration.map { min(max(0.0, state.currentTime), $0) } ?? max(0.0, state.currentTime)
                playbackClock.apply(PlaybackSnapshot(
                    positionSeconds: clamped,
                    durationSeconds: validDuration,
                    playing: state.isPlaying,
                    rate: 0.0
                ))
                clockSampleDate = anchorNow
                clockSamplePosition = playbackClock.position() ?? clamped
            }
        }

        let significantDurationChange = (previousDuration <= 0 && state.duration > 0)
            || abs(state.duration - previousDuration) >= 0.5
        if trackChanged || significantDurationChange {
            GlieseLyricsManager.shared.loadLyrics(
                title: state.title, artist: state.artist,
                album: state.album, duration: state.duration
            )
        } else if state.isPlaying && !previousIsPlaying {
            GlieseLyricsManager.shared.retryIfTransientFailure()
        }
    }

    func toggleFavoriteTrack() {
        guard canFavoriteTrack else { return }
        setFavorite(!isFavoriteTrack)
    }

    func setFavorite(_ favorite: Bool) {
        guard canFavoriteTrack else { return }
        guard let controller = activeController else { return }

        Task { @MainActor in
            await controller.setFavorite(favorite)
            try? await Task.sleep(for: .milliseconds(150))
            await controller.updatePlaybackInfo()
        }
    }

    private func updateIdleState(state: Bool) {
        if state {
            isPlayerIdle = false
            debounceIdleTask?.cancel()
        } else {
            debounceIdleTask?.cancel()
            debounceIdleTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .seconds(Defaults[.waitInterval]))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                withAnimation {
                    self.isPlayerIdle = !self.isPlaying
                }
            }
        }
    }

    public func estimatedPlaybackPosition(at date: Date = Date()) -> TimeInterval {
        if let sampleDate = clockSampleDate, let samplePosition = clockSamplePosition {
            if isPlaying && playbackRate > 0 {
                let dt = max(0, date.timeIntervalSince(sampleDate))
                let estimated = max(0, samplePosition + dt * playbackRate)
                return songDuration > 0 ? min(estimated, songDuration) : estimated
            }
            return songDuration > 0 ? min(max(0, samplePosition), songDuration) : max(0, samplePosition)
        }
        let timeDifference = (isPlaying && timestampDate != .distantPast)
            ? max(0, date.timeIntervalSince(timestampDate))
            : 0
        let effectiveRate = max(0.0, playbackRate)
        let estimated = max(0, elapsedTime + (timeDifference * effectiveRate))
        return songDuration > 0 ? min(estimated, songDuration) : estimated
    }

    func calculateAverageColor() {
        let generation = artworkGeneration
        albumArt.averageColor { [weak self] color in
            DispatchQueue.main.async {
                guard let self, self.artworkGeneration == generation else { return }
                withAnimation(.smooth) {
                    self.avgColor = color ?? .white
                }
            }
        }
    }

    private func updateSneakPeek() {
        if isPlaying && Defaults[.enableSneakPeek] {
            if Defaults[.sneakPeekStyles] == .standard {
                coordinator.toggleSneakPeek(status: true, type: .music)
            } else {
                coordinator.toggleExpandingView(status: true, type: .music)
            }
        }
    }

    func playPause() {
        Task { @MainActor in
            if await GlieseMultiSourceMediaManager.shared.executeCommand(.togglePlayPause) {
                return
            }
            await activeController?.togglePlay()
        }
    }

    func play() {
        Task { @MainActor in
            if await GlieseMultiSourceMediaManager.shared.executeCommand(.play) {
                return
            }
            await activeController?.play()
        }
    }

    func pause() {
        Task { @MainActor in
            if await GlieseMultiSourceMediaManager.shared.executeCommand(.pause) {
                return
            }
            await activeController?.pause()
        }
    }

    func toggleShuffle() {
        Task {
            await activeController?.toggleShuffle()
        }
    }

    func toggleRepeat() {
        Task {
            await activeController?.toggleRepeat()
        }
    }
    
    func togglePlay() {
        Task { @MainActor in
            if await GlieseMultiSourceMediaManager.shared.executeCommand(.togglePlayPause) {
                return
            }
            await activeController?.togglePlay()
        }
    }

    func nextTrack() {
        Task { @MainActor in
            if await GlieseMultiSourceMediaManager.shared.executeCommand(.nextTrack) {
                return
            }
            await activeController?.nextTrack()
        }
    }

    func previousTrack() {
        Task { @MainActor in
            if await GlieseMultiSourceMediaManager.shared.executeCommand(.previousTrack) {
                return
            }
            await activeController?.previousTrack()
        }
    }

    func seek(to position: TimeInterval) {
        Task { @MainActor in
            if await GlieseMultiSourceMediaManager.shared.executeCommand(.seek(seconds: position)) {
                return
            }
            await activeController?.seek(to: position)
        }
    }
    func skip(seconds: TimeInterval) {
        let current = estimatedPlaybackPosition()
        let raw = max(0, current + seconds)
        let newPos = songDuration > 0 ? min(raw, songDuration) : raw
        seek(to: newPos)
    }
    
    func setVolume(to level: Double) {
        if let controller = activeController {
            Task {
                await controller.setVolume(level)
            }
        }
    }
    func openMusicApp() {
        guard let bundleID = bundleIdentifier else {
            print("Error: appBundleIdentifier is nil")
            return
        }

        let workspace = NSWorkspace.shared
        if let appURL = workspace.urlForApplication(withBundleIdentifier: bundleID) {
            let configuration = NSWorkspace.OpenConfiguration()
            workspace.openApplication(at: appURL, configuration: configuration) { (app, error) in
                if let error = error {
                    print("Failed to launch app with bundle ID: \(bundleID), error: \(error)")
                } else {
                    print("Launched app with bundle ID: \(bundleID)")
                }
            }
        } else {
            print("Failed to find app with bundle ID: \(bundleID)")
        }
    }

    func forceUpdate() {
        Task { [weak self] in
            if self?.activeController?.isActive() == true {
                if let youtubeController = self?.activeController as? YouTubeMusicController {
                    await youtubeController.pollPlaybackState()
                } else {
                    await self?.activeController?.updatePlaybackInfo()
                }
            }
        }
    }
    
    
    func syncVolumeFromActiveApp() async {
        guard let bundleID = bundleIdentifier, !bundleID.isEmpty,
              NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == bundleID }) else { return }
        
        var script: String?
        if bundleID == "com.spotify.client" {
            script = """
            tell application "Spotify"
                if it is running then
                    get sound volume
                else
                    return 50
                end if
            end tell
            """
        } else {
            return
        }
        
        if let volumeScript = script,
           let result = try? await AppleScriptHelper.execute(volumeScript) {
            let volumeValue = result.int32Value
            let currentVolume = Double(volumeValue) / 100.0
            
            await MainActor.run {
                if abs(currentVolume - self.volume) > 0.01 {
                    self.volume = currentVolume
                }
            }
        }
    }
}
