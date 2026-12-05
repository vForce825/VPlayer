// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore

@MainActor
final class RefreshCoordinatorTests: XCTestCase {
    private let profileID = UUID(uuidString: "00000000-0000-0000-0000-000000000801")!
    private let now = Date(timeIntervalSince1970: 8_000)

    func testPlaylistSuccessAndMalformedEPGHaveIndependentOutcomesAndSnapshots() async throws {
        let profile = makeProfile()
        let originalPlaylist = [channel(name: "Original")]
        let originalEPG = [EPGChannel(id: "old", displayNames: ["Old"], iconURL: nil)]
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profileID: originalPlaylist],
            epgChannels: [profileID: originalEPG]
        )
        let downloader = FakeRemoteDownloader(data: [
            .playlist: validPlaylist(name: "Replacement"),
            .epg: Data("<tv><channel".utf8)
        ])
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.epg, .playlist],
            trigger: .manual
        )

        XCTAssertEqual(outcomes.map(\.resource), [.playlist, .epg])
        XCTAssertEqual(outcomes.map(\.succeeded), [true, false])
        XCTAssertNil(outcomes[0].message)
        XCTAssertNotNil(outcomes[1].message)

        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.channels[profileID]?.map(\.displayName), ["Replacement"])
        XCTAssertEqual(snapshot.epgChannels[profileID], originalEPG)
        XCTAssertEqual(snapshot.playlistInstallCount, 1)
        XCTAssertEqual(snapshot.epgInstallCount, 0)
        let updated = try XCTUnwrap(snapshot.profiles.first)
        XCTAssertEqual(updated.m3uStatus.state, .succeeded)
        XCTAssertEqual(updated.m3uStatus.lastSuccessAt, now)
        XCTAssertEqual(updated.epgStatus.state, .failed)
        XCTAssertEqual(updated.epgStatus.lastSuccessAt, profile.epgStatus.lastSuccessAt)
        XCTAssertEqual(
            snapshot.events.filter { $0.resource == .playlist },
            [
                .attempt(profileID, .playlist),
                .installPlaylist(profileID),
                .success(profileID, .playlist)
            ]
        )
        XCTAssertEqual(
            snapshot.events.filter { $0.resource == .epg },
            [
                .attempt(profileID, .epg),
                .failure(profileID, .epg, try XCTUnwrap(updated.epgStatus.errorSummary))
            ]
        )
        await assertTemporaryDownloadsWereDeleted(downloader)
    }

    func testBothMalformedResourcesPreserveBothLastKnownGoodSnapshots() async {
        let profile = makeProfile()
        let originalPlaylist = [channel(name: "Original")]
        let originalEPG = [EPGChannel(id: "old", displayNames: ["Old"], iconURL: nil)]
        let repository = RepositorySpy(
            profiles: [profile],
            channels: [profileID: originalPlaylist],
            epgChannels: [profileID: originalEPG]
        )
        let downloader = FakeRemoteDownloader(data: [
            .playlist: Data("not an m3u".utf8),
            .epg: Data("not xml".utf8)
        ])
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.playlist, .epg],
            trigger: .foreground
        )

        XCTAssertEqual(outcomes.map(\.succeeded), [false, false])
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.channels[profileID], originalPlaylist)
        XCTAssertEqual(snapshot.epgChannels[profileID], originalEPG)
        XCTAssertEqual(snapshot.playlistInstallCount, 0)
        XCTAssertEqual(snapshot.epgInstallCount, 0)
        XCTAssertEqual(snapshot.profiles[0].m3uStatus.lastSuccessAt, profile.m3uStatus.lastSuccessAt)
        XCTAssertEqual(snapshot.profiles[0].epgStatus.lastSuccessAt, profile.epgStatus.lastSuccessAt)
        await assertTemporaryDownloadsWereDeleted(downloader)
    }

    func testPlaylistCommitSaveFailureCannotActivateNewSnapshotWithFailedStatus() async {
        let original = [channel(name: "Original")]
        let repository = RepositorySpy(
            profiles: [makeProfile()],
            channels: [profileID: original],
            failedRefreshCommits: [.playlist]
        )
        let downloader = FakeRemoteDownloader(
            data: [.playlist: validPlaylist(name: "Replacement")]
        )
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.playlist],
            trigger: .manual
        )

        XCTAssertEqual(outcomes.map(\.succeeded), [false])
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.channels[profileID], original)
        XCTAssertEqual(snapshot.playlistInstallCount, 0)
        XCTAssertEqual(snapshot.events.filter { $0 == .success(profileID, .playlist) }.count, 0)
        XCTAssertEqual(snapshot.profiles[0].m3uStatus.state, .failed)
        XCTAssertEqual(snapshot.profiles[0].m3uStatus.lastSuccessAt, makeProfile().m3uStatus.lastSuccessAt)
        await assertTemporaryDownloadsWereDeleted(downloader)
    }

    func testEPGCommitSaveFailureCannotActivateNewSnapshotWithFailedStatus() async {
        let original = [EPGChannel(id: "original", displayNames: ["Original"], iconURL: nil)]
        let repository = RepositorySpy(
            profiles: [makeProfile()],
            epgChannels: [profileID: original],
            failedRefreshCommits: [.epg]
        )
        let downloader = FakeRemoteDownloader(data: [.epg: validEPG()])
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.epg],
            trigger: .manual
        )

        XCTAssertEqual(outcomes.map(\.succeeded), [false])
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.epgChannels[profileID], original)
        XCTAssertEqual(snapshot.epgInstallCount, 0)
        XCTAssertEqual(snapshot.events.filter { $0 == .success(profileID, .epg) }.count, 0)
        XCTAssertEqual(snapshot.profiles[0].epgStatus.state, .failed)
        XCTAssertEqual(snapshot.profiles[0].epgStatus.lastSuccessAt, makeProfile().epgStatus.lastSuccessAt)
        await assertTemporaryDownloadsWereDeleted(downloader)
    }

    func testRecordFailureSaveFaultReturnsSanitizedFailureWithoutActivatingSnapshot() async throws {
        let sensitiveURL = URL(string: "https://user:pass@example.test/list?token=secret")!
        let original = [channel(name: "Original")]
        let repository = RepositorySpy(
            profiles: [makeProfile(m3uURL: sensitiveURL)],
            channels: [profileID: original],
            failedRefreshCommits: [.playlist],
            failsRecordFailure: true
        )
        let downloader = FakeRemoteDownloader(
            data: [.playlist: validPlaylist(name: "Replacement")]
        )
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.playlist],
            trigger: .manual
        )

        let outcome = try XCTUnwrap(outcomes.first)
        XCTAssertFalse(outcome.succeeded)
        let message = try XCTUnwrap(outcome.message)
        XCTAssertTrue(message.hasPrefix("刷新频道列表失败："))
        XCTAssertFalse(message.contains("example.test"))
        XCTAssertFalse(message.contains("secret"))
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.channels[profileID], original)
        XCTAssertEqual(snapshot.playlistInstallCount, 0)
        XCTAssertEqual(snapshot.profiles[0].m3uStatus.state, .refreshing)
        XCTAssertEqual(snapshot.events.filter { $0 == .success(profileID, .playlist) }.count, 0)
        await assertTemporaryDownloadsWereDeleted(downloader)
    }

    func testPlaylistAndEPGUseIndependentInFlightKeys() async {
        let repository = RepositorySpy(profiles: [makeProfile()])
        let downloader = FakeRemoteDownloader(
            data: [
                .playlist: validPlaylist(name: "One"),
                .epg: validEPG()
            ],
            isSuspended: true
        )
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let refreshTask = Task {
            await coordinator.refresh(
                profileID: profileID,
                resources: [.epg, .playlist],
                trigger: .background
            )
        }
        await downloader.waitForInvocation(resource: .playlist, count: 1)
        await downloader.waitForInvocation(resource: .epg, count: 1)
        await downloader.resume(.playlist)
        await downloader.resume(.epg)

        let outcomes = await refreshTask.value
        let playlistInvocationCount = await downloader.invocationCount(for: .playlist)
        let epgInvocationCount = await downloader.invocationCount(for: .epg)

        XCTAssertEqual(outcomes.map(\.succeeded), [true, true])
        XCTAssertEqual(playlistInvocationCount, 1)
        XCTAssertEqual(epgInvocationCount, 1)
        await assertTemporaryDownloadsWereDeleted(downloader)
    }

    func testUnsupportedProfileURLFailsOnceWithoutCallingDownloader() async {
        let profile = makeProfile(m3uURL: URL(string: "ftp://receiver.local/list.m3u")!)
        let repository = RepositorySpy(profiles: [profile])
        let downloader = FakeRemoteDownloader(data: [.playlist: validPlaylist(name: "Unused")])
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.playlist],
            trigger: .manual
        )
        let playlistInvocationCount = await downloader.invocationCount(for: .playlist)

        XCTAssertEqual(outcomes.count, 1)
        XCTAssertFalse(outcomes[0].succeeded)
        XCTAssertEqual(playlistInvocationCount, 0)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileLookupCount, 1)
        XCTAssertEqual(snapshot.events.count, 2)
        XCTAssertEqual(snapshot.events.first, .attempt(profileID, .playlist))
        XCTAssertEqual(snapshot.profiles[0].m3uStatus.state, .failed)
    }

    func testPreCancelledTaskReturnsCancellationWithoutTouchingRepositoryOrDownloader() async throws {
        let repository = RepositorySpy(profiles: [makeProfile()])
        let downloader = FakeRemoteDownloader(data: [.playlist: validPlaylist(name: "Unused")])
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let task = Task { () -> [RefreshOutcome] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await coordinator.refresh(
                profileID: profileID,
                resources: [.playlist],
                trigger: .manual
            )
        }
        let outcomes = await task.value
        let outcome = try XCTUnwrap(outcomes.first)

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.message, "刷新已取消。")
        XCTAssertNil(outcome.attemptID)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profileLookupCount, 0)
        let invocationCount = await downloader.invocationCount(for: .playlist)
        XCTAssertEqual(invocationCount, 0)
    }

    func testMissingProfileReturnsSanitizedNotFoundFailure() async throws {
        let repository = RepositorySpy(profiles: [])
        let downloader = FakeRemoteDownloader(data: [.playlist: validPlaylist(name: "Unused")])
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.playlist],
            trigger: .manual
        )
        let outcome = try XCTUnwrap(outcomes.first)

        XCTAssertFalse(outcome.succeeded)
        XCTAssertNil(outcome.attemptID)
        XCTAssertTrue(outcome.message?.contains("未找到对应的播放列表配置") == true)
        let invocationCount = await downloader.invocationCount(for: .playlist)
        XCTAssertEqual(invocationCount, 0)
    }

    func testNonRemotePlaylistResponseURLIsRejectedWithoutInstalling() async throws {
        let repository = RepositorySpy(profiles: [makeProfile()])
        let downloader = FakeRemoteDownloader(
            data: [.playlist: validPlaylist(name: "Local")],
            responseURLByResource: [.playlist: URL(fileURLWithPath: "/tmp/local.m3u")]
        )
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.playlist],
            trigger: .manual
        )
        let outcome = try XCTUnwrap(outcomes.first)

        XCTAssertFalse(outcome.succeeded)
        XCTAssertTrue(outcome.message?.contains("仅支持 HTTP 或 HTTPS 地址") == true)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.playlistInstallCount, 0)
        XCTAssertEqual(snapshot.profiles[0].m3uStatus.state, .failed)
        await assertTemporaryDownloadsWereDeleted(downloader)
    }

    func testSanitizedSummariesMapHTTPDownloadNetworkParsingAndRepositoryErrors() async throws {
        let cases: [(RefreshResource, any Error, String)] = [
            (.playlist, RemoteDownloadError.invalidResponse, "服务器返回了无法识别的响应"),
            (.playlist, RemoteDownloadError.httpStatus(401), "HTTP 401"),
            (.playlist, RemoteDownloadError.httpStatus(403), "HTTP 403"),
            (.playlist, RemoteDownloadError.httpStatus(404), "HTTP 404"),
            (.playlist, RemoteDownloadError.httpStatus(410), "HTTP 410"),
            (.playlist, RemoteDownloadError.httpStatus(429), "HTTP 429"),
            (.playlist, RemoteDownloadError.httpStatus(503), "HTTP 503"),
            (.playlist, RemoteDownloadError.httpStatus(418), "HTTP 418"),
            (.playlist, RemoteDownloadError.responseTooLarge(limit: 10 * 1_048_576), "10 MB"),
            (.playlist, URLError(.timedOut), "连接服务器超时"),
            (.playlist, PlaylistTextDecodingError.unsupportedEncoding, "编码不受支持"),
            (.epg, XMLTVParserError.malformed, "XML 格式损坏"),
            (.epg, XMLTVParserError.entityDeclarationForbidden, "不安全的 XML 实体声明"),
            (.epg, XMLTVParserError.excessiveDepth, "嵌套层级过深"),
            (.epg, XMLTVParserError.excessiveText, "单段文本过长"),
            (.epg, XMLTVParserError.excessiveChannels, "频道数量超出上限"),
            (.epg, XMLTVParserError.excessiveProgrammes, "节目数量超出上限"),
            (.epg, XMLTVParserError.excessiveEvents, "内容过于庞大"),
            (.epg, XMLTVParserError.invalidProgramme, "格式异常的节目条目"),
            (.epg, LibraryRepositoryError.epgHasNoChannels, "未包含任何频道信息"),
            (.playlist, LibraryRepositoryError.invalidChannelProfile, "频道归属与当前播放列表不一致"),
            (.playlist, LibraryRepositoryError.duplicatePlaylistChannel, "存在重复频道"),
            (.playlist, LibraryRepositoryError.corruptPersistedValue, "本地资料库数据异常"),
            (.playlist, LibraryRepositoryError.corruptPersistedField(field: "streamURL"), "本地资料库字段异常（streamURL）"),
            (
                .playlist,
                LibraryRepositoryError.persistedValueDecodingFailed(
                    field: "attributes",
                    diagnostic: ErrorDiagnosticSnapshot(typeName: "DecodingError", message: "corrupt")
                ),
                "本地资料库数据读取异常（attributes）"
            ),
            (.epg, EPGPersistenceSinkError.duplicateChannelID, "重复的频道 ID"),
        ]

        for (resource, injectedError, expectedSubstring) in cases {
            let repository = RepositorySpy(profiles: [makeProfile()])
            let downloader = FakeRemoteDownloader(
                data: [:],
                failures: [resource: .error(injectedError)]
            )
            let coordinator = makeCoordinator(repository: repository, downloader: downloader)

            let outcomes = await coordinator.refresh(
                profileID: profileID,
                resources: [resource],
                trigger: .manual
            )
            let outcome = try XCTUnwrap(outcomes.first)
            XCTAssertFalse(outcome.succeeded, expectedSubstring)
            let message = try XCTUnwrap(outcome.message, expectedSubstring)
            XCTAssertTrue(message.contains(expectedSubstring), "Expected '\(expectedSubstring)' in '\(message)'")
            XCTAssertLessThanOrEqual(message.count, 240)
        }
    }

    func testFailureSummaryOmitsTheEntireSourceURL() async throws {
        let sensitiveURL = URL(
            string: "https://user:pass@example.test/path?token=secret#fragment"
        )!
        let repository = RepositorySpy(profiles: [makeProfile(m3uURL: sensitiveURL)])
        let downloader = FakeRemoteDownloader(
            data: [:],
            failures: [.playlist: .connection]
        )
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.playlist],
            trigger: .manual
        )
        let outcome = try XCTUnwrap(outcomes.first)

        let message = try XCTUnwrap(outcome.message)
        XCTAssertTrue(message.hasPrefix("刷新频道列表失败："))
        XCTAssertFalse(message.contains("example.test"))
        XCTAssertFalse(message.contains("/path"))
        XCTAssertFalse(message.contains("user"))
        XCTAssertFalse(message.contains("pass"))
        XCTAssertFalse(message.contains("token"))
        XCTAssertFalse(message.contains("secret"))
        XCTAssertLessThanOrEqual(message.count, 240)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profiles[0].m3uStatus.errorSummary, message)
    }

    func testUnknownRefreshFailurePreservesTypeAndOriginalReason() async throws {
        let repository = RepositorySpy(profiles: [makeProfile()])
        let downloader = FakeRemoteDownloader(data: [:], failures: [.playlist: .connection])
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)
        let outcomes = await coordinator.refresh(
            profileID: profileID, resources: [.playlist], trigger: .manual
        )
        let message = try XCTUnwrap(outcomes.first?.message)
        XCTAssertTrue(message.contains("LeakyDownloadError"))
        XCTAssertTrue(message.contains("could not load"))
        XCTAssertFalse(message.contains("secret"))
    }

    func testPlaylistFailuresDistinguishMissingHeaderFromEmptyChannels() async throws {
        var messages: [String] = []
        for data in [Data("bad header".utf8), Data("#EXTM3U\n".utf8)] {
            let repository = RepositorySpy(profiles: [makeProfile()])
            let coordinator = makeCoordinator(
                repository: repository, downloader: FakeRemoteDownloader(data: [.playlist: data])
            )
            let outcomes = await coordinator.refresh(
                profileID: profileID, resources: [.playlist], trigger: .manual
            )
            messages.append(try XCTUnwrap(outcomes.first?.message))
        }
        XCTAssertNotEqual(messages[0], messages[1])
        XCTAssertTrue(messages[0].contains("missingHeader"))
        XCTAssertTrue(messages[1].contains("noChannels"))
    }

    func testFailureSummaryRemainsBoundedWhenSourceURLHasALongPath() async throws {
        let path = String(repeating: "a", count: 400)
        let url = URL(string: "https://example.test/\(path)?token=secret")!
        let repository = RepositorySpy(profiles: [makeProfile(m3uURL: url)])
        let downloader = FakeRemoteDownloader(
            data: [:],
            failures: [.playlist: .connection]
        )
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.playlist],
            trigger: .manual
        )
        let outcome = try XCTUnwrap(outcomes.first)

        let message = try XCTUnwrap(outcome.message)
        XCTAssertLessThanOrEqual(message.count, 240)
        XCTAssertFalse(message.contains(String(repeating: "a", count: 20)))
        XCTAssertFalse(message.contains("token"))
        XCTAssertFalse(message.contains("secret"))
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profiles[0].m3uStatus.errorSummary, message)
    }

    func testCancellationBecomesTerminalFailureWithoutGenericErrorText() async throws {
        let repository = RepositorySpy(profiles: [makeProfile()])
        let downloader = FakeRemoteDownloader(
            data: [:],
            failures: [.epg: .cancelled]
        )
        let coordinator = makeCoordinator(repository: repository, downloader: downloader)

        let outcomes = await coordinator.refresh(
            profileID: profileID,
            resources: [.epg],
            trigger: .manual
        )
        let outcome = try XCTUnwrap(outcomes.first)

        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.message, "刷新已取消。")
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profiles[0].epgStatus.state, .failed)
        XCTAssertEqual(snapshot.profiles[0].epgStatus.errorSummary, "刷新已取消。")
        XCTAssertNotNil(outcome.attemptID)
        XCTAssertEqual(snapshot.profiles[0].epgStatus.attemptID, outcome.attemptID)
    }

    func testPersistedOutcomeHookRunsAfterSuccessAndFailureReachTerminalStatus() async {
        let repository = RepositorySpy(profiles: [makeProfile()])
        let downloader = FakeRemoteDownloader(data: [
            .playlist: validPlaylist(name: "Success"),
            .epg: Data("<tv><channel".utf8),
        ])
        let probe = PersistedOutcomeProbe()
        let fixedNow = now
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: downloader,
            now: { fixedNow },
            onPersistedOutcome: { profileID, outcome in
                let snapshot = await repository.snapshot()
                let profile = snapshot.profiles.first { $0.id == profileID }
                let status = outcome.resource == .playlist
                    ? profile?.m3uStatus.state
                    : profile?.epgStatus.state
                await probe.record(outcome: outcome, observedStatus: status)
            }
        )

        _ = await coordinator.refresh(
            profileID: profileID,
            resources: [.playlist, .epg],
            trigger: .foreground
        )

        let records = await probe.records
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.first { $0.outcome.resource == .playlist }?.observedStatus, .succeeded)
        XCTAssertEqual(records.first { $0.outcome.resource == .epg }?.observedStatus, .failed)
    }

    func testAutomaticRefreshStartHookRunsAfterRefreshingStatusIsPersisted() async {
        let repository = RepositorySpy(profiles: [makeProfile()])
        let downloader = FakeRemoteDownloader(
            data: [.playlist: validPlaylist(name: "Replacement")],
            isSuspended: true
        )
        let probe = PersistedRefreshStartProbe()
        let fixedNow = now
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: downloader,
            now: { fixedNow },
            onRefreshStarted: { profileID, resource in
                let snapshot = await repository.snapshot()
                let status = resource == .playlist
                    ? snapshot.profiles.first?.m3uStatus.state
                    : snapshot.profiles.first?.epgStatus.state
                await probe.save(profileID: profileID, resource: resource, status: status)
            }
        )

        let refresh = Task {
            await coordinator.refresh(
                profileID: profileID,
                resources: [.playlist],
                trigger: .foreground
            )
        }
        let record = await probe.waitUntilRecorded()

        XCTAssertEqual(record.profileID, profileID)
        XCTAssertEqual(record.resource, .playlist)
        XCTAssertEqual(record.status, .refreshing)

        await downloader.resume(.playlist)
        _ = await refresh.value
    }

    func testPersistedOutcomeHookDoesNotRunWhenFailureStatusCannotBePersisted() async {
        let repository = RepositorySpy(
            profiles: [makeProfile()],
            failsRecordFailure: true
        )
        let downloader = FakeRemoteDownloader(data: [.playlist: Data("invalid".utf8)])
        let probe = PersistedOutcomeProbe()
        let fixedNow = now
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: downloader,
            now: { fixedNow },
            onPersistedOutcome: { _, outcome in
                await probe.record(outcome: outcome, observedStatus: nil)
            }
        )

        _ = await coordinator.refresh(
            profileID: profileID,
            resources: [.playlist],
            trigger: .foreground
        )

        let records = await probe.records
        XCTAssertTrue(records.isEmpty)
    }

    func testRetargetBetweenProfileReadAndBeginSkipsAllRefreshSideEffects() async {
        for resource in [RefreshResource.playlist, .epg] {
            let oldProfile = makeProfile()
            let repository = RepositorySpy(profiles: [oldProfile])
            await repository.gateNextBeginRefresh()
            let downloader = FakeRemoteDownloader(data: [
                .playlist: validPlaylist(name: "Unused"),
                .epg: validEPG()
            ])
            let persistedProbe = PersistedOutcomeProbe()
            let startedProbe = PersistedRefreshStartProbe()
            let fixedNow = now
            let coordinator = RefreshCoordinator(
                repository: repository,
                downloader: downloader,
                now: { fixedNow },
                onPersistedOutcome: { _, outcome in
                    await persistedProbe.record(outcome: outcome, observedStatus: nil)
                },
                onRefreshStarted: { profileID, startedResource in
                    await startedProbe.save(
                        profileID: profileID,
                        resource: startedResource,
                        status: nil
                    )
                }
            )
            let refresh = Task {
                await coordinator.refresh(
                    profileID: profileID,
                    resources: [resource],
                    trigger: .foreground
                )
            }
            await repository.waitUntilBeginRefreshIsBlocked()

            let retargeted = resource == .playlist
                ? makeProfile(m3uURL: URL(string: "https://new.example/list.m3u")!)
                : makeProfile(epgURL: URL(string: "https://new.example/guide.xml")!)
            await repository.replaceProfiles([retargeted], activeProfileID: profileID)
            await repository.releaseBeginRefresh()
            let outcomes = await refresh.value

            XCTAssertEqual(outcomes.count, 1)
            XCTAssertFalse(outcomes[0].succeeded)
            let downloadCount = await downloader.invocationCount(for: resource)
            let startedRecord = await startedProbe.value
            let persistedRecords = await persistedProbe.records
            XCTAssertEqual(downloadCount, 0)
            XCTAssertNil(startedRecord)
            XCTAssertTrue(persistedRecords.isEmpty)
            let snapshot = await repository.snapshot()
            let status = resource == .playlist
                ? snapshot.profiles[0].m3uStatus
                : snapshot.profiles[0].epgStatus
            XCTAssertEqual(status.state, .succeeded)
            XCTAssertNil(status.attemptID)
        }
    }

    func testRetargetedOldFlightCompletesLastAndOnlyNewSnapshotWins() async throws {
        for resource in [RefreshResource.playlist, .epg] {
            let oldURL = resource == .playlist
                ? URL(string: "https://old.example/list.m3u")!
                : URL(string: "https://old.example/guide.xml")!
            let newURL = resource == .playlist
                ? URL(string: "https://new.example/list.m3u")!
                : URL(string: "https://new.example/guide.xml")!
            let oldProfile = resource == .playlist
                ? makeProfile(m3uURL: oldURL)
                : makeProfile(epgURL: oldURL)
            let repository = RepositorySpy(profiles: [oldProfile])
            let oldPayload = resource == .playlist
                ? validPlaylist(name: "Old")
                : Data("<tv><channel id=\"old\"><display-name>Old</display-name></channel></tv>".utf8)
            let newPayload = resource == .playlist
                ? validPlaylist(name: "New")
                : Data("<tv><channel id=\"new\"><display-name>New</display-name></channel></tv>".utf8)
            let downloader = FakeRemoteDownloader(
                data: [:],
                dataByURL: [oldURL: oldPayload, newURL: newPayload],
                suspendedURLs: [oldURL, newURL]
            )
            let persistedProbe = PersistedOutcomeProbe()
            let fixedNow = now
            let coordinator = RefreshCoordinator(
                repository: repository,
                downloader: downloader,
                now: { fixedNow },
                onPersistedOutcome: { _, outcome in
                    await persistedProbe.record(outcome: outcome, observedStatus: nil)
                }
            )
            let oldRefresh = Task {
                await coordinator.refresh(
                    profileID: profileID,
                    resources: [resource],
                    trigger: .manual
                )
            }
            await downloader.waitForRequestedURLs(resource: resource, containing: [oldURL])

            let retargeted = resource == .playlist
                ? makeProfile(m3uURL: newURL)
                : makeProfile(epgURL: newURL)
            await repository.replaceProfiles([retargeted], activeProfileID: profileID)
            let newRefresh = Task {
                await coordinator.refresh(
                    profileID: profileID,
                    resources: [resource],
                    trigger: .manual
                )
            }
            await downloader.waitForRequestedURLs(resource: resource, containing: [oldURL, newURL])
            await downloader.resume(url: newURL)
            let newOutcomes = await newRefresh.value
            XCTAssertEqual(newOutcomes.first?.succeeded, true)

            await downloader.resume(url: oldURL)
            let oldOutcomes = await oldRefresh.value
            XCTAssertEqual(oldOutcomes.first?.succeeded, false)
            let requestedURLs = await downloader.requestedURLs(for: resource)
            XCTAssertEqual(Set(requestedURLs), Set([oldURL, newURL]))
            let snapshot = await repository.snapshot()
            if resource == .playlist {
                XCTAssertEqual(snapshot.channels[profileID]?.map(\.displayName), ["New"])
                XCTAssertEqual(snapshot.profiles[0].m3uStatus.state, .succeeded)
                XCTAssertEqual(snapshot.profiles[0].m3uStatus.attemptID, newOutcomes.first?.attemptID)
            } else {
                XCTAssertEqual(snapshot.epgChannels[profileID]?.map(\.id), ["new"])
                XCTAssertEqual(snapshot.profiles[0].epgStatus.state, .succeeded)
                XCTAssertEqual(snapshot.profiles[0].epgStatus.attemptID, newOutcomes.first?.attemptID)
            }
            let records = await persistedProbe.records
            XCTAssertEqual(records.map(\.outcome.attemptID), [newOutcomes.first?.attemptID])
            await assertTemporaryDownloadsWereDeleted(downloader)
        }
    }

    func testOldTerminalFailureAfterRetargetDoesNotMutateStatusOrNotifyPersistedOutcome() async {
        let oldURL = URL(string: "https://old.example/list.m3u")!
        let newURL = URL(string: "https://new.example/list.m3u")!
        let repository = RepositorySpy(profiles: [makeProfile(m3uURL: oldURL)])
        let downloader = FakeRemoteDownloader(
            data: [:],
            failuresByURL: [oldURL: .connection],
            suspendedURLs: [oldURL]
        )
        let persistedProbe = PersistedOutcomeProbe()
        let fixedNow = now
        let coordinator = RefreshCoordinator(
            repository: repository,
            downloader: downloader,
            now: { fixedNow },
            onPersistedOutcome: { _, outcome in
                await persistedProbe.record(outcome: outcome, observedStatus: nil)
            }
        )
        let refresh = Task {
            await coordinator.refresh(
                profileID: profileID,
                resources: [.playlist],
                trigger: .manual
            )
        }
        await downloader.waitForRequestedURLs(resource: .playlist, containing: [oldURL])
        await repository.replaceProfiles(
            [makeProfile(m3uURL: newURL)],
            activeProfileID: profileID
        )

        await downloader.resume(url: oldURL)
        let outcomes = await refresh.value

        XCTAssertEqual(outcomes.first?.succeeded, false)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.profiles[0].m3uStatus.state, .succeeded)
        XCTAssertNil(snapshot.profiles[0].m3uStatus.attemptID)
        let persistedRecords = await persistedProbe.records
        XCTAssertTrue(persistedRecords.isEmpty)
        XCTAssertEqual(snapshot.playlistInstallCount, 0)
    }

    private func makeCoordinator(
        repository: RepositorySpy,
        downloader: FakeRemoteDownloader
    ) -> RefreshCoordinator {
        let fixedNow = now
        return RefreshCoordinator(
            repository: repository,
            downloader: downloader,
            now: { fixedNow }
        )
    }

    private func makeProfile(
        id: UUID? = nil,
        m3uURL: URL = URL(string: "https://example.test/list.m3u")!,
        epgURL: URL = URL(string: "https://example.test/guide.xml")!
    ) -> SourceProfile {
        RefreshCoordinatorTestFixtures.makeProfile(
            id: id ?? profileID,
            m3uURL: m3uURL,
            epgURL: epgURL
        )
    }

    private func channel(name: String) -> Channel {
        RefreshCoordinatorTestFixtures.channel(profileID: profileID, name: name)
    }

    private func validPlaylist(name: String) -> Data {
        RefreshCoordinatorTestFixtures.validPlaylist(name: name)
    }

    private func validEPG() -> Data {
        RefreshCoordinatorTestFixtures.validEPG()
    }

    private func assertTemporaryDownloadsWereDeleted(
        _ downloader: FakeRemoteDownloader,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await RefreshCoordinatorTestFixtures.assertTemporaryDownloadsWereDeleted(
            downloader,
            file: file,
            line: line
        )
    }
}

