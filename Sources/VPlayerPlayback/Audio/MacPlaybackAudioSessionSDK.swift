// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.
#if os(macOS)
import CoreAudio
import Dispatch
import Foundation
import ObjectiveC
import Security

/// Mac 没有需要激活的全局 AVAudioSession，输出租约仍由现有 Registry 管理。
final class MacPlaybackAudioSessionSDK: PlaybackAudioSessionSDK, @unchecked Sendable {
    func setPlaybackCategory(policy: AudioSessionActualPolicy) throws {}
    func setSupportsMultichannelContent() throws {}
    func activate() async throws -> Bool {
        // 将冷启动 CoreAudio HAL 查询前移到 5s 获取窗口的非协作线程，
        // 避免延后到 3s 路由观察窗口并在控制执行器内同步阻塞。
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                _ = MacAudioDeviceProperties.defaultOutput
                continuation.resume(returning: true)
            }
        }
    }
    func deactivate() async throws -> Bool { true }
    func currentRoute() -> any AudioSessionRouteSnapshot { MacAudioRouteSnapshot() }
    func fillRandomBytes(_ bytes: UnsafeMutableRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress else { return false }
        return SecRandomCopyBytes(kSecRandomDefault, bytes.count, base) == errSecSuccess
    }
}

typealias SystemPlaybackAudioSessionSDK = MacPlaybackAudioSessionSDK
typealias SystemAudioSessionRouteSnapshot = MacAudioRouteSnapshot

