import CoreFoundation
import Foundation

/// The six starting points under Modes › + New mode. Each sets how the mode
/// writes (kind, cleanup, tone, switches, a short prompt) and none sets where
/// it runs: the new mode has no apps or sites.
struct ModeTemplate: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let summary: String
    /// Something you might say, put in the Test card for a first Run.
    let sample: String
    let mode: Mode

    private static func make(
        _ name: String, kind: String, formatting: String, tone: String = "neutral",
        options: [String: Bool] = [:], prompt: String
    ) -> Mode {
        Mode(name: name, prompt: prompt, formatting: formatting, apps: [], vocabulary: [], replacements: [],
             kind: kind, tone: tone, options: options)
    }

    static let all: [ModeTemplate] = [
        ModeTemplate(
            id: "blank", title: "Blank", symbol: "slider.horizontal.3",
            summary: "Light cleanup, your own instructions.",
            sample: "so um I think we should meet on thursday maybe in the afternoon",
            mode: make("New mode", kind: "custom", formatting: "light",
                       prompt: "Fix punctuation and remove fillers. Keep my wording.")),
        ModeTemplate(
            id: "note", title: "Note", symbol: "note.text",
            summary: "Clear notes with short paragraphs and bullets.",
            sample: "ideas for onboarding start with the shortcut practice then show the model download and mention the accessibility permission",
            mode: make("Quick note", kind: "note", formatting: "full",
                       prompt: "Write clear notes. Use short paragraphs, and bullets when I list items. Keep every fact, name and number.")),
        ModeTemplate(
            id: "email", title: "Email", symbol: "envelope",
            summary: "Polished, polite, ready to send.",
            sample: "hi sam thanks for the deck can we move our call to thursday afternoon let me know what works",
            mode: make("Email draft", kind: "email", formatting: "full", tone: "formal",
                       prompt: "Write as a clear, polite email. Keep my meaning and details. Add no greeting or sign-off unless I say one.")),
        ModeTemplate(
            id: "work-chat", title: "Work chat", symbol: "bubble.left",
            summary: "Short and direct for Slack or Teams.",
            sample: "hey can you take a look at the pull request when you get a chance I think the tests are flaky",
            mode: make("Work chat", kind: "message", formatting: "light",
                       prompt: "Write as a short workplace chat message. Direct and friendly. No greeting or sign-off unless I say one.")),
        ModeTemplate(
            id: "texting", title: "Texting", symbol: "message",
            summary: "Casual, relaxed punctuation.",
            sample: "running ten minutes late grab me a coffee if you can",
            mode: make("Texting", kind: "message", formatting: "light", tone: "casual",
                       prompt: "Write as a casual text message. Short sentences, relaxed punctuation. Keep my words.")),
        ModeTemplate(
            id: "prompt", title: "Prompt / Agent", symbol: "sparkles",
            summary: "Dictate prompts for an AI agent.",
            sample: "refactor the settings view to use the new design tokens and add a test that covers dark mode",
            mode: make("Prompt", kind: "agent", formatting: "full",
                       options: ["instruction": true, "exact_identifiers": true],
                       prompt: "The speaker is dictating a prompt for an AI agent. Keep every requirement, name and detail, and add none. Use short paragraphs.")),
    ]
}

/// Scaffolds the local control API hands out (`velora modes init --recipe`,
/// `LocalWorkflowService`). Not shown in the Modes pane.
struct ModeRecipe: Identifiable {
    let id: String
    let name: String
    let summary: String
    let example: String
    let instructions: String

    var mode: Mode {
        Mode(name: name, prompt: instructions, formatting: "full", apps: [], vocabulary: [], replacements: [])
    }

