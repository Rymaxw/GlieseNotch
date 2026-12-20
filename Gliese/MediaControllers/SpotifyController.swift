import Foundation
import Combine
import SwiftUI

class SpotifyController: MediaControllerProtocol {
    func setFavorite(_ favorite: Bool) async {
    }
    
    @Published private var playbackState: PlaybackState = PlaybackState(
        bundleIdentifier: "com.spotify.client"
    )
    
    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var supportsVolumeControl: Bool {
        return true
    }

    var supportsFavorite: Bool { false }

    private var notificationTask: Task<Void, Never>?
    
    private let commandUpdateDelay: Duration = .milliseconds(25)

    private var lastArtworkURL: String?
    private var artworkFetchTask: Task<Void, Never>?
    private var artworkGeneration: UInt64 = 0
    private var updateGeneration: UInt64 = 0
    
    init() {
        setupPlaybackStateChangeObserver()
        Task {
            if isActive() {
                await updatePlaybackInfo()
            }
        }
    }
    
    private func setupPlaybackStateChangeObserver() {
        notificationTask = Task { @Sendable [weak self] in
            let notifications = DistributedNotificationCenter.default().notifications(
                named: NSNotification.Name("com.spotify.client.PlaybackStateChanged")
            )
            
            for await notification in notifications {
                guard let self else { break }
                if let stateStr = notification.userInfo?["Player State"] as? String, stateStr == "Stopped" {
                    await MainActor.run {
                        var stopped = self.playbackState
                        stopped.isPlaying = false
                        stopped.playbackRate = 0
                        self.playbackState = stopped
                    }
                    continue
                }
                guard self.isActive() else { continue }
                await self.updatePlaybackInfo()
            }
        }
    }
    
    deinit {
        notificationTask?.cancel()
        artworkFetchTask?.cancel()
    }
    
    func play() async { await executeCommand("play") }
    func pause() async { await executeCommand("pause") }
    func togglePlay() async { await executeCommand("playpause") }
    func nextTrack() async { await executeCommand("next track") }
    func previousTrack() async {
        await executeAndRefresh("previous track")
    }
    
    func seek(to time: Double) async {
        await executeAndRefresh("set player position to \(time)")
    }
    
    func toggleShuffle() async {
        await executeAndRefresh("set shuffling to not shuffling")
    }
    
    func toggleRepeat() async {
        await executeAndRefresh("set repeating to not repeating")
    }
    
    func setVolume(_ level: Double) async {
        let clampedLevel = max(0.0, min(1.0, level))
        let volumePercentage = Int(clampedLevel * 100)
        await executeCommand("set sound volume to \(volumePercentage)")
        try? await Task.sleep(for: commandUpdateDelay)
        await updatePlaybackInfo()
    }
    
    func isActive() -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.spotify.client" }
    }
    
    func updatePlaybackInfo() async {
        guard isActive() else { return }
        let generation = await MainActor.run { () -> UInt64 in
            self.updateGeneration &+= 1
            return self.updateGeneration
        }
        guard let descriptor = try? await fetchPlaybackInfoAsync() else { return }
        guard descriptor.numberOfItems >= 10 else { return }
        
        let isPlaying = descriptor.atIndex(1)?.booleanValue ?? false
        let currentTrack = descriptor.atIndex(2)?.stringValue ?? "Unknown"
        let currentTrackArtist = descriptor.atIndex(3)?.stringValue ?? "Unknown"
        let currentTrackAlbum = descriptor.atIndex(4)?.stringValue ?? "Unknown"
        let currentTime = descriptor.atIndex(5)?.doubleValue ?? 0
        let duration = (descriptor.atIndex(6)?.doubleValue ?? 0)/1000
        let isShuffled = descriptor.atIndex(7)?.booleanValue ?? false
        let isRepeating = descriptor.atIndex(8)?.booleanValue ?? false
        let volumePercentage = descriptor.atIndex(9)?.int32Value ?? 50
        let artworkURL = descriptor.atIndex(10)?.stringValue ?? ""
        
        await MainActor.run {
            guard self.updateGeneration == generation else { return }
            var state = PlaybackState(
                bundleIdentifier: "com.spotify.client",
                isPlaying: isPlaying,
                title: currentTrack,
                artist: currentTrackArtist,
                album: currentTrackAlbum,
                currentTime: currentTime,
                duration: duration,
                playbackRate: isPlaying ? 1.0 : 0.0,
                isShuffled: isShuffled,
                repeatMode: isRepeating ? .all : .off,
                lastUpdated: Date(),
                artwork: nil,
                volume: Double(volumePercentage) / 100.0
            )

            if artworkURL == self.lastArtworkURL, let existingArtwork = self.playbackState.artwork {
                state.artwork = existingArtwork
            }

            self.playbackState = state

            if !artworkURL.isEmpty, let url = URL(string: artworkURL) {
                guard artworkURL != self.lastArtworkURL || state.artwork == nil else { return }
                self.artworkFetchTask?.cancel()
                self.artworkGeneration &+= 1
                let artGen = self.artworkGeneration
                let expectedTitle = state.title
                let expectedArtist = state.artist

                self.artworkFetchTask = Task { [weak self] in
                    do {
                        let data = try await ImageService.shared.fetchImageData(from: url)
                        await MainActor.run {
                            guard let self, self.artworkGeneration == artGen else { return }
                            if self.playbackState.title == expectedTitle && self.playbackState.artist == expectedArtist {
                                var updatedState = self.playbackState
                                updatedState.artwork = data
                                self.playbackState = updatedState
                                self.lastArtworkURL = artworkURL
                            }
                            self.artworkFetchTask = nil
                        }
                    } catch {
                        await MainActor.run {
                            guard let self, self.artworkGeneration == artGen else { return }
                            self.artworkFetchTask = nil
                        }
                    }
                }
            }
        }
    }
    
    private func executeCommand(_ command: String) async {
        guard isActive() else { return }
        let script = """
        tell application "Spotify"
            if it is running then
                \(command)
            end if
        end tell
        """
        try? await AppleScriptHelper.executeVoid(script)
    }

    private func executeAndRefresh(_ command: String) async {
        await executeCommand(command)
        try? await Task.sleep(for: commandUpdateDelay)
        await updatePlaybackInfo()
    }
    
    private func fetchPlaybackInfoAsync() async throws -> NSAppleEventDescriptor? {
        let script = """
        tell application "Spotify"
            if it is not running then
                return {false, "Unknown", "Unknown", "Unknown", 0, 0, false, false, 50, ""}
            end if
            try
                set playerState to player state is playing
                set currentTrackName to name of current track
                set currentTrackArtist to artist of current track
                set currentTrackAlbum to album of current track
                set trackPosition to player position
                set trackDuration to duration of current track
                set shuffleState to shuffling
                set repeatState to repeating
                set currentVolume to sound volume
                set artworkURL to artwork url of current track
                return {playerState, currentTrackName, currentTrackArtist, currentTrackAlbum, trackPosition, trackDuration, shuffleState, repeatState, currentVolume, artworkURL}
            on error
                return {false, "Unknown", "Unknown", "Unknown", 0, 0, false, false, 50, ""}
            end try
        end tell
        """
        
        return try await AppleScriptHelper.execute(script)
    }
    
}
