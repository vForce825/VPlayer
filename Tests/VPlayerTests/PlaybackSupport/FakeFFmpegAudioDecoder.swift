// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
@testable import VPlayerPlayback

final class FakePCMAudioDecoder: PCMAudioDecoding, @unchecked Sendable {
    typealias PushBody = @Sendable (CompressedAudioSample) throws -> [CMSampleBuffer]

    private let lock = NSLock()
    private let pushBody: PushBody
    private var pushError: PlaybackCoreError?
    private var pushedIDs: [UInt64] = []
    private var flushCount = 0
    private var destroyCount = 0
    private var drainCount = 0
    private var drainOutputs: [CMSampleBuffer] = []

    init(pushBody: @escaping PushBody) {
        self.pushBody = pushBody
    }

    func push(_ sample: CompressedAudioSample) throws -> [CMSampleBuffer] {
        let error = withLock { () -> PlaybackCoreError? in
            pushedIDs.append(sample.id)
            return pushError
        }
        if let error { throw error }
        return try pushBody(sample)
    }

    func configureDrainOutputs(_ outputs: [CMSampleBuffer]) { withLock { drainOutputs = outputs } }

    func drainForNaturalEOF() throws -> [CMSampleBuffer] {
        withLock {
            drainCount += 1
            defer { drainOutputs.removeAll() }
            return drainOutputs
        }
    }

    var drainCountSnapshot: Int { withLock { drainCount } }

    func configurePushError(_ error: PlaybackCoreError?) {
        withLock { pushError = error }
    }

    func flush() { withLock { flushCount += 1 } }
    func destroy() { withLock { destroyCount += 1 } }

    var pushedIDSnapshot: [UInt64] { withLock { pushedIDs } }
    var flushCountSnapshot: Int { withLock { flushCount } }
    var destroyCountSnapshot: Int { withLock { destroyCount } }

