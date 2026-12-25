import Foundation

/// The sets that all devices share. Each device writes only its own file, so
/// two devices never overwrite each other.
protocol SaveStore: AnyObject {
    func read() throws -> StoreContents
    func write(_ set: SaveSet) throws
}

struct StoreContents {
    var sets: [SaveSet] = []
    /// The devices whose files are not downloaded, or come from a later version
    /// of the app.
    var waiting: Set<String> = []
    /// The devices whose files no version of the app can read.
    var damaged: Set<String> = []

    mutating func add(device: String, _ read: () throws -> Data) {
        do {
            sets.append(try SaveSet(encoded: read()))
        } catch SaveSet.Unreadable.damaged {
            damaged.insert(device)
        } catch {
            waiting.insert(device)
        }
    }
}

/// Decides which saves are newest, and replaces the local set safely.
///
/// It never uses clocks to decide. It keeps no lock, so call it from one queue.
final class SyncEngine {
    enum Outcome: Equatable {
        /// The local set is the newest one that can be read.
        case current
        /// Another device has newer saves, and this device has no changes of its own.
        case incoming(SaveSet)
        /// The player must choose. The local set comes first if it is a candidate.
        case choice([SaveSet])
    }

    struct Report {
        var outcome: Outcome
        var local: SaveSet
        /// Files in the store that are not readable yet.
        var waiting: Int
    }

    enum Failure: Error {
        /// The local saves changed after the check. Nothing was replaced.
        case localSavesChanged
        case incompleteCopy
        /// A replacement is neither finished nor undone. The game must not start.
        case replacementPending
        /// A replacement failed, and the old saves are back.
        case undone
    }

    /// What this device remembers about its last sync.
    struct State: Codable {
        var device = UUID().uuidString
        /// Detects saves that moved to another device through a transfer.
        var vendor: String?
        var version = Version()
        /// The last version that this device started to upload.
        var uploaded = Version()
        /// The contents that `version` describes.
        var fingerprint: String?
        /// The device on which the player made this progress.
        var madeOn: String?
    }

    /// A decided replacement. It survives an interruption, so the next launch
    /// can finish the copy, or undo it if the copy fails.
    struct Journal: Codable {
        var set: SaveSet
        var old: [String: Data]
        var oldSavedAt: Date
        var oldState: State
    }

    let folder: SaveFolder
    let backups: Backups
    private let store: SaveStore
    private let deviceName: String
    private let vendor: String?
    private let stateFile: URL
    let journalFile: URL
    private var hadFiles = false
    private var rules: SaveRules { folder.rules }

    /// `support` is a private folder of the app, outside Documents.
    init(folder: SaveFolder, support: URL, store: SaveStore, deviceName: String, vendor: String?) throws {
        self.folder = folder
        self.store = store
        self.deviceName = deviceName
        self.vendor = vendor
        backups = Backups(folder: support.appendingPathComponent("backups"))
        // A device restored from a backup must not continue the old counts,
        // because it can lack later changes. Without this folder, it starts as
        // a new device.
        var privateFolder = support.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try privateFolder.setResourceValues(values)
        stateFile = privateFolder.appendingPathComponent("state.json")
        journalFile = privateFolder.appendingPathComponent("pending.plist")
    }

    // MARK: - Check

    /// Records local changes, uploads them, and compares all sets. It never
    /// changes the local saves.
    ///
    /// `playing` tells whether the game is running. A game can delete its own
    /// saves as part of the story. Without a running game, a missing set means
    /// that something else removed it, and this is not a change to share.
    func check(_ snapshot: SaveFolder.Snapshot, playing: Bool) throws -> Report {
        guard !isReplacementPending else { throw Failure.replacementPending }
        var state = try loadState()
        note(snapshot, playing: playing, in: &state)
        try save(state)

        let contents = try store.read()
        let sets = contents.sets
        if let mine = sets.first(where: { $0.device == state.device }), !state.uploaded.covers(mine.version) {
            // This device never uploaded that set, so its state is an old copy.
            // Its next counts would repeat the ones in the store.
            state = newIdentity()
            note(snapshot, playing: playing, in: &state)
        }

        let print = rules.fingerprint(snapshot.files)
        // Sets with equal contents share their history, so they never conflict.
        var groups: [String: SaveSet] = [:]
        for set in sets where set.device != state.device {
            let key = rules.fingerprint(set.files)
            guard let other = groups[key] else {
                groups[key] = set
                continue
            }
            // The player sees the name and the time of the newest one.
            var newest = set.version.isNewer(than: other.version) ? set : other
            newest.version.merge(set.version)
            newest.version.merge(other.version)
            groups[key] = newest
        }
        if let same = groups.removeValue(forKey: print), !same.version.isEmpty {
            if state.fingerprint != print { state.version = Version() }
            state.version.merge(same.version)
            state.fingerprint = print
            state.madeOn = state.madeOn ?? same.deviceName
        }
        try save(state)

        let known = state.fingerprint == print
        let local = SaveSet(device: state.device, deviceName: state.madeOn ?? deviceName, savedAt: snapshot.savedAt,
                            version: known ? state.version : Version(), files: snapshot.files)
        // Upload even during a conflict: the other device must learn about it.
        // If this device's own file is not readable yet, it can hold later
        // changes, so do not overwrite it.
        if !local.version.isEmpty, !contents.waiting.contains(state.device),
           sets.first(where: { $0.device == state.device })?.version != local.version {
            state.uploaded = local.version
            try save(state)
            try store.write(local)
        }

        let candidates = [local] + groups.values.sorted { $0.device < $1.device }
        let newest = candidates.filter { set in !candidates.contains { $0.version.isNewer(than: set.version) } }
        return Report(outcome: outcome(local, newest), local: local, waiting: contents.waiting.count + contents.damaged.count)
    }

