import Foundation
import JavaScriptCore

extension SaveRules {
    /// The save slots, `global.rpgsave`, which lists them, and TITLEDATA, which
    /// selects the title screen, form one set.
    ///
    /// These files stay on the device: `config.rpgsave` (options),
    /// `nwcompat.json` (button layout and achievements), `.bak` files, which
    /// exist only during a save, and the cheat backups.
    static let omori = SaveRules(
        folders: ["save", "data/OMORI"],
        isSave: { path in
            path == seenCutscenes || path == "save/TITLEDATA"
                || (path.hasSuffix(".rpgsave") && path != "save/config.rpgsave")
        },
        // The game writes this list during play, also without a save.
        isCompanion: { $0 == seenCutscenes },
        hasProgress: { $0.keys.contains { $0.hasPrefix("save/file") } },
        describe: describe)

    private static let seenCutscenes = "data/OMORI/CUTSCENE.json"

    /// Describes the newest slot in global.rpgsave.
    private static func describe(_ files: [String: Data]) -> String {
        guard let data = files["save/global.rpgsave"], let json = decompress(data),
              let slots = (try? JSONSerialization.jsonObject(with: json)) as? [Any] else { return "" }
        let time = { (slot: [String: Any]) in slot["timestamp"] as? Double ?? 0 }
        guard let slot = slots.compactMap({ $0 as? [String: Any] }).max(by: { time($0) < time($1) }) else { return "" }
        let actor = slot["actorData"] as? [String: Any]
        return [
            actor?["name"] as? String,
            (actor?["level"] as? Int).map { "level \($0)" },
            slot["location"] as? String,
            (slot["playtime"] as? String).map { "played \($0)" },
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// RPG Maker compresses saves with the LZString library that the game contains.
    private static func decompress(_ data: Data) -> Data? {
        let library = Bundle.main.bundleURL.appendingPathComponent("game/www/js/libs/lz-string.js")
        guard let source = try? String(contentsOf: library, encoding: .utf8), let context = JSContext() else { return nil }
        context.evaluateScript(source)
        let text = context.objectForKeyedSubscript("LZString")?
            .invokeMethod("decompressFromBase64", withArguments: [String(decoding: data, as: UTF8.self)])
        return text?.isString == true ? text?.toString().data(using: .utf8) : nil
    }
}