    @discardableResult
    private func withLock<Result>(_ body: () -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

final class FakePCMAudioDecoderFactory: PCMAudioDecoderFactory, @unchecked Sendable {
    struct Creation: Sendable, Equatable {
        let codec: VPlayerPlayback.AudioCodec
        let extradata: Data
    }

    private let lock = NSLock()
    var createError: PlaybackCoreError?
    var pushBody: FakePCMAudioDecoder.PushBody
    private var decoders: [FakePCMAudioDecoder] = []
    private var creations: [Creation] = []

    init(pushBody: @escaping FakePCMAudioDecoder.PushBody) {
        self.pushBody = pushBody
    }

    func makeDecoder(
        codec: VPlayerPlayback.AudioCodec,
        extradata: Data
    ) throws -> any PCMAudioDecoding {
        if let createError { throw createError }
        let decoder = FakePCMAudioDecoder(pushBody: pushBody)
        lock.withLock {
            creations.append(Creation(codec: codec, extradata: extradata))
            decoders.append(decoder)
        }
        return decoder
    }

    var snapshot: [FakePCMAudioDecoder] {
        lock.lock()
        defer { lock.unlock() }
        return decoders
    }

    var creationSnapshot: [Creation] {
        lock.withLock { creations }
    }
}

final class FakeFFmpegAudioDecoderAPI: FFmpegAudioDecoderAPI, @unchecked Sendable {
    struct OutputScript: Sendable {
        let samples: [Float]
        let frames: Int
        let rate: Int32
        let channels: Int32
        let channelOrder: VPFFChannelOrder
        let mask: UInt64?

        init(
            samples: [Float],
            frames: Int,
            rate: Int32,
            channels: Int32,
            channelOrder: VPFFChannelOrder,
            mask: UInt64?
        ) {
            self.samples = samples
            self.frames = frames
            self.rate = rate
            self.channels = channels
            self.channelOrder = channelOrder
            self.mask = mask
        }

        static func stereo(frames: Int) -> OutputScript {
            OutputScript(
                samples: [Float](repeating: 0, count: frames * 2),
                frames: frames,
                rate: 48_000,
                channels: 2,
                channelOrder: VPFF_CHANNEL_ORDER_NATIVE,
                mask: 3
            )
        }
    }

    private final class Handle: FFmpegAudioDecoderHandle, @unchecked Sendable {
        private weak var owner: FakeFFmpegAudioDecoderAPI?
        private let receiver: @Sendable (BorrowedFFmpegPCMFrame) -> Void
        private var destroyed = false

        init(
            owner: FakeFFmpegAudioDecoderAPI,
            receiver: @escaping @Sendable (BorrowedFFmpegPCMFrame) -> Void
        ) {
            self.owner = owner
            self.receiver = receiver
        }

        func push(_ bytes: Data, token: Int64) -> Int32 {
            guard !destroyed, let owner else { return FFmpegPCMAudioDecoder.destroyedErrorCode }
            owner.beginNativeCall(blockNextPush: true)
            defer { owner.endNativeCall() }
            return owner.push(bytes: bytes, token: token, receiver: receiver)
        }

        func drain() -> Int32 {
            guard !destroyed, let owner else { return FFmpegPCMAudioDecoder.destroyedErrorCode }
            owner.beginNativeCall(blockNextPush: false)
            defer { owner.endNativeCall() }
            return owner.drain(receiver: receiver)
        }

        func flush() {
            guard let owner else { return }
            owner.beginNativeCall(blockNextPush: false)
            defer { owner.endNativeCall() }
            owner.recordFlush()
        }

        func destroy() {
            guard !destroyed else { return }
            destroyed = true
            owner?.recordDestroy()
        }
    }

    var outputScripts: [[OutputScript]] = []
    var drainOutputScripts: [[OutputScript]] = []
    var onBeforeSynchronousCallback: (@Sendable () -> Void)?
    var overrideToken: Int64?
    var overrideABIVersion: UInt32?
    var overrideStructSize: UInt32?
    var pushResult: Int32 = 0
    /// 仅用于并发验证：阻塞下一次 native push，使第二个调用是否进入 handle 可观测。
    var nextPushNativeBlocker: DispatchSemaphore?
    var nativeEntrySignal: DispatchSemaphore?
    /// 令 native destroy 在实际进入后停住，验证所有 close 调用都等待 teardown 完成。
    var destroyEntrySignal: DispatchSemaphore?
    var nextDestroyNativeBlocker: DispatchSemaphore?
    private let lock = NSLock()
    private var tokens: [Int64] = []
    private var allocated: [(UnsafeMutablePointer<Float>, Int)] = []
    private var flushes = 0
    private var destroys = 0
    private var drains = 0
    private var reachedEOF = false
    private var callbacksInFlight = 0
    private var destroyedDuringCallback = false
    private var activeNativeCalls = 0
    private var maximumConcurrentNativeCalls = 0

    deinit {
        for (pointer, _) in allocated { pointer.deallocate() }
    }

    func create(
        codec: VPlayerPlayback.AudioCodec,
        extradata: Data,
        hlsCopyOwnership: HLSAudioCopyOwnership?,
        receiver: @escaping @Sendable (BorrowedFFmpegPCMFrame) -> Void
    ) throws -> any FFmpegAudioDecoderHandle {
        _ = codec
        _ = extradata
        _ = hlsCopyOwnership
        return Handle(owner: self, receiver: receiver)
    }

    private func push(
        bytes: Data,
        token: Int64,
        receiver: @Sendable (BorrowedFFmpegPCMFrame) -> Void
    ) -> Int32 {
        _ = bytes
        lock.lock()
        tokens.append(token)
        let scripts = outputScripts.isEmpty ? [] : outputScripts.removeFirst()
        let callbackToken = overrideToken ?? token
        let result = pushResult
        lock.unlock()

        for script in scripts {
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: script.samples.count)
            pointer.initialize(from: script.samples, count: script.samples.count)
            lock.lock()
            allocated.append((pointer, script.samples.count))
            lock.unlock()
            beginCallback()
            receiver(BorrowedFFmpegPCMFrame(
                interleaved: UnsafePointer(pointer),
                frameCount: script.frames,
                sampleRate: script.rate,
                channels: script.channels,
                token: callbackToken,
                abiVersion: overrideABIVersion ?? VPFF_AUDIO_DECODER_ABI_VERSION,
                structSize: overrideStructSize ?? UInt32(MemoryLayout<VPFFPCMFrame>.stride),
                channelOrder: script.channelOrder,
                hasChannelLayoutMask: script.mask == nil ? 0 : 1,
                reserved: (0, 0, 0),
                channelLayoutMask: script.mask ?? 0
            ))
            endCallback()
        }
        return result
    }

    private func drain(receiver: @Sendable (BorrowedFFmpegPCMFrame) -> Void) -> Int32 {
        lock.lock()
        if reachedEOF { lock.unlock(); return -541_478_725 }
        reachedEOF = true
        drains += 1
        let scripts = drainOutputScripts.isEmpty ? [] : drainOutputScripts.removeFirst()
        let token = tokens.last ?? 0
        lock.unlock()

        for script in scripts {
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: script.samples.count)
            pointer.initialize(from: script.samples, count: script.samples.count)
            lock.lock()
            allocated.append((pointer, script.samples.count))
            lock.unlock()
            beginCallback()
            receiver(BorrowedFFmpegPCMFrame(
                interleaved: UnsafePointer(pointer),
                frameCount: script.frames,
                sampleRate: script.rate,
                channels: script.channels,
                token: token,
                abiVersion: overrideABIVersion ?? VPFF_AUDIO_DECODER_ABI_VERSION,
                structSize: overrideStructSize ?? UInt32(MemoryLayout<VPFFPCMFrame>.stride),
                channelOrder: script.channelOrder,
                hasChannelLayoutMask: script.mask == nil ? 0 : 1,
                reserved: (0, 0, 0),
                channelLayoutMask: script.mask ?? 0
            ))
            endCallback()
        }
        return -541_478_725
    }

