import AppKit
import AudioToolbox
import AVFoundation
import Combine
import CoreAudio
import Darwin
import Foundation
import GlieseCore
import SwiftUI

final class GlieseAppTapEngine {
    let bundleIdentifier: String
    let targetDeviceUID: String
    let processObjectIDs: [AudioObjectID]
    let gainBox: AtomicFloat32

    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private(set) var isRunning: Bool = false

    init(
        bundleIdentifier: String,
        targetDeviceUID: String,
        processObjectIDs: [AudioObjectID],
        initialGain: Float
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.targetDeviceUID = targetDeviceUID
        self.processObjectIDs = processObjectIDs
        self.gainBox = AtomicFloat32(initialGain)
    }

    deinit {
        stop()
    }

    func start() -> Bool {
        guard #available(macOS 14.2, *) else { return false }
        guard !processObjectIDs.isEmpty else { return false }

        let tapDesc = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        tapDesc.uuid = UUID()
        tapDesc.name = "GlieseTap-\(bundleIdentifier)"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(tapDesc, &createdTapID) == noErr,
              createdTapID != kAudioObjectUnknown else {
            return false
        }
        self.tapID = createdTapID

        let aggUID = "com.rymaxw.gliese.mixer.\(UUID().uuidString)"
        let subDevices: [[String: Any]] = [[kAudioSubDeviceUIDKey: targetDeviceUID]]
        let subTaps: [[String: Any]] = [[
            kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
            kAudioSubTapDriftCompensationKey: true,
        ]]
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "GlieseMixer-\(bundleIdentifier)",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: targetDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
            kAudioAggregateDeviceTapListKey: subTaps,
        ]

        var createdAggID = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAggID) == noErr,
              createdAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(createdTapID)
            self.tapID = AudioObjectID(kAudioObjectUnknown)
            return false
        }
        self.aggregateID = createdAggID

        let box = self.gainBox
        var createdIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
            &createdIOProcID,
            createdAggID,
            nil
        ) { _, inInputData, _, outOutputData, _ in
            let g = box.load()
            let inBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let outBuffers = UnsafeMutableAudioBufferListPointer(outOutputData)

            for outIdx in 0..<outBuffers.count {
                if let outRaw = outBuffers[outIdx].mData, outBuffers[outIdx].mDataByteSize > 0 {
                    memset(outRaw, 0, Int(outBuffers[outIdx].mDataByteSize))
                }
            }
            guard g > 0.00001 else { return }

            let floatSize = MemoryLayout<Float>.size

            if inBuffers.count == 1,
               outBuffers.count >= 2,
               inBuffers[0].mNumberChannels == 2,
               outBuffers[0].mNumberChannels == 1,
               outBuffers[1].mNumberChannels == 1,
               let inPtr = inBuffers[0].mData?.assumingMemoryBound(to: Float.self),
               let outL = outBuffers[0].mData?.assumingMemoryBound(to: Float.self),
               let outR = outBuffers[1].mData?.assumingMemoryBound(to: Float.self) {
                let inFrames = Int(inBuffers[0].mDataByteSize) / (2 * floatSize)
                let outFramesL = Int(outBuffers[0].mDataByteSize) / floatSize
                let outFramesR = Int(outBuffers[1].mDataByteSize) / floatSize
                let frames = min(inFrames, min(outFramesL, outFramesR))
                for f in 0..<frames {
                    outL[f] = inPtr[f * 2] * g
                    outR[f] = inPtr[f * 2 + 1] * g
                }
                return
            }

            if inBuffers.count == 1,
               outBuffers.count == 1,
               inBuffers[0].mNumberChannels == 2,
               outBuffers[0].mNumberChannels > 2,
               let inPtr = inBuffers[0].mData?.assumingMemoryBound(to: Float.self),
               let outPtr = outBuffers[0].mData?.assumingMemoryBound(to: Float.self) {
                let outCh = Int(outBuffers[0].mNumberChannels)
                let inFrames = Int(inBuffers[0].mDataByteSize) / (2 * floatSize)
                let outFrames = Int(outBuffers[0].mDataByteSize) / (outCh * floatSize)
                let frames = min(inFrames, outFrames)
                for f in 0..<frames {
                    outPtr[f * outCh] = inPtr[f * 2] * g
                    outPtr[f * outCh + 1] = inPtr[f * 2 + 1] * g
                }
                return
            }

            let count = min(inBuffers.count, outBuffers.count)
            for idx in 0..<count {
                guard inBuffers[idx].mNumberChannels == outBuffers[idx].mNumberChannels,
                      let inPtr = inBuffers[idx].mData?.assumingMemoryBound(to: Float.self),
                      let outPtr = outBuffers[idx].mData?.assumingMemoryBound(to: Float.self) else {
                    continue
                }
                let sampleCount = min(
                    Int(inBuffers[idx].mDataByteSize) / floatSize,
                    Int(outBuffers[idx].mDataByteSize) / floatSize
                )
                for s in 0..<sampleCount {
                    outPtr[s] = inPtr[s] * g
                }
            }
        }

        guard ioStatus == noErr, let validIOProc = createdIOProcID else {
            AudioHardwareDestroyAggregateDevice(createdAggID)
            AudioHardwareDestroyProcessTap(createdTapID)
            self.aggregateID = AudioObjectID(kAudioObjectUnknown)
            self.tapID = AudioObjectID(kAudioObjectUnknown)
            return false
        }
        self.ioProcID = validIOProc

        guard AudioDeviceStart(createdAggID, validIOProc) == noErr else {
            AudioDeviceDestroyIOProcID(createdAggID, validIOProc)
            AudioHardwareDestroyAggregateDevice(createdAggID)
            AudioHardwareDestroyProcessTap(createdTapID)
            self.ioProcID = nil
            self.aggregateID = AudioObjectID(kAudioObjectUnknown)
            self.tapID = AudioObjectID(kAudioObjectUnknown)
            return false
        }

        self.isRunning = true
        return true
    }

    func stop() {
        if let ioProcID, aggregateID != kAudioObjectUnknown {
            _ = AudioDeviceStop(aggregateID, ioProcID)
            _ = AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        self.ioProcID = nil

        if aggregateID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyAggregateDevice(aggregateID)
            self.aggregateID = AudioObjectID(kAudioObjectUnknown)
        }

        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                _ = AudioHardwareDestroyProcessTap(tapID)
            }
            self.tapID = AudioObjectID(kAudioObjectUnknown)
        }
        self.isRunning = false
    }
}