    private func outcome(_ local: SaveSet, _ newest: [SaveSet]) -> Outcome {
        if newest == [local] { return .current }
        let others = newest.filter { $0.device != local.device }
        // An unsaved new game has no version, so it cannot be a candidate.
        if local.version.isEmpty || others.count == newest.count {
            if others.count > 1 { return .choice(others) }
            // Another device deleted or restarted the game. Ask before this
            // device loses its progress too.
            if let only = others.first {
                let losesProgress = rules.hasProgress(local.files) && !rules.hasProgress(only.files)
                return losesProgress ? .choice([local, only]) : .incoming(only)
            }
            return .current
        }
        return .choice([local] + others)
    }

    /// Counts a new local change.
    private func note(_ snapshot: SaveFolder.Snapshot, playing: Bool, in state: inout State) {
        let empty = rules.isEmpty(snapshot.files)
        defer { hadFiles = !empty }
        let print = rules.fingerprint(snapshot.files)
        guard print != state.fingerprint else { return }
        if empty, !(playing && hadFiles) {
            // Something outside the game removed the saves. Start as a new
            // device, so that the saves in the store stay the newest.
            if !state.version.isEmpty { state = newIdentity() }
            return
        }
        // A new game without a save must not compete with real progress.
        if state.version.isEmpty, !rules.hasProgress(snapshot.files) { return }
        state.version.bump(state.device)
        state.fingerprint = print
        state.madeOn = deviceName
    }

    // MARK: - Replace

    /// Makes `choice` the newest set, on this device and in the store. Call it
    /// only while the game is stopped, unless `choice` is the local set.
    /// It first backs up every set that the choice replaces.
    func use(_ choice: SaveSet, from report: Report) throws {
        guard !isReplacementPending else { throw Failure.replacementPending }
        var state = try loadState()
        let current = try folder.read()
        let print = rules.fingerprint(current.files)
        // The saves can change and change back, so compare the version too.
        guard print == rules.fingerprint(report.local.files), state.version == report.local.version else {
            throw Failure.localSavesChanged
        }

        var options = [report.local]
        var version = choice.version
        if case .choice(let sets) = report.outcome {
            options += sets
            for set in options { version.merge(set.version) }
            version.bump(state.device)
        }
        let chosen = rules.fingerprint(choice.files)
        var saved: Set<String> = [chosen]
        for set in options where !rules.isEmpty(set.files) && saved.insert(rules.fingerprint(set.files)).inserted {
            try backups.add(set)
        }
        if chosen == print {
            state.version = version
            state.fingerprint = print
            return try save(state)
        }
        try replace(current, state, with: choice, version: version)
    }

    /// Restores a backup as a new change. Call it only while the game is stopped.
    func restore(_ backup: SaveSet) throws {
        guard !isReplacementPending else { throw Failure.replacementPending }
        var state = try loadState()
        let current = try folder.read()
        // Count unrecorded changes first, so that they stay in the history.
        note(current, playing: false, in: &state)
        try save(state)
        if !rules.isEmpty(current.files) {
            try backups.add(SaveSet(device: state.device, deviceName: state.madeOn ?? deviceName,
                                    savedAt: current.savedAt, version: state.version, files: current.files))
        }
        var version = state.version
        version.bump(state.device)
        try replace(current, state, with: backup, version: version)
    }