    func mutateLastBorrowedMemory() {
        lock.lock()
        let copied = allocated
        lock.unlock()
        for (pointer, count) in copied {
            pointer.update(repeating: 99, count: count)
        }
    }

    fileprivate func recordFlush() { lock.lock(); flushes += 1; lock.unlock() }

    fileprivate func beginNativeCall(blockNextPush: Bool) {
        let blocker: DispatchSemaphore?
        let signal: DispatchSemaphore?
        lock.lock()
        activeNativeCalls += 1
        maximumConcurrentNativeCalls = max(maximumConcurrentNativeCalls, activeNativeCalls)
        blocker = blockNextPush ? nextPushNativeBlocker : nil
        if blockNextPush { nextPushNativeBlocker = nil }
        signal = nativeEntrySignal
        lock.unlock()
        signal?.signal()
        blocker?.wait()
    }

    fileprivate func endNativeCall() { lock.withLock { activeNativeCalls -= 1 } }

    fileprivate func recordDestroy() {
        let signal: DispatchSemaphore?
        let blocker: DispatchSemaphore?
        lock.lock()
        destroys += 1
        signal = destroyEntrySignal
        blocker = nextDestroyNativeBlocker
        nextDestroyNativeBlocker = nil
        destroyedDuringCallback = destroyedDuringCallback || callbacksInFlight > 0
        lock.unlock()
        signal?.signal()
        blocker?.wait()
    }

    private func beginCallback() {
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            callbacksInFlight += 1
            return onBeforeSynchronousCallback
        }
        hook?()
    }

    private func endCallback() { lock.withLock { callbacksInFlight -= 1 } }
    var pushedTokens: [Int64] { lock.lock(); defer { lock.unlock() }; return tokens }
    var flushCount: Int { lock.lock(); defer { lock.unlock() }; return flushes }
    var destroyCount: Int { lock.lock(); defer { lock.unlock() }; return destroys }
    var drainCount: Int { lock.lock(); defer { lock.unlock() }; return drains }
    var destroyOccurredAfterCallbackReturned: Bool { lock.withLock { !destroyedDuringCallback } }
    var maxConcurrentNativeCalls: Int { lock.withLock { maximumConcurrentNativeCalls } }
}
