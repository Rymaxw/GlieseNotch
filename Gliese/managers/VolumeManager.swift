import AppKit
import Combine
import CoreAudio
import Foundation

final class VolumeManager: NSObject, ObservableObject {
    static let shared = VolumeManager()

    @Published private(set) var rawVolume: Float = 0
    @Published private(set) var isMuted: Bool = false
    @Published private(set) var lastChangeAt: Date = .distantPast

    let visibleDuration: TimeInterval = 1.2

    private var didInitialFetch = false
    private let step: Float32 = 1.0 / 16.0
    private let stateLock = NSLock()
    private var previousVolumeBeforeMute: Float32 = 0.2
    private var softwareMuted: Bool = false
    private var observedDeviceID: AudioObjectID = kAudioObjectUnknown
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceListenerBlocks: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    private override init() {
        super.init()
        setupAudioListener()
        fetchCurrentVolume()
    }

    deinit {
        removeDeviceListeners()
        if let defaultDeviceListenerBlock {
            var defaultDevAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &defaultDevAddr,
                nil,
                defaultDeviceListenerBlock
            )
        }
    }

    @MainActor func increase(stepDivisor: Float = 1.0) {
        let divisor = max(stepDivisor, 0.25)
        let delta = step / Float32(divisor)
        let current = readVolumeInternal() ?? rawVolume
        let target = max(0, min(1, current + delta))
        setAbsolute(target)
        BoringViewCoordinator.shared.toggleSneakPeek(status: true, type: .volume, value: CGFloat(target))
    }

    @MainActor func decrease(stepDivisor: Float = 1.0) {
        let divisor = max(stepDivisor, 0.25)
        let delta = step / Float32(divisor)
        let current = readVolumeInternal() ?? rawVolume
        let target = max(0, min(1, current - delta))
        setAbsolute(target)
        BoringViewCoordinator.shared.toggleSneakPeek(status: true, type: .volume, value: CGFloat(target))
    }

    @MainActor func toggleMuteAction() {
        let result = toggleMuteInternal()
        BoringViewCoordinator.shared.toggleSneakPeek(status: true, type: .volume, value: CGFloat(result.muted ? 0 : result.volume))
    }

    @MainActor func setAbsolute(_ value: Float32) {
        let clamped = max(0, min(1, value))
        let currentlyMuted = isMutedInternal()

        if clamped == 0 {
            if !currentlyMuted {
                let currentVol = readVolumeInternal() ?? rawVolume
                stateLock.lock()
                if currentVol > 0.001 {
                    previousVolumeBeforeMute = currentVol
                }
                stateLock.unlock()
                writeVolumeInternal(0)
                _ = setMuteInternal(true, currentVolumeBeforeMute: currentVol)
            } else {
                writeVolumeInternal(0)
            }
            publish(volume: 0, muted: true, touchDate: true)
            return
        }

        if currentlyMuted {
            stateLock.lock()
            softwareMuted = false
            stateLock.unlock()
            _ = setMuteInternal(false, currentVolumeBeforeMute: clamped)
        }

        writeVolumeInternal(clamped)
        publish(volume: clamped, muted: isMutedInternal(), touchDate: true)
    }

    private func systemOutputDeviceID() -> AudioObjectID {
        var defaultDeviceID = kAudioObjectUnknown
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &defaultDeviceID
        )
        if status != noErr { return kAudioObjectUnknown }
        return defaultDeviceID
    }

    private func fetchCurrentVolume() {
        let deviceID = systemOutputDeviceID()
        guard deviceID != kAudioObjectUnknown else { return }
        var volumes: [Float32] = []
        let candidateElements: [UInt32] = [kAudioObjectPropertyElementMain, 1, 2, 3, 4]
        for element in candidateElements {
            if let v = readValidatedScalar(deviceID: deviceID, element: element) {
                volumes.append(v)
            }
        }
        if !volumes.isEmpty {
            let avg = max(0, min(1, volumes.reduce(0, +) / Float32(volumes.count)))
            DispatchQueue.main.async {
                if self.rawVolume != avg && self.didInitialFetch {
                    self.lastChangeAt = Date()
                }
                self.rawVolume = avg
                self.didInitialFetch = true
            }
        }

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &muteAddr) {
            var sizeNeeded: UInt32 = 0
            if AudioObjectGetPropertyDataSize(deviceID, &muteAddr, 0, nil, &sizeNeeded) == noErr,
                sizeNeeded == UInt32(MemoryLayout<UInt32>.size)
            {
                var muted: UInt32 = 0
                var mSize = sizeNeeded
                if AudioObjectGetPropertyData(deviceID, &muteAddr, 0, nil, &mSize, &muted) == noErr
                {
                    let newMuted = muted != 0
                    DispatchQueue.main.async {
                        if self.isMuted != newMuted { self.lastChangeAt = Date() }
                        self.isMuted = newMuted
                    }
                }
            }
        }
    }

    private func setupAudioListener() {
        var defaultDevAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.reattachDeviceListeners()
            self.fetchCurrentVolume()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &defaultDevAddr, nil, block
        ) == noErr {
            defaultDeviceListenerBlock = block
        }

        reattachDeviceListeners()
    }

    private func removeDeviceListeners() {
        stateLock.lock()
        let prevDevice = observedDeviceID
        let blocks = deviceListenerBlocks
        observedDeviceID = kAudioObjectUnknown
        deviceListenerBlocks.removeAll()
        stateLock.unlock()

        guard prevDevice != kAudioObjectUnknown else { return }
        for (var addr, block) in blocks {
            AudioObjectRemovePropertyListenerBlock(prevDevice, &addr, nil, block)
        }
    }

    private func reattachDeviceListeners() {
        let deviceID = systemOutputDeviceID()
        stateLock.lock()
        let alreadyObserved = observedDeviceID
        stateLock.unlock()
        if deviceID == alreadyObserved { return }

        removeDeviceListeners()
        guard deviceID != kAudioObjectUnknown else { return }

        var newBlocks: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

        func attach(_ addr: AudioObjectPropertyAddress) {
            var mutableAddr = addr
            guard AudioObjectHasProperty(deviceID, &mutableAddr) else { return }
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.fetchCurrentVolume()
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &mutableAddr, nil, block) == noErr {
                newBlocks.append((addr, block))
            }
        }

        let masterAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var probeMaster = masterAddr
        if AudioObjectHasProperty(deviceID, &probeMaster) {
            attach(masterAddr)
        } else {
            for ch in [UInt32(1), UInt32(2)] {
                attach(AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyVolumeScalar,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: ch
                ))
            }
        }

        attach(AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        ))

        stateLock.lock()
        observedDeviceID = deviceID
        deviceListenerBlocks = newBlocks
        stateLock.unlock()
    }

    private func readVolumeInternal() -> Float32? {
        let deviceID = systemOutputDeviceID()
        if deviceID == kAudioObjectUnknown { return nil }
        var collected: [Float32] = []
        for el in [kAudioObjectPropertyElementMain, 1, 2, 3, 4] {
            if let v = readValidatedScalar(deviceID: deviceID, element: el) { collected.append(v) }
        }
        guard !collected.isEmpty else { return nil }
        return collected.reduce(0, +) / Float32(collected.count)
    }

    private func writeVolumeInternal(_ value: Float32) {
        let deviceID = systemOutputDeviceID()
        if deviceID == kAudioObjectUnknown { return }
        let newVal = max(0, min(1, value))

        if !writeValidatedScalar(
            deviceID: deviceID, element: kAudioObjectPropertyElementMain, value: newVal)
        {
            for el in [UInt32](1...4) {
                _ = writeValidatedScalar(deviceID: deviceID, element: el, value: newVal)
            }
        }
    }

    private func isMutedInternal() -> Bool {
        let deviceID = systemOutputDeviceID()
        if deviceID == kAudioObjectUnknown {
            stateLock.lock()
            let muted = softwareMuted
            stateLock.unlock()
            return muted
        }
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &muteAddr) else {
            stateLock.lock()
            let muted = softwareMuted
            stateLock.unlock()
            return muted
        }
        var sizeNeeded: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &muteAddr, 0, nil, &sizeNeeded) == noErr,
            sizeNeeded == UInt32(MemoryLayout<UInt32>.size)
        else {
            stateLock.lock()
            let muted = softwareMuted
            stateLock.unlock()
            return muted
        }
        var muted: UInt32 = 0
        var size = sizeNeeded
        if AudioObjectGetPropertyData(deviceID, &muteAddr, 0, nil, &size, &muted) == noErr {
            return muted != 0
        }
        stateLock.lock()
        let swMuted = softwareMuted
        stateLock.unlock()
        return swMuted
    }

    private func setMuteInternal(_ mute: Bool, currentVolumeBeforeMute: Float32) -> Bool {
        let deviceID = systemOutputDeviceID()
        guard deviceID != kAudioObjectUnknown else {
            stateLock.lock()
            softwareMuted = mute
            stateLock.unlock()
            return true
        }
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var isSettable: DarwinBoolean = false
        guard AudioObjectHasProperty(deviceID, &muteAddr),
              AudioObjectIsPropertySettable(deviceID, &muteAddr, &isSettable) == noErr,
              isSettable.boolValue else {
            stateLock.lock()
            if mute && currentVolumeBeforeMute > 0.001 {
                previousVolumeBeforeMute = currentVolumeBeforeMute
            }
            softwareMuted = mute
            stateLock.unlock()
            return false
        }
        var newVal: UInt32 = mute ? 1 : 0
        let status = AudioObjectSetPropertyData(
            deviceID,
            &muteAddr,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &newVal
        )
        if status == noErr {
            stateLock.lock()
            softwareMuted = false
            stateLock.unlock()
            return true
        }
        return false
    }

    @discardableResult
    private func toggleMuteInternal() -> (muted: Bool, volume: Float32) {
        let deviceID = systemOutputDeviceID()
        let currentVol = readVolumeInternal() ?? rawVolume
        if deviceID == kAudioObjectUnknown {
            return performSoftwareMuteToggle(currentVolume: currentVol)
        }
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var isSettable: DarwinBoolean = false
        guard AudioObjectHasProperty(deviceID, &muteAddr),
              AudioObjectIsPropertySettable(deviceID, &muteAddr, &isSettable) == noErr,
              isSettable.boolValue else {
            return performSoftwareMuteToggle(currentVolume: currentVol)
        }
        var sizeNeeded: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &muteAddr, 0, nil, &sizeNeeded) == noErr,
            sizeNeeded == UInt32(MemoryLayout<UInt32>.size)
        else {
            return performSoftwareMuteToggle(currentVolume: currentVol)
        }
        var muted: UInt32 = 0
        var size = sizeNeeded
        if AudioObjectGetPropertyData(deviceID, &muteAddr, 0, nil, &size, &muted) == noErr {
            var newVal: UInt32 = muted == 0 ? 1 : 0
            if AudioObjectSetPropertyData(deviceID, &muteAddr, 0, nil, size, &newVal) == noErr {
                let vol = readVolumeInternal() ?? currentVol
                publish(volume: vol, muted: newVal != 0, touchDate: true)
                return (newVal != 0, vol)
            }
        }
        return performSoftwareMuteToggle(currentVolume: currentVol)
    }

    @discardableResult
    private func performSoftwareMuteToggle(currentVolume: Float32) -> (muted: Bool, volume: Float32) {
        stateLock.lock()
        let currentlyMuted = softwareMuted
        let savedRestore = previousVolumeBeforeMute
        if !currentlyMuted && currentVolume > 0.001 {
            previousVolumeBeforeMute = currentVolume
        }
        softwareMuted = !currentlyMuted
        stateLock.unlock()

        if currentlyMuted {
            let restore = max(0, min(1, savedRestore))
            writeVolumeInternal(restore)
            publish(volume: restore, muted: false, touchDate: true)
            return (false, restore)
        } else {
            writeVolumeInternal(0)
            publish(volume: 0, muted: true, touchDate: true)
            return (true, 0)
        }
    }

    private func readValidatedScalar(deviceID: AudioObjectID, element: UInt32) -> Float32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var sizeNeeded: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &sizeNeeded) == noErr,
            sizeNeeded == UInt32(MemoryLayout<Float32>.size)
        else { return nil }
        var vol = Float32(0)
        var size = sizeNeeded
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol)
        return status == noErr ? vol : nil
    }

    private func writeValidatedScalar(deviceID: AudioObjectID, element: UInt32, value: Float32)
        -> Bool
    {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return false }
        var sizeNeeded: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &sizeNeeded) == noErr,
            sizeNeeded == UInt32(MemoryLayout<Float32>.size)
        else { return false }
        var val = value
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, sizeNeeded, &val) == noErr
    }

    private func publish(volume: Float32, muted: Bool, touchDate: Bool) {
        DispatchQueue.main.async {
            if touchDate { self.lastChangeAt = Date() }
            self.rawVolume = volume
            self.isMuted = muted
        }
    }
}


