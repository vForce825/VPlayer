// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import XCTest
@testable import VPlayerCore

final class CommittedLibrarySnapshotTests: XCTestCase {
    private let profileA = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let profileB = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!

    func testEqualSnapshotsReturnNilForBothChangeAndDataChange() {
        let base = makeSnapshot(profiles: [profileA: makeProfile(id: profileA)])
        let renumbered = base.numbered(42)

        XCTAssertEqual(renumbered.revision, 42)
        XCTAssertNil(base.change(since: base))
        XCTAssertNil(base.dataChange(since: base))
        XCTAssertNil(renumbered.change(since: base))
        XCTAssertNil(renumbered.dataChange(since: base))
    }

    func testUpdatedAtOnlyChangeReturnsBothResourcesForChangeAndNilForDataChange() {
        let before = makeSnapshot(profiles: [
            profileA: makeProfile(id: profileA, updatedAt: Date(timeIntervalSince1970: 100))
        ])
        let after = makeSnapshot(profiles: [
            profileA: makeProfile(id: profileA, updatedAt: Date(timeIntervalSince1970: 200))
        ])

        XCTAssertEqual(after.change(since: before), .refreshes([profileA: [.playlist, .epg]]))
        XCTAssertNil(after.dataChange(since: before))
    }

    func testStatusOnlyResourceChangesTriggerChangeButAreIgnoredByDataChange() {
        let playlistSnap = UUID(uuidString: "11111111-0000-0000-0000-000000000001")!
        let epgSnap = UUID(uuidString: "22222222-0000-0000-0000-000000000001")!
        let before = makeSnapshot(profiles: [
            profileA: makeProfile(
                id: profileA,
                playlistSnapshotID: playlistSnap,
                epgSnapshotID: epgSnap,
                m3uState: "succeeded",
                epgState: "succeeded",
                updatedAt: Date(timeIntervalSince1970: 100)
            )
        ])

        let playlistStatusOnly = makeSnapshot(profiles: [
            profileA: makeProfile(
                id: profileA,
                playlistSnapshotID: playlistSnap,
                epgSnapshotID: epgSnap,
                m3uState: "failed",
                m3uError: "timeout",
                m3uFailures: 1,
                epgState: "succeeded",
                updatedAt: Date(timeIntervalSince1970: 105)
            )
        ])
        XCTAssertEqual(playlistStatusOnly.change(since: before), .refreshes([profileA: [.playlist]]))
        XCTAssertNil(playlistStatusOnly.dataChange(since: before))

        let epgStatusOnly = makeSnapshot(profiles: [
            profileA: makeProfile(
                id: profileA,
                playlistSnapshotID: playlistSnap,
                epgSnapshotID: epgSnap,
                m3uState: "succeeded",
                epgState: "refreshing",
                updatedAt: Date(timeIntervalSince1970: 110)
            )
        ])
        XCTAssertEqual(epgStatusOnly.change(since: before), .refreshes([profileA: [.epg]]))
        XCTAssertNil(epgStatusOnly.dataChange(since: before))
    }

    func testSnapshotPointerChangesProducePerProfileResourceRefreshesForBothChangeAndDataChange() {
        let oldPlaylistA = UUID(uuidString: "11111111-0000-0000-0000-000000000001")!
        let newPlaylistA = UUID(uuidString: "11111111-0000-0000-0000-000000000002")!
        let oldEPGB = UUID(uuidString: "22222222-0000-0000-0000-000000000001")!
        let newEPGB = UUID(uuidString: "22222222-0000-0000-0000-000000000002")!

        let before = makeSnapshot(profiles: [
            profileA: makeProfile(id: profileA, playlistSnapshotID: oldPlaylistA),
            profileB: makeProfile(id: profileB, epgSnapshotID: oldEPGB),
        ])
        let after = makeSnapshot(profiles: [
            profileA: makeProfile(id: profileA, playlistSnapshotID: newPlaylistA),
            profileB: makeProfile(id: profileB, epgSnapshotID: newEPGB),
        ])

        let expected: CommittedLibraryChange = .refreshes([
            profileA: [.playlist],
            profileB: [.epg],
        ])
        XCTAssertEqual(after.change(since: before), expected)
        XCTAssertEqual(after.dataChange(since: before), expected)
    }

