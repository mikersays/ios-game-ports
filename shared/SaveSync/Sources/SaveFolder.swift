import CryptoKit
import Foundation

/// What the sync must know about one game. Paths are relative to Documents,
/// such as "save/file0".
struct SaveRules {
    /// The folders that hold saves. Subfolders are ignored.
    var folders: [String]
    /// Chooses the files that sync. Leave out backups, logs, and device settings.
    var isSave: (String) -> Bool
    /// Files that travel with a set, but whose changes alone are not progress.
    var isCompanion: (String) -> Bool = { _ in false }
    /// False for a new game that the player has not saved yet.
    var hasProgress: ([String: Data]) -> Bool
    /// One line for the player, such as the level and the play time.
    var describe: ([String: Data]) -> String

    /// Identifies the contents of a set, without its companions.
    func fingerprint(_ files: [String: Data]) -> String {
        var hash = SHA256()
        for (path, data) in files.sorted(by: { $0.key < $1.key }) where !isCompanion(path) {
            hash.update(data: Data("\(path)\n\(data.count)\n".utf8))
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func isEmpty(_ files: [String: Data]) -> Bool { files.keys.allSatisfy(isCompanion) }

    /// Rejects a path from the store that points outside the save folders.
    func accepts(_ path: String) -> Bool {
        let folder = (path as NSString).deletingLastPathComponent
        return folders.contains(folder) && !path.hasSuffix("/..") && isSave(path)
    }
}

/// The game's save files on this device.
struct SaveFolder {
    struct Snapshot {
        var files: [String: Data] = [:]
        var savedAt = Date.distantPast
    }

    let root: URL
    let rules: SaveRules

    private func list() throws -> [(path: String, url: URL)] {
        try rules.folders.flatMap { folder -> [(path: String, url: URL)] in
            let url = root.appendingPathComponent(folder)
            // Only a folder that does not exist counts as empty. Any other
            // failure must not look like deleted saves.
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(atPath: url.path)
                .map { (path: "\(folder)/\($0)", url: url.appendingPathComponent($0)) }
                .filter { item in
                    guard rules.isSave(item.path) else { return false }
                    return try item.url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                }
        }
    }

    /// Reads the whole set. While the game runs, call this on the thread that
    /// writes the saves. Otherwise, it can read a file that is half written.
    func read() throws -> Snapshot {
        var result = Snapshot()
        for (path, url) in try list() {
            result.files[path] = try Data(contentsOf: url)
            if !rules.isCompanion(path) { result.savedAt = max(result.savedAt, try modified(url)) }
        }
        return result
    }

    /// Changes when a file changes. It costs less than reading the files.
    func signature() -> String? {
        try? list().map { path, url in
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            return "\(path) \(values.fileSize ?? 0) \(try modified(url).timeIntervalSince1970)"
        }.sorted().joined(separator: "\n")
    }

    private func modified(_ url: URL) throws -> Date {
        try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date ?? .distantPast
    }

    /// Makes the folder match the set. Running it again after an interruption
    /// gives the same result. Local companions stay if the set has none.
    func write(_ files: [String: Data], savedAt: Date) throws {
        for (path, data) in files where rules.accepts(path) {
            let url = root.appendingPathComponent(path)
            if (try? Data(contentsOf: url)) == data { continue }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.modificationDate: savedAt], ofItemAtPath: url.path)
        }
        for (path, url) in try list() where files[path] == nil && !rules.isCompanion(path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}
