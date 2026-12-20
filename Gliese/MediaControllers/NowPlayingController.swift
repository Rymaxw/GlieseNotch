import AppKit
import Combine
import Foundation

final class NowPlayingController: ObservableObject, MediaControllerProtocol {
    func updatePlaybackInfo() async {
        await fetchFavoriteStateIfSupported()
    }

    @Published private(set) var playbackState: PlaybackState = .init(
        bundleIdentifier: "com.spotify.client"
    )

    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var supportsVolumeControl: Bool {
        let bundleID = playbackState.bundleIdentifier
        return bundleID == "com.spotify.client"
    }

    var supportsFavorite: Bool {
        return false
    }

    func setFavorite(_ favorite: Bool) async {
        let bundleID = playbackState.bundleIdentifier
        
        if bundleID == "com.apple.Music" {
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
            if !runningApps.isEmpty {
                let script = """
                tell application "Music"
                    try
                        set favorited of current track to \(favorite ? "true" : "false")
                    end try
                end tell
                """
                try? await AppleScriptHelper.executeVoid(script)
            }
        }
        
        try? await Task.sleep(for: .milliseconds(150))
        await updatePlaybackInfo()
    }

    private let mediaRemoteBundle: CFBundle
    private let MRMediaRemoteSendCommandFunction: @convention(c) (Int, AnyObject?) -> Void
    private let MRMediaRemoteSetElapsedTimeFunction: @convention(c) (Double) -> Void
    private let MRMediaRemoteSetShuffleModeFunction: @convention(c) (Int) -> Void
    private let MRMediaRemoteSetRepeatModeFunction: @convention(c) (Int) -> Void

    private var process: Process?
    private var pipeHandler: JSONLinesPipeHandler?
    private var setupTask: Task<Void, Never>?
    private var streamTask: Task<Void, Never>?
    private let stateLock = NSLock()
    private var isStopped = false

    init?() {
        guard
            let bundle = CFBundleCreate(
                kCFAllocatorDefault,
                NSURL(fileURLWithPath: "/System/Library/PrivateFrameworks/MediaRemote.framework")),
            let MRMediaRemoteSendCommandPointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSendCommand" as CFString),
            let MRMediaRemoteSetElapsedTimePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetElapsedTime" as CFString),
            let MRMediaRemoteSetShuffleModePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetShuffleMode" as CFString),
            let MRMediaRemoteSetRepeatModePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetRepeatMode" as CFString)
            
        else { return nil }

        mediaRemoteBundle = bundle
        MRMediaRemoteSendCommandFunction = unsafeBitCast(
            MRMediaRemoteSendCommandPointer, to: (@convention(c) (Int, AnyObject?) -> Void).self)
        MRMediaRemoteSetElapsedTimeFunction = unsafeBitCast(
            MRMediaRemoteSetElapsedTimePointer, to: (@convention(c) (Double) -> Void).self)
        MRMediaRemoteSetShuffleModeFunction = unsafeBitCast(
            MRMediaRemoteSetShuffleModePointer, to: (@convention(c) (Int) -> Void).self)
        MRMediaRemoteSetRepeatModeFunction = unsafeBitCast(
            MRMediaRemoteSetRepeatModePointer, to: (@convention(c) (Int) -> Void).self)

        setupTask = Task { [weak self] in
            await self?.setupNowPlayingObserver()
        }
    }

    deinit {
        stop()
    }