enum RefreshCoordinatorTestFixtures {
    static func makeProfile(
        id: UUID,
        m3uURL: URL = URL(string: "https://example.test/list.m3u")!,
        epgURL: URL = URL(string: "https://example.test/guide.xml")!
    ) -> SourceProfile {
        SourceProfile(
            id: id,
            name: "Home",
            m3uURL: m3uURL,
            epgURL: epgURL,
            m3uRefreshInterval: .sixHours,
            epgRefreshInterval: .daily,
            m3uStatus: ResourceRefreshStatus(
                lastAttemptAt: Date(timeIntervalSince1970: 1_000),
                lastSuccessAt: Date(timeIntervalSince1970: 2_000),
                state: .succeeded
            ),
            epgStatus: ResourceRefreshStatus(
                lastAttemptAt: Date(timeIntervalSince1970: 3_000),
                lastSuccessAt: Date(timeIntervalSince1970: 4_000),
                state: .succeeded
            ),
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 4_000)
        )
    }

    static func channel(profileID: UUID, name: String) -> Channel {
        Channel(
            sourceProfileID: profileID,
            displayName: name,
            streamURL: URL(string: "https://stream.example/\(name)")!,
            tvgID: nil,
            tvgName: nil,
            logoURL: nil,
            groupTitle: nil,
            attributes: [:],
            order: 0
        )
    }

    static func validPlaylist(name: String) -> Data {
        Data(
            """
            #EXTM3U
            #EXTINF:-1,\(name)
            https://stream.example/live
            """.utf8
        )
    }

    static func validEPG() -> Data {
        Data(
            """
            <tv>
              <channel id="news"><display-name>News</display-name></channel>
            </tv>
            """.utf8
        )
    }

    @MainActor
    static func assertTemporaryDownloadsWereDeleted(
        _ downloader: FakeRemoteDownloader,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let files = await downloader.producedFiles()
        XCTAssertFalse(files.isEmpty, file: file, line: line)
        XCTAssertTrue(
            files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
            file: file,
            line: line
        )
    }
}

