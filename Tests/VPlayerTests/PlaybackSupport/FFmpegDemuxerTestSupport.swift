// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Dispatch
import Foundation
import XCTest
@testable import VPlayerPlayback

protocol FFmpegDemuxerTestSupport {}

extension FFmpegDemuxerTestSupport where Self: XCTestCase {
    func run(bridge: FakeFFmpegDemuxBridge) throws -> [DemuxEvent] {
        let recorder = DemuxEventRecorder()
        let subject = FFmpegDemuxer(bridge: bridge)
        try subject.start(url: try httpURL(), sink: recorder.record)
        return recorder.waitForTerminal()
    }

    func run(extrasBridge: ExtrasDemuxBridge) throws -> [DemuxEvent] {
        let recorder = DemuxEventRecorder()
        let subject = FFmpegDemuxer(bridge: extrasBridge)
        try subject.start(url: try httpURL(), sink: recorder.record)
        return recorder.waitForTerminal()
    }

#if DEBUG
    func run(
        productionExtrasBridge: ProductionExtrasDemuxBridge
    ) throws -> [DemuxEvent] {
        let recorder = DemuxEventRecorder()
        let subject = FFmpegDemuxer(bridge: productionExtrasBridge)
        try subject.start(url: try httpURL(), sink: recorder.record)
        return recorder.waitForTerminal()
    }
#endif

    func httpURL() throws -> URL {
        try XCTUnwrap(URL(string: "https://example.invalid/live.ts"))
    }

    func waitForDestroy(_ handle: FakeFFmpegDemuxHandle?, timeout: TimeInterval = 5) -> Int {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, handle?.destroyCount == 0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.001))
        }
        return handle?.destroyCount ?? 0
    }

    func waitForDestroy(_ handle: ExtrasDemuxHandle?, timeout: TimeInterval = 5) -> Int {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, handle?.destroyCount == 0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.001))
        }
        return handle?.destroyCount ?? 0
    }
}

final class DemuxLockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    func set(_ value: Value) { lock.withLock { stored = value } }
    var value: Value { lock.withLock { stored } }
}

final class AdmittedDemuxEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [AdmittedDemuxEvent] = []

    func append(_ value: AdmittedDemuxEvent) {
        lock.withLock { values.append(value) }
    }

    func assertPacketData(
        _ expected: [Data],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        lock.withLock {
            let actual = values.compactMap { envelope in
                var data: Data?
                envelope.withBorrowedEvent { data = $0.packet?.data }
                return data
            }
            XCTAssertEqual(actual, expected, file: file, line: line)
        }
    }

    func assertFirstPacketBorrowSupportsSmallDataSliceAndCOW(
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        lock.withLock {
            guard let first = values.first else { return XCTFail("missing owner", file: file, line: line) }
            first.withBorrowedEvent { event in
                guard var data = event.packet?.data else {
                    return XCTFail("missing packet", file: file, line: line)
                }
                XCTAssertEqual(data, Data([1, 2]), file: file, line: line)
                XCTAssertEqual(data[0..<1], Data([1]), file: file, line: line)
                data[0] = 9
                XCTAssertEqual(data, Data([9, 2]), file: file, line: line)
            }
        }
    }

    func assertFirstPacketData(
        _ expected: Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        lock.withLock {
            guard let first = values.first else { return XCTFail("missing owner", file: file, line: line) }
            first.withBorrowedEvent {
                XCTAssertEqual($0.packet?.data, expected, file: file, line: line)
            }
        }
    }

    func assertFirstTrackExtradata(
        video: Data,
        audio: Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        lock.withLock {
            guard let first = values.first else { return XCTFail("missing owner", file: file, line: line) }
            first.withBorrowedEvent { event in
                guard case let .tracks(tracks) = event else {
                    return XCTFail("missing tracks", file: file, line: line)
                }
                XCTAssertEqual(tracks.video?.extradata, video, file: file, line: line)
                XCTAssertEqual(tracks.audio?.extradata, audio, file: file, line: line)
            }
        }
    }

    func removeFirstOwner() { lock.withLock { _ = values.removeFirst() } }

    func removeAll() {
        lock.withLock { values.removeAll(keepingCapacity: false) }
    }
}

final class AdmittedDemuxPayloadCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvent: DemuxEvent?

    var event: DemuxEvent? { lock.withLock { storedEvent } }

    func record(_ event: DemuxEvent) { lock.withLock { storedEvent = event } }
}

