import XCTest
@testable import ConfigBox

final class ProtectionOverrideIndicatorTests: XCTestCase {
    private final class MockPreferencesBackend: ProtectionOverrideIndicator.PreferencesBackend {
        struct EntryKey: Hashable {
            let domain: String
            let currentHost: Bool
            let key: String
        }

        var values: [EntryKey: Any] = [:]
        var failSync = false

        func copyValue(key: String, domain: String, currentHost: Bool) -> Any? {
            values[EntryKey(domain: domain, currentHost: currentHost, key: key)]
        }

        func setValue(_ value: Any?, key: String, domain: String, currentHost: Bool) {
            let entry = EntryKey(domain: domain, currentHost: currentHost, key: key)
            if let value { values[entry] = value } else { values.removeValue(forKey: entry) }
        }

        func synchronize(domain: String, currentHost: Bool) -> Bool {
            !failSync
        }
    }

    func testSupportedVersionStartsAtMacOS27_3() {
        XCTAssertFalse(ProtectionOverrideIndicator.isSupported(version: .init(majorVersion: 26, minorVersion: 9, patchVersion: 0)))
        XCTAssertFalse(ProtectionOverrideIndicator.isSupported(version: .init(majorVersion: 27, minorVersion: 2, patchVersion: 9)))
        XCTAssertTrue(ProtectionOverrideIndicator.isSupported(version: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0)))
        XCTAssertTrue(ProtectionOverrideIndicator.isSupported(version: .init(majorVersion: 27, minorVersion: 3, patchVersion: 1)))
        XCTAssertTrue(ProtectionOverrideIndicator.isSupported(version: .init(majorVersion: 28, minorVersion: 0, patchVersion: 0)))
    }

    func testSetHiddenPreservesOtherAuthorizationRecordsAndUsesBoolFalse() {
        let backend = MockPreferencesBackend()
        backend.setValue(
            ["com.apple.MediaRemoteUIService": false],
            key: ProtectionOverrideIndicator.appAuthorizationRecordsKey,
            domain: ProtectionOverrideIndicator.liveActivitiesDomain,
            currentHost: false
        )

        XCTAssertFalse(ProtectionOverrideIndicator.isHidden(using: backend))
        XCTAssertTrue(ProtectionOverrideIndicator.setHidden(true, using: backend))
        XCTAssertTrue(ProtectionOverrideIndicator.isHidden(using: backend))

        let records = backend.copyValue(
            key: ProtectionOverrideIndicator.appAuthorizationRecordsKey,
            domain: ProtectionOverrideIndicator.liveActivitiesDomain,
            currentHost: false
        ) as? [String: Any]
        XCTAssertEqual(records?["com.apple.MediaRemoteUIService"] as? Bool, false)
        XCTAssertEqual(records?[ProtectionOverrideIndicator.agentBundleID] as? Bool, false)
        XCTAssertEqual(
            backend.copyValue(
                key: ProtectionOverrideIndicator.statusItemVisibleKey,
                domain: ProtectionOverrideIndicator.agentBundleID,
                currentHost: true
            ) as? Bool,
            false
        )

        XCTAssertTrue(ProtectionOverrideIndicator.setHidden(false, using: backend))
        XCTAssertFalse(ProtectionOverrideIndicator.isHidden(using: backend))

        let restored = backend.copyValue(
            key: ProtectionOverrideIndicator.appAuthorizationRecordsKey,
            domain: ProtectionOverrideIndicator.liveActivitiesDomain,
            currentHost: false
        ) as? [String: Any]
        XCTAssertEqual(restored?["com.apple.MediaRemoteUIService"] as? Bool, false)
        XCTAssertNil(restored?[ProtectionOverrideIndicator.agentBundleID])
        XCTAssertNil(
            backend.copyValue(
                key: ProtectionOverrideIndicator.statusItemVisibleKey,
                domain: ProtectionOverrideIndicator.agentBundleID,
                currentHost: true
            )
        )
    }

    func testIsHiddenRequiresBothPreferencesAndAcceptsIntegerZero() {
        let backend = MockPreferencesBackend()
        backend.setValue(
            [ProtectionOverrideIndicator.agentBundleID: 0],
            key: ProtectionOverrideIndicator.appAuthorizationRecordsKey,
            domain: ProtectionOverrideIndicator.liveActivitiesDomain,
            currentHost: false
        )
        XCTAssertFalse(ProtectionOverrideIndicator.isHidden(using: backend))

        backend.setValue(
            0,
            key: ProtectionOverrideIndicator.statusItemVisibleKey,
            domain: ProtectionOverrideIndicator.agentBundleID,
            currentHost: true
        )
        XCTAssertTrue(ProtectionOverrideIndicator.isHidden(using: backend))
    }

    func testSetHiddenReturnsFalseWhenSynchronizeFails() {
        let backend = MockPreferencesBackend()
        backend.failSync = true
        XCTAssertFalse(ProtectionOverrideIndicator.setHidden(true, using: backend))
    }

    func testTrackedEntriesParsesEmptyAndRejectsOddCount() throws {
        XCTAssertTrue(try ProtectionOverrideIndicator.trackedEntries(from: nil).isEmpty)

        let oddData = try PropertyListSerialization.data(fromPropertyList: ["only-one"], format: .binary, options: 0)
        XCTAssertThrowsError(try ProtectionOverrideIndicator.trackedEntries(from: oddData))
    }

    func testSetAgentAllowedInsertsWhenMissingAndPreservesOtherApps() throws {
        let otherKey: [String: Any] = ["bundle": ["_0": "com.example.Other"]]
        let otherVal: [String: Any] = ["isAllowed": true, "extraField": "keep"]
        let initial: [Any] = [otherKey, otherVal]

        let raw = try PropertyListSerialization.data(fromPropertyList: initial, format: .binary, options: 0)
        let parsed = try ProtectionOverrideIndicator.trackedEntries(from: raw)
        let updated = try XCTUnwrap(ProtectionOverrideIndicator.setAgentAllowed(false, in: parsed, target: ProtectionOverrideIndicator.agentBundleID))

        XCTAssertEqual(updated.count, 4)
        XCTAssertEqual(ProtectionOverrideIndicator.isAgentAllowed(in: updated, target: ProtectionOverrideIndicator.agentBundleID), false)
        XCTAssertEqual(ProtectionOverrideIndicator.isAgentAllowed(in: updated, target: "com.example.Other"), true)
        XCTAssertEqual((updated[3] as? [String: Any])?["extraField"] as? String, "keep")
    }

    func testSetAgentAllowedUpdatesAllDuplicatesAndDetectsMixedState() throws {
        let axKey: [String: Any] = ["bundle": ["_0": ProtectionOverrideIndicator.agentBundleID]]
        let entries: [Any] = [
            axKey, ["isAllowed": true, "keep": 1],
            axKey, ["isAllowed": false, "keep": 2],
        ]

        XCTAssertNil(ProtectionOverrideIndicator.isAgentAllowed(in: entries, target: ProtectionOverrideIndicator.agentBundleID))

        let updated = try XCTUnwrap(ProtectionOverrideIndicator.setAgentAllowed(false, in: entries, target: ProtectionOverrideIndicator.agentBundleID))
        XCTAssertEqual(ProtectionOverrideIndicator.isAgentAllowed(in: updated, target: ProtectionOverrideIndicator.agentBundleID), false)
        XCTAssertEqual((updated[1] as? [String: Any])?["keep"] as? Int, 1)
        XCTAssertEqual((updated[3] as? [String: Any])?["keep"] as? Int, 2)
    }
}