actor FakeRemoteDownloader: RemoteResourceDownloading {
    enum Failure: Sendable {
        case connection
        case cancelled
        case error(any Error)
    }

    private struct SuspendedEntry {
        let resource: RefreshResource
        let url: URL
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let data: [RefreshResource: Data]
    private let dataByURL: [URL: Data]
    private let failures: [RefreshResource: Failure]
    private let failuresByURL: [URL: Failure]
    private let responseURLByResource: [RefreshResource: URL]
    private let isSuspended: Bool
    private let suspendedURLs: Set<URL>
    private let holdsCancellation: Bool
    private var invocationCounts: [RefreshResource: Int] = [:]
    private var cancellationCounts: [RefreshResource: Int] = [:]
    private var resumedResources: Set<RefreshResource> = []
    private var resumedURLs: Set<URL> = []
    private var releasedCancellations: Set<RefreshResource> = []
    private var requests: [RemoteResourceRequest] = []
    private var files: [URL] = []

    private var suspendedEntries: [UUID: SuspendedEntry] = [:]
    private var cancelledTokens: Set<UUID> = []
    private var invocationWaiters: [RefreshResource: [(target: Int, continuation: CheckedContinuation<Void, Never>)]] = [:]
    private var urlRequestWaiters: [RefreshResource: [(expected: Set<URL>, continuation: CheckedContinuation<Void, Never>)]] = [:]
    private var cancellationWaiters: [RefreshResource: [(target: Int, continuation: CheckedContinuation<Void, Never>)]] = [:]
    private var cancellationHoldContinuations: [RefreshResource: [CheckedContinuation<Void, Never>]] = [:]

    init(
        data: [RefreshResource: Data],
        dataByURL: [URL: Data] = [:],
        failures: [RefreshResource: Failure] = [:],
        failuresByURL: [URL: Failure] = [:],
        responseURLByResource: [RefreshResource: URL] = [:],
        isSuspended: Bool = false,
        suspendedURLs: Set<URL> = [],
        holdsCancellation: Bool = false
    ) {
        self.data = data
        self.dataByURL = dataByURL
        self.failures = failures
        self.failuresByURL = failuresByURL
        self.responseURLByResource = responseURLByResource
        self.isSuspended = isSuspended
        self.suspendedURLs = suspendedURLs
        self.holdsCancellation = holdsCancellation
    }

    func download(_ request: RemoteResourceRequest) async throws -> DownloadedResource {
        let newCount = invocationCounts[request.resource, default: 0] + 1
        invocationCounts[request.resource] = newCount
        requests.append(request)
        notifyInvocationWaiters(for: request.resource, count: newCount)
        notifyURLRequestWaiters(for: request.resource)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FakeRemoteDownloader-\(UUID().uuidString)")
        try Data("partial".utf8).write(to: url, options: .atomic)
        files.append(url)
        do {
            try await waitWhileSuspended(resource: request.resource, url: request.url)
        } catch is CancellationError {
            let newCancelCount = cancellationCounts[request.resource, default: 0] + 1
            cancellationCounts[request.resource] = newCancelCount
            notifyCancellationWaiters(for: request.resource, count: newCancelCount)
            if holdsCancellation, !releasedCancellations.contains(request.resource) {
                await withCheckedContinuation { continuation in
                    cancellationHoldContinuations[request.resource, default: []].append(continuation)
                }
            }
            try? FileManager.default.removeItem(at: url)
            throw CancellationError()
        }
        switch failuresByURL[request.url] ?? failures[request.resource] {
        case .connection:
            try? FileManager.default.removeItem(at: url)
            throw LeakyDownloadError(
                description: "could not load \(request.url.absoluteString) token=secret"
            )
        case .cancelled:
            try? FileManager.default.removeItem(at: url)
            throw RemoteDownloadError.cancelled
        case let .error(injected):
            try? FileManager.default.removeItem(at: url)
            throw injected
        case nil:
            break
        }
        guard let payload = dataByURL[request.url] ?? data[request.resource] else {
            try? FileManager.default.removeItem(at: url)
            throw URLError(.resourceUnavailable)
        }
        try payload.write(to: url, options: .atomic)
        return DownloadedResource(
            temporaryFileURL: url,
            byteCount: Int64(payload.count),
            responseURL: responseURLByResource[request.resource] ?? request.url
        )
    }

    func invocationCount(for resource: RefreshResource) -> Int {
        invocationCounts[resource, default: 0]
    }

    func cancellationCount(for resource: RefreshResource) -> Int {
        cancellationCounts[resource, default: 0]
    }

    func waitForInvocation(resource: RefreshResource, count: Int) async {
        if invocationCounts[resource, default: 0] >= count { return }
        await withCheckedContinuation { continuation in
            invocationWaiters[resource, default: []].append((count, continuation))
        }
    }

    func waitForRequestedURLs(resource: RefreshResource, containing expected: Set<URL>) async {
        let current = Set(requestedURLs(for: resource))
        if expected.isSubset(of: current) { return }
        await withCheckedContinuation { continuation in
            urlRequestWaiters[resource, default: []].append((expected, continuation))
        }
    }

    func waitForCancellation(resource: RefreshResource, count: Int) async {
        if cancellationCounts[resource, default: 0] >= count { return }
        await withCheckedContinuation { continuation in
            cancellationWaiters[resource, default: []].append((count, continuation))
        }
    }

    func resume(_ resource: RefreshResource) {
        resumedResources.insert(resource)
        let matching = suspendedEntries.filter { $0.value.resource == resource }
        for (token, entry) in matching {
            suspendedEntries.removeValue(forKey: token)
            entry.continuation.resume()
        }
    }

    func resume(url: URL) {
        resumedURLs.insert(url)
        let matching = suspendedEntries.filter { $0.value.url == url }
        for (token, entry) in matching {
            suspendedEntries.removeValue(forKey: token)
            entry.continuation.resume()
        }
    }

    func releaseCancellation(_ resource: RefreshResource) {
        releasedCancellations.insert(resource)
        let waiting = cancellationHoldContinuations.removeValue(forKey: resource) ?? []
        for continuation in waiting {
            continuation.resume()
        }
    }

    func requestedURLs(for resource: RefreshResource) -> [URL] {
        requests.filter { $0.resource == resource }.map(\.url)
    }

    func producedFiles() -> [URL] {
        files
    }

    private func waitWhileSuspended(resource: RefreshResource, url: URL) async throws {
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled || cancelledTokens.remove(token) != nil {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let blockedByResource = isSuspended && !resumedResources.contains(resource)
                let blockedByURL = suspendedURLs.contains(url) && !resumedURLs.contains(url)
                guard blockedByResource || blockedByURL else {
                    continuation.resume()
                    return
                }
                suspendedEntries[token] = SuspendedEntry(
                    resource: resource,
                    url: url,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { await self.cancelSuspendedDownload(token: token) }
        }
    }

    private func cancelSuspendedDownload(token: UUID) {
        if let entry = suspendedEntries.removeValue(forKey: token) {
            entry.continuation.resume(throwing: CancellationError())
        } else {
            cancelledTokens.insert(token)
        }
    }

    private func notifyInvocationWaiters(for resource: RefreshResource, count: Int) {
        guard var waiters = invocationWaiters[resource] else { return }
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if count >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
        invocationWaiters[resource] = waiters.isEmpty ? nil : waiters
    }

    private func notifyURLRequestWaiters(for resource: RefreshResource) {
        guard var waiters = urlRequestWaiters[resource] else { return }
        let current = Set(requestedURLs(for: resource))
        var remaining: [(expected: Set<URL>, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if waiter.expected.isSubset(of: current) {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
        urlRequestWaiters[resource] = waiters.isEmpty ? nil : waiters
    }

    private func notifyCancellationWaiters(for resource: RefreshResource, count: Int) {
        guard var waiters = cancellationWaiters[resource] else { return }
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if count >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
        cancellationWaiters[resource] = waiters.isEmpty ? nil : waiters
    }
}

actor OutcomeProbe {
    private(set) var value: [RefreshOutcome]?
    private var waiters: [CheckedContinuation<[RefreshOutcome], Never>] = []

    func record(_ outcomes: [RefreshOutcome]) {
        value = outcomes
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(returning: outcomes)
        }
    }

    func waitUntilRecorded() async -> [RefreshOutcome] {
        if let value { return value }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

actor PersistedOutcomeProbe {
    struct Record: Sendable {
        let outcome: RefreshOutcome
        let observedStatus: RefreshState?
    }

    private(set) var records: [Record] = []
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func record(outcome: RefreshOutcome, observedStatus: RefreshState?) {
        records.append(Record(outcome: outcome, observedStatus: observedStatus))
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if records.count >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }

    func waitUntilCount(_ expected: Int) async {
        if records.count >= expected { return }
        await withCheckedContinuation { continuation in
            waiters.append((expected, continuation))
        }
    }
}

actor PersistedRefreshStartProbe {
    struct Record: Sendable {
        let profileID: UUID
        let resource: RefreshResource
        let status: RefreshState?
    }

    private(set) var value: Record?
    private var waiters: [CheckedContinuation<Record, Never>] = []

    func save(profileID: UUID, resource: RefreshResource, status: RefreshState?) {
        let record = Record(profileID: profileID, resource: resource, status: status)
        value = record
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(returning: record)
        }
    }

    func waitUntilRecorded() async -> Record {
        if let value { return value }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

struct LeakyDownloadError: Error, CustomStringConvertible, Sendable {
    let description: String
}

extension RepositorySpy.Event {
    var resource: RefreshResource? {
        switch self {
        case .installPlaylist:
            .playlist
        case .installEPG:
            .epg
        case let .attempt(_, resource),
             let .success(_, resource),
             let .failure(_, resource, _):
            resource
        }
    }
}
