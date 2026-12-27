import XCTest
@testable import ConfigBox

final class ProfilesTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigBoxProfilesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testInitializesWithDefaultProfilePointingToConfigJSON() throws {
        let store = ConfigStore(baseDirectory: tempDir)
        XCTAssertEqual(store.profiles.count, 1)
        XCTAssertTrue(store.activeProfile.isDefault)
        XCTAssertEqual(store.fileURL.lastPathComponent, "config.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("config.json").path))
    }

    func testPreservesExistingConfigJSONAndIsolatesNewProfiles() throws {
        let configURL = tempDir.appendingPathComponent("config.json")
        var legacy = Config.sample
        legacy.general.swipeThreshold = 0.33
        let data = try JSONEncoder().encode(legacy)
        try data.write(to: configURL, options: .atomic)

        let store = ConfigStore(baseDirectory: tempDir)
        XCTAssertEqual(store.config.general.swipeThreshold, 0.33)
        let defaultID = store.activeProfileID

        let work = try store.createProfile(name: "  Work  ", source: .current, switchToNew: true)
        XCTAssertEqual(work.name, "Work")
        XCTAssertEqual(store.activeProfileID, work.id)
        XCTAssertEqual(store.config.general.swipeThreshold, 0.33)
        XCTAssertEqual(store.fileURL.deletingLastPathComponent().lastPathComponent, "profiles")

        // Edit the new profile and switch back: pending edits must flush to Work and not leak into Default.
        store.config.general.swipeThreshold = 0.55
        try store.switchProfile(to: defaultID)
        XCTAssertEqual(store.config.general.swipeThreshold, 0.33)

        // Reloading from disk keeps both profiles and the active selection.
        let reloaded = ConfigStore(baseDirectory: tempDir)
        XCTAssertEqual(reloaded.profiles.count, 2)
        XCTAssertEqual(reloaded.activeProfileID, defaultID)
        try reloaded.switchProfile(to: work.id)
        XCTAssertEqual(reloaded.config.general.swipeThreshold, 0.55)
    }

    func testSampleProfileStartsFromSampleDefaults() throws {
        let store = ConfigStore(baseDirectory: tempDir)
        store.config.general.swipeThreshold = 0.42
        store.saveNow()

        let fresh = try store.createProfile(name: "Clean", source: .sample, switchToNew: true)
        XCTAssertEqual(store.activeProfileID, fresh.id)
        XCTAssertEqual(store.config.general.swipeThreshold, Config.sample.general.swipeThreshold)
    }

    func testRenameDuplicateAndDeleteRules() throws {
        let store = ConfigStore(baseDirectory: tempDir)
        let defaultID = store.activeProfileID

        XCTAssertThrowsError(try store.createProfile(name: "   "))
        XCTAssertThrowsError(try store.renameProfile(defaultID, to: "  "))
        XCTAssertThrowsError(try store.deleteProfile(defaultID))

        try store.renameProfile(defaultID, to: "Home")
        XCTAssertEqual(store.activeProfile.name, "Home")

        let copy = try store.duplicateProfile(defaultID)
        XCTAssertEqual(store.profiles.count, 2)
        XCTAssertFalse(copy.isDefault)
        let copyURL = tempDir.appendingPathComponent("profiles/\(copy.id.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyURL.path))

        // Deleting the active profile switches cleanly to another profile and removes its file.
        try store.switchProfile(to: copy.id)
        try store.deleteProfile(copy.id)
        XCTAssertEqual(store.profiles.count, 1)
        XCTAssertEqual(store.activeProfileID, defaultID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copyURL.path))
    }

    func testCorruptManifestFallsBackToDefaultProfile() throws {
        try Data("not-json".utf8).write(to: tempDir.appendingPathComponent("profiles.json"))
        let store = ConfigStore(baseDirectory: tempDir)
        XCTAssertEqual(store.profiles.count, 1)
        XCTAssertTrue(store.activeProfile.isDefault)
    }

    func testMissingActiveIDInManifestFallsBackToFirstProfile() throws {
        let p = ProfileInfo(id: UUID(), name: "Only")
        let manifest = ProfileManifest(activeID: UUID(), profiles: [p])
        try JSONEncoder().encode(manifest).write(to: tempDir.appendingPathComponent("profiles.json"))

        let store = ConfigStore(baseDirectory: tempDir)
        XCTAssertEqual(store.activeProfileID, p.id)
    }

    func testSwitchToNextProfileCyclesAndWraps() throws {
        let store = ConfigStore(baseDirectory: tempDir)
        let first = store.activeProfileID
        try store.switchToNextProfile()
        XCTAssertEqual(store.activeProfileID, first)

        let second = try store.createProfile(name: "Second", source: .sample, switchToNew: false).id
        let third = try store.createProfile(name: "Third", source: .sample, switchToNew: false).id

        try store.switchToNextProfile()
        XCTAssertEqual(store.activeProfileID, second)
        try store.switchToNextProfile()
        XCTAssertEqual(store.activeProfileID, third)
        try store.switchToNextProfile()
        XCTAssertEqual(store.activeProfileID, first)
    }

    func testProfileActionsRoundTripJSON() throws {
        let id = UUID()
        for action in [Action.switchProfile(id), Action.nextProfile] {
            let data = try JSONEncoder().encode(action)
            let decoded = try JSONDecoder().decode(Action.self, from: data)
            XCTAssertEqual(decoded, action)
        }
    }
}