    func testStateMappingProfileMembershipAndConfigurationChangesReturnFull() {
        let baseProfile = makeProfile(id: profileA)
        let base = makeSnapshot(
            profiles: [profileA: baseProfile],
            activeProfileID: profileA,
            mappings: [CommittedLibrarySnapshot.MappingKey(profileID: profileA, channelID: "ch-1"): "epg-1"]
        )

        let changedActiveState = makeSnapshot(
            profiles: [profileA: baseProfile],
            activeProfileID: nil,
            mappings: base.mappings
        )
        XCTAssertEqual(changedActiveState.change(since: base), .full)
        XCTAssertEqual(changedActiveState.dataChange(since: base), .full)

        let changedMapping = makeSnapshot(
            profiles: [profileA: baseProfile],
            activeProfileID: profileA,
            mappings: [CommittedLibrarySnapshot.MappingKey(profileID: profileA, channelID: "ch-1"): "epg-2"]
        )
        XCTAssertEqual(changedMapping.change(since: base), .full)
        XCTAssertEqual(changedMapping.dataChange(since: base), .full)

        let addedProfile = makeSnapshot(
            profiles: [profileA: baseProfile, profileB: makeProfile(id: profileB)],
            activeProfileID: profileA,
            mappings: base.mappings
        )
        XCTAssertEqual(addedProfile.change(since: base), .full)
        XCTAssertEqual(addedProfile.dataChange(since: base), .full)
        XCTAssertEqual(base.change(since: addedProfile), .full)
        XCTAssertEqual(base.dataChange(since: addedProfile), .full)

        let editedConfig = makeSnapshot(
            profiles: [profileA: makeProfile(id: profileA, name: "Renamed")],
            activeProfileID: profileA,
            mappings: base.mappings
        )
        XCTAssertEqual(editedConfig.change(since: base), .full)
        XCTAssertEqual(editedConfig.dataChange(since: base), .full)
    }

    func testNegativePersistedFailureCountsClampToZeroInSnapshotProfile() {
        let record = SourceProfileRecord(
            id: profileA,
            name: "Home",
            m3uURLString: "https://example.test/list.m3u",
            epgURLString: "https://example.test/guide.xml",
            m3uRefreshIntervalRaw: RefreshInterval.hourly.rawValue,
            epgRefreshIntervalRaw: RefreshInterval.daily.rawValue,
            createdAt: Date(timeIntervalSince1970: 10),
            updatedAt: Date(timeIntervalSince1970: 20)
        )
        record.m3uFailureCount = -5
        record.epgFailureCount = -1

        let profile = CommittedLibrarySnapshot.Profile(record)
        XCTAssertEqual(profile.playlist.failureCount, 0)
        XCTAssertEqual(profile.epg.failureCount, 0)
    }

    private func makeSnapshot(
        profiles: [UUID: CommittedLibrarySnapshot.Profile],
        activeProfileID: UUID? = nil,
        mappings: [CommittedLibrarySnapshot.MappingKey: String] = [:]
    ) -> CommittedLibrarySnapshot {
        CommittedLibrarySnapshot(
            profiles: profiles,
            states: ["app": CommittedLibrarySnapshot.State(activeProfileID: activeProfileID)],
            mappings: mappings
        )
    }

    private func makeProfile(
        id: UUID,
        name: String = "Home",
        playlistSnapshotID: UUID? = nil,
        epgSnapshotID: UUID? = nil,
        m3uState: String = "never",
        m3uError: String? = nil,
        m3uFailures: Int = 0,
        epgState: String = "never",
        updatedAt: Date = Date(timeIntervalSince1970: 100)
    ) -> CommittedLibrarySnapshot.Profile {
        let record = SourceProfileRecord(
            id: id,
            name: name,
            m3uURLString: "https://example.test/list.m3u",
            epgURLString: "https://example.test/guide.xml",
            m3uRefreshIntervalRaw: RefreshInterval.sixHours.rawValue,
            epgRefreshIntervalRaw: RefreshInterval.daily.rawValue,
            createdAt: Date(timeIntervalSince1970: 10),
            updatedAt: updatedAt
        )
        record.playlistSnapshotID = playlistSnapshotID
        record.epgSnapshotID = epgSnapshotID
        record.m3uStateRaw = m3uState
        record.m3uErrorSummary = m3uError
        record.m3uFailureCount = m3uFailures
        record.epgStateRaw = epgState
        return CommittedLibrarySnapshot.Profile(record)
    }
}