    static let all: [ModeRecipe] = [
        ModeRecipe(
            id: "work-update", name: "Work update",
            summary: "Turn a spoken update into concise progress, next steps, and blockers.",
            example: "Finished the settings screen today. Next I'll test onboarding. Waiting on the icons.",
            instructions: "Organize the dictated facts as a concise work update. Use Done, Next, and Blocked headings only when the speech provides facts for them. Preserve names, dates, uncertainty, and technical identifiers. Do not invent progress, owners, deadlines, or blockers. Output only the update."),
        ModeRecipe(
            id: "issue-report", name: "Issue report",
            summary: "Structure a bug report using only the details you dictate.",
            example: "Opening settings twice crashes the app. I expected the window to come back. Happened on my Mac this morning.",
            instructions: "Structure the dictated bug report with a short descriptive title and supported sections such as Steps, Expected, and Actual. Include environment details only if dictated. Do not invent reproduction steps, error messages, causes, versions, or fixes. Preserve uncertainty and technical text. Output only the report."),
        ModeRecipe(
            id: "meeting-follow-up", name: "Meeting follow-up",
            summary: "Draft a recap with decisions and actions supported by your words.",
            example: "We agreed to ship Friday. Priya will review the copy. The pricing decision is still open.",
            instructions: "Turn the dictated facts into a concise meeting follow-up. Separate Decisions, Actions, and Open questions when supported. Attribute an owner or deadline only when explicitly dictated. Preserve unresolved questions and uncertainty. Do not invent attendees, commitments, greetings, or a sign-off. Output only the follow-up."),
        ModeRecipe(
            id: "structured-note", name: "Structured note",
            summary: "Keep a longer thought readable with paragraphs and relevant headings.",
            example: "Ideas for onboarding. Start with the shortcut practice. Show the model download progress. Accessibility permission is the part people miss.",
            instructions: "Organize the dictated material into a readable note, with short headings where they clarify the topics. Use bullets for enumerated points and paragraphs for prose. Preserve every substantive fact, caveat, name, number, and technical identifier. Do not add advice, examples, conclusions, or facts not dictated. Output only the note."),
    ]
}

/// A portable, declarative recipe. Local app assignments are deliberately not
/// applied on import; the person reviews the new draft and explicitly saves it.
enum ModeRecipeDocument {
    static let format = "velora-mode"
    static let version = 1
    static let maximumBytes = 256 * 1_024
    static let maximumNameCharacters = 240

    struct ValidationError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func read(from url: URL) throws -> Mode {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // Bound the actual read as well as the parsed document, even when a
        // file changes after the picker returns.
        return try decode(handle.read(upToCount: maximumBytes + 1) ?? Data())
    }