@MainActor
final class GlieseAudioMixerManager: ObservableObject {
    static let shared = GlieseAudioMixerManager()

    struct OutputDeviceItem: Identifiable, Equatable {
        let id: String
        let objectID: AudioObjectID
        let name: String
        let isSystemDefault: Bool
    }

    struct AppMixerItem: Identifiable, Equatable {
        let id: String
        var displayName: String
        var icon: NSImage?
        var pids: [Int32]
        var processObjectIDs: [AudioObjectID]
        var isRunningOutput: Bool
        var setting: AudioMixerPolicy.AppAudioSetting
        var routeResolution: AudioMixerPolicy.RouteResolution
        var hasActiveTapEngine: Bool

        static func == (lhs: AppMixerItem, rhs: AppMixerItem) -> Bool {
            lhs.id == rhs.id &&
            lhs.displayName == rhs.displayName &&
            lhs.pids == rhs.pids &&
            lhs.processObjectIDs == rhs.processObjectIDs &&
            lhs.isRunningOutput == rhs.isRunningOutput &&
            lhs.setting == rhs.setting &&
            lhs.routeResolution == rhs.routeResolution &&
            lhs.hasActiveTapEngine == rhs.hasActiveTapEngine
        }
    }

    @Published private(set) var outputDevices: [OutputDeviceItem] = []
    @Published private(set) var systemDefaultDeviceUID: String = ""
    @Published private(set) var systemDefaultDeviceName: String = "System Output"
    @Published private(set) var appItems: [AppMixerItem] = []

    private var settingsByBundle: [String: AudioMixerPolicy.AppAudioSetting] = [:]
    private var activeEngines: [String: GlieseAppTapEngine] = [:]
    private var tokenFence = AudioMixerPolicy.EngineTokenFence()
    private var refreshTimer: Timer?
    private let audioEngineQueue = DispatchQueue(label: "com.rymaxw.gliese.audiomixer.engine", qos: .userInitiated)
    private var hardwareListenerBlocks: [(AudioObjectPropertySelector, AudioObjectPropertyListenerBlock)] = []

    private init() {}

