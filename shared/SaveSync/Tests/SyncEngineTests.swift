import XCTest
@testable import SaveSync

/// Two simulated devices with real folders and one shared store.
final class SyncEngineTests: XCTestCase {
    private var root: URL!
    private var phone: Device!
    private var pad: Device!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("savesync-\(UUID().uuidString)")
        phone = try Device("iPhone", root)
        pad = try Device("iPad", root)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    // MARK: - Normal exchange

    func testExchangeInBothDirections() throws {
        try phone.save("file0", "one")
        XCTAssertEqual(try phone.check().outcome, .current)
        try pad.pull()
        XCTAssertEqual(try pad.files(), ["save/file0": "one"])
        XCTAssertEqual(try phone.check().outcome, .current)

        try pad.save("file0", "two")
        try pad.save("undertale.ini", "ini")
        XCTAssertEqual(try pad.check().outcome, .current)
        try phone.pull()
        XCTAssertEqual(try phone.files(), ["save/file0": "two", "save/undertale.ini": "ini"])
        XCTAssertEqual(phone.engine.backups.all().map { $0.files["save/file0"] }, [Data("one".utf8)])
        XCTAssertEqual(try pad.check().outcome, .current)
        XCTAssertEqual(try phone.check().outcome, .current)
    }

    func testLocalFilesStayLocal() throws {
        try phone.save("file0", "one")
        try phone.save("config.ini", "phone")
        try pad.save("config.ini", "pad")
        _ = try phone.check()
        try pad.pull()
        XCTAssertEqual(try pad.read("config.ini"), "pad")
        XCTAssertFalse(try pad.check().local.files.keys.contains("save/config.ini"))
    }

    func testCompanionTravelsButIsNotAChange() throws {
        try phone.save("file0", "one")
        try phone.save("seen.json", "a")
        _ = try phone.check()
        try pad.pull()
        XCTAssertEqual(try pad.read("seen.json"), "a")
        try pad.save("seen.json", "b")
        _ = try pad.check()
        try phone.save("file0", "two")
        _ = try phone.check()
        try pad.pull()
        XCTAssertEqual(try pad.read("file0"), "two")
    }

    func testEqualSavesDoNotConflict() throws {
        try phone.save("file0", "same")
        try pad.save("file0", "same")
        XCTAssertEqual(try phone.check().outcome, .current)
        XCTAssertEqual(try pad.check().outcome, .current)
        XCTAssertEqual(try phone.check().outcome, .current)
        try phone.save("file0", "next")
        _ = try phone.check()
        try pad.pull()
        XCTAssertEqual(try pad.read("file0"), "next")
    }

    // MARK: - Conflicts

    func testBothChangedAsksAndKeepsTheOtherSet() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try pad.pull()
        try phone.save("file0", "phone")
        try pad.save("file0", "pad")
        _ = try phone.check()
        let report = try pad.check()
        let sets = try XCTUnwrap(report.choices)
        XCTAssertEqual(sets.map(\.deviceName), ["iPad", "iPhone"])
        XCTAssertEqual(try pad.read("file0"), "pad", "A check must not change saves")
        XCTAssertNotNil(try phone.check().choices, "The other device also sees the conflict")

