// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import Foundation
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

@MainActor
private final class ReleasePreparationProgressProbe {
    var stage: String {
        didSet {
            print("RELEASE_PREPARATION_STAGE stage=\(stage) callerCancelled=\(Task.isCancelled)")
        }
    }
    weak var driver: SystemAVPlayerDriver?
    weak var server: LoopbackHTTPServer?
    var setupGETs: LoopbackAcceptedGETSnapshot?
    var requestedRange: FMP4PresentationRange?
    private var task: Task<Void, Never>?

    init(stage: String) {
        self.stage = stage
        print("RELEASE_PREPARATION_STAGE stage=\(stage) callerCancelled=\(Task.isCancelled)")
        task = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            snapshot(reason: "delayed")
        }
    }

    func reportFailure(_ error: any Error) {
        // Record the caller before cleanup cancels the independent probe task.
        // Preserve the original thrown error and all existing assertions.
        print("RELEASE_PREPARATION_FAILURE stage=\(stage) "
            + "callerCancelled=\(Task.isCancelled) "
            + "isCancellation=\(error is CancellationError) "
            + "errorType=\(String(reflecting: type(of: error))) "
            + "errorFact=\(Self.errorFact(error as NSError))")
        snapshot(reason: "failure")
    }

    private func snapshot(reason: String) {
        let player = driver?.player
        let item = player?.currentItem
        // These bounded test-only facts are read once. Never retain an item,
        // URL, or production callback owner in the suspended probe task.
        let ranges = item?.loadedTimeRanges ?? []
        let first = ranges.count <= 128 ? ranges.first?.timeRangeValue : nil
        let last = ranges.count <= 128 ? ranges.last?.timeRangeValue : nil
        let requests = server?.acceptedGETSnapshot()
        let usage = server?.usage
        print("RELEASE_PREPARATION_WAIT reason=\(reason) stage=\(self.stage) "
            + "waitPhase=\(driver?.prepareWait.activePhase.map { String(describing: $0) } ?? "none") "
            + "playerStatus=\(player?.status.rawValue ?? -1) "
            + "playerError=\(Self.errorFact(player?.error as NSError?)) "
            + "itemStatus=\(item?.status.rawValue ?? -1) "
            + "itemError=\(Self.errorFact(item?.error as NSError?)) "
            + "assetPlayableState=\(Self.playableFact(item)) "
            + "timeControlStatus=\(player?.timeControlStatus.rawValue ?? -1) "
            + "rangeCount=\(ranges.count) "
            + "firstStart=\(Self.timeFact(first?.start)) "
            + "firstDuration=\(Self.timeFact(first?.duration)) "
            + "lastStart=\(Self.timeFact(last?.start)) "
            + "lastDuration=\(Self.timeFact(last?.duration)) "
            + "requestedStart=\(Self.timeFact(requestedRange?.start.cmTime)) "
            + "requestedDuration=\(Self.timeFact(requestedRange?.duration.cmTime)) "
            + "disconnected=\(driver?.disconnectedFromSystemAudio ?? false) "
            + "waiterCount=\(driver?.activeWaiterCount ?? 0) "
            + "setupGETs=\(Self.requestFact(setupGETs)) "
            + "currentGETs=\(Self.requestFact(requests)) "
            + "connections=\(usage?.connections ?? -1) "
            + "activeResponses=\(usage?.activeResponses ?? -1) "
            + "contextBytes=\(PlaybackResourceContextLedger.shared.chargedBytes)")
    }

    func observeRequests(afterSetup server: LoopbackHTTPServer) {
        self.server = server
        setupGETs = server.acceptedGETSnapshot()
    }

    private static func requestFact(_ snapshot: LoopbackAcceptedGETSnapshot?) -> String {
        guard let snapshot else { return "none" }
        return "playlist:\(snapshot.playlistCount),init:\(snapshot.initializationCount),media:\(snapshot.mediaCount)"
    }

    private static func errorFact(_ error: NSError?) -> String {
        guard let error else { return "none" }
        return "\(String(error.domain.prefix(96))):\(error.code)"
    }

    private static func playableFact(_ item: AVPlayerItem?) -> String {
        guard let item else { return "no_item" }
        // status(of:) only inspects current loading state. Do not call load(_:)
        // here, because that would change the operation this probe observes.
        switch item.asset.status(of: .isPlayable) {
        case .notYetLoaded: return "notYetLoaded"
        case .loading: return "loading"
        case .loaded(let playable): return "loaded:\(playable)"
        case .failed(let error): return "failed:\(errorFact(error))"
        }
    }

    private static func timeFact(_ time: CMTime?) -> String {
        guard let time else { return "none" }
        return "\(time.value)/\(time.timescale):flags\(time.flags.rawValue)"
    }

    func cancel() { task?.cancel(); task = nil }
    deinit { task?.cancel() }
}

