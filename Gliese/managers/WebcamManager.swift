import AVFoundation
import Foundation
import GlieseCore
import os
import SwiftUI

@MainActor
final class WebcamManager: ObservableObject {
    struct StubSessionHandle {
        let stop: @Sendable () -> Void
        let makePreviewLayer: @MainActor () -> AVCaptureVideoPreviewLayer
    }

    struct Dependencies {
        var authorizationStatus: @Sendable () -> AVAuthorizationStatus
        var requestAccess: @Sendable (@escaping @Sendable (Bool) -> Void) -> Void
        var startStubSession: (
            @Sendable (
                _ requestID: UUID,
                _ isCurrent: @escaping @Sendable () -> Bool,
                _ onDisconnect: @escaping @Sendable () -> Void,
                _ onRuntimeError: @escaping @Sendable (MirrorFailureReason) -> Void
            ) -> Result<StubSessionHandle, MirrorFailureReason>
        )?

        static let live = Dependencies(
            authorizationStatus: { AVCaptureDevice.authorizationStatus(for: .video) },
            requestAccess: { completion in
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    completion(granted)
                }
            },
            startStubSession: nil
        )
    }

    static let shared = WebcamManager()

    @Published private(set) var state = MirrorState()
    @Published private(set) var previewLayer: AVCaptureVideoPreviewLayer?

    private nonisolated let dependenciesLock: OSAllocatedUnfairLock<Dependencies>

    private struct ActiveToken: Sendable {
        var ownerID: UUID?
        var requestID: UUID?
    }

    private nonisolated let activeTokenLock = OSAllocatedUnfairLock<ActiveToken>(
        initialState: ActiveToken(ownerID: nil, requestID: nil)
    )
    private let sessionQueue = DispatchQueue(
        label: "Gliese.WebcamManager.SessionQueue",
        qos: .userInitiated
    )

    // Accessed exclusively on `sessionQueue`.
    private nonisolated(unsafe) var captureSession: AVCaptureSession?
    private nonisolated(unsafe) var activeDevice: AVCaptureDevice?
    private nonisolated(unsafe) var activeStubStop: (@Sendable () -> Void)?
    private nonisolated(unsafe) var activeSessionRequestID: UUID?
    private nonisolated(unsafe) var sessionObservers: [NSObjectProtocol] = []

    init(dependencies: Dependencies = .live) {
        self.dependenciesLock = OSAllocatedUnfairLock(initialState: dependencies)
    }

    func setDependencies(_ dependencies: Dependencies) {
        dependenciesLock.withLock { $0 = dependencies }
    }

    private nonisolated var currentDependencies: Dependencies {
        dependenciesLock.withLock { $0 }
    }

    var phase: MirrorPhase {
        state.phase
    }

    var isBlockedBySystemState: Bool {
        state.isBlockedBySystemState
    }

    func isVisible(for ownerID: UUID) -> Bool {
        state.isVisible(for: ownerID)
    }

    func isActive(for ownerID: UUID) -> Bool {
        state.isActive(for: ownerID)
    }

    func start(ownerID: UUID) {
        let outcome = state.start(ownerID: ownerID)
        syncTokenLock()

        switch outcome {
        case .ignored, .stopped:
            return
        case .started(let requestID):
            detachPreviewLayer()
            scheduleTeardownIfStale()
            evaluateAuthorization(for: requestID)
        }
    }

    func toggle(ownerID: UUID) {
        let outcome = state.toggle(ownerID: ownerID)
        syncTokenLock()

        switch outcome {
        case .ignored:
            return
        case .stopped:
            detachPreviewLayer()
            scheduleTeardownIfStale()
        case .started(let requestID):
            detachPreviewLayer()
            scheduleTeardownIfStale()
            evaluateAuthorization(for: requestID)
        }
    }

    func retry(ownerID: UUID) {
        let outcome = state.retry(ownerID: ownerID)
        syncTokenLock()

        switch outcome {
        case .ignored, .stopped:
            return
        case .started(let requestID):
            detachPreviewLayer()
            scheduleTeardownIfStale()
            evaluateAuthorization(for: requestID)
        }
    }

    func stop(ownerID: UUID? = nil) {
        let stopped = state.stop(ownerID: ownerID)
        syncTokenLock()

        if stopped {
            detachPreviewLayer()
            scheduleTeardownIfStale()
        }
    }

    func stopAll() {
        stop(ownerID: nil)
    }

    nonisolated func stopFromDeinit(ownerID: UUID) {
        let matched = activeTokenLock.withLock { token -> Bool in
            guard token.ownerID == ownerID else { return false }
            token.ownerID = nil
            token.requestID = nil
            return true
        }
        if matched {
            Task { @MainActor [weak self] in
                self?.stop(ownerID: ownerID)
            }
        }
    }

    func setSystemBlocked(_ blocked: Bool) {
        let stopped = state.setSystemBlocked(blocked)
        syncTokenLock()

        if stopped {
            detachPreviewLayer()
            scheduleTeardownIfStale()
        }
    }

    private func syncTokenLock() {
        let ownerID = state.activeOwnerID
        let requestID = state.activeRequestID
        activeTokenLock.withLock { token in
            token.ownerID = ownerID
            token.requestID = requestID
        }
    }

    private nonisolated func isCurrentRequest(_ requestID: UUID?) -> Bool {
        guard let requestID else { return false }
        return activeTokenLock.withLock { $0.requestID == requestID }
    }

    private func detachPreviewLayer() {
        previewLayer?.session = nil
        previewLayer = nil
    }

    private func evaluateAuthorization(for requestID: UUID) {
        let deps = currentDependencies
        let status = deps.authorizationStatus()
        switch status {
        case .authorized:
            guard state.handleAuthorizationResult(requestID: requestID, outcome: .authorized) else {
                syncTokenLock()
                return
            }
            syncTokenLock()
            startSessionOnQueue(requestID: requestID)

        case .denied:
            _ = state.handleAuthorizationResult(requestID: requestID, outcome: .denied)
            syncTokenLock()

        case .restricted:
            _ = state.handleAuthorizationResult(requestID: requestID, outcome: .restricted)
            syncTokenLock()

        case .notDetermined:
            deps.requestAccess { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let outcome: MirrorAuthorizationOutcome = granted ? .authorized : .denied
                    guard self.state.handleAuthorizationResult(requestID: requestID, outcome: outcome) else {
                        self.syncTokenLock()
                        return
                    }
                    self.syncTokenLock()
                    self.startSessionOnQueue(requestID: requestID)
                }
            }

        @unknown default:
            _ = state.handleAuthorizationResult(requestID: requestID, outcome: .denied)
            syncTokenLock()
        }
    }

    private func scheduleTeardownIfStale() {
        sessionQueue.async { [weak self] in
            self?.teardownIfStaleOnQueue()
        }
    }

    private nonisolated func teardownIfStaleOnQueue() {
        guard captureSession != nil || activeStubStop != nil else { return }
        if !isCurrentRequest(activeSessionRequestID) {
            teardownSessionOnQueue()
        }
    }

    private nonisolated func teardownSessionOnQueue() {
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        sessionObservers.removeAll()

        if let stubStop = activeStubStop {
            activeStubStop = nil
            stubStop()
        }

        if let session = captureSession {
            if session.isRunning {
                session.stopRunning()
            }
            session.beginConfiguration()
            for input in session.inputs {
                session.removeInput(input)
            }
            for output in session.outputs {
                session.removeOutput(output)
            }
            session.commitConfiguration()
        }

        captureSession = nil
        activeDevice = nil
        activeSessionRequestID = nil
    }

    private func startSessionOnQueue(requestID: UUID) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.isCurrentRequest(requestID) else { return }

            self.teardownSessionOnQueue()

            if let startStubSession = self.currentDependencies.startStubSession {
                let result = startStubSession(
                    requestID,
                    { [weak self] in self?.isCurrentRequest(requestID) ?? false },
                    { [weak self] in
                        self?.sessionQueue.async { [weak self] in
                            guard let self, self.activeSessionRequestID == requestID else { return }
                            self.teardownSessionOnQueue()
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                if self.state.handleDeviceDisconnected(requestID: requestID) {
                                    self.syncTokenLock()
                                    self.detachPreviewLayer()
                                }
                            }
                        }
                    },
                    { [weak self] reason in
                        self?.sessionQueue.async { [weak self] in
                            guard let self, self.activeSessionRequestID == requestID else { return }
                            self.teardownSessionOnQueue()
                            self.reportFailureOnMain(requestID: requestID, reason: reason)
                        }
                    }
                )

                switch result {
                case .failure(let reason):
                    self.reportFailureOnMain(requestID: requestID, reason: reason)
                    return
                case .success(let handle):
                    guard self.isCurrentRequest(requestID) else {
                        handle.stop()
                        return
                    }
                    self.activeStubStop = handle.stop
                    self.activeSessionRequestID = requestID
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if self.state.handleSessionStarted(requestID: requestID) {
                            let layer = handle.makePreviewLayer()
                            layer.videoGravity = .resizeAspectFill
                            self.previewLayer = layer
                        } else {
                            self.syncTokenLock()
                            self.scheduleTeardownIfStale()
                        }
                    }
                    return
                }
            }

            let discoverySession = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external],
                mediaType: .video,
                position: .unspecified
            )
            let videoDevice = AVCaptureDevice.default(for: .video) ?? discoverySession.devices.first

            guard let videoDevice else {
                self.reportFailureOnMain(requestID: requestID, reason: .noCamera)
                return
            }

            if videoDevice.isSuspended {
                self.reportFailureOnMain(requestID: requestID, reason: .deviceBusy)
                return
            }

            let session = AVCaptureSession()
            do {
                let videoInput = try AVCaptureDeviceInput(device: videoDevice)

                session.beginConfiguration()
                let preferredPresets: [AVCaptureSession.Preset] = [.medium, .vga640x480, .cif352x288, .low]
                if let preset = preferredPresets.first(where: { session.canSetSessionPreset($0) }) {
                    session.sessionPreset = preset
                }
                guard session.canAddInput(videoInput) else {
                    session.commitConfiguration()
                    self.reportFailureOnMain(
                        requestID: requestID,
                        reason: .configurationFailed("Cannot attach camera input.")
                    )
                    return
                }
                session.addInput(videoInput)
                session.commitConfiguration()
            } catch {
                self.reportFailureOnMain(requestID: requestID, reason: Self.mapCaptureError(error))
                return
            }

            guard self.isCurrentRequest(requestID) else {
                Self.cleanupUnattachedSession(session)
                return
            }

            let disconnectObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureDevice.wasDisconnectedNotification,
                object: videoDevice,
                queue: nil
            ) { [weak self] _ in
                self?.sessionQueue.async { [weak self] in
                    guard let self, self.activeSessionRequestID == requestID else { return }
                    self.teardownSessionOnQueue()
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if self.state.handleDeviceDisconnected(requestID: requestID) {
                            self.syncTokenLock()
                            self.detachPreviewLayer()
                        }
                    }
                }
            }

            let runtimeErrorObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: session,
                queue: nil
            ) { [weak self] notification in
                let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
                let reason = error.map(Self.mapCaptureError) ?? .configurationFailed("Camera session interrupted.")
                self?.sessionQueue.async { [weak self] in
                    guard let self, self.activeSessionRequestID == requestID else { return }
                    self.teardownSessionOnQueue()
                    self.reportFailureOnMain(requestID: requestID, reason: reason)
                }
            }

            session.startRunning()

            guard self.isCurrentRequest(requestID) else {
                NotificationCenter.default.removeObserver(disconnectObserver)
                NotificationCenter.default.removeObserver(runtimeErrorObserver)
                if session.isRunning {
                    session.stopRunning()
                }
                Self.cleanupUnattachedSession(session)
                return
            }

            self.captureSession = session
            self.activeDevice = videoDevice
            self.activeSessionRequestID = requestID
            self.sessionObservers = [disconnectObserver, runtimeErrorObserver]

            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.state.handleSessionStarted(requestID: requestID) {
                    let layer = AVCaptureVideoPreviewLayer(session: session)
                    layer.videoGravity = .resizeAspectFill
                    self.previewLayer = layer
                } else {
                    self.syncTokenLock()
                    self.scheduleTeardownIfStale()
                }
            }
        }
    }

    private nonisolated func reportFailureOnMain(requestID: UUID, reason: MirrorFailureReason) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.state.handleSessionFailed(requestID: requestID, reason: reason) {
                self.syncTokenLock()
                self.detachPreviewLayer()
            }
        }
    }

    private nonisolated static func cleanupUnattachedSession(_ session: AVCaptureSession) {
        session.beginConfiguration()
        for input in session.inputs {
            session.removeInput(input)
        }
        for output in session.outputs {
            session.removeOutput(output)
        }
        session.commitConfiguration()
    }

    private nonisolated static func mapCaptureError(_ error: Error) -> MirrorFailureReason {
        let nsError = error as NSError
        if nsError.domain == AVFoundationErrorDomain {
            switch nsError.code {
            case AVError.deviceInUseByAnotherApplication.rawValue:
                return .deviceBusy
            case AVError.deviceNotConnected.rawValue:
                return .disconnected
            case AVError.applicationIsNotAuthorizedToUseDevice.rawValue:
                return .denied
            default:
                break
            }
        }
        return .configurationFailed(error.localizedDescription)
    }
}
