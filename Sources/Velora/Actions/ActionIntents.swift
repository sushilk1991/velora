import Foundation

/// The commands that need no thinking: "open Safari", "mute", "volume up".
/// They run at once, without a model.
///
/// Only a whole command that says exactly one of these things counts. Anything
/// with a second half or a doubt in it goes to the planner.
enum ActionIntents {
    static func steps(for command: String, installedApps: [String]) -> [ActionStep]? {
        let said = core(command)
        if let action = phrases[said] { return [.system(action: action, value: nil)] }
        if let level = volumeLevel(said) { return [.system(action: "volume_set", value: level)] }
        for verb in ["open ", "launch ", "start ", "switch to ", "go to "] where said.hasPrefix(verb) {
            if let app = app(named: String(said.dropFirst(verb.count)), in: installedApps) {
                return [.openApp(app)]
            }
        }
        return nil
    }

    private static let phrases: [String: String] = {
        let table: [(String, [String])] = [
            ("volume_up", ["volume up", "turn the volume up", "turn up the volume", "turn it up", "louder"]),
            ("volume_down", ["volume down", "turn the volume down", "turn down the volume", "turn it down", "quieter"]),
            ("volume_mute", ["mute", "mute my mac", "mute the volume", "mute the sound"]),
            ("volume_unmute", ["unmute", "unmute my mac", "unmute the volume", "unmute the sound"]),
            ("brightness_up", ["brightness up", "turn up the brightness", "brighter"]),
            ("brightness_down", ["brightness down", "turn down the brightness", "dimmer"]),
            ("dark_mode_on", ["dark mode", "dark mode on", "turn on dark mode", "switch to dark mode"]),
            ("dark_mode_off", ["light mode", "dark mode off", "turn off dark mode", "switch to light mode"]),
            ("lock_screen", ["lock the screen", "lock my screen", "lock screen", "lock my mac"]),
            ("media_next", ["next song", "next track", "skip this song"]),
            ("media_previous", ["previous song", "previous track"]),
        ]
        return Dictionary(uniqueKeysWithValues: table.flatMap { action, said in
            said.map { ($0, action) }
        })
    }()

    /// "Hey, can you please open Safari for me?" → "open safari"
    private static func core(_ command: String) -> String {
        var words = command.lowercased().split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?")) }
            .filter { !$0.isEmpty }
        let before = [["hey"], ["ok"], ["okay"], ["please"], ["can", "you"], ["could", "you"]]
        let after = [["please"], ["for", "me"], ["now"]]
        while let lead = before.first(where: { words.starts(with: $0) }) { words.removeFirst(lead.count) }
        while let tail = after.first(where: { words.suffix($0.count).elementsEqual($0) }) {
            words.removeLast(tail.count)
        }
        return words.joined(separator: " ")
    }

    /// "set volume to 40 percent" → "40"
    private static func volumeLevel(_ said: String) -> String? {
        for lead in ["set volume to ", "set the volume to ", "volume to ", "volume "] where said.hasPrefix(lead) {
            let rest = said.dropFirst(lead.count).replacingOccurrences(of: " percent", with: "")
                .replacingOccurrences(of: "%", with: "")
            if let level = Int(rest), (0...100).contains(level) { return String(level) }
        }
        return nil
    }

    /// An app by its own name, or by it without the maker's ("Chrome").
    private static func app(named said: String, in apps: [String]) -> String? {
        let name = AppMatcher.normalize(said.hasPrefix("the ") ? String(said.dropFirst(4)) : said)
        guard !name.isEmpty else { return nil }
        if let exact = apps.first(where: { AppMatcher.normalize($0) == name }) { return exact }
        let makers = ["google", "microsoft", "adobe"]
        let short = apps.filter { app in makers.contains { AppMatcher.normalize(app) == $0 + name } }
        return short.count == 1 ? short[0] : nil
    }
}
