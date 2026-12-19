import Foundation
import Testing
@testable import GlieseCore

@Suite("MirrorState Lifecycle & Cancellation Tests")
struct MirrorStateTests {

    @Test("Normal open, authorize, start, live, and toggle close flow")
    func normalLifecycle() {
        var state = MirrorState()
        let owner = UUID()
        let req1 = UUID()

        #expect(state.phase == .idle)
        #expect(!state.isVisible(for: owner))

        let openOutcome = state.toggle(ownerID: owner, requestID: req1)
        #expect(openOutcome == .started(requestID: req1))
        #expect(state.phase == .requesting)
        #expect(state.activeOwnerID == owner)
        #expect(state.activeRequestID == req1)
        #expect(state.isVisible(for: owner))
        #expect(state.isActive(for: owner))

        let authAccepted = state.handleAuthorizationResult(requestID: req1, outcome: .authorized)
        #expect(authAccepted)
        #expect(state.phase == .starting)
        #expect(state.canStartRunning(requestID: req1))

        let started = state.handleSessionStarted(requestID: req1)
        #expect(started)
        #expect(state.phase == .live)

        let closeOutcome = state.toggle(ownerID: owner)
        #expect(closeOutcome == .stopped)
        #expect(state.phase == .idle)
        #expect(state.activeOwnerID == nil)
        #expect(state.activeRequestID == nil)
        #expect(!state.isVisible(for: owner))
    }

    @Test("Late permission after notch close is ignored and next click opens in one click")
    func latePermissionIgnoredAfterClose() {
        var state = MirrorState()
        let owner = UUID()
        let req1 = UUID()
        let req2 = UUID()

        let firstOpen = state.toggle(ownerID: owner, requestID: req1)
        #expect(firstOpen == .started(requestID: req1))
        let stopped = state.stop(ownerID: owner)
        #expect(stopped)
        #expect(state.phase == .idle)

        // Late permission callback from req1 must not start the camera
        let lateAuth = state.handleAuthorizationResult(requestID: req1, outcome: .authorized)
        #expect(!lateAuth)
        #expect(state.phase == .idle)
        #expect(state.activeOwnerID == nil)
        #expect(!state.canStartRunning(requestID: req1))

        // Next user click opens immediately in a single click
        let secondOpen = state.toggle(ownerID: owner, requestID: req2)
        #expect(secondOpen == .started(requestID: req2))
        let secondAuth = state.handleAuthorizationResult(requestID: req2, outcome: .authorized)
        #expect(secondAuth)
        let secondStart = state.handleSessionStarted(requestID: req2)
        #expect(secondStart)
        #expect(state.phase == .live)
    }

    @Test("Repeated stop calls are idempotent and do not fail")
    func repeatedCloseIsIdempotent() {
        var state = MirrorState()
        let owner = UUID()
        let req = UUID()

        let stopWhenIdleOwner = state.stop(ownerID: owner)
        let stopWhenIdleGlobal = state.stop(ownerID: nil)
        #expect(!stopWhenIdleOwner)
        #expect(!stopWhenIdleGlobal)

        _ = state.toggle(ownerID: owner, requestID: req)
        let firstStop = state.stop(ownerID: owner)
        let secondStop = state.stop(ownerID: owner)
        let thirdStop = state.stop(ownerID: nil)
        #expect(firstStop)
        #expect(!secondStop)
        #expect(!thirdStop)
        #expect(state.phase == .idle)
    }

    @Test("Rapid open-close-reopen ignores stale session start and failure without stopping new session")
    func rapidReopenIgnoresStaleResults() {
        var state = MirrorState()
        let owner = UUID()
        let req1 = UUID()
        let req2 = UUID()

        _ = state.toggle(ownerID: owner, requestID: req1)
        let auth1 = state.handleAuthorizationResult(requestID: req1, outcome: .authorized)
        #expect(auth1)
        let stop1 = state.stop(ownerID: owner)
        #expect(stop1)

        // Rapidly reopen with req2
        let reopen = state.toggle(ownerID: owner, requestID: req2)
        #expect(reopen == .started(requestID: req2))
        let auth2 = state.handleAuthorizationResult(requestID: req2, outcome: .authorized)
        #expect(auth2)

        // Stale req1 completes or fails late -> must be ignored, req2 stays starting
        let staleStart = state.handleSessionStarted(requestID: req1)
        let staleFail = state.handleSessionFailed(requestID: req1, reason: .deviceBusy)
        #expect(!staleStart)
        #expect(!staleFail)
        #expect(state.phase == .starting)
        #expect(state.activeRequestID == req2)

        // req2 starts cleanly
        let start2 = state.handleSessionStarted(requestID: req2)
        #expect(start2)
        #expect(state.phase == .live)

        // Stale req1 disconnect must not disturb req2
        let staleDisconnect = state.handleDeviceDisconnected(requestID: req1)
        #expect(!staleDisconnect)
        #expect(state.phase == .live)
        #expect(state.activeRequestID == req2)
    }

