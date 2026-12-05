// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import CoreMedia
import CryptoKit
import Foundation
import XCTest
@testable import VPlayerPlayback

enum AACCalibrationMutationField: CaseIterable {
    case asbd, layout, leading, duration
}

final class AACCalibrationMutationFixture: AACCalibrationObserver, @unchecked Sendable {
    private let lock = NSLock()
    var onDispose: (() -> Void)?
    var cancelAtLoadTracks = false
    var mutatePassFormat = false
    var mutationStage: AACActualFormatStage?
    var mutationField = AACCalibrationMutationField.asbd
    private(set) var mutationsApplied = 0
    private let injectedWorkspace = AACCalibrationWorkspace()
    private(set) var readerEntries = 0
    private(set) var creationFormats = 0
    private(set) var probeFrames: [Int] = []
    private(set) var guardsSilent = true
    private(set) var initializationEvents = 0
    private(set) var mediaEvents = 0
    private(set) var writerIdentities: [ObjectIdentifier] = []
    private(set) var maximumCallbackCount = 0
    private(set) var rawFormatEvidence = ""

    func cookie(_ value: Data, at stage: AACCookieStage) -> Data { value }
    func completedPass(_ pass: Int, lane: AACOwnedCallLane) {}
    func willDispose() { onDispose?() }

    func observedFormat(_ format: AACRenditionEncoder.ActualFormat) {
        rawFormatEvidence = "实际 ASBD=\(format.asbd), prime=\(format.leadingPrimeFrames)/\(format.trailingPrimeFrames), layout=\(format.layoutBacking.data as NSData)"
    }

    func observedProbe(_ samples: [Float], channels: Int) {
        probeFrames.append(samples.count / channels)
        guardsSilent = guardsSilent && samples.prefix(256 * channels).allSatisfy { $0 == 0 }
            && samples.suffix(256 * channels).allSatisfy { $0 == 0 }
    }

    func actualFormat(
        _ format: AACRenditionEncoder.ActualFormat,
        at stage: AACActualFormatStage
    ) -> AACRenditionEncoder.ActualFormat {
        if case .creation = stage { creationFormats += 1 }
        guard (mutatePassFormat && stage == .beforePass(1)) || mutationStage == stage else { return format }
        mutationsApplied += 1
        var changed = format.asbd, leading = format.leadingPrimeFrames, layout = format.layoutBacking
        switch mutationField {
        case .asbd: changed.reserved = 1
        case .duration: changed.framesPerPacket = 960
        case .leading: leading += 1
        case .layout:
            var data = layout.data; data[0] ^= 1
            layout = AACDataBacking(data: data, lease: try! injectedWorkspace.acquire(.nonPayload, bytes: data.count))
        }
        return AACRenditionEncoder.ActualFormat(
            asbd: changed,
            layoutBacking: layout,
            leadingPrimeFrames: leading,
            trailingPrimeFrames: format.trailingPrimeFrames
        )
    }

    func loopbackPhase(_ phase: AACLoopbackPhase, lane: AACOwnedCallLane) {
        switch phase {
        case .loadedTracks: if cancelAtLoadTracks { lane.requestCancel() }
        case .createReader: readerEntries += 1
        }
    }

    func writerSegment(initialization: Bool, writerIdentity: ObjectIdentifier) {
        lock.withLock {
            if initialization { initializationEvents += 1; writerIdentities.append(writerIdentity) }
            else { mediaEvents += 1 }
            maximumCallbackCount = max(maximumCallbackCount, initializationEvents + mediaEvents)
        }
    }
}

struct AACPrimingCalibratorTestHarness {
    struct TailBlockEvidence {
        let block: Int
        let channel: Int
        let correlation: Double
        let energyRatio: Double
        // 手工固定下限拒绝静音/弱内容，上限拒绝异常放大；不从本次正常解码自适应。
        var matches: Bool {
            correlation.isFinite && correlation >= 0.70 && energyRatio.isFinite && energyRatio >= 0.25 && energyRatio <= 2.0
        }
    }