        try pad.engine.use(sets[1], from: report)
        XCTAssertEqual(try pad.read("file0"), "phone")
        XCTAssertEqual(pad.engine.backups.all().first?.files["save/file0"], Data("pad".utf8))
        XCTAssertEqual(try pad.check().outcome, .current)
        XCTAssertEqual(try phone.check().outcome, .current, "One answer solves the conflict on both devices")
    }

    func testKeepingTheLocalSetReplacesTheOtherOne() throws {
        try phone.save("file0", "phone")
        try pad.save("file0", "pad")
        _ = try phone.check()
        let report = try pad.check()
        try pad.engine.use(try XCTUnwrap(report.choices)[0], from: report)
        XCTAssertEqual(pad.engine.backups.all().first?.files["save/file0"], Data("phone".utf8))
        XCTAssertEqual(try pad.check().outcome, .current)
        try phone.pull()
        XCTAssertEqual(try phone.read("file0"), "pad")
        XCTAssertEqual(phone.engine.backups.all().first?.files["save/file0"], Data("phone".utf8))
    }

    func testDifferentAnswersOnBothDevicesAskAgain() throws {
        try phone.save("file0", "phone")
        try pad.save("file0", "pad")
        _ = try phone.check()
        let onPad = try pad.check(), onPhone = try phone.check()
        try pad.engine.use(try XCTUnwrap(onPad.choices)[0], from: onPad)
        try phone.engine.use(try XCTUnwrap(onPhone.choices)[0], from: onPhone)
        _ = try pad.check()
        XCTAssertNotNil(try phone.check().choices)
    }

    func testThreeDevices() throws {
        let third = try Device("Third", root)
        try phone.save("file0", "phone")
        try pad.save("file0", "pad")
        _ = try phone.check()
        _ = try pad.check()
        let report = try third.check()
        let sets = try XCTUnwrap(report.choices)
        XCTAssertEqual(Set(sets.map(\.deviceName)), ["iPhone", "iPad"])
        try third.engine.use(sets[0], from: report)
        _ = try third.check()
        XCTAssertNil(try phone.check().choices)
        XCTAssertNil(try pad.check().choices)
    }

    func testEqualSetsShowTheNewestName() throws {
        let third = try Device("Third", root)
        try phone.save("file0", "a")
        _ = try phone.check()
        try pad.pull()
        for text in ["b", "a"] {
            try pad.save("file0", text)
            _ = try pad.check()
        }
        try third.save("file0", "third")
        XCTAssertEqual(try XCTUnwrap(third.check().choices).map(\.deviceName), ["Third", "iPad"])
    }

    // MARK: - First sync

    func testFreshDeviceNeverReplacesProgress() throws {
        try pad.save("undertale.ini", "fresh")
        XCTAssertEqual(try pad.check().outcome, .current)
        XCTAssertEqual(try pad.stored().count, 0, "A fresh game is not uploaded")
        try phone.save("file0", "one")
        XCTAssertEqual(try phone.check().outcome, .current)
        try pad.pull()
        XCTAssertEqual(try pad.files(), ["save/file0": "one"])
        XCTAssertEqual(pad.engine.backups.all().count, 1)
    }

    func testProgressOnBothDevicesIsAConflict() throws {
        try phone.save("file0", "phone")
        try pad.save("file0", "pad")
        _ = try phone.check()
        XCTAssertNotNil(try pad.check().choices)
    }

    func testReinstalledAppGetsItsSavesBack() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try FileManager.default.removeItem(at: phone.home)
        phone = try Device("iPhone", root)
        try phone.pull()
        XCTAssertEqual(try phone.read("file0"), "one")
    }

    // MARK: - Missing files

    func testMissingAndDamagedFilesAreNotDeletions() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try pad.pull()
        for url in try pad.stored() {
            let data = try Data(contentsOf: url)
            try data.prefix(data.count / 2).write(to: url)
        }
        let report = try pad.check()
        XCTAssertEqual(report.outcome, .current)
        XCTAssertEqual(report.waiting, 2)
        XCTAssertEqual(try pad.read("file0"), "one")
        XCTAssertEqual(try pad.check().waiting, 1, "A device replaces its own damaged file")

        for url in try pad.stored() { try FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try pad.check().outcome, .current)
        XCTAssertEqual(try phone.check().outcome, .current)
        XCTAssertEqual(try phone.read("file0"), "one")
        XCTAssertEqual(try pad.stored().count, 2, "Each device uploads its set again")
    }

    func testRemovedSavesComeBack() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try phone.delete("file0")
        try phone.pull()
        XCTAssertEqual(try phone.read("file0"), "one")
    }

    func testNewGameAfterRemovedSavesAsks() throws {
        try phone.save("file0", "long game")
        _ = try phone.check()
        try phone.delete("file0")
        _ = try phone.check() // The player starts without the arriving set.
        try phone.save("undertale.ini", "fresh")
        if case .incoming = try phone.check(playing: true).outcome {} else { XCTFail("The old set must stay the newest") }
        try phone.save("file0", "new game")
        XCTAssertNotNil(try phone.check(playing: true).choices)
    }

    // MARK: - Story changes

    func testGameDeletesOneFile() throws {
        try phone.save("file0", "one")
        try phone.save("file9", "nine")
        _ = try phone.check()
        try pad.pull()
        try phone.delete("file9")
        _ = try phone.check(playing: true)
        try pad.pull()
        XCTAssertEqual(try pad.files(), ["save/file0": "one"])
    }

    func testGameDeletesEverything() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try pad.pull()
        _ = try phone.check(playing: true)
        try phone.delete("file0")
        XCTAssertEqual(try phone.check(playing: true).outcome, .current)
        XCTAssertEqual(try phone.check().outcome, .current, "The old saves must not come back")

        let report = try pad.check()
        let sets = try XCTUnwrap(report.choices, "Ask before progress disappears on the other device")
        try pad.engine.use(sets[1], from: report)
        XCTAssertEqual(try pad.files(), [:])
        XCTAssertEqual(pad.engine.backups.all().first?.files["save/file0"], Data("one".utf8))
        XCTAssertEqual(try phone.check().outcome, .current)
        XCTAssertEqual(try pad.check().outcome, .current)
    }

    // MARK: - Offline, interruptions, and clocks

    func testOfflineProgressOnOneDevice() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try pad.pull()
        pad.store.offline = true
        for text in ["two", "three"] {
            try pad.save("file0", text)
            XCTAssertThrowsError(try pad.check())
        }
        XCTAssertEqual(try phone.check().outcome, .current)
        pad.store.offline = false
        XCTAssertEqual(try pad.check().outcome, .current)
        try phone.pull()
        XCTAssertEqual(try phone.read("file0"), "three")
    }

    func testOfflineProgressOnBothDevicesIsAConflict() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try pad.pull()
        pad.store.offline = true
        try pad.save("file0", "pad")
        XCTAssertThrowsError(try pad.check())
        try phone.save("file0", "phone")
        _ = try phone.check()
        pad.store.offline = false
        XCTAssertNotNil(try pad.check().choices)
    }

    /// Puts a folder in place of a file, so that the copy of that file fails.
    private func block(_ file: String) throws {
        try FileManager.default.createDirectory(at: pad.url(file).appendingPathComponent("x"), withIntermediateDirectories: true)
    }

    private func prepareFailingCopy() throws -> (SaveSet, SyncEngine.Report) {
        for number in 0..<12 { try phone.save("file\(number)", "new \(number)") }
        for number in 0..<6 { try pad.save("file\(number)", "old \(number)") }
        try pad.save("undertale.ini", "old ini")
        _ = try phone.check()
        let report = try pad.check()
        return (try XCTUnwrap(report.choices)[1], report)
    }

    func testFailedCopyPutsTheOldSavesBack() throws {
        let (set, report) = try prepareFailingCopy()
        let old = try pad.files()
        try block("file7")
        XCTAssertThrowsError(try pad.engine.use(set, from: report))
        XCTAssertFalse(pad.engine.isReplacementPending)
        XCTAssertEqual(try pad.files(), old)
        XCTAssertNotNil(try pad.check().choices, "The question comes back")

        try pad.save("file0", "hours later")
        _ = try pad.check()
        try pad.relaunch()
        try pad.engine.finishReplacement()
        XCTAssertEqual(try pad.read("file0"), "hours later")
    }

    /// The app ends in the middle of a copy, and then the disk refuses writes.
    func testPendingCopyBlocksEverythingAndIsFinishedLater() throws {
        let (set, report) = try prepareFailingCopy()
        let old = try pad.engine.folder.read()
        let state = try JSONDecoder().decode(SyncEngine.State.self, from: Data(
            contentsOf: pad.home.appendingPathComponent("Support/state/state.json")))
        var chosen = set
        chosen.version.merge(report.local.version)
        let journal = SyncEngine.Journal(set: chosen, old: old.files, oldSavedAt: old.savedAt, oldState: state)
        try PropertyListEncoder().encode(journal).write(to: pad.engine.journalFile)
        try pad.save("file0", "new 0")
        try pad.save("file1", "played without the sync")
        try pad.delete("undertale.ini")
        let saves = pad.url("file0").deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: saves)

        try pad.relaunch()
        XCTAssertThrowsError(try pad.engine.finishReplacement())
        XCTAssertTrue(pad.engine.isReplacementPending)
        XCTAssertThrowsError(try pad.check())
        XCTAssertThrowsError(try pad.engine.use(set, from: report))
        XCTAssertThrowsError(try pad.engine.restore(set))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: saves)
        try pad.engine.finishReplacement()
        XCTAssertFalse(pad.engine.isReplacementPending)
        XCTAssertEqual(try pad.files(), try phone.files())
        XCTAssertTrue(pad.engine.backups.all().contains { $0.files["save/file1"] == Data("played without the sync".utf8) })
        XCTAssertEqual(try pad.check().outcome, .current)
        XCTAssertEqual(try phone.check().outcome, .current)
    }

    func testStaleAnswerIsRejected() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try pad.pull()
        try phone.save("file0", "two")
        _ = try phone.check()
        let report = try pad.check()
        guard case .incoming(let set) = report.outcome else { return XCTFail("No incoming set") }
        for text in ["x", "one"] {
            try pad.save("file0", text)
            _ = try pad.check()
        }
        XCTAssertThrowsError(try pad.engine.use(set, from: report))
    }

    func testFileFromALaterFormatIsLeftAlone() throws {
        struct Envelope: Codable { var format = 99, checksum = Data(), payload = Data() }
        try phone.save("file0", "one")
        let device = try phone.check().local.device
        let url = phone.store.files.folder.appendingPathComponent("\(device).saveset")
        let later = try PropertyListEncoder().encode(Envelope())
        try later.write(to: url)
        try phone.save("file0", "two")
        XCTAssertEqual(try phone.check().waiting, 1)
        XCTAssertEqual(try Data(contentsOf: url), later)
    }

    func testFailedBackupStopsTheReplacement() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try pad.pull()
        try phone.save("file0", "two")
        _ = try phone.check()
        try Data().write(to: pad.engine.backups.folder)
        XCTAssertThrowsError(try pad.pull())
        XCTAssertEqual(try pad.read("file0"), "one")
    }

    func testSlowClock() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try pad.pull()
        try pad.save("file0", "two", at: Date(timeIntervalSince1970: 0))
        _ = try pad.check()
        try phone.pull()
        XCTAssertEqual(try phone.read("file0"), "two")
    }

    func testSaveDuringAReplacement() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try pad.pull()
        try phone.save("file0", "phone")
        _ = try phone.check()
        let report = try pad.check()
        guard case .incoming(let set) = report.outcome else { return XCTFail("No incoming set") }
        try pad.save("file0", "pad")
        XCTAssertThrowsError(try pad.engine.use(set, from: report))
        XCTAssertEqual(try pad.read("file0"), "pad")
        XCTAssertNotNil(try pad.check().choices)
    }

    // MARK: - Restored devices and backups

    func testOldStateDoesNotHideNewProgress() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        let old = root.appendingPathComponent("old")
        try FileManager.default.copyItem(at: phone.home, to: old)
        try phone.save("file0", "two")
        _ = try phone.check()
        try FileManager.default.removeItem(at: phone.home)
        try FileManager.default.moveItem(at: old, to: phone.home)
        try phone.relaunch()
        try phone.save("file0", "other")
        phone.store.offline = true
        XCTAssertThrowsError(try phone.check())
        phone.store.offline = false
        XCTAssertNotNil(try phone.check().choices)
        XCTAssertTrue(try phone.stored().contains { try SaveSet(encoded: Data(contentsOf: $0)).files["save/file0"] == Data("two".utf8) })
    }

    func testSavesMovedToAnotherDeviceGetANewIdentity() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        let first = try phone.check().local.device
        phone.vendor = "another"
        try phone.relaunch()
        let report = try phone.check()
        XCTAssertNotEqual(report.local.device, first)
        XCTAssertEqual(report.outcome, .current)
    }

    func testRestoredBackupReachesTheOtherDevice() throws {
        try phone.save("file0", "one")
        _ = try phone.check()
        try pad.pull()
        try pad.save("file0", "two")
        _ = try pad.check()
        try phone.pull()
        try phone.engine.restore(phone.engine.backups.all()[0])
        XCTAssertEqual(try phone.read("file0"), "one")
        XCTAssertEqual(phone.engine.backups.all().first?.files["save/file0"], Data("two".utf8))
        XCTAssertEqual(try phone.check().outcome, .current)
        try pad.pull()
        XCTAssertEqual(try pad.read("file0"), "one")
    }

    func testBackupLimitKeepsTheNewest() throws {
        for number in 1...15 {
            try phone.engine.backups.add(SaveSet(device: "d", deviceName: "n", savedAt: .distantPast,
                                                 version: Version(), files: ["save/file0": Data("\(number)".utf8)]))
        }
        let kept = phone.engine.backups.all().map { String(decoding: $0.files["save/file0"]!, as: UTF8.self) }
        XCTAssertEqual(kept, (6...15).reversed().map(String.init))
    }

    func testFailedAttemptsDoNotPushOutBackups() throws {
        try pad.engine.backups.add(SaveSet(device: "d", deviceName: "n", savedAt: .distantPast,
                                           version: Version(), files: ["save/file0": Data("older".utf8)]))
        let (set, _) = try prepareFailingCopy()
        try block("file7")
        for _ in 0..<12 {
            let report = try pad.check()
            XCTAssertThrowsError(try pad.engine.use(set, from: report))
        }
        XCTAssertEqual(pad.engine.backups.all().count, 2)
        XCTAssertEqual(pad.engine.backups.all().last?.files["save/file0"], Data("older".utf8))
    }

    func testFileFromAnEarlierFormatIsReadable() throws {
        struct Envelope: Codable { var format: Int, checksum: Data, payload: Data }
        let set = SaveSet(device: "d", deviceName: "n", savedAt: .distantPast, version: Version(), files: [:])
        var envelope = try PropertyListDecoder().decode(Envelope.self, from: set.encoded())
        envelope.format = SaveSet.format - 1
        XCTAssertEqual(try SaveSet(encoded: PropertyListEncoder().encode(envelope)), set)
    }

    func testPathsOutsideTheSaveFolderAreIgnored() throws {
        try phone.save("file0", "one")
        var version = Version()
        version.bump("evil")
        try phone.store.write(SaveSet(device: "evil", deviceName: "x", savedAt: Date(), version: version, files: [
            "save/file0": Data("two".utf8), "save/../escape": Data(), "/tmp/escape": Data(), "other/file0": Data(),
        ]))
        let report = try phone.check()
        try phone.engine.use(try XCTUnwrap(report.choices)[1], from: report)
        XCTAssertEqual(try phone.files(), ["save/file0": "two"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: phone.home.appendingPathComponent("Documents/escape").path))
    }
}