    private func replace(_ old: SaveFolder.Snapshot, _ oldState: State, with set: SaveSet, version: Version) throws {
        var set = set
        set.version = version
        set.files = set.files.filter { rules.accepts($0.key) }
        let journal = Journal(set: set, old: old.files, oldSavedAt: old.savedAt, oldState: oldState)
        try PropertyListEncoder().encode(journal).write(to: journalFile, options: .atomic)
        try finishReplacement()
    }

    /// True while the save folder can hold a mix of two sets. The game must not
    /// start then.
    var isReplacementPending: Bool { FileManager.default.fileExists(atPath: journalFile.path) }

    /// Finishes a copy that an interruption stopped. Call it before the game
    /// starts, even if the store is not available. If the copy fails, for
    /// example on a full disk, this method puts the old saves back and throws.
    func finishReplacement() throws {
        guard isReplacementPending else { return }
        let data = try Data(contentsOf: journalFile)
        guard let journal = try? PropertyListDecoder().decode(Journal.self, from: data) else {
            // Without a usable journal, this device starts as a new one. The
            // player then chooses between its files and the store.
            try save(newIdentity())
            return try FileManager.default.removeItem(at: journalFile)
        }
        // A build without the sync can run the game before the copy is finished.
        // Keep the progress that neither set contains.
        let current = try folder.read()
        if current.files.contains(where: { journal.old[$0.key] != $0.value && journal.set.files[$0.key] != $0.value }) {
            try backups.add(SaveSet(device: journal.oldState.device, deviceName: deviceName, savedAt: current.savedAt,
                                    version: Version(), files: current.files))
        }
        var state = journal.oldState
        state.version = journal.set.version
        state.fingerprint = rules.fingerprint(journal.set.files)
        state.madeOn = journal.set.deviceName
        do {
            try finish(journal.set.files, journal.set.savedAt, state)
        } catch {
            try finish(journal.old, journal.oldSavedAt, journal.oldState)
            throw Failure.undone
        }
    }

    private func finish(_ files: [String: Data], _ savedAt: Date, _ state: State) throws {
        try folder.write(files, savedAt: savedAt)
        let written = try folder.read().files
        guard rules.fingerprint(written) == rules.fingerprint(files) else { throw Failure.incompleteCopy }
        try save(state)
        hadFiles = !rules.isEmpty(written)
        try FileManager.default.removeItem(at: journalFile)
    }

    // MARK: - State

    private func newIdentity() -> State { State(vendor: vendor) }

    private func loadState() throws -> State {
        guard FileManager.default.fileExists(atPath: stateFile.path) else { return newIdentity() }
        let data = try Data(contentsOf: stateFile)
        guard let state = try? JSONDecoder().decode(State.self, from: data), state.vendor == vendor else {
            return newIdentity()
        }
        return state
    }

    private func save(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
    }
}

/// Copies of replaced sets. The names are numbers, because a clock can be wrong.
struct Backups {
    static let limit = 10
    let folder: URL

    private func files() -> [(number: Int, url: URL)] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { url in Int(url.deletingPathExtension().lastPathComponent).map { ($0, url) } }
            .sorted { $0.number > $1.number }
    }

    func add(_ set: SaveSet) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = files()
        let name = "\((old.first?.number ?? 0) + 1).\(SaveSet.fileExtension)"
        try set.encoded().write(to: folder.appendingPathComponent(name), options: .atomic)
        // A repeated attempt must not push out older sets, so keep equal sets once.
        let different = old.filter { (try? SaveSet(encoded: Data(contentsOf: $0.url)))?.files != set.files }
        let kept = Set(different.prefix(Self.limit - 1).map(\.number))
        for file in old where !kept.contains(file.number) { try? FileManager.default.removeItem(at: file.url) }
    }

    /// The newest backup comes first.
    func all() -> [SaveSet] {
        files().compactMap { try? SaveSet(encoded: Data(contentsOf: $0.url)) }
    }
}

/// Keeps the sets in a plain folder. The tests use it, also in the Simulator.
final class FolderStore: SaveStore {
    let folder: URL

    init(folder: URL) { self.folder = folder }

    func read() throws -> StoreContents {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var contents = StoreContents()
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where url.pathExtension == SaveSet.fileExtension {
            contents.add(device: url.deletingPathExtension().lastPathComponent) { try Data(contentsOf: url) }
        }
        return contents
    }

    func write(_ set: SaveSet) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try set.encoded().write(to: folder.appendingPathComponent("\(set.device).\(SaveSet.fileExtension)"), options: .atomic)
    }
}
