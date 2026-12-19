import Foundation

public enum MirrorFailureReason: Equatable, Sendable, Error {
    case denied
    case restricted
    case noCamera
    case deviceBusy
    case disconnected
    case configurationFailed(String)
}

public enum MirrorAuthorizationOutcome: Equatable, Sendable {
    case authorized
    case denied
    case restricted
}

public enum MirrorPhase: Equatable, Sendable {
    case idle
    case requesting
    case starting
    case live
    case failed(MirrorFailureReason)
}

public enum MirrorToggleOutcome: Equatable, Sendable {
    case started(requestID: UUID)
    case stopped
    case ignored
}

public struct MirrorState: Equatable, Sendable {
    public private(set) var phase: MirrorPhase = .idle
    public private(set) var activeOwnerID: UUID?
    public private(set) var activeRequestID: UUID?
    public private(set) var isBlockedBySystemState: Bool = false

    public init() {}

    public func isVisible(for ownerID: UUID) -> Bool {
        activeOwnerID == ownerID && phase != .idle
    }

    public func isActive(for ownerID: UUID) -> Bool {
        guard activeOwnerID == ownerID else { return false }
        switch phase {
        case .requesting, .starting, .live:
            return true
        case .idle, .failed:
            return false
        }
    }

    public func isRequestCurrent(_ requestID: UUID) -> Bool {
        guard activeRequestID == requestID else { return false }
        switch phase {
        case .requesting, .starting, .live:
            return true
        case .idle, .failed:
            return false
        }
    }

    public func canStartRunning(requestID: UUID) -> Bool {
        activeRequestID == requestID && phase == .starting && !isBlockedBySystemState
    }

    @discardableResult
    public mutating func start(ownerID: UUID, requestID: UUID = UUID()) -> MirrorToggleOutcome {
        if isBlockedBySystemState {
            return .ignored
        }

        if activeOwnerID == ownerID && isActive(for: ownerID) {
            return .ignored
        }

        activeOwnerID = ownerID
        activeRequestID = requestID
        phase = .requesting
        return .started(requestID: requestID)
    }

    @discardableResult
    public mutating func toggle(ownerID: UUID, requestID: UUID = UUID()) -> MirrorToggleOutcome {
        if isBlockedBySystemState {
            return .ignored
        }

        if activeOwnerID == ownerID && phase != .idle {
            resetToIdle()
            return .stopped
        }

        activeOwnerID = ownerID
        activeRequestID = requestID
        phase = .requesting
        return .started(requestID: requestID)
    }

    @discardableResult
    public mutating func retry(ownerID: UUID, requestID: UUID = UUID()) -> MirrorToggleOutcome {
        if isBlockedBySystemState {
            return .ignored
        }

        activeOwnerID = ownerID
        activeRequestID = requestID
        phase = .requesting
        return .started(requestID: requestID)
    }

    @discardableResult
    public mutating func stop(ownerID: UUID? = nil) -> Bool {
        if let ownerID, activeOwnerID != ownerID {
            return false
        }

        let hadState = phase != .idle || activeOwnerID != nil || activeRequestID != nil
        resetToIdle()
        return hadState
    }

    @discardableResult
    public mutating func setSystemBlocked(_ blocked: Bool) -> Bool {
        isBlockedBySystemState = blocked
        if blocked {
            let hadState = phase != .idle || activeOwnerID != nil || activeRequestID != nil
            resetToIdle()
            return hadState
        }
        return false
    }

    @discardableResult
    public mutating func handleAuthorizationResult(
        requestID: UUID,
        outcome: MirrorAuthorizationOutcome
    ) -> Bool {
        guard !isBlockedBySystemState, activeRequestID == requestID, phase == .requesting else {
            return false
        }

        switch outcome {
        case .authorized:
            phase = .starting
            return true
        case .denied:
            phase = .failed(.denied)
            activeRequestID = nil
            return false
        case .restricted:
            phase = .failed(.restricted)
            activeRequestID = nil
            return false
        }
    }

    @discardableResult
    public mutating func handleSessionStarted(requestID: UUID) -> Bool {
        guard !isBlockedBySystemState, activeRequestID == requestID, phase == .starting else {
            return false
        }

        phase = .live
        return true
    }

    @discardableResult
    public mutating func handleSessionFailed(
        requestID: UUID,
        reason: MirrorFailureReason
    ) -> Bool {
        guard activeRequestID == requestID else {
            return false
        }
        switch phase {
        case .requesting, .starting, .live:
            phase = .failed(reason)
            activeRequestID = nil
            return true
        case .idle, .failed:
            return false
        }
    }

    @discardableResult
    public mutating func handleDeviceDisconnected(requestID: UUID?) -> Bool {
        if let requestID, activeRequestID != requestID {
            return false
        }
        switch phase {
        case .starting, .live:
            phase = .failed(.disconnected)
            activeRequestID = nil
            return true
        case .idle, .requesting, .failed:
            return false
        }
    }

    private mutating func resetToIdle() {
        phase = .idle
        activeOwnerID = nil
        activeRequestID = nil
    }
}