    static func tailContentEvidence(source: [Float], decoded: [Float]) -> [TailBlockEvidence] {
        guard source.count == 8_192, decoded.count == 8_192,
              source.allSatisfy(\.isFinite), decoded.allSatisfy(\.isFinite) else { return [] }
        var evidence: [TailBlockEvidence] = []; evidence.reserveCapacity(16)
        // 测试内独立逐样本计算去均值NCC，不调用生产leadingOffset，也不搜索最佳偏移。
        for block in 0..<8 {
            for channel in 0..<2 {
                var sourceSum = 0.0, decodedSum = 0.0, sourceEnergy = 0.0, decodedEnergy = 0.0, product = 0.0
                for frame in (block * 512)..<((block + 1) * 512) {
                    let a = Double(source[frame * 2 + channel]), b = Double(decoded[frame * 2 + channel])
                    sourceSum += a; decodedSum += b
                    sourceEnergy += a * a; decodedEnergy += b * b; product += a * b
                }
                let sourceVariance = sourceEnergy - sourceSum * sourceSum / 512.0
                let decodedVariance = decodedEnergy - decodedSum * decodedSum / 512.0
                let covariance = product - sourceSum * decodedSum / 512.0
                let correlation = sourceVariance > 0 && decodedVariance > 0
                    ? covariance / (sourceVariance * decodedVariance).squareRoot() : Double.nan
                let energyRatio = sourceEnergy > 0 ? decodedEnergy / sourceEnergy : Double.nan
                evidence.append(TailBlockEvidence(block: block, channel: channel, correlation: correlation, energyRatio: energyRatio))
            }
        }
        return evidence
    }

    static func completeTailContentMatches(_ evidence: [TailBlockEvidence]) -> Bool {
        evidence.count == 16 && evidence.allSatisfy(\.matches)
    }

    static func packetIdentity(_ buffers: [CMSampleBuffer]) throws -> AACPacketSequenceEvidence {
        var digest = SHA256(); digest.update(data: Data("VPlayer.AACPacketSequence.v2".utf8))
        var packets = 0
        for buffer in buffers {
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
            var descriptions: UnsafePointer<AudioStreamPacketDescription>?, bytes = 0
            try AACRenditionEncoder.check(CMSampleBufferGetAudioStreamPacketDescriptionsPtr(
                buffer, packetDescriptionsPointerOut: &descriptions, sizeOut: &bytes))
            let values = try XCTUnwrap(descriptions)
            XCTAssertEqual(bytes, CMSampleBufferGetNumSamples(buffer) * MemoryLayout<AudioStreamPacketDescription>.stride)
            for index in 0..<CMSampleBufferGetNumSamples(buffer) {
                let packet = values[index]
                let size = Int(packet.mDataByteSize)
                var data = Data(count: size)
                try data.withUnsafeMutableBytes { target in
                    try AACRenditionEncoder.check(CMBlockBufferCopyDataBytes(
                        block, atOffset: Int(packet.mStartOffset), dataLength: size, destination: target.baseAddress!))
                }
                for value: UInt32 in [1_024, packet.mVariableFramesInPacket, packet.mDataByteSize] {
                    withUnsafeBytes(of: value.bigEndian) { digest.update(data: Data($0)) }
                }
                digest.update(data: data); packets += 1
            }
        }
        return .init(accessUnitCount: packets, digest: Data(digest.finalize()))
    }

    static func indexedSignal(start: Int, frames: Int, channels: Int) -> [Float] {
        var samples: [Float] = []; samples.reserveCapacity(frames * channels)
        for frame in start..<(start + frames) {
            var value = UInt32(frame) &+ 0x71a2b3c4
            value = (value ^ (value >> 16)) &* 0x7feb352d
            value = (value ^ (value >> 15)) &* 0x846ca68b
            value ^= value >> 16
            let sample = Float(Int32(bitPattern: value) >> 17) / 32_768
            for _ in 0..<channels { samples.append(sample) }
        }
        return samples
    }

    let plan: AACCalibrationPlan
    let calibrator: AACPrimingCalibrator
    let observer: AACCookieBoundaryFixture

    init(labels: [RenditionChannelLabel], mutation: AACBoundaryMutation = .none) throws {
        plan = try AACCalibrationPlan.build([Self.request(labels)])
        observer = AACCookieBoundaryFixture(mutation: mutation)
        calibrator = AACPrimingCalibrator(observer: observer)
    }

    static func request(_ labels: [RenditionChannelLabel]) throws -> AACRenditionRequest {
        try AACRenditionRequest(layout: RenditionAudioLayout(labels: labels), capabilityVersion: "simulator-fixture-v1")
    }

