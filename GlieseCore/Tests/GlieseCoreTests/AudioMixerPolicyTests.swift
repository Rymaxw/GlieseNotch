import Foundation
import Testing
@testable import GlieseCore

@Suite("AudioMixerPolicy & Engine State Machine Tests")
struct AudioMixerPolicyTests {

    @Test("Volume clamps strictly to 0.0...1.0 without boost")
    func volumeClampingNoBoost() {
        #expect(AudioMixerPolicy.clampVolume(-0.5) == 0.0)
        #expect(AudioMixerPolicy.clampVolume(0.0) == 0.0)
        #expect(AudioMixerPolicy.clampVolume(0.5) == 0.5)
        #expect(AudioMixerPolicy.clampVolume(1.0) == 1.0)
        #expect(AudioMixerPolicy.clampVolume(2.0) == 1.0)
        #expect(AudioMixerPolicy.clampVolume(.nan) == 1.0)
        #expect(AudioMixerPolicy.clampVolume(.infinity) == 1.0)
    }

    @Test("Quadratic loudness gain curve and inverse volume mapping")
    func gainCurveAndInverse() {
        #expect(AudioMixerPolicy.gain(forVolume: 0.0) == 0.0)
        #expect(AudioMixerPolicy.gain(forVolume: 0.8, isMuted: true) == 0.0)
        #expect(AudioMixerPolicy.gain(forVolume: 0.5) == 0.25)
        #expect(AudioMixerPolicy.gain(forVolume: 1.0) == 1.0)
        #expect(AudioMixerPolicy.gain(forVolume: 1.5) == 1.0)

        let roundTrip = AudioMixerPolicy.volume(forGain: Double(AudioMixerPolicy.gain(forVolume: 0.5)))
        #expect(abs(roundTrip - 0.5) < 0.0001)
        #expect(AudioMixerPolicy.volume(forGain: 1.5) == 1.0)
    }