    func startMonitoring() {
        registerHardwareListenersIfNeeded()
        refreshInventory()
        guard refreshTimer == nil else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshInventory()
            }
        }
    }

    func stopMonitoring() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        if activeEngines.isEmpty {
            removeHardwareListeners()
        }
    }

    func stopAllEngines() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        removeHardwareListeners()
        for (bundleID, engine) in activeEngines {
            _ = tokenFence.issueToken(for: bundleID)
            engine.stop()
        }
        activeEngines.removeAll()
    }

    private func registerHardwareListenersIfNeeded() {
        guard hardwareListenerBlocks.isEmpty else { return }
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyProcessObjectList,
        ]
        for selector in selectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor in
                    self?.refreshInventory()
                }
            }
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, nil, block) == noErr {
                hardwareListenerBlocks.append((selector, block))
            }
        }
    }

    private func removeHardwareListeners() {
        for (selector, block) in hardwareListenerBlocks {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, nil, block)
        }
        hardwareListenerBlocks.removeAll()
    }

    func setVolume(for bundleID: String, volume: Double) {
        var setting = settingsByBundle[bundleID] ?? AudioMixerPolicy.AppAudioSetting(bundleIdentifier: bundleID)
        setting.volume = AudioMixerPolicy.clampVolume(volume)
        if setting.volume > 0 && setting.isMuted {
            setting.isMuted = false
        }
        settingsByBundle[bundleID] = setting
        applyEngineState(for: bundleID)
    }

    func toggleMute(for bundleID: String) {
        var setting = settingsByBundle[bundleID] ?? AudioMixerPolicy.AppAudioSetting(bundleIdentifier: bundleID)
        setting.isMuted.toggle()
        settingsByBundle[bundleID] = setting
        applyEngineState(for: bundleID)
    }

    func setOutputDevice(for bundleID: String, deviceUID: String?) {
        var setting = settingsByBundle[bundleID] ?? AudioMixerPolicy.AppAudioSetting(bundleIdentifier: bundleID)
        setting.selectedDeviceUID = (deviceUID?.isEmpty == true) ? nil : deviceUID
        settingsByBundle[bundleID] = setting
        applyEngineState(for: bundleID)
    }

    func resetApp(_ bundleID: String) {
        settingsByBundle[bundleID] = AudioMixerPolicy.AppAudioSetting(
            bundleIdentifier: bundleID,
            volume: 1.0,
            isMuted: false,
            selectedDeviceUID: nil
        )
        applyEngineState(for: bundleID)
    }

    func refreshInventory() {
        let defaultID = readDefaultOutputDeviceID()
        let devices = enumerateOutputDevices(defaultID: defaultID)
        outputDevices = devices

        if let defDev = devices.first(where: { $0.isSystemDefault }) ?? devices.first {
            systemDefaultDeviceUID = defDev.id
            systemDefaultDeviceName = defDev.name
        } else {
            systemDefaultDeviceUID = ""
            systemDefaultDeviceName = "No Output Device"
        }

        let availableUIDs = Set(devices.map(\.id))
        let selfPID = getpid()

        let discoveredApps = discoverAudioProcesses(selfPID: selfPID)
        var nextItems: [AppMixerItem] = []

        for entry in discoveredApps {
            let setting = settingsByBundle[entry.bundleID]
                ?? AudioMixerPolicy.AppAudioSetting(bundleIdentifier: entry.bundleID)
            settingsByBundle[entry.bundleID] = setting

            let resolution = AudioMixerPolicy.resolveRoute(
                selectedDeviceUID: setting.selectedDeviceUID,
                availableDeviceUIDs: availableUIDs
            )

            let needsEngine = AudioMixerPolicy.requiresTapEngine(
                for: setting,
                effectiveDeviceUID: resolution.effectiveDeviceUID,
                systemDefaultDeviceUID: systemDefaultDeviceUID
            ) && !entry.processObjectIDs.isEmpty

            synchronizeEngine(
                bundleID: entry.bundleID,
                setting: setting,
                resolution: resolution,
                processObjectIDs: entry.processObjectIDs,
                needsEngine: needsEngine
            )

            nextItems.append(
                AppMixerItem(
                    id: entry.bundleID,
                    displayName: entry.displayName,
                    icon: entry.icon,
                    pids: entry.pids,
                    processObjectIDs: entry.processObjectIDs,
                    isRunningOutput: entry.isRunningOutput,
                    setting: setting,
                    routeResolution: resolution,
                    hasActiveTapEngine: activeEngines[entry.bundleID]?.isRunning == true
                )
            )
        }

        let activeBundles = Set(nextItems.map(\.id))
        for (bundleID, engine) in activeEngines where !activeBundles.contains(bundleID) {
            _ = tokenFence.issueToken(for: bundleID)
            activeEngines.removeValue(forKey: bundleID)
            audioEngineQueue.async {
                engine.stop()
            }
        }
        if activeEngines.isEmpty && refreshTimer == nil {
            removeHardwareListeners()
        }

        appItems = nextItems
    }

    private func applyEngineState(for bundleID: String) {
        guard let idx = appItems.firstIndex(where: { $0.id == bundleID }),
              let setting = settingsByBundle[bundleID] else { return }

        let availableUIDs = Set(outputDevices.map(\.id))
        let resolution = AudioMixerPolicy.resolveRoute(
            selectedDeviceUID: setting.selectedDeviceUID,
            availableDeviceUIDs: availableUIDs
        )
        let item = appItems[idx]
        let needsEngine = AudioMixerPolicy.requiresTapEngine(
            for: setting,
            effectiveDeviceUID: resolution.effectiveDeviceUID,
            systemDefaultDeviceUID: systemDefaultDeviceUID
        ) && !item.processObjectIDs.isEmpty

        synchronizeEngine(
            bundleID: bundleID,
            setting: setting,
            resolution: resolution,
            processObjectIDs: item.processObjectIDs,
            needsEngine: needsEngine
        )

        appItems[idx].setting = setting
        appItems[idx].routeResolution = resolution
        appItems[idx].hasActiveTapEngine = activeEngines[bundleID]?.isRunning == true
    }

    private func synchronizeEngine(
        bundleID: String,
        setting: AudioMixerPolicy.AppAudioSetting,
        resolution: AudioMixerPolicy.RouteResolution,
        processObjectIDs: [AudioObjectID],
        needsEngine: Bool
    ) {
        let token = tokenFence.issueToken(for: bundleID)

        if !needsEngine {
            if let existing = activeEngines.removeValue(forKey: bundleID) {
                audioEngineQueue.async {
                    existing.stop()
                }
            }
            if activeEngines.isEmpty && refreshTimer == nil {
                removeHardwareListeners()
            }
            return
        }

        let targetUID = resolution.effectiveDeviceUID ?? systemDefaultDeviceUID
        guard !targetUID.isEmpty else { return }
        let gain = AudioMixerPolicy.gainScalar(for: setting)
        let incomingSet = Set(processObjectIDs)

        if let existing = activeEngines[bundleID],
           existing.isRunning,
           existing.targetDeviceUID == targetUID,
           Set(existing.processObjectIDs) == incomingSet {
            existing.gainBox.store(gain)
            return
        }

        let previousEngine = activeEngines.removeValue(forKey: bundleID)
        let sortedIDs = processObjectIDs.sorted()
        let newEngine = GlieseAppTapEngine(
            bundleIdentifier: bundleID,
            targetDeviceUID: targetUID,
            processObjectIDs: sortedIDs,
            initialGain: gain
        )

        registerHardwareListenersIfNeeded()
        audioEngineQueue.async { [weak self] in
            previousEngine?.stop()
            let started = newEngine.start()
            Task { @MainActor [weak self] in
                guard let self else {
                    if started { newEngine.stop() }
                    return
                }
                guard self.tokenFence.isCurrent(token: token, for: bundleID) else {
                    if started {
                        self.audioEngineQueue.async {
                            newEngine.stop()
                        }
                    }
                    return
                }
                if started {
                    self.activeEngines[bundleID] = newEngine
                }
                if let idx = self.appItems.firstIndex(where: { $0.id == bundleID }) {
                    self.appItems[idx].hasActiveTapEngine = self.activeEngines[bundleID]?.isRunning == true
                }
                if self.activeEngines.isEmpty && self.refreshTimer == nil {
                    self.removeHardwareListeners()
                }
            }
        }
    }

    private static let responsibilityPIDFunc: (@convention(c) (pid_t) -> pid_t)? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        return unsafeBitCast(sym, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    private struct DiscoveredAudioApp {
        let bundleID: String
        let displayName: String
        let icon: NSImage?
        let activationPolicy: AudioMixerPolicy.AppActivationPolicyKind
        var pids: [Int32]
        var processObjectIDs: [AudioObjectID]
        var isRunningOutput: Bool
    }

    private func discoverAudioProcesses(selfPID: Int32) -> [DiscoveredAudioApp] {
        let procObjects = readAudioObjectIDArray(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyProcessObjectList
        )

        var grouped: [String: DiscoveredAudioApp] = [:]

        for objID in procObjects {
            guard let pid: Int32 = readScalar(objID, selector: kAudioProcessPropertyPID), pid > 0 else {
                continue
            }
            let respPID = responsiblePID(for: pid)
            if AudioMixerPolicy.isSelfOrDescendant(
                pid: pid,
                selfPID: selfPID,
                responsiblePID: respPID,
                parentPID: { self.parentPID(of: $0) }
            ) {
                continue
            }

            let rawBundleID = readCFString(objID, selector: kAudioProcessPropertyBundleID)
                ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                ?? ""
            let isRunningOut = (readScalar(objID, selector: kAudioProcessPropertyIsRunningOutput) as UInt32? ?? 0) != 0
            let isRunningIn = (readScalar(objID, selector: kAudioProcessPropertyIsRunningInput) as UInt32? ?? 0) != 0

            let resolvedBundleID: String
            let resolvedApp: NSRunningApplication?
            let resolvedPolicy: AudioMixerPolicy.AppActivationPolicyKind
            let resolvedBundlePath: String?

            if let owningApp = resolveOwningRegularApp(for: pid, responsiblePID: respPID, rawBundleID: rawBundleID) {
                let ownerBundle = owningApp.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                resolvedBundleID = ownerBundle.isEmpty
                    ? AudioMixerPolicy.canonicalAppBundleIdentifier(rawBundleID)
                    : ownerBundle
                resolvedApp = owningApp
                resolvedPolicy = .regular
                resolvedBundlePath = owningApp.bundleURL?.path
            } else {
                let runningApp = NSRunningApplication(processIdentifier: pid)
                let fallbackBundle = rawBundleID.isEmpty ? (runningApp?.bundleIdentifier ?? "") : rawBundleID
                resolvedBundleID = fallbackBundle.trimmingCharacters(in: .whitespacesAndNewlines)
                resolvedApp = runningApp
                resolvedPolicy = activationPolicyKind(for: runningApp)
                resolvedBundlePath = runningApp?.bundleURL?.path
            }

            guard AudioMixerPolicy.isEligibleMixerSource(
                bundleIdentifier: resolvedBundleID,
                activationPolicy: resolvedPolicy,
                bundlePath: resolvedBundlePath
            ),
            !AudioMixerPolicy.shouldExcludeProcess(
                bundleIdentifier: resolvedBundleID,
                isCapturingMicrophoneInput: isRunningIn
            ) else {
                continue
            }

            let name = resolvedApp?.localizedName ?? resolvedBundleID.components(separatedBy: ".").last ?? resolvedBundleID
            let icon = resolvedApp?.icon

            if var existing = grouped[resolvedBundleID] {
                if !existing.pids.contains(pid) {
                    existing.pids.append(pid)
                }
                if !existing.processObjectIDs.contains(objID) {
                    existing.processObjectIDs.append(objID)
                }
                existing.isRunningOutput = existing.isRunningOutput || isRunningOut
                grouped[resolvedBundleID] = existing
            } else {
                grouped[resolvedBundleID] = DiscoveredAudioApp(
                    bundleID: resolvedBundleID,
                    displayName: name,
                    icon: icon,
                    activationPolicy: resolvedPolicy,
                    pids: [pid],
                    processObjectIDs: [objID],
                    isRunningOutput: isRunningOut
                )
            }
        }

        let pinnedMediaBundles = [
            MediaControlPolicy.spotifyBundleID,
            MediaControlPolicy.braveBundleID,
            MediaControlPolicy.safariBundleID,
        ]
        for bundleID in pinnedMediaBundles where grouped[bundleID] == nil {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { $0.activationPolicy == .regular }) {
                grouped[bundleID] = DiscoveredAudioApp(
                    bundleID: bundleID,
                    displayName: app.localizedName ?? bundleID,
                    icon: app.icon,
                    activationPolicy: .regular,
                    pids: [app.processIdentifier],
                    processObjectIDs: [],
                    isRunningOutput: false
                )
            }
        }

        var visibleApps: [DiscoveredAudioApp] = []
        for var entry in grouped.values {
            entry.pids.sort()
            entry.processObjectIDs.sort()

            let setting = settingsByBundle[entry.bundleID]
                ?? AudioMixerPolicy.AppAudioSetting(bundleIdentifier: entry.bundleID)
            let hasActiveEngine = activeEngines[entry.bundleID]?.isRunning == true

            guard AudioMixerPolicy.shouldDisplayMixerRow(
                bundleIdentifier: entry.bundleID,
                activationPolicy: entry.activationPolicy,
                isRunningOutput: entry.isRunningOutput,
                setting: setting,
                hasActiveTapEngine: hasActiveEngine
            ) else {
                continue
            }
            visibleApps.append(entry)
        }

        return visibleApps.sorted { lhs, rhs in
            if lhs.isRunningOutput != rhs.isRunningOutput {
                return lhs.isRunningOutput && !rhs.isRunningOutput
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    private func responsiblePID(for pid: Int32) -> Int32 {
        guard pid > 0, let fn = Self.responsibilityPIDFunc else { return pid }
        let resolved = fn(pid)
        return resolved > 0 ? resolved : pid
    }

    private func resolveOwningRegularApp(
        for pid: Int32,
        responsiblePID respPID: Int32,
        rawBundleID: String
    ) -> NSRunningApplication? {
        let isRegular: (Int32) -> Bool = { candidatePID in
            NSRunningApplication(processIdentifier: candidatePID)?.activationPolicy == .regular
        }

        if let ownerPID = AudioMixerPolicy.owningRegularAppPID(
            responsiblePID: respPID,
            isRegularApp: isRegular,
            parentPID: { self.parentPID(of: $0) }
        ), let ownerApp = NSRunningApplication(processIdentifier: ownerPID) {
            return ownerApp
        }

        if respPID != pid,
           let ownerPID = AudioMixerPolicy.owningRegularAppPID(
               responsiblePID: pid,
               isRegularApp: isRegular,
               parentPID: { self.parentPID(of: $0) }
           ), let ownerApp = NSRunningApplication(processIdentifier: ownerPID) {
            return ownerApp
        }

        let canonicalFallback = AudioMixerPolicy.canonicalAppBundleIdentifier(rawBundleID)
        if !canonicalFallback.isEmpty,
           let runningRegular = NSRunningApplication.runningApplications(withBundleIdentifier: canonicalFallback)
               .first(where: { $0.activationPolicy == .regular }) {
            return runningRegular
        }

        return nil
    }

    private func activationPolicyKind(for app: NSRunningApplication?) -> AudioMixerPolicy.AppActivationPolicyKind {
        guard let app else { return .none }
        switch app.activationPolicy {
        case .regular:
            return .regular
        case .accessory:
            return .accessory
        case .prohibited:
            return .prohibited
        @unknown default:
            return .none
        }
    }

    private func parentPID(of pid: Int32) -> Int32 {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    private func readDefaultOutputDeviceID() -> AudioObjectID {
        readScalar(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        ) ?? AudioObjectID(kAudioObjectUnknown)
    }

    private func enumerateOutputDevices(defaultID: AudioObjectID) -> [OutputDeviceItem] {
        let allIDs = readAudioObjectIDArray(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDevices
        )
        var result: [OutputDeviceItem] = []

        for devID in allIDs {
            guard hasOutputChannels(devID),
                  let uid = readCFString(devID, selector: kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix("com.rymaxw.gliese.mixer.") else {
                continue
            }
            let name = readCFString(devID, selector: kAudioObjectPropertyName) ?? uid
            result.append(
                OutputDeviceItem(
                    id: uid,
                    objectID: devID,
                    name: name,
                    isSystemDefault: devID == defaultID
                )
            )
        }
        return result
    }

    private func hasOutputChannels(_ deviceID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else {
            return false
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, rawPtr) == noErr else {
            return false
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(rawPtr.assumingMemoryBound(to: AudioBufferList.self))
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private func readScalar<T>(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<T>.size)
        let ptr = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { ptr.deallocate() }
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, ptr) == noErr else {
            return nil
        }
        return ptr.pointee
    }

    private func readCFString(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var unmanaged: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &unmanaged) { ptr in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cfStr = unmanaged?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }

    private func readAudioObjectIDArray(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var values = Array(repeating: AudioObjectID(0), count: count)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &values) == noErr else {
            return []
        }
        return values
    }
}

struct GlieseMixerView: View {
    @ObservedObject var mixer = GlieseAudioMixerManager.shared
    @ObservedObject var volumeManager = VolumeManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            masterSystemRow
            Divider().overlay(Color.white.opacity(0.12))
            perAppSection
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            mixer.startMonitoring()
        }
        .onDisappear {
            mixer.stopMonitoring()
        }
    }

    private var masterSystemRow: some View {
        HStack(spacing: 10) {
            Button {
                volumeManager.toggleMuteAction()
            } label: {
                Image(systemName: volumeManager.isMuted || volumeManager.rawVolume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(volumeManager.isMuted ? Color.orange : Color.white)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(volumeManager.isMuted ? "Unmute system output" : "Mute system output")

            VStack(alignment: .leading, spacing: 1) {
                Text("System Output")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                Text(mixer.systemDefaultDeviceName)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
            }
            .frame(width: 145, alignment: .leading)

            Slider(
                value: Binding(
                    get: { Double(volumeManager.isMuted ? 0 : volumeManager.rawVolume) },
                    set: { newVal in
                        volumeManager.setAbsolute(Float32(AudioMixerPolicy.clampVolume(newVal)))
                    }
                ),
                in: 0.0...1.0
            )
            .controlSize(.small)
            .accessibilityLabel("System output volume")

            Text("\(Int(round((volumeManager.isMuted ? 0 : volumeManager.rawVolume) * 100)))%")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 38, alignment: .trailing)
        }
    }

    @ViewBuilder
    private var perAppSection: some View {
        if mixer.appItems.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text("No active audio applications")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                Text("Start playback in Spotify, Brave, Safari, or any audio app to adjust per-app volume and output routing.")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.48))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(mixer.appItems) { item in
                        appRow(item)
                    }
                }
            }
        }
    }

    private func appRow(_ item: GlieseAudioMixerManager.AppMixerItem) -> some View {
        HStack(spacing: 8) {
            Button {
                mixer.toggleMute(for: item.id)
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    if let icon = item.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 22, height: 22)
                    } else {
                        Image(systemName: "app.fill")
                            .font(.system(size: 16))
                            .frame(width: 22, height: 22)
                    }
                    if item.setting.isMuted {
                        Image(systemName: "speaker.slash.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.setting.isMuted ? "Unmute \(item.displayName)" : "Mute \(item.displayName)")

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(item.displayName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if item.isRunningOutput {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 5, height: 5)
                    }
                }
                if item.routeResolution.didFallbackToSystemDefault {
                    Text("Device disconnected — using System Default")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
            }
            .frame(width: 130, alignment: .leading)

            Slider(
                value: Binding(
                    get: { item.setting.isMuted ? 0.0 : item.setting.volume },
                    set: { newVal in
                        mixer.setVolume(for: item.id, volume: newVal)
                    }
                ),
                in: 0.0...1.0
            )
            .controlSize(.small)
            .accessibilityLabel("\(item.displayName) volume")

            Text("\(Int(round((item.setting.isMuted ? 0.0 : item.setting.volume) * 100)))%")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 36, alignment: .trailing)

            Menu {
                Button {
                    mixer.setOutputDevice(for: item.id, deviceUID: nil)
                } label: {
                    HStack {
                        Text("System Default (\(mixer.systemDefaultDeviceName))")
                        if item.setting.selectedDeviceUID == nil {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                Divider()
                ForEach(mixer.outputDevices) { dev in
                    Button {
                        mixer.setOutputDevice(for: item.id, deviceUID: dev.id)
                    } label: {
                        HStack {
                            Text(dev.name)
                            if item.setting.selectedDeviceUID == dev.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(shortRouteLabel(for: item))
                    .font(.system(size: 9.5, weight: .medium))
                    .lineLimit(1)
                    .frame(width: 105, alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .controlSize(.small)
            .accessibilityLabel("\(item.displayName) output device")
        }
        .padding(.vertical, 2)
    }

    private func shortRouteLabel(for item: GlieseAudioMixerManager.AppMixerItem) -> String {
        guard let selectedUID = item.setting.selectedDeviceUID else {
            return "Default Output"
        }
        if let dev = mixer.outputDevices.first(where: { $0.id == selectedUID }) {
            return dev.name
        }
        return "Default (Fallback)"
    }
}