final class DemuxerCancelBox: @unchecked Sendable {
    private weak var subject: FFmpegDemuxer?

    init(_ subject: FFmpegDemuxer) { self.subject = subject }
    func cancel() { subject?.cancel() }
}

final class DemuxTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = 0

    var value: Int { lock.withLock { storedValue } }
    func increment() { lock.withLock { storedValue += 1 } }
}

final class DemuxAdmissionGateProbe: DemuxDataPlaneAdmitting, @unchecked Sendable {
    private let condition = NSCondition()
    private let base: HLSDataPlaneAdmission
    private var attemptCount = 0

    init(_ base: HLSDataPlaneAdmission) { self.base = base }

    func waitForAdmission(bytes: Int, applicationBytes: Int)
        -> DemuxDataPlaneAdmissionResult {
        condition.withLock {
            attemptCount += 1
            condition.broadcast()
        }
        return base.waitForAdmission(bytes: bytes, applicationBytes: applicationBytes)
    }

    func cancel() { base.cancel() }

    func waitUntilAttemptCount(_ expected: Int, timeout: TimeInterval = 2) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while attemptCount < expected, condition.wait(until: deadline) {}
        return attemptCount >= expected
    }
}

#if DEBUG
func runBootstrapDebugScenario(
    _ scenario: VPFFBootstrapDebugScenario
) -> (status: Int32, details: VPFFBootstrapDebugResult) {
    var details = VPFFBootstrapDebugResult()
    let status = vp_ffmpeg_demuxer_debug_run_bootstrap(scenario, &details)
    return (status, details)
}

final class ProductionExtrasDemuxBridge: FFmpegDemuxBridging, @unchecked Sendable {
    private let scenario: VPFFTrackExtrasDebugScenario

    init(scenario: VPFFTrackExtrasDebugScenario) {
        self.scenario = scenario
    }

    func create(
        urlBytes _: Data,
        timeoutUS _: Int64,
        receiver _: @escaping RawFFmpegDemuxReceiver
    ) -> FFmpegDemuxCreateResult {
        .failure(-11)
    }

    func createV2(
        urlBytes _: Data,
        timeoutUS _: Int64,
        receiver: @escaping RawFFmpegDemuxReceiverV2
    ) -> FFmpegDemuxCreateResult {
        .success(ProductionExtrasDemuxHandle(scenario: scenario, receiver: receiver))
    }
}

final class ProductionExtrasDemuxHandle: FFmpegDemuxHandle, @unchecked Sendable {
    let scenario: VPFFTrackExtrasDebugScenario
    let receiver: RawFFmpegDemuxReceiverV2

    init(scenario: VPFFTrackExtrasDebugScenario, receiver: @escaping RawFFmpegDemuxReceiverV2) {
        self.scenario = scenario
        self.receiver = receiver
    }

