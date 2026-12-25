import CryptoKit
import Foundation

/// Counts the changes that each device made to a set. It shows which of two
/// sets is newer without comparing clocks.
struct Version: Codable, Equatable {
    var counts: [String: Int] = [:]

    var isEmpty: Bool { counts.isEmpty }

    /// True if this version contains every change of `other`.
    func covers(_ other: Version) -> Bool {
        other.counts.allSatisfy { counts[$0.key, default: 0] >= $0.value }
    }

    func isNewer(than other: Version) -> Bool { covers(other) && !other.covers(self) }

    mutating func merge(_ other: Version) { counts.merge(other.counts, uniquingKeysWith: max) }

    mutating func bump(_ device: String) { counts[device, default: 0] += 1 }
}

/// All save files of one game at one moment. One store file holds the whole
/// set, so another device never sees half of it.
struct SaveSet: Codable, Equatable {
    static let fileExtension = "saveset"
    /// Raise this number when `SaveRules.isSave` of a game changes. Otherwise, an
    /// older build drops the files that it does not know. Keep the fields of
    /// `Envelope`, because older builds must still recognize the file.
    static let format = 1

    /// The random ID of the device that wrote this copy.
    var device: String
    /// The device on which the player made this progress.
    var deviceName: String
    /// When the newest file changed. Only for display.
    var savedAt: Date
    var version: Version
    /// Contents by path, relative to the game's Documents folder.
    var files: [String: Data]

    private struct Envelope: Codable {
        var format: Int
        var checksum: Data
        var payload: Data
    }

    enum Unreadable: Error { case damaged, laterFormat }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let payload = try encoder.encode(self)
        return try encoder.encode(Envelope(format: Self.format, checksum: Data(SHA256.hash(data: payload)), payload: payload))
    }

    /// Throws for a damaged file, and for a format from a later version of the app.
    init(encoded data: Data) throws {
        guard let envelope = try? PropertyListDecoder().decode(Envelope.self, from: data) else { throw Unreadable.damaged }
        guard envelope.format <= Self.format else { throw Unreadable.laterFormat }
        guard envelope.checksum == Data(SHA256.hash(data: envelope.payload)),
              let set = try? PropertyListDecoder().decode(SaveSet.self, from: envelope.payload) else {
            throw Unreadable.damaged
        }
        self = set
    }

    init(device: String, deviceName: String, savedAt: Date, version: Version, files: [String: Data]) {
        self.device = device
        self.deviceName = deviceName
        self.savedAt = savedAt
        self.version = version
        self.files = files
    }
}