    @Test("Unity bypass requires no engine when unmuted at 100% on system default output")
    func unityBypassPolicy() {
        let devices = ["BuiltInSpeakerDevice", "USB-DAC-UID"]

        // 100% volume, unmuted, system default output (selectedUID == nil) -> bypass
        #expect(!AudioMixerPolicy.requiresEngine(
            volume: 1.0,
            isMuted: false,
            selectedUID: nil,
            availableUIDs: devices
        ))

        // Lowered volume -> requires engine
        #expect(AudioMixerPolicy.requiresEngine(
            volume: 0.6,
            isMuted: false,
            selectedUID: nil,
            availableUIDs: devices
        ))

        // Muted at 100% -> requires engine
        #expect(AudioMixerPolicy.requiresEngine(
            volume: 1.0,
            isMuted: true,
            selectedUID: nil,
            availableUIDs: devices
        ))

        // Explicit route to connected device at 100% -> requires engine
        #expect(AudioMixerPolicy.requiresEngine(
            volume: 1.0,
            isMuted: false,
            selectedUID: "USB-DAC-UID",
            availableUIDs: devices
        ))

        // Explicit route to disconnected device at 100% -> falls back to system default -> bypass
        #expect(!AudioMixerPolicy.requiresEngine(
            volume: 1.0,
            isMuted: false,
            selectedUID: "Unplugged-TWS-UID",
            availableUIDs: devices
        ))
    }

    @Test("Disconnected output device falls back cleanly to system default and marks unavailable")
    func routeFallbackOnDisconnect() {
        let connected = ["BuiltInSpeakerDevice"]
        let selected = "Bluetooth-TWS-UID"

        #expect(AudioMixerPolicy.effectiveDeviceUID(selectedUID: selected, availableUIDs: connected) == nil)
        #expect(AudioMixerPolicy.isSelectedOutputUnavailable(selectedUID: selected, availableUIDs: connected))

        let reconnected = ["BuiltInSpeakerDevice", "Bluetooth-TWS-UID"]
        #expect(AudioMixerPolicy.effectiveDeviceUID(selectedUID: selected, availableUIDs: reconnected) == selected)
        #expect(!AudioMixerPolicy.isSelectedOutputUnavailable(selectedUID: selected, availableUIDs: reconnected))
    }

    @Test("BSD parent process chain rolls browser audio helpers up to owning regular app")
    func browserHelperRollup() {
        // 400 (Brave Audio Helper) -> 300 (Brave GPU Helper) -> 200 (Brave Browser regular app) -> 1 (launchd)
        let parents: [Int32: Int32] = [400: 300, 300: 200, 200: 1]
        let regularApps: Set<Int32> = [200]

        let resolved = AudioMixerPolicy.owningRegularAppPID(
            responsiblePID: 400,
            isRegularApp: { regularApps.contains($0) },
            parentPID: { parents[$0] ?? 0 }
        )
        #expect(resolved == 200)

        // Daemon not owned by any regular app returns nil
        let daemon = AudioMixerPolicy.owningRegularAppPID(
            responsiblePID: 500,
            isRegularApp: { regularApps.contains($0) },
            parentPID: { _ in 1 }
        )
        #expect(daemon == nil)
    }

    @Test("Process exclusion prevents Gliese self-tapping and protects active call AEC while keeping Discord mixable")
    func processExclusions() {
        #expect(AudioMixerPolicy.shouldExcludeProcess(bundleIdentifier: "com.rymaxw.gliese"))
        #expect(!AudioMixerPolicy.shouldExcludeProcess(bundleIdentifier: "com.spotify.client"))
        #expect(!AudioMixerPolicy.shouldExcludeProcess(bundleIdentifier: "us.zoom.xos", isCapturingMicrophoneInput: false))
        #expect(AudioMixerPolicy.shouldExcludeProcess(bundleIdentifier: "us.zoom.xos", isCapturingMicrophoneInput: true))
        // Discord must remain mixable even when capturing microphone input
        #expect(!AudioMixerPolicy.shouldExcludeProcess(bundleIdentifier: "com.hnc.Discord", isCapturingMicrophoneInput: false))
        #expect(!AudioMixerPolicy.shouldExcludeProcess(bundleIdentifier: "com.hnc.Discord", isCapturingMicrophoneInput: true))
    }

    @Test("Canonical app bundle ID maps Discord, Electron, Chromium, and WebKit helpers to root apps")
    func canonicalBundleIdentifierRollup() {
        // Discord helpers (mixed case and role segments)
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.hnc.Discord") == "com.hnc.Discord")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.hnc.Discord.helper") == "com.hnc.Discord")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.hnc.Discord.Helper") == "com.hnc.Discord")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.hnc.Discord.helper.Renderer") == "com.hnc.Discord")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.hnc.Discord.helper.(Renderer)") == "com.hnc.Discord")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.hnc.Discord.Helper (GPU)") == "com.hnc.Discord")

        // Electron, Chromium, and media player helpers
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.tinyspeck.slackmacgap.helper.(Renderer)") == "com.tinyspeck.slackmacgap")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.brave.Browser.helper.Renderer") == "com.brave.Browser")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.brave.Browser.helper") == "com.brave.Browser")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.spotify.client.helper") == "com.spotify.client")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.google.Chrome.helper.Renderer") == "com.google.Chrome")

        // WebKit helpers map to Safari
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.apple.WebKit.GPU") == "com.apple.Safari")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.apple.WebKit.WebContent") == "com.apple.Safari")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.apple.WebKit.Networking") == "com.apple.Safari")

        // Unrelated app names containing the substring "helper" inside a segment are untouched
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("com.example.myhelperapp") == "com.example.myhelperapp")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier("") == "")
        #expect(AudioMixerPolicy.canonicalAppBundleIdentifier(nil) == "")
    }

    @Test("Multi-hop BSD parent chains roll up to regular apps and detect Gliese descendants")
    func multiHopParentChains() {
        // 600 (Discord Audio Worklet) -> 500 (Discord Renderer) -> 400 (Discord GPU) -> 300 (Discord Main) -> 1 (launchd)
        let parents: [Int32: Int32] = [600: 500, 500: 400, 400: 300, 300: 1]
        let regularApps: Set<Int32> = [300]

        let resolved = AudioMixerPolicy.owningRegularAppPID(
            responsiblePID: 600,
            isRegularApp: { regularApps.contains($0) },
            parentPID: { parents[$0] ?? 0 }
        )
        #expect(resolved == 300)

        // Exceeding maxParentSearchDepth (6) stops safely
        let deepParents: [Int32: Int32] = [10: 9, 9: 8, 8: 7, 7: 6, 6: 5, 5: 4, 4: 3, 3: 1]
        #expect(AudioMixerPolicy.owningRegularAppPID(
            responsiblePID: 10,
            isRegularApp: { $0 == 3 },
            parentPID: { deepParents[$0] ?? 0 }
        ) == nil)

        // Self/descendant check walks full BSD chain and honors responsiblePID
        #expect(AudioMixerPolicy.isSelfOrDescendant(pid: 600, selfPID: 300, parentPID: { parents[$0] ?? 0 }))
        #expect(AudioMixerPolicy.isSelfOrDescendant(pid: 999, selfPID: 300, responsiblePID: 300, parentPID: { _ in 1 }))
        #expect(!AudioMixerPolicy.isSelfOrDescendant(pid: 600, selfPID: 999, parentPID: { parents[$0] ?? 0 }))
    }

    @Test("Non-app daemons, Apple UI agents, and orphan helpers are rejected while valid apps pass")
    func daemonAndHelperRejection() {
        // System daemons & Apple non-regular agents rejected
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "systemsoundserverd", activationPolicy: .none))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.apple.systemsoundserverd", activationPolicy: .none))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.apple.mediaremoted", activationPolicy: .none))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.apple.avconferenced", activationPolicy: .none))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.apple.audiomxd", activationPolicy: .none))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.apple.universalaccessd", activationPolicy: .prohibited))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.apple.controlcenter", activationPolicy: .accessory, bundlePath: "/System/Library/CoreServices/ControlCenter.app"))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.apple.Siri", activationPolicy: .accessory, bundlePath: "/System/Library/CoreServices/Siri.app"))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.apple.PowerChime", activationPolicy: .accessory, bundlePath: "/System/Library/CoreServices/PowerChime.app"))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.rymaxw.gliese", activationPolicy: .accessory, bundlePath: "/Applications/Gliese.app"))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "", activationPolicy: .regular))

        // Orphan third-party helpers (by bundle ID or nested path) rejected when not rolled up
        #expect(!AudioMixerPolicy.isEligibleMixerSource(
            bundleIdentifier: "com.hnc.Discord.helper.Renderer",
            activationPolicy: .accessory,
            bundlePath: "/Applications/Discord.app/Contents/Frameworks/Discord Helper (Renderer).app"
        ))
        #expect(!AudioMixerPolicy.isEligibleMixerSource(
            bundleIdentifier: "com.example.OrphanNested",
            activationPolicy: .accessory,
            bundlePath: "/Applications/Parent.app/Contents/Helpers/OrphanNested.app"
        ))

        // Regular apps accepted
        #expect(AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.hnc.Discord", activationPolicy: .regular, bundlePath: "/Applications/Discord.app"))
        #expect(AudioMixerPolicy.isEligibleMixerSource(bundleIdentifier: "com.apple.Safari", activationPolicy: .regular, bundlePath: "/Applications/Safari.app"))

        // Third-party standalone accessory .app accepted as source candidate
        #expect(AudioMixerPolicy.isEligibleMixerSource(
            bundleIdentifier: "com.example.MenuBarRadio",
            activationPolicy: .accessory,
            bundlePath: "/Applications/MenuBarRadio.app"
        ))
    }

    @Test("Mixer row display filters idle clutter while preserving active, pinned, and customized apps")
    func mixerRowVisibilityFiltering() {
        let defaultSetting = AudioMixerPolicy.AppAudioSetting(bundleIdentifier: "net.whatsapp.WhatsApp")
        let loweredSetting = AudioMixerPolicy.AppAudioSetting(bundleIdentifier: "com.hnc.Discord", volume: 0.5)
        let mutedSetting = AudioMixerPolicy.AppAudioSetting(bundleIdentifier: "com.hnc.Discord", volume: 1.0, isMuted: true)
        let routedSetting = AudioMixerPolicy.AppAudioSetting(bundleIdentifier: "com.hnc.Discord", selectedDeviceUID: "USB-DAC")

        // Idle non-pinned regular app is hidden
        #expect(!AudioMixerPolicy.shouldDisplayMixerRow(
            bundleIdentifier: "net.whatsapp.WhatsApp",
            activationPolicy: .regular,
            isRunningOutput: false,
            setting: defaultSetting,
            hasActiveTapEngine: false
        ))

        // Active regular app is shown
        #expect(AudioMixerPolicy.shouldDisplayMixerRow(
            bundleIdentifier: "net.whatsapp.WhatsApp",
            activationPolicy: .regular,
            isRunningOutput: true,
            setting: defaultSetting,
            hasActiveTapEngine: false
        ))

        // Idle regular app with custom volume, mute, custom route, or active tap engine is kept
        #expect(AudioMixerPolicy.shouldDisplayMixerRow(bundleIdentifier: "com.hnc.Discord", activationPolicy: .regular, isRunningOutput: false, setting: loweredSetting, hasActiveTapEngine: false))
        #expect(AudioMixerPolicy.shouldDisplayMixerRow(bundleIdentifier: "com.hnc.Discord", activationPolicy: .regular, isRunningOutput: false, setting: mutedSetting, hasActiveTapEngine: false))
        #expect(AudioMixerPolicy.shouldDisplayMixerRow(bundleIdentifier: "com.hnc.Discord", activationPolicy: .regular, isRunningOutput: false, setting: routedSetting, hasActiveTapEngine: false))
        #expect(AudioMixerPolicy.shouldDisplayMixerRow(bundleIdentifier: "com.hnc.Discord", activationPolicy: .regular, isRunningOutput: false, setting: defaultSetting, hasActiveTapEngine: true))

        // Pinned media apps stay visible even when idle
        #expect(AudioMixerPolicy.shouldDisplayMixerRow(bundleIdentifier: "com.apple.Safari", activationPolicy: .regular, isRunningOutput: false, setting: AudioMixerPolicy.AppAudioSetting(bundleIdentifier: "com.apple.Safari"), hasActiveTapEngine: false))
        #expect(AudioMixerPolicy.shouldDisplayMixerRow(bundleIdentifier: "com.spotify.client", activationPolicy: .regular, isRunningOutput: false, setting: AudioMixerPolicy.AppAudioSetting(bundleIdentifier: "com.spotify.client"), hasActiveTapEngine: false))
        #expect(AudioMixerPolicy.shouldDisplayMixerRow(bundleIdentifier: "com.brave.Browser", activationPolicy: .regular, isRunningOutput: false, setting: AudioMixerPolicy.AppAudioSetting(bundleIdentifier: "com.brave.Browser"), hasActiveTapEngine: false))

        // Third-party accessory app is hidden when idle+default, shown when active or customized
        let accessoryDefault = AudioMixerPolicy.AppAudioSetting(bundleIdentifier: "com.example.MenuBarRadio")
        let accessoryCustom = AudioMixerPolicy.AppAudioSetting(bundleIdentifier: "com.example.MenuBarRadio", volume: 0.4)
        #expect(!AudioMixerPolicy.shouldDisplayMixerRow(bundleIdentifier: "com.example.MenuBarRadio", activationPolicy: .accessory, isRunningOutput: false, setting: accessoryDefault, hasActiveTapEngine: false))
        #expect(AudioMixerPolicy.shouldDisplayMixerRow(bundleIdentifier: "com.example.MenuBarRadio", activationPolicy: .accessory, isRunningOutput: true, setting: accessoryDefault, hasActiveTapEngine: false))
        #expect(AudioMixerPolicy.shouldDisplayMixerRow(bundleIdentifier: "com.example.MenuBarRadio", activationPolicy: .accessory, isRunningOutput: false, setting: accessoryCustom, hasActiveTapEngine: false))
    }

    @Test("Engine build tracker fences superseded async builds to prevent duplicate taps")
    func buildTrackerFencing() {
        var tracker = AudioEngineBuildTracker()
        let first = tracker.beginBuild(for: "com.spotify.client")
        let second = tracker.beginBuild(for: "com.spotify.client")

        #expect(!tracker.isCurrentBuild(first, for: "com.spotify.client"))
        #expect(tracker.isCurrentBuild(second, for: "com.spotify.client"))

        tracker.cancelBuild(for: "com.spotify.client")
        #expect(!tracker.isCurrentBuild(second, for: "com.spotify.client"))
    }

    @Test("Engine render verdict and bounded stall recovery")
    func renderVerdictAndStallRecovery() {
        #expect(AudioMixerPolicy.engineRenderVerdict(renderedFrames: 0, elapsedSinceStart: 0.2) == .waiting)
        #expect(AudioMixerPolicy.engineRenderVerdict(renderedFrames: 512, elapsedSinceStart: 0.2) == .healthy)
        #expect(AudioMixerPolicy.engineRenderVerdict(renderedFrames: 0, elapsedSinceStart: 0.6) == .stalled)

        var recovery = AudioEngineStallRecovery()
        let row = "com.brave.Browser"
        for attempt in 1...AudioEngineStallRecovery.maxAttempts {
            let scheduled = recovery.scheduleRetryIfAllowed(for: row)
            #expect(scheduled)
            // Duplicate schedule while pending is ignored
            let duplicate = recovery.scheduleRetryIfAllowed(for: row)
            #expect(!duplicate)
            recovery.retryDidBegin(for: row)
            #expect(recovery.attempts(for: row) == attempt)
        }
        // Exhausted budget -> false
        let exhausted = recovery.scheduleRetryIfAllowed(for: row)
        #expect(!exhausted)

        // Healthy render clears counter
        recovery.markHealthy(for: row)
        #expect(recovery.attempts(for: row) == 0)
        let afterHealthy = recovery.scheduleRetryIfAllowed(for: row)
        #expect(afterHealthy)
    }

    @Test("Engine teardown delay holds briefly during track transitions and drops immediately on unplug")
    func teardownDelayPolicy() {
        #expect(AudioMixerPolicy.engineTeardownDelay(stillListedInApps: true, outputDeviceStillAvailable: true) == nil)
        #expect(AudioMixerPolicy.engineTeardownDelay(stillListedInApps: false, outputDeviceStillAvailable: true) == 0.5)
        #expect(AudioMixerPolicy.engineTeardownDelay(stillListedInApps: false, outputDeviceStillAvailable: false) == 0.0)
    }
}