@MainActor
final class SDKSystemLoadedReleaseTests: XCTestCase {
    private let observationTimeout: TimeInterval = 15

    func testSystemLoopbackLoadedReceiptAndItemFailure() async throws {
        let probe = ReleasePreparationProgressProbe(stage: "loaded.fixture")
        defer { probe.cancel() }
        let allocator = PlaybackIdentityAllocator()
        let lifecycle = try ReleaseIdentityFixture.lifecycle(using: allocator)
        let fixture: ReleaseAACPublicationFixture
        do { fixture = try await ReleaseAACPublicationFixture.make(lifecycle: lifecycle) }
        catch { probe.reportFailure(error); throw error }
        defer { try? fixture.teardown() }
        probe.observeRequests(afterSetup: fixture.server)
        probe.stage = "loaded.timeline_mapping"
        let playhead: PreparedPlayheadIdentity
        do { playhead = try await fixture.makePreparedPlayhead() }
        catch { probe.reportFailure(error); throw error }
        let item = fixture.request.item
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        probe.driver = driver
        try driver.install(url: fixture.request.itemURL, identity: item)
        defer { driver.replaceCurrentItemWithNil(item: item) }

        let requested = try FMP4PresentationRange(
            start: playhead.playerItemTime,
            duration: ExactMediaTime(value: 1, timescale: 100))
        probe.requestedRange = requested
        probe.stage = "loaded.native_ranges"
        let receipt: AVPlayerLoadedRangeReceipt
        do {
            receipt = try await driver.waitForLoadedTimeRanges(
                item: item, playhead: playhead, covering: ExactMediaInterval(requested))
        } catch { probe.reportFailure(error); throw error }
        probe.stage = "loaded.native_ranges_returned"
        XCTAssertEqual(receipt, .init(item: item, playhead: playhead,
                                      requested: ExactMediaInterval(requested)))
        XCTAssertEqual(driver.activeWaiterCount, 0)

        driver.replaceCurrentItemWithNil(item: item)
        // The missing file-scheme HLS URL stalled even in raw AVPlayer controls.
        // This exact existing 43-byte fixture independently reaches native failure:
        // https://github.com/vForce825/VPlayer/actions/runs/37008106413
        let invalidURL = try ReleaseCorruptMP4ReadinessFixture.create()
        defer {
            driver.replaceCurrentItemWithNil(item: item)
            driver.removeObservers(item: item)
            XCTAssertNoThrow(try FileManager.default.removeItem(at: invalidURL))
        }
        try ReleaseCorruptMP4ReadinessFixture.verify(invalidURL)
        probe.stage = "loaded.invalid_item_ready"
        try driver.install(url: invalidURL, identity: item)
        let invalidItem = try XCTUnwrap(driver.player.currentItem)
        do {
            _ = try await driver.waitUntilReady(item: item)
            XCTFail("Malformed media must report the native item failure")
        } catch {
            probe.reportFailure(error)
            let diagnostic = try XCTUnwrap(error as? ErrorDiagnosticSnapshot)
            let nativeError = try XCTUnwrap(invalidItem.error)
            XCTAssertEqual(diagnostic, PlaybackErrorDiagnostics.snapshot(nativeError))
        }
        XCTAssertTrue(driver.player.currentItem === invalidItem)
        XCTAssertEqual(invalidItem.status, .failed)
        XCTAssertNotNil(invalidItem.error)
        XCTAssertEqual(driver.activeWaiterCount, 0)
        driver.replaceCurrentItemWithNil(item: item)
        driver.removeObservers(item: item)
        try fixture.teardown()
    }