    static func signal(frames: Int, channels: Int) -> [Float] {
        var result = [Float](); result.reserveCapacity(frames * channels)
        var state: UInt32 = 0x12345678
        for _ in 0..<frames {
            state = state &* 1_664_525 &+ 1_013_904_223
            let value = Float(Int32(bitPattern: state) >> 17) / 32_768
            for _ in 0..<channels { result.append(value) }
        }
        return result
    }

    static func components() throws -> [String] {
        var format = kAudioFormatMPEG4AAC
        var size: UInt32 = 0
        try AACRenditionEncoder.check(AudioFormatGetPropertyInfo(kAudioFormatProperty_Encoders, 4, &format, &size))
        guard size <= 8_192 else { throw AACRenditionFailure.capacityExceeded }
        var descriptions = [AudioClassDescription](repeating: AudioClassDescription(), count: Int(size) / MemoryLayout<AudioClassDescription>.stride)
        try AACRenditionEncoder.check(AudioFormatGetProperty(kAudioFormatProperty_Encoders, 4, &format, &size, &descriptions))
        return descriptions.map { "type=\($0.mType), subtype=\($0.mSubType), manufacturer=\($0.mManufacturer)" }
    }
}

enum AACBoundaryMutation: Sendable {
    case none, provisionalCookie, firstPassCookie, secondPassCookie, firstPassEmpty, secondPassEmpty
    case firstResetCookie, secondResetCookie, firstResetEmpty, secondResetEmpty, bothResetsEmpty
    case emptyResetsWithNonemptyBeforeLive, beforeLiveCookie, beforeLiveEmpty, finalDrainCookie, finalDrainEmpty
    case cancelAfterFirstPass
}

final class AACCookieBoundaryFixture: AACCalibrationObserver, @unchecked Sendable {
    let mutation: AACBoundaryMutation
    private let lock = NSLock()
    private var records: [String] = []
    private var formats: [String] = []

    struct DisposalRecord: Sendable {
        let failure: AACRenditionFailure?
        let workspaceBytes: Int
    }

    private weak var streamingEncoder: AACRenditionEncoder?
    private var streamPhases: [String] = []
    private var streamDisposals: [DisposalRecord] = []
    var disposalRecords: [DisposalRecord] { lock.withLock { streamDisposals } }
    var evidence: [String] { lock.withLock { records } }
    var formatEvidence: [String] { lock.withLock { formats } }

    init(mutation: AACBoundaryMutation) { self.mutation = mutation }

    func beginStreamDiagnostics(encoder: AACRenditionEncoder) {
        lock.withLock {
            streamingEncoder = encoder
            streamPhases.removeAll(keepingCapacity: true)
            streamDisposals.removeAll(keepingCapacity: true)
        }
    }

    func loopbackPhase(_ phase: AACLoopbackPhase, lane: AACOwnedCallLane) {
        lock.withLock {
            if streamingEncoder != nil, streamPhases.count < 32 {
                streamPhases.append(String(describing: phase))
            }
        }
    }

    func writerSegment(initialization: Bool, writerIdentity: ObjectIdentifier) {
        lock.withLock {
            if streamingEncoder != nil, streamPhases.count < 32 {
                streamPhases.append("writer=\(writerIdentity) init=\(initialization)")
            }
        }
    }

    func willDispose() {
        guard let encoder = lock.withLock({ streamingEncoder }) else { return }
        let record = DisposalRecord(
            failure: encoder.terminalFailure,
            workspaceBytes: encoder.workspace.currentBytes
        )
        let phases = lock.withLock { () -> [String] in
            if streamDisposals.count < 4 { streamDisposals.append(record) }
            return streamPhases
        }
        print("AAC_STREAM_PRE_NATIVE_CLEANUP terminal=\(String(reflecting: record.failure)) workspace=\(record.workspaceBytes) phases=\(phases)")
    }

    func recordCaughtStreamFailure(_ error: any Error, encoder: AACRenditionEncoder) {
        let caught = AACRenditionFailure(error)
        let phases = lock.withLock { streamPhases }
        print("AAC_STREAM_CAUGHT snapshot=\(String(reflecting: caught)) terminal=\(String(reflecting: encoder.terminalFailure)) workspace=\(encoder.workspace.currentBytes) peak=\(encoder.workspace.peakBytes) phases=\(phases)")
    }