    static func decode(_ data: Data, preservingAssignments: Bool = false) throws -> Mode {
        guard preservingAssignments || data.count <= maximumBytes else { throw invalid("The recipe is larger than 256 KB.") }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) }
        catch { throw invalid("This file isn't valid JSON. \(error.localizedDescription)") }
        guard let document = object as? [String: Any] else {
            throw invalid("The recipe must be a JSON object.")
        }

        let fields: [String: Any]
        if document["format"] != nil || document["version"] != nil || document["mode"] != nil {
            try knownKeys(document, allowed: ["format", "version", "mode"], label: "recipe")
            guard document["format"] as? String == format else {
                throw invalid("This isn't a Velora mode recipe.")
            }
            guard let number = document["version"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(), number.intValue == version,
                  number.doubleValue == Double(version) else {
                throw invalid("This recipe version isn't supported. Use a version 1 recipe.")
            }
            guard let mode = document["mode"] as? [String: Any] else {
                throw invalid("The recipe needs a mode object.")
            }
            fields = mode
        } else {
            // Existing mode JSON is also shareable, without an export step.
            fields = document
        }
        try knownKeys(fields, allowed: [
            "name", "prompt", "formatting", "apps", "sites", "steps", "vocabulary", "replacements",
            "kind", "icon", "tone", "options", "examples", "context_active_app", "context_selection",
            "context_clipboard", "shortcut", "auto_send",
        ], label: "mode")
        let name = try string(fields, "name", maximum: maximumNameCharacters, required: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw invalid("Give the recipe a name.") }
        let prompt = try string(fields, "prompt", maximum: 12_000)
        let formatting = try string(fields, "formatting", maximum: 16, fallback: "full")
        guard Mode.formattingOptions.contains(formatting) else {
            throw invalid("Formatting must be off, light, or full.")
        }
        let apps = try strings(fields, "apps", maximumCount: 256, maximumLength: 256)
        let rawSites = try strings(fields, "sites", maximumCount: Mode.maximumSites, maximumLength: 2_048)
        let sites = rawSites.compactMap(Mode.normalizedSite)
        guard sites.count == rawSites.count, Set(sites).count == sites.count else {
            throw invalid("Sites must be a unique list of at most \(Mode.maximumSites) domains or URL parts.")
        }
        let kind = try string(fields, "kind", maximum: 16, fallback: Mode.kind(forName: name))
        guard Mode.kinds.contains(kind) else { throw invalid("This mode has an unknown kind.") }
        let tone = try string(fields, "tone", maximum: 16, fallback: "neutral")
        guard Mode.tones.contains(tone) else { throw invalid("Tone must be casual, neutral, or formal.") }
        var icon: String?
        if fields["icon"] != nil, !(fields["icon"] is NSNull) {
            let symbol = try string(fields, "icon", maximum: 64)
            guard !symbol.isEmpty, symbol.unicodeScalars.allSatisfy({
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0))
            }) else { throw invalid("The icon must be a symbol name.") }
            icon = symbol
        }
        var options: [String: Bool] = [:]
        if let value = fields["options"] {
            guard let table = value as? [String: Any],
                  Set(table.keys).isSubset(of: Set(Mode.optionKeys)) else {
                throw invalid("Options must be on/off switches.")
            }
            for (key, flag) in table { options[key] = try boolean(flag, key) }
        }
        var examples: [Mode.Example] = []
        if let value = fields["examples"] {
            guard let list = value as? [[String: Any]], list.count <= Mode.maximumExamples else {
                throw invalid("A mode can have at most \(Mode.maximumExamples) examples.")
            }
            for example in list {
                guard Set(example.keys) == ["input", "output"],
                      let input = example["input"] as? String, let output = example["output"] as? String,
                      !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      input.unicodeScalars.count <= 2_000, output.unicodeScalars.count <= 2_000 else {
                    throw invalid("Each example needs spoken words and the output you want, at most 2,000 characters each.")
                }
                examples.append(Mode.Example(input: input, output: output))
            }
        }
        var shortcut: String?
        if fields["shortcut"] != nil, !(fields["shortcut"] is NSNull) {
            shortcut = try string(fields, "shortcut", maximum: 64)
            if shortcut?.isEmpty == true { shortcut = nil }
        }
        let contextActiveApp = try fields["context_active_app"].map { try boolean($0, "context_active_app") } ?? true
        let contextSelection = try fields["context_selection"].map { try boolean($0, "context_selection") } ?? false
        let contextClipboard = try fields["context_clipboard"].map { try boolean($0, "context_clipboard") } ?? false
        let autoSend = try fields["auto_send"].map { try boolean($0, "auto_send") } ?? false
        var steps: [String]?
        if fields["steps"] != nil {
            let list = try strings(fields, "steps", maximumCount: Mode.processingSteps.count, maximumLength: 32)
            guard Set(list).count == list.count, list.allSatisfy({ Mode.processingSteps.contains($0) }) else {
                throw invalid("Processing steps must be a unique ordered list of supported text rules.")
            }
            guard formatting != "off", !["raw", "code", "terminal"].contains(name.lowercased()) else {
                throw invalid("Custom steps require light or full formatting in a prose mode. Raw, Code, and Terminal use their standard processing.")
            }
            steps = list
        }
        let vocabulary = try strings(fields, "vocabulary", maximumCount: 256, maximumLength: 200)
        var replacements: [Mode.Replacement] = []
        if let value = fields["replacements"] {
            guard let pairs = value as? [String: String], pairs.count <= 256 else {
                throw invalid("Replacements must be an object containing at most 256 text pairs.")
            }
            for key in pairs.keys.sorted() {
                guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      key.unicodeScalars.count <= 200, let value = pairs[key], value.unicodeScalars.count <= 4_000 else {
                    throw invalid("Replacement phrases must be nonempty and at most 200 characters; replacement text must be at most 4,000 characters.")
                }
                replacements.append(Mode.Replacement(key: key, value: value))
            }
        }
        // A shared recipe carries how the mode writes, never where it runs or
        // which key starts it: those belong to the Mac it was made on. It also
        // never switches on reading the selection or the clipboard, or pressing
        // Send: someone else's file does not decide what leaves this Mac. Each
        // is one switch in the editor for whoever imports it.
        return Mode(name: name, prompt: prompt, formatting: formatting,
                    apps: preservingAssignments ? apps : [], vocabulary: vocabulary, replacements: replacements,
                    sites: preservingAssignments ? sites : [], steps: steps,
                    kind: kind, icon: icon, tone: tone, options: options, examples: examples,
                    contextActiveApp: contextActiveApp,
                    contextSelection: preservingAssignments && contextSelection,
                    contextClipboard: preservingAssignments && contextClipboard,
                    shortcut: preservingAssignments ? shortcut : nil,
                    autoSend: preservingAssignments && autoSend)
    }

    /// Validation runs before saving, exporting, or trying a draft. Sharing
    /// uses the same allowlist while deliberately dropping local assignments.
    static func validate(_ mode: Mode) throws {
        let data = try JSONSerialization.data(withJSONObject: payload(mode, sharing: false))
        _ = try decode(data, preservingAssignments: true)
    }

    static func payload(_ mode: Mode, sharing: Bool = false) throws -> [String: Any] {
        var replacements: [String: String] = [:]
        for pair in mode.replacements {
            guard replacements[pair.key] == nil else {
                throw invalid("Each heard phrase can have only one replacement.")
            }
            replacements[pair.key] = pair.value
        }
        var fields: [String: Any] = [
            "name": mode.name, "prompt": mode.prompt, "formatting": mode.formatting,
            "apps": sharing ? [String]() : mode.apps,
            "sites": sharing ? [String]() : mode.sites,
            "vocabulary": mode.vocabulary, "replacements": replacements,
        ]
        if let steps = mode.steps { fields["steps"] = steps }
        // Written only when they differ from the default, so a mode that
        // uses none of them stays readable by an older Velora.
        if mode.kind != Mode.kind(forName: mode.name) { fields["kind"] = mode.kind }
        if let icon = mode.icon, !icon.isEmpty { fields["icon"] = icon }
        if mode.tone != "neutral" { fields["tone"] = mode.tone }
        let options = mode.options.filter(\.value)
        if !options.isEmpty { fields["options"] = options }
        if !mode.examples.isEmpty {
            fields["examples"] = mode.examples.map { ["input": $0.input, "output": $0.output] }
        }
        if !mode.contextActiveApp { fields["context_active_app"] = false }
        if !sharing, mode.contextSelection { fields["context_selection"] = true }
        if !sharing, mode.contextClipboard { fields["context_clipboard"] = true }
        if !sharing, mode.autoSend { fields["auto_send"] = true }
        if !sharing, let shortcut = mode.shortcut, !shortcut.isEmpty { fields["shortcut"] = shortcut }
        return fields
    }

    static func encode(_ mode: Mode) throws -> Data {
        try validate(mode)
        let document: [String: Any] = ["format": format, "version": version,
                                       "mode": try payload(mode, sharing: true)]
        let data = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
        _ = try decode(data)
        return data
    }

    private static func invalid(_ message: String) -> ValidationError { ValidationError(message: message) }

    private static func knownKeys(_ fields: [String: Any], allowed: Set<String>, label: String) throws {
        let unknown = Set(fields.keys).subtracting(allowed).sorted()
        guard unknown.isEmpty else {
            throw invalid("Unsupported \(label) fields: \(unknown.joined(separator: ", ")). Recipes contain instructions and text rules only.")
        }
    }

    private static func boolean(_ value: Any, _ key: String) throws -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw invalid("\(key) must be true or false.")
        }
        return number.boolValue
    }

    private static func string(
        _ fields: [String: Any], _ key: String, maximum: Int,
        required: Bool = false, fallback: String = ""
    ) throws -> String {
        guard let value = fields[key] else {
            if required { throw invalid("The recipe needs a \(key).") }
            return fallback
        }
        guard let text = value as? String, text.unicodeScalars.count <= maximum else {
            throw invalid("\(key.capitalized) must be text with at most \(maximum) characters.")
        }
        return text
    }

    private static func strings(
        _ fields: [String: Any], _ key: String, maximumCount: Int, maximumLength: Int
    ) throws -> [String] {
        guard let value = fields[key] else { return [] }
        guard let list = value as? [String], list.count <= maximumCount,
              list.allSatisfy({ $0.unicodeScalars.count <= maximumLength }) else {
            throw invalid("\(key.capitalized) must be a list of at most \(maximumCount) text entries, each at most \(maximumLength) characters.")
        }
        return list
    }
}