    @Test("Owner transfer across displays invalidates previous owner and protects new owner from old stop")
    func ownerTransferAcrossDisplays() {
        var state = MirrorState()
        let ownerA = UUID()
        let ownerB = UUID()
        let reqA = UUID()
        let reqB = UUID()

        _ = state.toggle(ownerID: ownerA, requestID: reqA)
        _ = state.handleAuthorizationResult(requestID: reqA, outcome: .authorized)
        _ = state.handleSessionStarted(requestID: reqA)
        #expect(state.isVisible(for: ownerA))
        #expect(!state.isVisible(for: ownerB))

        // Owner B opens camera -> takes ownership, invalidating reqA
        let transferOutcome = state.toggle(ownerID: ownerB, requestID: reqB)
        #expect(transferOutcome == .started(requestID: reqB))
        #expect(state.activeOwnerID == ownerB)
        #expect(state.activeRequestID == reqB)
        #expect(!state.isVisible(for: ownerA))
        #expect(state.isVisible(for: ownerB))
        #expect(!state.isRequestCurrent(reqA))

        // Owner A closing its notch must NOT stop Owner B
        let oldOwnerStop = state.stop(ownerID: ownerA)
        #expect(!oldOwnerStop)
        #expect(state.activeOwnerID == ownerB)
        #expect(state.activeRequestID == reqB)

        // Owner B finishes starting
        let authB = state.handleAuthorizationResult(requestID: reqB, outcome: .authorized)
        let startB = state.handleSessionStarted(requestID: reqB)
        #expect(authB)
        #expect(startB)
        #expect(state.phase == .live)

        // Global stop (nil owner) stops Owner B
        let globalStop = state.stop(ownerID: nil)
        #expect(globalStop)
        #expect(state.phase == .idle)
    }

    @Test("Lock and sleep block clicks, stop active session, and unlock does not auto-restart")
    func lockAndSleepBlocking() {
        var state = MirrorState()
        let owner = UUID()
        let req1 = UUID()
        let req2 = UUID()

        _ = state.toggle(ownerID: owner, requestID: req1)
        _ = state.handleAuthorizationResult(requestID: req1, outcome: .authorized)
        _ = state.handleSessionStarted(requestID: req1)
        #expect(state.phase == .live)

        // Lock or sleep stops session immediately
        let blockedStopped = state.setSystemBlocked(true)
        #expect(blockedStopped)
        #expect(state.phase == .idle)
        #expect(state.activeOwnerID == nil)

        // Clicks while locked/sleeping are ignored
        let toggleWhileBlocked = state.toggle(ownerID: owner, requestID: req2)
        let retryWhileBlocked = state.retry(ownerID: owner, requestID: req2)
        #expect(toggleWhileBlocked == .ignored)
        #expect(retryWhileBlocked == .ignored)
        #expect(state.phase == .idle)

        // Unlock/wake does NOT restart camera
        let unblockedStopped = state.setSystemBlocked(false)
        #expect(!unblockedStopped)
        #expect(state.phase == .idle)

        // Explicit click after unlock works
        let openAfterUnlock = state.toggle(ownerID: owner, requestID: req2)
        #expect(openAfterUnlock == .started(requestID: req2))
        #expect(state.phase == .requesting)
    }

    @Test("Failure states and explicit user retry")
    func failureStatesAndManualRetry() {
        var state = MirrorState()
        let owner = UUID()
        let req1 = UUID()
        let req2 = UUID()

        _ = state.toggle(ownerID: owner, requestID: req1)
        let deniedResult = state.handleAuthorizationResult(requestID: req1, outcome: .denied)
        #expect(!deniedResult)
        #expect(state.phase == .failed(.denied))
        #expect(state.isVisible(for: owner))
        #expect(!state.isActive(for: owner))

        // Explicit retry starts a new request
        let retryOutcome = state.retry(ownerID: owner, requestID: req2)
        #expect(retryOutcome == .started(requestID: req2))
        #expect(state.phase == .requesting)
        let auth2 = state.handleAuthorizationResult(requestID: req2, outcome: .authorized)
        let start2 = state.handleSessionStarted(requestID: req2)
        let disconnected = state.handleDeviceDisconnected(requestID: req2)
        #expect(auth2)
        #expect(start2)
        #expect(disconnected)
        #expect(state.phase == .failed(.disconnected))
        #expect(state.isVisible(for: owner))

        // Clicking Camera button while failed closes the preview panel
        let closeOutcome = state.toggle(ownerID: owner)
        #expect(closeOutcome == .stopped)
        #expect(state.phase == .idle)
    }

    @Test("20 rapid open/close cycles converge cleanly to idle with no residual state")
    func twentyOpenCloseCycles() {
        var state = MirrorState()
        let owner = UUID()

        for _ in 0..<20 {
            let req = UUID()
            let openOutcome = state.toggle(ownerID: owner, requestID: req)
            #expect(openOutcome == .started(requestID: req))
            let auth = state.handleAuthorizationResult(requestID: req, outcome: .authorized)
            #expect(auth)
            let started = state.handleSessionStarted(requestID: req)
            #expect(started)
            #expect(state.phase == .live)
            let stopped = state.stop(ownerID: owner)
            #expect(stopped)
            #expect(state.phase == .idle)
            #expect(state.activeOwnerID == nil)
            #expect(state.activeRequestID == nil)
        }
    }