enum MacAudioDeviceProperties {
    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func integer(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var property = address(selector, scope: scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = withUnsafeMutableBytes(of: &value) {
            AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0.baseAddress!)
        }
        return status == noErr ? value : nil
    }
    static func rate(_ object: AudioObjectID) -> Double {
        var property = address(kAudioDevicePropertyNominalSampleRate)
        var value: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        let status = withUnsafeMutableBytes(of: &value) {
            AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0.baseAddress!)
        }
        return status == noErr && value.isFinite && value > 0 ? value : 0
    }
    static var defaultOutput: AudioObjectID {
        integer(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice) ?? kAudioObjectUnknown
    }
    static func uid(_ object: AudioObjectID) -> String? {
        var property = address(kAudioDevicePropertyDeviceUID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutableBytes(of: &value) {
            AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
    static func portName(transport: UInt32) -> String {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: PlaybackAudioPortNames.builtInSpeaker
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: PlaybackAudioPortNames.HDMI
        case kAudioDeviceTransportTypeBluetooth: PlaybackAudioPortNames.bluetoothA2DP
        case kAudioDeviceTransportTypeBluetoothLE: PlaybackAudioPortNames.bluetoothLE
        case kAudioDeviceTransportTypeAirPlay: PlaybackAudioPortNames.airPlay
        default: "MacAudioOutput"
        }
    }
}

final class MacAudioRouteSnapshot: AudioSessionRouteSnapshot, @unchecked Sendable {
    private let endpoint: AudioSessionRouteEndpoint?
    let outputLatency: TimeInterval
    let ioBufferDuration: TimeInterval
    var endpointCount: Int { endpoint == nil ? 0 : 1 }
    init() {
        let device = MacAudioDeviceProperties.defaultOutput
        let rate = MacAudioDeviceProperties.rate(device)
        let latency = MacAudioDeviceProperties.integer(device, kAudioDevicePropertyLatency,
            scope: kAudioObjectPropertyScopeOutput) ?? 0
        let safety = MacAudioDeviceProperties.integer(device, kAudioDevicePropertySafetyOffset,
            scope: kAudioObjectPropertyScopeOutput) ?? 0
        let buffer = MacAudioDeviceProperties.integer(device, kAudioDevicePropertyBufferFrameSize) ?? 0
        outputLatency = rate > 0 ? (Double(latency) + Double(safety)) / rate : 0
        ioBufferDuration = rate > 0 ? Double(buffer) / rate : 0
        if device != kAudioObjectUnknown, let uid = MacAudioDeviceProperties.uid(device), !uid.isEmpty {
            let transport = MacAudioDeviceProperties.integer(device, kAudioDevicePropertyTransportType) ?? 0
            endpoint = .init(uid: uid as NSString,
                portType: MacAudioDeviceProperties.portName(transport: transport) as NSString, dataSource: .missing)
        } else { endpoint = nil }
    }
    func endpoint(at index: Int) -> AudioSessionRouteEndpoint {
        guard index == 0, let endpoint else { return .init(uid: "", portType: "", dataSource: .invalid) }
        return endpoint
    }
}

/// 使用固定监听集合，设备切换时重绑设备属性；突发回调由现有安全入口合并。
final class MacAudioDeviceObserver: @unchecked Sendable {
    enum ChangeDecision: Equatable {
        case ignore
        case notify(rebind: Bool, topologyChangeHint: Bool)
    }

    private struct Listener {
        let object: AudioObjectID
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    #if DEBUG
    final class DebugHooks: @unchecked Sendable {
        let onBind: @Sendable () -> Void
        let onRemove: @Sendable () -> Void
        init(onBind: @escaping @Sendable () -> Void = {},
             onRemove: @escaping @Sendable () -> Void = {}) {
            self.onBind = onBind
            self.onRemove = onRemove
        }
    }
    #endif

    private final class ListenerState: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.vplayer.macos.audio-device")
        private let lock = NSLock()
        private var changed: (@Sendable (Bool) -> Void)?
        private var stopped = false
        private var listeners: [Listener] = []
        private var device: AudioObjectID = kAudioObjectUnknown
        #if DEBUG
        private let debugHooks: DebugHooks?
        private var debugBound = false
        #endif

        #if DEBUG
        init(changed: @escaping @Sendable (Bool) -> Void, debugHooks: DebugHooks? = nil) {
            self.changed = changed
            self.debugHooks = debugHooks
            listeners.reserveCapacity(8)
        }
        #else
        init(changed: @escaping @Sendable (Bool) -> Void) {
            self.changed = changed
            listeners.reserveCapacity(8)
        }
        #endif

        private var isStopped: Bool { lock.withLock { stopped } }

        private func activeChangedHandler() -> (@Sendable (Bool) -> Void)? {
            lock.withLock { stopped ? nil : changed }
        }

        func stop() {
            let (shouldEnqueueRemove, previousHandler) = lock.withLock {
                () -> (Bool, (@Sendable (Bool) -> Void)?) in
                let handler = changed
                changed = nil
                if stopped { return (false, handler) }
                stopped = true
                return (true, handler)
            }
            withExtendedLifetime(previousHandler) {}
            if shouldEnqueueRemove {
                queue.async { [self] in
                    self.removeOnQueue()
                }
            }
        }

        func bindOnQueue() {
            guard !isStopped else {
                removeOnQueue()
                return
            }
            removeOnQueue()
            #if DEBUG
            if let debugHooks {
                debugBound = true
                debugHooks.onBind()
                if isStopped {
                    removeOnQueue()
                }
                return
            }
            #endif
            device = MacAudioDeviceProperties.defaultOutput
            guard !isStopped else {
                removeOnQueue()
                return
            }
            addOnQueue(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
            addOnQueue(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
            if device != kAudioObjectUnknown {
                addOnQueue(device, kAudioDevicePropertyNominalSampleRate)
                addOnQueue(device, kAudioDevicePropertyBufferFrameSize)
                addOnQueue(device, kAudioDevicePropertyDeviceIsAlive)
                addOnQueue(device, kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput)
                addOnQueue(device, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
            }
            if isStopped {
                removeOnQueue()
            }
        }

        func removeOnQueue() {
            #if DEBUG
            if let debugHooks {
                if debugBound {
                    debugBound = false
                    debugHooks.onRemove()
                }
                return
            }
            #endif
            for var listener in listeners {
                AudioObjectRemovePropertyListenerBlock(listener.object, &listener.address, queue, listener.block)
            }
            listeners.removeAll(keepingCapacity: true)
        }

        private func addOnQueue(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
            guard !isStopped else { return }
            var address = MacAudioDeviceProperties.address(selector, scope: scope)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handlePropertyChangeOnQueue(
                    selector: selector,
                    currentDefaultOutput: MacAudioDeviceProperties.defaultOutput
                )
            }
            if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr {
                listeners.append(.init(object: object, address: address, block: block))
            }
        }

        func handlePropertyChangeOnQueue(
            selector: AudioObjectPropertySelector,
            currentDefaultOutput: AudioObjectID
        ) {
            guard activeChangedHandler() != nil else { return }
            let decision = MacAudioDeviceObserver.changeDecision(
                for: selector,
                observedDevice: device,
                currentDefaultOutput: currentDefaultOutput
            )
            switch decision {
            case .ignore:
                return
            case let .notify(rebind, topologyChangeHint):
                if rebind { bindOnQueue() }
                guard let handler = activeChangedHandler() else { return }
                handler(topologyChangeHint)
            }
        }
    }

    static var allocationReservationBytes: Int {
        // 固定的两个系统监听与五个设备监听；含内部状态对象、锁、队列、原生 block、异步闭包及数组峰值容量。
        malloc_good_size(class_getInstanceSize(MacAudioDeviceObserver.self)) +
            malloc_good_size(class_getInstanceSize(ListenerState.self)) +
            malloc_good_size(class_getInstanceSize(NSLock.self)) + 128 +
            malloc_good_size(32 + 8 * MemoryLayout<Listener>.stride) + 7 * (64 + 48 + 32) + 80 + 32
    }

    private let state: ListenerState

    init(changed: @escaping @Sendable (Bool) -> Void) {
        let state = ListenerState(changed: changed)
        self.state = state
        state.queue.async {
            state.bindOnQueue()
        }
    }

    #if DEBUG
    init(changed: @escaping @Sendable (Bool) -> Void, debugHooks: DebugHooks) {
        let state = ListenerState(changed: changed, debugHooks: debugHooks)
        self.state = state
        state.queue.async {
            state.bindOnQueue()
        }
    }

    func debugDrainQueue() {
        state.queue.sync {}
    }

    func debugDeliverPropertyChange(
        selector: AudioObjectPropertySelector,
        currentDefaultOutput: AudioObjectID
    ) {
        state.queue.sync {
            state.handlePropertyChangeOnQueue(
                selector: selector,
                currentDefaultOutput: currentDefaultOutput
            )
        }
    }
    #endif

    deinit { state.stop() }
    func stop() { state.stop() }

    static func changeDecision(
        for selector: AudioObjectPropertySelector,
        observedDevice: AudioObjectID,
        currentDefaultOutput: AudioObjectID
    ) -> ChangeDecision {
        let defaultChanged = currentDefaultOutput != observedDevice
        switch selector {
        case kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice:
            // 插入/移除无关音频设备（麦克风、摄像头、Continuity Camera 等）时
            // 默认输出设备并未变化，忽略以避免无意义的重采与短暂断音。
            guard defaultChanged else { return .ignore }
            return .notify(rebind: true, topologyChangeHint: true)
        case kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyStreamConfiguration:
            return .notify(rebind: defaultChanged, topologyChangeHint: true)
        default:
            return .notify(rebind: defaultChanged, topologyChangeHint: defaultChanged)
        }
    }
}
#endif