// MARK: - Helpers

private extension SyncEngine.Report {
    var choices: [SaveSet]? { if case .choice(let sets) = outcome { sets } else { nil } }
}

private final class TestStore: SaveStore {
    struct Offline: Error {}
    let files: FolderStore
    var offline = false

    init(_ folder: URL) { files = FolderStore(folder: folder) }

    func read() throws -> StoreContents {
        if offline { throw Offline() }
        return try files.read()
    }

    func write(_ set: SaveSet) throws {
        if offline { throw Offline() }
        try files.write(set)
    }
}

private final class Device {
    let name: String
    let home: URL
    let store: TestStore
    var vendor: String
    private(set) var engine: SyncEngine!

    init(_ name: String, _ root: URL) throws {
        self.name = name
        vendor = name
        home = root.appendingPathComponent(name)
        store = TestStore(root.appendingPathComponent("store"))
        try relaunch()
    }

    /// Starts again with only the files on disk.
    func relaunch() throws {
        let rules = SaveRules(
            folders: ["save"],
            isSave: { !$0.hasSuffix("config.ini") },
            isCompanion: { $0.hasSuffix("seen.json") },
            hasProgress: { $0.keys.contains("save/file0") },
            describe: { _ in "" })
        engine = try SyncEngine(folder: SaveFolder(root: home.appendingPathComponent("Documents"), rules: rules),
                                support: home.appendingPathComponent("Support"), store: store, deviceName: name, vendor: vendor)
    }

    func url(_ file: String) -> URL { home.appendingPathComponent("Documents/save/\(file)") }

    func save(_ file: String, _ text: String, at date: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url(file).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url(file))
        if let date { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url(file).path) }
    }

    func delete(_ file: String) throws { try FileManager.default.removeItem(at: url(file)) }
    func read(_ file: String) throws -> String { try String(contentsOf: url(file), encoding: .utf8) }
    func files() throws -> [String: String] { try engine.folder.read().files.mapValues { String(decoding: $0, as: UTF8.self) } }
    func check(playing: Bool = false) throws -> SyncEngine.Report { try engine.check(engine.folder.read(), playing: playing) }

    /// Takes a set that only the other device changed.
    func pull() throws {
        let report = try check()
        guard case .incoming(let set) = report.outcome else {
            throw NSError(domain: "No incoming set: \(report.outcome)", code: 0)
        }
        try engine.use(set, from: report)
        XCTAssertEqual(try check().outcome, .current)
    }

    func stored() throws -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: store.files.folder, includingPropertiesForKeys: nil)) ?? [])
    }
}
