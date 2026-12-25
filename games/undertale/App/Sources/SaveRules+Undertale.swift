import Foundation

extension SaveRules {
    /// Every file in the save folder can be part of the story, so only the
    /// settings of the controls and the engine stay on the device.
    static let undertale = SaveRules(
        folders: ["save"],
        isSave: { !["save/config.ini", "save/options.ini"].contains($0) && !$0.hasPrefix("save/.") },
        hasProgress: { files in files.keys.contains { $0.hasPrefix("save/file") } },
        describe: describe)

    /// Describes the save point that undertale.ini records.
    private static func describe(_ files: [String: Data]) -> String {
        guard let data = files["save/undertale.ini"] else { return "" }
        var values: [String: String] = [:], section = ""
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            if line.hasPrefix("[") { section = String(line) }
            guard section == "[General]", let equals = line.firstIndex(of: "=") else { continue }
            values[line[..<equals].trimmingCharacters(in: .whitespaces)] =
                line[line.index(after: equals)...].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        }
        // The game counts the play time in frames, 30 per second.
        let time = values["Time"].flatMap(Double.init).map { frames in
            Duration.seconds(Int(frames / 30)).formatted(.time(pattern: .hourMinuteSecond))
        }
        return [
            values["Name"],
            values["Love"].flatMap(Double.init).map { "LV \(Int($0))" },
            time.map { "played \($0)" },
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