    func stop() {
        stateLock.lock()
        if isStopped {
            stateLock.unlock()
            return
        }
        isStopped = true
        let pendingSetup = setupTask
        setupTask = nil
        let pendingStream = streamTask
        streamTask = nil
        let activePipe = pipeHandler
        pipeHandler = nil
        let activeProcess = process
        process = nil
        stateLock.unlock()

        pendingSetup?.cancel()
        pendingStream?.cancel()

        Task.detached(priority: .utility) {
            await activePipe?.close()
            if let activeProcess, activeProcess.isRunning {
                activeProcess.terminate()
                let pid = activeProcess.processIdentifier
                try? await Task.sleep(for: .milliseconds(300))
                if activeProcess.isRunning && pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    func play() async {
        MRMediaRemoteSendCommandFunction(0, nil)
    }

    func pause() async {
        MRMediaRemoteSendCommandFunction(1, nil)
    }

    func togglePlay() async {
        MRMediaRemoteSendCommandFunction(2, nil)
    }

    func nextTrack() async {
        MRMediaRemoteSendCommandFunction(4, nil)
    }

    func previousTrack() async {
        MRMediaRemoteSendCommandFunction(5, nil)
    }

    func seek(to time: Double) async {
        MRMediaRemoteSetElapsedTimeFunction(time)
    }

    func isActive() -> Bool {
        return true
    }
    
    func toggleShuffle() async {
        let wasShuffled = await MainActor.run { self.playbackState.isShuffled }
        MRMediaRemoteSetShuffleModeFunction(wasShuffled ? 1 : 3)
        await MainActor.run {
            self.playbackState.isShuffled.toggle()
        }
    }
    
    func toggleRepeat() async {
        let newRepeatMode = await MainActor.run { () -> Int in
            let mode = (self.playbackState.repeatMode == .off) ? 3 : (self.playbackState.repeatMode.rawValue - 1)
            self.playbackState.repeatMode = RepeatMode(rawValue: mode) ?? .off
            return mode
        }
        MRMediaRemoteSetRepeatModeFunction(newRepeatMode)
    }
    
    func setVolume(_ level: Double) async {
        let clampedLevel = max(0.0, min(1.0, level))
        let volumePercentage = Int(clampedLevel * 100)
        
        let bundleID = await MainActor.run { self.playbackState.bundleIdentifier }
        if bundleID == "com.spotify.client" {
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client")
            if !runningApps.isEmpty {
                let script = "tell application \"Spotify\" to set sound volume to \(volumePercentage)"
                try? await AppleScriptHelper.executeVoid(script)
            }
        }
        
        await MainActor.run {
            self.playbackState.volume = clampedLevel
        }
    }
    
    private func setupNowPlayingObserver() async {
        guard !Task.isCancelled else { return }
        guard
            let scriptURL = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
            let frameworkPath = Bundle.main.privateFrameworksPath?.appending("/MediaRemoteAdapter.framework")
        else {
            assertionFailure("Could not find mediaremote-adapter.pl script or framework path")
            return
        }

        let pipeHandler = JSONLinesPipeHandler()
        let pipe = await pipeHandler.getPipe()

        stateLock.lock()
        let stopped = isStopped || Task.isCancelled
        stateLock.unlock()
        if stopped {
            await pipeHandler.close()
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [scriptURL.path, frameworkPath, "stream", "--micros"]
        process.standardOutput = pipe

        do {
            try process.run()
            await pipeHandler.closeWriteEnd()

            stateLock.lock()
            if isStopped || Task.isCancelled {
                stateLock.unlock()
                if process.isRunning { process.terminate() }
                await pipeHandler.close()
                return
            }
            self.process = process
            self.pipeHandler = pipeHandler
            let stream = Task { [weak self, pipeHandler] in
                await pipeHandler.readJSONLines(as: NowPlayingUpdate.self) { [weak self] update in
                    await self?.handleAdapterUpdate(update)
                }
            }
            self.streamTask = stream
            stateLock.unlock()
        } catch {
            await pipeHandler.close()
            assertionFailure("Failed to launch mediaremote-adapter.pl: \(error)")
        }
    }

    private func handleAdapterUpdate(_ update: NowPlayingUpdate) async {
        let now = Date()
        let prev = await MainActor.run { self.playbackState }
        let payload = update.payload
        let diff = update.diff ?? false

        let resolvedDuration: Double? = payload.durationMicros.map { $0 / 1_000_000.0 } ?? payload.duration
        let resolvedElapsed: Double? = payload.elapsedTimeMicros.map { $0 / 1_000_000.0 } ?? payload.elapsedTime
        let resolvedTimestamp: Date? = {
            if let micros = payload.timestampEpochMicros {
                return Date(timeIntervalSince1970: micros / 1_000_000.0)
            }
            if let dateString = payload.timestamp {
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let d = fractional.date(from: dateString) {
                    return d
                }
                return ISO8601DateFormatter().date(from: dateString)
            }
            return nil
        }()

        var newPlaybackState = PlaybackState(bundleIdentifier: prev.bundleIdentifier)

        newPlaybackState.title = payload.title ?? (diff ? prev.title : "")
        newPlaybackState.artist = payload.artist ?? (diff ? prev.artist : "")
        newPlaybackState.album = payload.album ?? (diff ? prev.album : "")
        newPlaybackState.duration = max(0, resolvedDuration ?? (diff ? prev.duration : 0))

        let trackMetadataChanged = diff && (
            (payload.title != nil && payload.title != prev.title) ||
            (payload.artist != nil && payload.artist != prev.artist)
        )

        let newIsPlaying = payload.playing ?? (diff ? prev.isPlaying : false)
        let newPlaybackRate: Double
        if let explicitRate = payload.playbackRate {
            newPlaybackRate = max(0.0, explicitRate)
        } else if diff {
            if payload.playing == true && prev.playbackRate <= 0 {
                newPlaybackRate = 1.0
            } else {
                newPlaybackRate = prev.playbackRate
            }
        } else {
            newPlaybackRate = newIsPlaying ? 1.0 : 0.0
        }
        newPlaybackState.isPlaying = newIsPlaying
        newPlaybackState.playbackRate = newPlaybackRate

        let resumedFromBufferOrPause = (newIsPlaying && newPlaybackRate > 0) && (!prev.isPlaying || prev.playbackRate <= 0)
        let pausedOrBuffered = prev.isPlaying && prev.playbackRate > 0 && (!newIsPlaying || newPlaybackRate <= 0)
        let rateChangedWhilePlaying = prev.isPlaying && newIsPlaying && prev.playbackRate > 0 && newPlaybackRate > 0 && newPlaybackRate != prev.playbackRate
        let hasValidPrevAnchor = prev.lastUpdated != .distantPast
        let anchorMoment = resolvedTimestamp ?? now
        var reanchoredWithoutElapsed = false

        if let elapsedTime = resolvedElapsed {
            newPlaybackState.currentTime = max(0, elapsedTime)
        } else if trackMetadataChanged {
            newPlaybackState.currentTime = 0
        } else if diff {
            if (pausedOrBuffered || rateChangedWhilePlaying) && hasValidPrevAnchor {
                let dt = max(0, anchorMoment.timeIntervalSince(prev.lastUpdated))
                let computed = prev.currentTime + (prev.playbackRate * dt)
                newPlaybackState.currentTime = newPlaybackState.duration > 0 ? min(computed, newPlaybackState.duration) : computed
                reanchoredWithoutElapsed = true
            } else if resumedFromBufferOrPause {
                newPlaybackState.currentTime = prev.currentTime
                reanchoredWithoutElapsed = true
            } else {
                newPlaybackState.currentTime = prev.currentTime
            }
        } else {
            newPlaybackState.currentTime = 0
        }

        if let shuffleMode = payload.shuffleMode {
            newPlaybackState.isShuffled = shuffleMode != 1
        } else if !diff {
            newPlaybackState.isShuffled = false
        } else {
            newPlaybackState.isShuffled = prev.isShuffled
        }
        if let repeatModeValue = payload.repeatMode {
            newPlaybackState.repeatMode = RepeatMode(rawValue: repeatModeValue) ?? .off
        } else if !diff {
            newPlaybackState.repeatMode = .off
        } else {
            newPlaybackState.repeatMode = prev.repeatMode
        }

        if let artworkDataString = payload.artworkData {
            newPlaybackState.artwork = Data(
                base64Encoded: artworkDataString.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        } else if diff && !trackMetadataChanged {
            newPlaybackState.artwork = prev.artwork
        } else {
            newPlaybackState.artwork = nil
        }

        if diff && !trackMetadataChanged {
            newPlaybackState.isFavorite = prev.isFavorite
        }

        if trackMetadataChanged && resolvedElapsed == nil {
            if let ts = resolvedTimestamp, ts > prev.lastUpdated, abs(now.timeIntervalSince(ts)) < 1.0 {
                newPlaybackState.lastUpdated = ts
            } else {
                newPlaybackState.lastUpdated = now
            }
        } else if !diff || resolvedElapsed != nil || reanchoredWithoutElapsed || !hasValidPrevAnchor {
            if let ts = resolvedTimestamp {
                if reanchoredWithoutElapsed && ts <= prev.lastUpdated {
                    newPlaybackState.lastUpdated = now
                } else {
                    newPlaybackState.lastUpdated = ts
                }
            } else {
                newPlaybackState.lastUpdated = now
            }
        } else {
            newPlaybackState.lastUpdated = prev.lastUpdated
        }

        newPlaybackState.bundleIdentifier = (
            payload.parentApplicationBundleIdentifier ??
            payload.bundleIdentifier ??
            (diff ? prev.bundleIdentifier : "")
        )

        newPlaybackState.volume = payload.volume ?? (diff ? prev.volume : 0.5)

        await MainActor.run {
            self.playbackState = newPlaybackState
        }
    }
    
    private func fetchFavoriteStateIfSupported() async {
        let bundleID = await MainActor.run { self.playbackState.bundleIdentifier }
        if bundleID == "com.apple.Music" {
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
            guard !runningApps.isEmpty else { return }
            
            let script = """
            tell application "Music"
                if it is running then
                    try
                        return favorited of current track
                    on error
                        return false
                    end try
                end if
                return false
            end tell
            """
            if let result = try? await AppleScriptHelper.execute(script) {
                let isFavorite = result.booleanValue
                await MainActor.run {
                    var updated = self.playbackState
                    updated.isFavorite = isFavorite
                    self.playbackState = updated
                }
            }
        }
    }
    
}

struct NowPlayingUpdate: Codable {
    let payload: NowPlayingPayload
    let diff: Bool?
}

struct NowPlayingPayload: Codable {
    let title: String?
    let artist: String?
    let album: String?
    let duration: Double?
    let durationMicros: Double?
    let elapsedTime: Double?
    let elapsedTimeMicros: Double?
    let shuffleMode: Int?
    let repeatMode: Int?
    let artworkData: String?
    let timestamp: String?
    let timestampEpochMicros: Double?
    let playbackRate: Double?
    let playing: Bool?
    let parentApplicationBundleIdentifier: String?
    let bundleIdentifier: String?
    let volume: Double?
}

actor JSONLinesPipeHandler {
    private let pipe: Pipe
    private let fileHandle: FileHandle
    private var buffer = Data()
    private var pendingContinuation: CheckedContinuation<Data, Error>?
    private var isClosed = false
    
    init() {
        self.pipe = Pipe()
        self.fileHandle = pipe.fileHandleForReading
    }
    
    func getPipe() -> Pipe {
        return pipe
    }

    func closeWriteEnd() {
        try? pipe.fileHandleForWriting.close()
    }
    
    func readJSONLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async {
        do {
            try await self.processLines(as: type) { decodedObject in
                await onLine(decodedObject)
            }
        } catch {
            print("Error processing JSON stream: \(error)")
        }
    }
    
    private func processLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async throws {
        while !Task.isCancelled && !isClosed {
            let data = try await readData()
            guard !data.isEmpty else { break }

            buffer.append(data)
            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<newlineIndex]
                buffer.removeSubrange(buffer.startIndex...newlineIndex)
                if !lineData.isEmpty {
                    await processJSONLineData(Data(lineData), as: type, onLine: onLine)
                }
            }
        }
    }

    private func processJSONLineData<T: Decodable>(_ data: Data, as type: T.Type, onLine: @escaping (T) async -> Void) async {
        do {
            let decodedObject = try JSONDecoder().decode(T.self, from: data)
            await onLine(decodedObject)
        } catch {
        }
    }
    
    private func readData() async throws -> Data {
        if isClosed || Task.isCancelled { return Data() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if self.isClosed || Task.isCancelled {
                    continuation.resume(returning: Data())
                    return
                }
                self.pendingContinuation = continuation
                let handle = self.fileHandle
                handle.readabilityHandler = { [weak self] readable in
                    guard let self else {
                        readable.readabilityHandler = nil
                        return
                    }
                    readable.readabilityHandler = nil
                    Task { await self.drainAvailableData() }
                }
            }
        } onCancel: {
            Task { await self.cancelPendingRead() }
        }
    }

    private func drainAvailableData() {
        guard !isClosed, let cont = pendingContinuation else { return }
        pendingContinuation = nil
        let data = fileHandle.availableData
        cont.resume(returning: data)
    }

    private func cancelPendingRead() {
        fileHandle.readabilityHandler = nil
        guard let cont = pendingContinuation else { return }
        pendingContinuation = nil
        cont.resume(returning: Data())
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        fileHandle.readabilityHandler = nil
        if let cont = pendingContinuation {
            pendingContinuation = nil
            cont.resume(returning: Data())
        }
        try? fileHandle.close()
        try? pipe.fileHandleForWriting.close()
    }
}