    func run() -> Int32 {
        vp_ffmpeg_demuxer_debug_emit_track_extras(
            scenario,
            task11ProductionExtrasCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    func cancel() {}
    func destroy() {}
}

func task11ProductionExtrasCallback(
    _ context: UnsafeMutableRawPointer?,
    _ event: UnsafePointer<VPFFDemuxEvent>?,
    _ extras: UnsafePointer<VPFFDemuxEventExtras>?
) {
    guard let context, let event else { return }
    Unmanaged<ProductionExtrasDemuxHandle>
        .fromOpaque(context)
        .takeUnretainedValue()
        .receiver(event, extras)
}
#endif

enum MalformedDemuxExtras: Sendable, Equatable {
    case version
    case size
    case offset
    case presence
    case utf8
    case sampleAspectRatio
    case masteringDisplay
    case masteringChromaticity
    case contentLightLevel
}

enum MalformedV2PrimaryEvidence: String, CaseIterable, Sendable {
    case unknownVersion
    case shortSize
    case nonBooleanPresence
    case mismatchedSelectedStream
    case mismatchedProgramIdentity
    case inconsistentCounts
}

final class ExtrasDemuxBridge: FFmpegDemuxBridging, @unchecked Sendable {
    typealias RunScript = @Sendable (ExtrasDemuxHandle) -> Int32

    private let lock = NSLock()
    private let runScript: RunScript
    private var storedHandle: ExtrasDemuxHandle?

    init(runScript: @escaping RunScript) {
        self.runScript = runScript
    }

    func create(
        urlBytes _: Data,
        timeoutUS _: Int64,
        receiver _: @escaping RawFFmpegDemuxReceiver
    ) -> FFmpegDemuxCreateResult {
        .failure(-11)
    }

    func createV2(
        urlBytes _: Data,
        timeoutUS _: Int64,
        receiver: @escaping RawFFmpegDemuxReceiverV2
    ) -> FFmpegDemuxCreateResult {
        let handle = ExtrasDemuxHandle(receiver: receiver, runScript: runScript)
        lock.withLock { storedHandle = handle }
        return .success(handle)
    }

    var handle: ExtrasDemuxHandle? {
        lock.withLock { storedHandle }
    }
}

final class ExtrasDemuxHandle: FFmpegDemuxHandle, @unchecked Sendable {
    private let lock = NSLock()
    private let receiver: RawFFmpegDemuxReceiverV2
    private let runScript: ExtrasDemuxBridge.RunScript
    private var storedCancelCount = 0
    private var storedDestroyCount = 0

    init(
        receiver: @escaping RawFFmpegDemuxReceiverV2,
        runScript: @escaping ExtrasDemuxBridge.RunScript
    ) {
        self.receiver = receiver
        self.runScript = runScript
    }

    func run() -> Int32 { runScript(self) }
    func cancel() { lock.withLock { storedCancelCount += 1 } }
    func destroy() { lock.withLock { storedDestroyCount += 1 } }

    var cancelCount: Int { lock.withLock { storedCancelCount } }
    var destroyCount: Int { lock.withLock { storedDestroyCount } }

    func emitTracks(
        video: Bool,
        audio: Bool,
        kind: VPFFDemuxEventKind = VPFF_EVENT_TRACKS,
        reason: VPFFDemuxDiscontinuityReason = VPFF_DISCONTINUITY_NONE,
        videoLanguage: [UInt8] = [],
        audioLanguage: [UInt8] = [],
        configure: (inout VPFFDemuxEventExtrasV1) -> Void
    ) {
        emitTracks(
            video: video,
            audio: audio,
            kind: kind,
            reason: reason,
            videoLanguage: videoLanguage,
            audioLanguage: audioLanguage,
            malformed: nil,
            configure: configure
        )
    }

    func emitMalformedTracks(_ malformed: MalformedDemuxExtras) {
        emitTracks(
            video: true,
            audio: false,
            videoLanguage: malformed == .utf8 ? [0xC0, 0xAF] : [],
            malformed: malformed
        ) { extras in
            switch malformed {
            case .presence:
                extras.video.presence = 1 << 63
            case .utf8:
                extras.video.presence = 1 << 1
            case .sampleAspectRatio:
                extras.video.presence = 1 << 4
                extras.video.sample_aspect_ratio = .init(num: 4, den: 0)
            case .masteringDisplay:
                extras.video.presence = 1 << 10
                Self.fillMasteringDisplay(&extras.video)
                extras.video.mastering_display_maximum_luminance.den = 0
            case .masteringChromaticity:
                extras.video.presence = 1 << 10
                Self.fillMasteringDisplay(&extras.video)
                extras.video.mastering_display_red_x = .init(num: 2, den: 1)
            case .contentLightLevel:
                extras.video.presence = 1 << 11
                extras.video.maximum_content_light_level = 400
                extras.video.maximum_frame_average_light_level = 1_000
            case .version, .size, .offset:
                break
            }
        }
    }

    func emitMalformedV2PrimaryEvidence(_ malformed: MalformedV2PrimaryEvidence) {
        var event = VPFFDemuxEvent()
        event.kind = VPFF_EVENT_TRACKS
        event.has_program_id = 1
        event.selected_program_id = 1
        event.audio = Self.audioTrack(present: true)

        var extras = VPFFDemuxEventExtrasV2()
        extras.header.version = 2
        extras.header.size = UInt32(MemoryLayout<VPFFDemuxEventExtrasV2>.size)
        extras.header.audio_track_offset = UInt32(MemoryLayout<VPFFDemuxEventExtrasV1>.offset(of: \.audio)!)
        extras.has_audio_primary_evidence = 1
        extras.audio_primary_evidence.version = 1
        extras.audio_primary_evidence.scope = VPFF_AUDIO_PRIMARY_SCOPE_PROGRAM
        extras.audio_primary_evidence.program_index = 0
        extras.audio_primary_evidence.program_id = 1
        extras.audio_primary_evidence.selected_stream_index = 8
        extras.audio_primary_evidence.audio_stream_count = 2
        extras.audio_primary_evidence.default_audio_stream_count = 0
        extras.audio_primary_evidence.explicit_main_stream_count = 1
        extras.audio_primary_evidence.unclassifiable_role_stream_count = 0
        extras.audio_primary_evidence.primary_basis = VPFF_AUDIO_PRIMARY_EXPLICIT_MAIN

        switch malformed {
        case .unknownVersion:
            extras.header.version = 3
        case .shortSize:
            extras.header.size -= 1
        case .nonBooleanPresence:
            extras.has_audio_primary_evidence = 2
        case .mismatchedSelectedStream:
            extras.audio_primary_evidence.selected_stream_index = 9
        case .mismatchedProgramIdentity:
            extras.audio_primary_evidence.program_id = 2
        case .inconsistentCounts:
            extras.audio_primary_evidence.default_audio_stream_count = 3
        }

        withUnsafePointer(to: &event) { eventPointer in
            withUnsafePointer(to: &extras.header) { extrasPointer in
                receiver(eventPointer, extrasPointer)
            }
        }
    }

    func emitTerminal() {
        var event = VPFFDemuxEvent()
        event.kind = VPFF_EVENT_END
        withUnsafePointer(to: &event) { receiver($0, nil) }
    }

    static func fillMasteringDisplay(_ track: inout VPFFTrackExtrasV1) {
        track.mastering_display_red_x = .init(num: 17, den: 50)
        track.mastering_display_red_y = .init(num: 33, den: 100)
        track.mastering_display_green_x = .init(num: 13, den: 50)
        track.mastering_display_green_y = .init(num: 69, den: 100)
        track.mastering_display_blue_x = .init(num: 3, den: 20)
        track.mastering_display_blue_y = .init(num: 3, den: 50)
        track.mastering_display_white_point_x = .init(num: 3127, den: 10_000)
        track.mastering_display_white_point_y = .init(num: 329, den: 1_000)
        track.mastering_display_minimum_luminance = .init(num: 1, den: 10_000)
        track.mastering_display_maximum_luminance = .init(num: 1_000, den: 1)
    }

    private func emitTracks(
        video: Bool,
        audio: Bool,
        kind: VPFFDemuxEventKind = VPFF_EVENT_TRACKS,
        reason: VPFFDemuxDiscontinuityReason = VPFF_DISCONTINUITY_NONE,
        videoLanguage: [UInt8] = [],
        audioLanguage: [UInt8] = [],
        malformed: MalformedDemuxExtras?,
        configure: (inout VPFFDemuxEventExtrasV1) -> Void
    ) {
        var mutableVideoLanguage = videoLanguage
        var mutableAudioLanguage = audioLanguage
        mutableVideoLanguage.withUnsafeBufferPointer { videoBytes in
            mutableAudioLanguage.withUnsafeBufferPointer { audioBytes in
                emitTracks(
                    video: video,
                    audio: audio,
                    kind: kind,
                    reason: reason,
                    videoLanguage: videoBytes,
                    audioLanguage: audioBytes,
                    malformed: malformed,
                    configure: configure
                )
            }
        }
        mutableVideoLanguage.indices.forEach { mutableVideoLanguage[$0] = 0xEE }
        mutableAudioLanguage.indices.forEach { mutableAudioLanguage[$0] = 0xEE }
    }

    private func emitTracks(
        video: Bool,
        audio: Bool,
        kind: VPFFDemuxEventKind,
        reason: VPFFDemuxDiscontinuityReason,
        videoLanguage: UnsafeBufferPointer<UInt8>,
        audioLanguage: UnsafeBufferPointer<UInt8>,
        malformed: MalformedDemuxExtras?,
        configure: (inout VPFFDemuxEventExtrasV1) -> Void
    ) {
        var event = VPFFDemuxEvent()
        event.kind = kind
        event.video = Self.videoTrack(present: video)
        event.audio = Self.audioTrack(present: audio)
        event.discontinuity_reason = reason

        var extras = VPFFDemuxEventExtrasV1()
        extras.header.version = VPFF_DEMUX_EVENT_EXTRAS_VERSION_1
        extras.header.size = 320
        extras.header.video_track_offset = video ? 16 : 0
        extras.header.audio_track_offset = audio ? 168 : 0
        configure(&extras)
        extras.video.language = videoLanguage.isEmpty ? nil : videoLanguage.baseAddress
        extras.video.language_size = videoLanguage.count
        extras.audio.language = audioLanguage.isEmpty ? nil : audioLanguage.baseAddress
        extras.audio.language_size = audioLanguage.count

        switch malformed {
        case .version: extras.header.version = 99
        case .size: extras.header.size = 319
        case .offset: extras.header.video_track_offset = 17
        case .presence, .utf8, .sampleAspectRatio, .masteringDisplay,
             .masteringChromaticity, .contentLightLevel, nil:
            break
        }

        withUnsafePointer(to: &event) { eventPointer in
            withUnsafePointer(to: &extras.header) { extrasPointer in
                receiver(eventPointer, extrasPointer)
            }
        }
    }

    private static func videoTrack(present: Bool) -> VPFFTrack {
        var track = VPFFTrack()
        guard present else { return track }
        track.present = 1
        track.stream_index = 7
        track.codec = VPFF_CODEC_H264
        track.time_base_num = 1
        track.time_base_den = 90_000
        track.width = 1_920
        track.height = 1_080
        return track
    }

    private static func audioTrack(present: Bool) -> VPFFTrack {
        var track = VPFFTrack()
        guard present else { return track }
        track.present = 1
        track.stream_index = 8
        track.codec = VPFF_CODEC_AAC
        track.time_base_num = 1
        track.time_base_den = 48_000
        track.sample_rate = 48_000
        track.channel_count = 2
        track.channel_order = VPFF_CHANNEL_ORDER_NATIVE
        track.has_channel_layout_mask = 1
        track.channel_layout_mask = 3
        return track
    }
}

final class WeakDemuxerBox: @unchecked Sendable {
    weak var value: FFmpegDemuxer?

    init(_ value: FFmpegDemuxer?) {
        self.value = value
    }
}

final class DemuxLockedEventList: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [DemuxEvent] = []

    func append(_ event: DemuxEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var snapshot: [DemuxEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

final class DemuxLockedOptionalInt: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int?

    func store(_ value: Int) {
        lock.withLock { stored = value }
    }

    var value: Int? {
        lock.withLock { stored }
    }
}

final class DemuxCSmokeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedKinds: [Int] = []

    func append(_ kind: Int) {
        lock.lock()
        storedKinds.append(kind)
        lock.unlock()
    }

    var kinds: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return storedKinds
    }
}

func cDemuxSmokeCallback(
    _ context: UnsafeMutableRawPointer?,
    _ event: UnsafePointer<VPFFDemuxEvent>?
) {
    guard let context, let event else { return }
    Unmanaged<DemuxCSmokeRecorder>.fromOpaque(context).takeUnretainedValue().append(Int(event.pointee.kind.rawValue))
}

extension RawTrackSpec {
    static func h264(
        width: Int32 = 1_920,
        videoDelay: Int32 = 1,
        frameRateNum: Int32 = 0,
        frameRateDen: Int32 = 0,
        fieldOrder: UInt8 = 0,
        extradata: Data = Data([1, 2, 3])
    ) -> Self {
        .init(
            streamIndex: 7,
            codec: VPFF_CODEC_H264,
            width: width,
            height: 1_080,
            videoDelay: videoDelay,
            fieldOrder: fieldOrder,
            frameRateNum: frameRateNum,
            frameRateDen: frameRateDen,
            extradata: extradata
        )
    }

    static func aac(
        channelOrder: VPFFChannelOrder = VPFF_CHANNEL_ORDER_NATIVE,
        hasMask: Bool = true,
        mask: UInt64 = 3,
        extradata: Data = Data([0x12, 0x10])
    ) -> Self {
        .init(
            streamIndex: 8,
            codec: VPFF_CODEC_AAC,
            sampleRate: 48_000,
            channelCount: 2,
            channelOrder: channelOrder,
            hasChannelLayoutMask: hasMask,
            channelLayoutMask: mask,
            extradata: extradata
        )
    }

    static var unsupportedAudio: Self {
        .init(
            streamIndex: 8,
            codec: VPFF_CODEC_UNSUPPORTED,
            sampleRate: 48_000,
            channelCount: 2
        )
    }

    static var unsupportedVideo: Self {
        .init(
            streamIndex: 7,
            codec: VPFF_CODEC_UNSUPPORTED,
            width: 1_920,
            height: 1_080
        )
    }
}
