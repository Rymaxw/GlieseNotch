import Foundation
import Combine
import SwiftUI

final class YouTubeMusicController: MediaControllerProtocol {
    @Published var playbackState = PlaybackState(
        bundleIdentifier: YouTubeMusicConfiguration.default.bundleIdentifier
    )

    private var artworkFetchTask: Task<Void, Never>?
    private var artworkGeneration: UInt64 = 0
    private var pollingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var appStateObserver: Task<Void, Never>?
    private var webSocketClient: YouTubeMusicWebSocketClient?
    private var reconnectDelay: TimeInterval = 1.0
    private var isStopped = false
    
    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var supportsVolumeControl: Bool {
        return true
    }

    var supportsFavorite: Bool { true }

    func setFavorite(_ favorite: Bool) async {
        do {
            let token = try await authManager.authenticate()
            let currentFavorite = await MainActor.run { self.playbackState.isFavorite }
            if favorite != currentFavorite {
                _ = try await httpClient.toggleLike(token: token)
            }
            try? await Task.sleep(for: .milliseconds(150))
            await updatePlaybackInfo()
        } catch {
            print("[YouTubeMusicController] Failed to set favorite: \(error)")
        }
    }

    private let configuration: YouTubeMusicConfiguration
    private let httpClient: YouTubeMusicHTTPClient
    private let authManager: YouTubeMusicAuthManager
    
    init(configuration: YouTubeMusicConfiguration = .default) {
        self.configuration = configuration
        self.httpClient = YouTubeMusicHTTPClient(baseURL: configuration.baseURL)
        self.authManager = YouTubeMusicAuthManager(httpClient: httpClient)
        
        setupAppStateObserver()
        
        Task { @MainActor [weak self] in
            self?.startReconnectLoop(immediate: true)
        }
    }

    deinit {
        stop()
    }

    func stop() {
        isStopped = true
        appStateObserver?.cancel()
        appStateObserver = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        pollingTask?.cancel()
        pollingTask = nil
        artworkFetchTask?.cancel()
        artworkFetchTask = nil
        if let client = webSocketClient {
            webSocketClient = nil
            Task { await client.disconnect() }
        }
    }
    
    func play() async { await sendCommand(endpoint: "/play", method: "POST") }
    
    func pause() async { await sendCommand(endpoint: "/pause", method: "POST") }
    
    func togglePlay() async {
        if !isActive() { launchApp() }
        await sendCommand(endpoint: "/toggle-play", method: "POST")
    }
    
    func nextTrack() async { await sendCommand(endpoint: "/next", method: "POST") }

    func previousTrack() async { await sendCommand(endpoint: "/previous", method: "POST") }
    
    func seek(to time: Double) async {
        let payload = ["seconds": time]
        await sendCommand(endpoint: "/seek-to", method: "POST", body: payload)
    }

    func setVolume(_ level: Double) async {
        let clampedLevel = max(0.0, min(1.0, level))
        let volumePercentage = Int(clampedLevel * 100)
        let payload = ["volume": volumePercentage]
        await sendCommand(endpoint: "/volume", method: "POST", body: payload)
    }
    func fetchShuffleState() async { await sendCommand(endpoint: "/shuffle", method: "GET", refresh: false) }
    func fetchRepeatMode() async { await sendCommand(endpoint: "/repeat-mode", method: "GET", refresh: false) }
    
    func toggleShuffle() async { await sendCommand(endpoint: "/shuffle", method: "POST") }
    func toggleRepeat() async { await sendCommand(endpoint: "/switch-repeat", method: "POST") }