    func testFreshDriverCorruptMP4Fails() async throws {
        let url = try ReleaseCorruptMP4ReadinessFixture.create()
        defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: url)) }
        try ReleaseCorruptMP4ReadinessFixture.verify(url)
        let allocator = PlaybackIdentityAllocator()
        let lifecycle = try ReleaseIdentityFixture.lifecycle(using: allocator)
        let identity = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: lifecycle,
            itemGeneration: try allocator.next(in: .outputItem))
        let driver = try SystemAVPlayerDriver.make(player: AVPlayer())
        try driver.install(url: url, identity: identity)
        defer {
            driver.replaceCurrentItemWithNil(item: identity)
            driver.removeObservers(item: identity)
        }
        let item = try XCTUnwrap(driver.player.currentItem)
        let terminal = expectation(description: "Fresh driver rejects malformed MP4 bytes")
        let progress = ReleaseReadinessTaskProgress()
        let task = Task { @MainActor in
            let result: Result<AVPlayerItemInstanceIdentity, Error>
            do { result = .success(try await driver.waitUntilReady(item: identity)) }
            catch { result = .failure(error) }
            progress.completed = true
            terminal.fulfill()
            return result
        }
        defer { task.cancel() }

        await fulfillment(of: [terminal], timeout: observationTimeout)
        let completedBeforeCancellation = progress.completed
        print("READINESS_REFERENCE stage=driver.observed \(Self.playerFact(driver.player)) "
            + "completedBeforeCancellation=\(completedBeforeCancellation) "
            + "waitPhase=\(driver.prepareWait.activePhase.map { String(describing: $0) } ?? "none") "
            + "waiterCount=\(driver.activeWaiterCount)")
        // Join the owned operation before releasing the driver. The production
        // wait has a cancellation handler; the outer XCTest limit still applies.
        task.cancel()
        let result = await task.value
        XCTAssertTrue(completedBeforeCancellation)
        XCTAssertEqual(item.status, .failed)
        XCTAssertNotNil(item.error)
        XCTAssertEqual(driver.rate, 0)
        XCTAssertEqual(driver.timeControlStatus, .paused)
        XCTAssertEqual(driver.activeWaiterCount, 0)
        switch result {
        case .success:
            XCTFail("Malformed MP4 bytes must not produce a ready identity")
        case .failure(let error):
            print("READINESS_REFERENCE stage=driver.returned error=\(Self.errorFact(error as NSError))")
            XCTAssertFalse(error is CancellationError,
                           "Diagnostic cancellation is not native item failure")
            let nativeError = try XCTUnwrap(item.error)
            XCTAssertEqual(PlaybackErrorDiagnostics.snapshot(error),
                           PlaybackErrorDiagnostics.snapshot(nativeError),
                           "The wait must report this item's native failure")
        }
    }

    private static func playerFact(_ player: AVPlayer) -> String {
        let item = player.currentItem
        return "playerStatus=\(player.status.rawValue) playerError=\(errorFact(player.error as NSError?)) "
            + "itemStatus=\(item?.status.rawValue ?? -1) itemError=\(errorFact(item?.error as NSError?)) "
            + "assetPlayableState=\(item.map { playableFact($0.asset) } ?? "no_item") "
            + "rate=\(player.rate) timeControlStatus=\(player.timeControlStatus.rawValue) "
            + "disconnected=\(player.disconnectedFromSystemAudio)"
    }

    private static func playableFact(_ asset: AVAsset) -> String {
        switch asset.status(of: .isPlayable) {
        case .notYetLoaded: return "notYetLoaded"
        case .loading: return "loading"
        case .loaded(let value): return "loaded:\(value)"
        case .failed(let error): return "failed:\(errorFact(error))"
        }
    }

    private static func errorFact(_ error: NSError?) -> String {
        guard let error else { return "none" }
        return "\(String(error.domain.prefix(96))):\(error.code)"
    }
}

private enum ReleaseCorruptMP4ReadinessFixture {
    private static let corruptMP4Bytes = Data("VPlayer deliberately malformed MP4 fixture\n".utf8)

    static func create() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("VPlayer-readiness-reference-\(UUID().uuidString).mp4")
        try Self.corruptMP4Bytes.write(to: url, options: .atomic)
        return url
    }

    static func verify(_ url: URL) throws {
        let exists = FileManager.default.fileExists(atPath: url.path)
        let bytes = try Data(contentsOf: url)
        let matches = bytes == Self.corruptMP4Bytes
        print("READINESS_REFERENCE fixture=corrupt_mp4 exists=\(exists) "
            + "bytes=\(bytes.count) contentMatches=\(matches)")
        XCTAssertTrue(exists)
        XCTAssertTrue(matches)
        guard exists, matches else {
            throw NSError(domain: "ReleaseReadinessFixture", code: 1)
        }
    }
}

@MainActor
private final class ReleaseReadinessTaskProgress {
    var completed = false
}