    @Test("Explicit start is idempotent while active, restarts from failed, transfers owners, and respects system block")
    func explicitStartBehavior() {
        var state = MirrorState()
        let ownerA = UUID()
        let ownerB = UUID()
        let req1 = UUID()
        let req2 = UUID()
        let req3 = UUID()

        let start1 = state.start(ownerID: ownerA, requestID: req1)
        #expect(start1 == .started(requestID: req1))
        #expect(state.phase == .requesting)

        // Clicking active Camera tab again while requesting/starting/live must not restart or stop
        let repeatWhileRequesting = state.start(ownerID: ownerA, requestID: req2)
        #expect(repeatWhileRequesting == .ignored)
        #expect(state.activeRequestID == req1)

        let auth1 = state.handleAuthorizationResult(requestID: req1, outcome: .authorized)
        let started1 = state.handleSessionStarted(requestID: req1)
        #expect(auth1)
        #expect(started1)
        #expect(state.phase == .live)
        let repeatWhileLive = state.start(ownerID: ownerA, requestID: req2)
        #expect(repeatWhileLive == .ignored)
        #expect(state.phase == .live)
        #expect(state.activeRequestID == req1)

        // Explicit start from another display transfers ownership cleanly
        let transfer = state.start(ownerID: ownerB, requestID: req2)
        #expect(transfer == .started(requestID: req2))
        #expect(state.activeOwnerID == ownerB)
        #expect(state.activeRequestID == req2)

        // Failed state allows explicit start again
        let failed = state.handleSessionFailed(requestID: req2, reason: .noCamera)
        #expect(failed)
        #expect(state.phase == .failed(.noCamera))
        let restart = state.start(ownerID: ownerB, requestID: req3)
        #expect(restart == .started(requestID: req3))
        #expect(state.phase == .requesting)

        // Blocked system state ignores explicit start
        let blocked = state.setSystemBlocked(true)
        #expect(blocked)
        let startWhileBlocked = state.start(ownerID: ownerB)
        #expect(startWhileBlocked == .ignored)
        #expect(state.phase == .idle)
    }

    @Test("Manual Camera switch OFF cancels pending permission and failures return switch to OFF with error visible")
    func manualSwitchCancellationAndFailureRecovery() {
        var state = MirrorState()
        let ownerA = UUID()
        let ownerB = UUID()
        let reqPending = UUID()
        let reqFail = UUID()
        let reqRecover = UUID()

        // Default state: switch is OFF
        #expect(!state.isActive(for: ownerA))
        #expect(!state.isVisible(for: ownerA))

        // Switch ON -> requesting -> switch OFF cancels before permission arrives
        let startPending = state.start(ownerID: ownerA, requestID: reqPending)
        #expect(startPending == .started(requestID: reqPending))
        #expect(state.isActive(for: ownerA))
        let cancelPending = state.stop(ownerID: ownerA)
        #expect(cancelPending)
        #expect(!state.isActive(for: ownerA))
        #expect(state.phase == .idle)

        // Late authorization for cancelled request is ignored
        let lateAuth = state.handleAuthorizationResult(requestID: reqPending, outcome: .authorized)
        #expect(!lateAuth)
        #expect(state.phase == .idle)
        #expect(!state.isActive(for: ownerA))

        // Failure returns switch to OFF while keeping failure message visible for owner
        let startFail = state.start(ownerID: ownerA, requestID: reqFail)
        #expect(startFail == .started(requestID: reqFail))
        let authFail = state.handleAuthorizationResult(requestID: reqFail, outcome: .authorized)
        #expect(authFail)
        let sessionFailed = state.handleSessionFailed(requestID: reqFail, reason: .deviceBusy)
        #expect(sessionFailed)
        #expect(state.phase == .failed(.deviceBusy))
        #expect(!state.isActive(for: ownerA))
        #expect(state.isVisible(for: ownerA))
        #expect(!state.isActive(for: ownerB))
        #expect(!state.isVisible(for: ownerB))

        // Other owner stop does not clear ownerA's failure state
        let otherStop = state.stop(ownerID: ownerB)
        #expect(!otherStop)
        #expect(state.phase == .failed(.deviceBusy))

        // Turning switch ON again recovers from failure into live
        let startRecover = state.start(ownerID: ownerA, requestID: reqRecover)
        #expect(startRecover == .started(requestID: reqRecover))
        #expect(state.isActive(for: ownerA))
        let authRecover = state.handleAuthorizationResult(requestID: reqRecover, outcome: .authorized)
        #expect(authRecover)
        let startedRecover = state.handleSessionStarted(requestID: reqRecover)
        #expect(startedRecover)
        #expect(state.phase == .live)
        #expect(state.isActive(for: ownerA))
        #expect(!state.isActive(for: ownerB))
    }
}