    nonisolated func isActive() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == configuration.bundleIdentifier
        }
    }
    
    func updatePlaybackInfo() async {
        guard !isStopped, isActive() else {
            await MainActor.run { self.resetPlaybackState() }
            return
        }
        
        do {
            let token = try await authManager.authenticate()
            let response = try await httpClient.getPlaybackInfo(token: token)
            await updatePlaybackState(with: response)
            do {
                let likeResp = try await httpClient.getLikeState(token: token)
                await MainActor.run {
                    var newState = self.playbackState
                    switch likeResp.state?.uppercased() {
                    case "LIKE":
                        newState.isFavorite = true
                    default:
                        newState.isFavorite = false
                    }
                    self.playbackState = newState
                }
            } catch {
            }
        } catch YouTubeMusicError.authenticationRequired {
            await authManager.invalidateToken()
        } catch {
            print("[YouTubeMusicController] Failed to update playback info: \(error)")
        }
    }
    
    private func setupAppStateObserver() {
        appStateObserver = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    let launchNotifications = NSWorkspace.shared.notificationCenter.notifications(
                        named: NSWorkspace.didLaunchApplicationNotification
                    )
                    
                    for await notification in launchNotifications {
                        guard !Task.isCancelled else { break }
                        await self?.handleAppLaunched(notification)
                    }
                }
                
                group.addTask {
                    let terminateNotifications = NSWorkspace.shared.notificationCenter.notifications(
                        named: NSWorkspace.didTerminateApplicationNotification
                    )
                    
                    for await notification in terminateNotifications {
                        guard !Task.isCancelled else { break }
                        await self?.handleAppTerminated(notification)
                    }
                }
            }
        }
    }
    
    private func handleAppLaunched(_ notification: Notification) async {
        guard !isStopped,
              let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == configuration.bundleIdentifier else {
            return
        }
        
        await MainActor.run {
            self.reconnectDelay = self.configuration.reconnectDelay.lowerBound
            self.startReconnectLoop(immediate: true)
        }
    }
    
    private func handleAppTerminated(_ notification: Notification) async {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == configuration.bundleIdentifier else {
            return
        }
        
        let clientToClose = await MainActor.run { () -> YouTubeMusicWebSocketClient? in
            self.reconnectTask?.cancel()
            self.reconnectTask = nil
            self.stopPeriodicUpdates()
            let existing = self.webSocketClient
            self.webSocketClient = nil
            self.resetPlaybackState()
            return existing
        }
        await clientToClose?.disconnect()
    }

    @MainActor
    private func startReconnectLoop(immediate: Bool) {
        guard !isStopped, isActive() else { return }
        guard reconnectTask == nil else { return }

        reconnectTask = Task { @MainActor [weak self] in
            var firstAttempt = immediate
            while !Task.isCancelled {
                guard let self, !self.isStopped, self.isActive() else { break }
                if !firstAttempt {
                    let delay = self.reconnectDelay
                    self.reconnectDelay = min(delay * 2, self.configuration.reconnectDelay.upperBound)
                    do {
                        try await Task.sleep(for: .seconds(delay))
                    } catch {
                        break
                    }
                }
                firstAttempt = false
                guard !Task.isCancelled, !self.isStopped, self.isActive() else { break }

                do {
                    let token = try await self.authManager.authenticate()
                    let connected = await self.setupWebSocketIfPossible(token: token)
                    if connected {
                        await self.updatePlaybackInfo()
                        break
                    }
                } catch {
                    print("[YouTubeMusicController] Failed to initialize: \(error)")
                    self.startPeriodicUpdates()
                }
            }
            self?.reconnectTask = nil
        }
    }
    
    @MainActor
    private func setupWebSocketIfPossible(token: String) async -> Bool {
        guard !isStopped else { return false }
        guard let wsURL = WebSocketURLBuilder.buildURL(from: configuration.baseURL) else {
            print("[YouTubeMusicController] Failed to build WebSocket URL")
            return false
        }

        if let previous = webSocketClient {
            webSocketClient = nil
            await previous.disconnect()
        }
        
        let client = YouTubeMusicWebSocketClient(
            onConnect: { [weak self] in
                await MainActor.run {
                    guard let self else { return }
                    self.reconnectDelay = self.configuration.reconnectDelay.lowerBound
                    self.stopPeriodicUpdates()
                }
            },
            onMessage: { [weak self] data in
                await self?.handleWebSocketMessage(data)
            },
            onDisconnect: { [weak self] authFailed in
                await self?.handleWebSocketDisconnect(authFailed: authFailed)
            }
        )
        
        do {
            try await client.connect(to: wsURL, with: token)
            guard !isStopped else {
                await client.disconnect()
                return false
            }
            webSocketClient = client
            return true
        } catch {
            print("[YouTubeMusicController] WebSocket connection failed: \(error)")
            return false
        }
    }
    
    private func handleWebSocketMessage(_ data: Data) async {
        guard !isStopped else { return }
        guard let message = WebSocketMessage(from: data) else {
            if let response = try? JSONDecoder().decode(PlaybackResponse.self, from: data) {
                await updatePlaybackState(with: response)
            }
            return
        }
        switch message.type {
        case .playerInfo, .videoChanged, .playerStateChanged:
            if let data = message.extractData(),
               let response = PlaybackResponse.from(websocketData: data) {
                await updatePlaybackState(with: response)
            }

        case .positionChanged:
            guard let data = message.extractData() else { return }

            var position: Double? = nil
            if let pos = data["position"] as? Double {
                position = pos
            } else if let elapsed = data["elapsedSeconds"] as? Double {
                position = elapsed
            }
            guard let newPosition = position else { return }

            await MainActor.run {
                var copied = self.playbackState
                copied.currentTime = newPosition
                copied.lastUpdated = Date()
                self.playbackState = copied
            }

        case .repeatChanged:
            guard let data = message.extractData() else { return }
            await MainActor.run {
                var copy = self.playbackState
                if let repeatStr = data["repeat"] as? String {
                    switch repeatStr.uppercased() {
                    case "NONE": copy.repeatMode = .off
                    case "ALL": copy.repeatMode = .all
                    case "ONE": copy.repeatMode = .one
                    default: break
                    }
                }
                copy.lastUpdated = Date()
                if copy != self.playbackState { self.playbackState = copy }
            }

        case .shuffleChanged:
            guard let data = message.extractData() else { return }
            await MainActor.run {
                var copy = self.playbackState
                if let shuffle = data["shuffle"] as? Bool { copy.isShuffled = shuffle }
                else if let shuffle = data["isShuffled"] as? Bool { copy.isShuffled = shuffle }
                copy.lastUpdated = Date()
                if copy != self.playbackState { self.playbackState = copy }
            }

        case .volumeChanged:
            guard let data = message.extractData() else { return }
            await MainActor.run {
                var copy = self.playbackState
                if let volume = data["volume"] as? Double {
                    copy.volume = volume / 100.0
                } else if let volume = data["volume"] as? Int {
                    copy.volume = Double(volume) / 100.0
                }
                copy.lastUpdated = Date()
                if copy != self.playbackState { self.playbackState = copy }
            }
        }
    }
    
    private func handleWebSocketDisconnect(authFailed: Bool) async {
        guard !isStopped else { return }
        if authFailed {
            await authManager.invalidateToken()
        }
        await MainActor.run {
            self.webSocketClient = nil
            guard !self.isStopped, self.isActive() else { return }
            self.startPeriodicUpdates()
            self.startReconnectLoop(immediate: false)
        }
    }

    @MainActor
    private func startPeriodicUpdates() {
        guard !isStopped, isActive(), webSocketClient == nil, pollingTask == nil else { return }
        let interval = configuration.updateInterval
        pollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    break
                }
                guard let self, !self.isStopped, self.isActive(), self.webSocketClient == nil else { break }
                await self.updatePlaybackInfo()
            }
            self?.pollingTask = nil
        }
    }

    @MainActor
    private func stopPeriodicUpdates() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    func pollPlaybackState() async {
        if !isActive() {
            return
        }
        
        await fetchRepeatMode()
        await fetchShuffleState()
        await updatePlaybackInfo()
    }
    
    private func sendCommand(
        endpoint: String,
        method: String = "POST",
        body: (any Codable & Sendable)? = nil,
        refresh: Bool = true
    ) async {
        do {
            let token = try await authManager.authenticate()
            
            let data = try await httpClient.sendCommand(
                endpoint: endpoint,
                method: method,
                body: body,
                token: token
            )
            if endpoint == "/shuffle" {
                await MainActor.run {
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let shuffleState = json["state"] as? Bool {
                        self.playbackState.isShuffled = shuffleState
                    } else {
                        self.playbackState.isShuffled.toggle()
                    }
                }
            } else if endpoint == "/repeat-mode" {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let mode = json["mode"] as? String {
                    await MainActor.run { self.updateRepeatMode(mode) }
                }
            } else if endpoint == "/switch-repeat" {
                await MainActor.run {
                    switch self.playbackState.repeatMode {
                    case .off: self.playbackState.repeatMode = .all
                    case .all: self.playbackState.repeatMode = .one
                    case .one: self.playbackState.repeatMode = .off
                    }
                }
            } else if refresh {
                let needsPoll = await MainActor.run { self.webSocketClient == nil }
                if needsPoll {
                    try? await Task.sleep(for: .milliseconds(100))
                    await updatePlaybackInfo()
                }
            }
        } catch YouTubeMusicError.authenticationRequired {
            await authManager.invalidateToken()
        } catch {
            print("[YouTubeMusicController] Command failed: \(error)")
        }
    }
    
    private func updatePlaybackState(with response: PlaybackResponse) async {
        await MainActor.run {
            guard !self.isStopped else { return }
            var newState = self.playbackState
            
            newState.isPlaying = !response.isPaused

            if let title = response.title {
                newState.title = title
            }

            if let artist = response.artist {
                newState.artist = artist
            }

            if let album = response.album {
                newState.album = album
            }

            if let elapsed = response.elapsedSeconds {
                newState.currentTime = elapsed
            }

            if let duration = response.songDuration {
                newState.duration = duration
            }

            newState.lastUpdated = Date()
            
            if let shuffled = response.isShuffled {
                newState.isShuffled = shuffled
            }
            
            if let mode = response.repeatMode {
                switch mode {
                case 0: newState.repeatMode = .off
                case 1: newState.repeatMode = .all
                case 2: newState.repeatMode = .one
                default: break
                }
            }

            if let volume = response.volume {
                newState.volume = volume / 100.0
            }

            let shouldPublish = (newState != self.playbackState) || (newState.isPlaying && response.elapsedSeconds != nil)
            guard shouldPublish else { return }

            let trackChanged = newState.title != self.playbackState.title || newState.artist != self.playbackState.artist
            self.playbackState = newState

            if trackChanged || self.playbackState.artwork == nil {
                self.artworkFetchTask?.cancel()
                self.artworkFetchTask = nil
                self.artworkGeneration &+= 1
                let artGen = self.artworkGeneration

                if let artworkURL = response.imageSrc,
                   let url = URL(string: artworkURL) {
                    let expectedTitle = newState.title
                    let expectedArtist = newState.artist
                    self.artworkFetchTask = Task { [weak self] in
                        do {
                            let data = try await ImageService.shared.fetchImageData(from: url)
                            await MainActor.run {
                                guard let self,
                                      !self.isStopped,
                                      self.artworkGeneration == artGen,
                                      self.playbackState.title == expectedTitle,
                                      self.playbackState.artist == expectedArtist else { return }
                                self.playbackState.artwork = data
                                self.artworkFetchTask = nil
                            }
                        } catch {
                            await MainActor.run {
                                if self?.artworkGeneration == artGen {
                                    self?.artworkFetchTask = nil
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    
    @MainActor
    private func resetPlaybackState() {
        playbackState = PlaybackState(
            bundleIdentifier: configuration.bundleIdentifier,
            isPlaying: false
        )
    }
    
    private func launchApp() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: configuration.bundleIdentifier) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    @MainActor
    private func updateRepeatMode(_ mode: String) {
        var target: RepeatMode? = nil
        switch mode {
            case "NONE": target = .off
            case "ALL": target = .all
            case "ONE": target = .one
            default: break
        }
        if let target, target != playbackState.repeatMode { playbackState.repeatMode = target }
    }
    
}