    func cookie(_ value: Data, at stage: AACCookieStage) -> Data {
        lock.withLock {
            if streamingEncoder != nil, streamPhases.count < 32 {
                streamPhases.append("cookie=\(stage) bytes=\(value.count)")
            }
            if records.count < 8 { records.append("\(stage):\(value.map { String(format: "%02x", $0) }.joined())") }
        }
        switch (stage, mutation) {
        case (.provisional, .provisionalCookie): return Data([0xaa])
        case (.finalizedPass(1), .firstPassCookie), (.finalizedPass(2), .secondPassCookie),
             (.afterReset(1), .firstResetCookie), (.afterReset(2), .secondResetCookie),
             (.beforeLive, .beforeLiveCookie):
            var changed = value
            if changed.count > 21 { changed[21] ^= 1 } else { changed.append(0xcc) }
            return changed
        case (.finalDrain, .finalDrainCookie):
            var changed = value
            if changed.count > 31 { changed[31] ^= 1 } else { changed.append(0xcc) }
            return changed
        case (.finalizedPass(1), .firstPassEmpty), (.finalizedPass(2), .secondPassEmpty),
             (.afterReset(1), .firstResetEmpty), (.afterReset(2), .secondResetEmpty),
             (.afterReset, .bothResetsEmpty), (.beforeLive, .bothResetsEmpty),
             (.afterReset, .emptyResetsWithNonemptyBeforeLive),
             (.beforeLive, .beforeLiveEmpty), (.finalDrain, .finalDrainEmpty):
            return Data()
        default: return value
        }
    }

    func completedPass(_ pass: Int, lane: AACOwnedCallLane) {
        if pass == 1, mutation == .cancelAfterFirstPass { lane.requestCancel() }
    }

    func observedFormat(_ format: AACRenditionEncoder.ActualFormat) {
        lock.withLock {
            if formats.count < 8 {
                formats.append("actual[\(formats.count)]: ASBD=\(format.asbd), leading=\(format.leadingPrimeFrames), trailing=\(format.trailingPrimeFrames), layout=\(format.layoutBacking.data.map { String(format: "%02x", $0) }.joined())")
            }
        }
    }
}

actor AACCalibrationAppendGate {
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}

final class AACCalibrationStreamProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var appends = 0
    private var frames: Int64 = 0
    var readCount: Int { lock.withLock { reads } }
    var appendCount: Int { lock.withLock { appends } }
    var appendedFrames: Int64 { lock.withLock { frames } }

    func nextPCM() -> [Float]? {
        let index = lock.withLock { let index = reads; reads += 1; return index }
        guard index < 4 else { return nil }
        return AACPrimingCalibratorTestHarness.indexedSignal(
            start: index * 16_384, frames: 16_384, channels: 2)
    }

    func recordAppend(_ buffer: CMSampleBuffer) -> Int {
        lock.withLock {
            appends += 1
            frames += Int64(CMSampleBufferGetNumSamples(buffer)) * 1_024
            return appends
        }
    }
}

final class AACWeakWriterRetirementProbe {
    weak var value: AACWriterRetirementProbe?
    init(_ value: AACWriterRetirementProbe) { self.value = value }
}

final class AACWriterRetirementRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var retirements = 0
    private var excluded = true
    var count: Int { lock.withLock { retirements } }
    var wasExcludedDuringRetirement: Bool { lock.withLock { excluded } }

    func record(excluded: Bool) {
        lock.withLock { retirements += 1; self.excluded = self.excluded && excluded }
    }
}

final class AACWriterRetirementProbe: AACOwnedWriterRetiring, @unchecked Sendable {
    let lane: AACOwnedCallLane
    let lease: AACCalibrationWorkspace.Lease?
    let record: AACWriterRetirementRecord

    init(lane: AACOwnedCallLane, lease: AACCalibrationWorkspace.Lease?, record: AACWriterRetirementRecord) {
        self.lane = lane; self.lease = lease; self.record = record
    }

    func retireWriterResources() {
        let excluded: Bool
        do { try lane.call {}; excluded = false }
        catch { excluded = true }
        record.record(excluded: excluded)
        lease?.release()
    }
}
