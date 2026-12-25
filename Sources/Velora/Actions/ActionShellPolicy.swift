import Foundation

/// Judges one shell command without running it.
///
///     git status && make test      allow: reads, or runs the repo's own checks
///     git push, rm notes.txt       hold:  the user reads it and presses Return
///     rm -rf ~, curl … | sh        deny:  never, not even when asked
///
/// A line runs unasked only when it means exactly what it says: no expansion,
/// comment, redirection or history, a known program with options known to be
/// harmless, and no hidden folder. Everything else is held, so a clever
/// spelling or a forgotten option can only cost a confirmation.
enum ActionShellPolicy {
    /// `folder` is where it runs, nil when that is unknown.
    static func judge(_ command: String, in folder: String? = nil) -> ActionVerdict {
        if let reason = never(command) { return .deny(reason) }
        guard let segments = split(command) else {
            return held(command, "has shell syntax Velora cannot check")
        }
        let plain = command.filter { !quoting.contains($0) }
        // After a `cd` the rest of the line could be anywhere.
        let folder = segments.contains { $0[0] == "cd" } ? "/" : folder.map { ($0 as NSString).standardizingPath }
        let place = folder ?? ""
        if readsSecrets(plain) || readsSecrets(place) { return held(command, "reads passwords or keys") }
        if ([place] + segments.flatMap { $0 }).contains(where: { isPrivate($0, in: folder) }) {
            return held(command, "looks inside hidden or system folders")
        }
        for segment in segments {
            if let reason = reasonToHold(segment, in: folder, all: segments) { return held(command, reason) }
        }
        return .allow
    }

    private static func held(_ command: String, _ reason: String) -> ActionVerdict {
        guard let shown = ActionHold.whole(command) else {
            return .deny("the command is too long to show you before it runs")
        }
        return .hold(ActionHold(kind: .shell, title: "Run this command?", detail: shown, reason: reason))
    }

    // MARK: Never

    private static let quoting = "\\'\""

    /// Why this may not run, even when the user would say yes.
    static func never(_ command: String) -> String? {
        forbidden(command.filter { !quoting.contains($0) })
            ?? (split(command) ?? []).lazy.compactMap { forbidden(words: $0) }.first
    }

    private static let shells = "(?:sudo\\s+)?(?:/\\S*/)?(?:sh|bash|zsh|dash|ksh|fish|python3?|perl|ruby|node|osascript)\\b"
    private static let forbiddenPatterns: [(NSRegularExpression, String)] = [
        ("\\b(?:curl|wget)\\b.*\\|\\s*\(shells)", "pipes a download into a shell"),
        ("\\b(?:sh|bash|zsh|eval|source)\\b.*(?:\\$\\(|`|<\\()\\s*(?:curl|wget)\\b", "runs a download"),
        (":\\(\\)\\s*\\{", "is a fork bomb"),
        ("\\b(?:mkfs\\S*|newfs_\\S+|csrutil|nvram)\\b", "changes disks or system protection"),
        ("\\bdd\\b.*\\bof=/dev/", "writes to a raw disk"),
        (">\\s*/dev/r?disk", "writes to a raw disk"),
        ("\\bdiskutil\\b.*\\b(?:erase|partition|zeroDisk|secureErase|delete)", "erases a disk"),
        ("(?:^|[;&|\\s])(?:shutdown|reboot|halt)\\b", "shuts down the Mac"),
        ("(?:^|[;&|(\\s])sudo\\b", "needs an administrator password"),
        ("(?:\(secretPattern)).*\\b(?:curl|wget|nc|ncat|scp|sftp|rsync|ssh|mail)\\b", "sends a secret off this Mac"),
        ("\\b(?:curl|wget|nc|ncat|scp|sftp|rsync)\\b.*(?:\(secretPattern))", "sends a secret off this Mac"),
    ].map { (try! NSRegularExpression(  // literals, covered by the selftest
        pattern: $0.0, options: [.caseInsensitive, .dotMatchesLineSeparators]), $0.1) }

    private static let secretPattern = "\\.ssh/|id_rsa|id_ed25519|\\.aws/|\\.netrc|\\.gnupg|\\.pgpass|\\.npmrc|\\.kube/config"
        + "|\\.env\\b|\\.docker/config|keychain|\\bsecurity\\s+(?:find|dump|export)|credentials|\\.pem\\b|\\bauth\\s+token"
        + "|passw(?:or)?ds?\\b"
    private static let secrets = try! NSRegularExpression(  // literal
        pattern: secretPattern + "|\\bprintenv\\b|\\benv\\b", options: [.caseInsensitive])

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func readsSecrets(_ plain: String) -> Bool { matches(secrets, plain) }

    private static func forbidden(_ plain: String) -> String? {
        if let hit = forbiddenPatterns.first(where: { matches($0.0, plain) }) { return hit.1 }
        // Also inside `bash -c "rm -rf ~"`, where it is one quoted word.
        for part in plain.split(whereSeparator: { ";&|\n(){}".contains($0) }) {
            let words = part.split(whereSeparator: \.isWhitespace).map(String.init)
            if let at = words.firstIndex(where: { name($0) == "rm" }),
               let reason = forbidden(words: Array(words[at...])) { return reason }
        }
        return nil
    }

    private static func forbidden(words: [String]) -> String? {
        guard let first = words.first, name(first) == "rm" else { return nil }
        let recursive = words.dropFirst().contains {
            $0 == "--recursive" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.lowercased().contains("r"))
        }
        guard recursive else { return nil }
        let whole = words.dropFirst().filter { !$0.hasPrefix("-") }.contains { target in
            var path = target.replacingOccurrences(of: "${HOME}", with: "~")
                .replacingOccurrences(of: "$HOME", with: "~")
                .replacingOccurrences(of: NSHomeDirectory(), with: "~")
            while path.count > 1, path.hasSuffix("/") || path.hasSuffix("*") || path.hasSuffix("/.") {
                path.removeLast()
            }
            // A top-level folder ("/Users", "~/Documents") is as total as "/".
            let depth = path.split(separator: "/").count
            return ["/", "~", "*", ".", ".."].contains(path)
                || (path.hasPrefix("/") && depth <= 1) || (path.hasPrefix("~/") && depth <= 2)
        }
        return whole ? "deletes a whole folder tree" : nil
    }

    // MARK: Allowed as is

    /// Programs that only print, whatever their options. Not `printf`: zsh
    /// computes its numbers, and "a[$(…)]" is a number that runs a command.
    private static let readers: Set<String> = [
        "basename", "cal", "cat", "cd", "cut", "df", "dirname", "du", "echo", "false", "head", "id",
        "jq", "ls", "mdfind", "pwd", "readlink", "realpath", "stat", "sw_vers", "tail", "tr",
        "true", "uname", "uptime", "wc", "which", "whoami",
    ]

    /// Any other program: what it may be asked to do, and with which options.
    /// An option that is not listed could write a file or run something.
    private struct Program {
        let tasks: [String]
        /// One-letter options, which can be joined: "-sb", "-A3".
        let letters: String
        let options: Set<String>

        init(_ tasks: [String] = [], _ letters: String = "", _ options: String = "") {
            self.tasks = tasks
            self.letters = letters
            self.options = Set(options.split(separator: " ").map(String.init))
        }

        func allows(_ option: String) -> Bool {
            options.contains(String(option.prefix { $0 != "=" }))
                || (!option.hasPrefix("--") && option.dropFirst().allSatisfy { (letters + "0123456789").contains($0) })
        }
    }

    private static let testLetters = "qvxslkmrAn"
    private static let testOptions = "--lf --ff --sw --last-failed --failed-first --exitfirst --maxfail --tb "
        + "--collect-only --durations --no-header --verbose --quiet"
    private static let scripts = ["test", "ls", "run test", "run lint", "run build"]
    private static let programs: [String: Program] = [
        "git": Program(
            ["status", "log", "diff", "show", "blame", "grep", "ls-files", "rev-parse", "shortlog",
             "branch", "remote", "tag"], "abeilnpsvwE",
            "-- --oneline --stat --shortstat --numstat --name-only --name-status --graph --all --cached --staged "
                + "--short --branch --porcelain --since --until --after --before --author --grep --format --pretty "
                + "--decorate --merges --no-merges --first-parent --follow --word-diff --color --no-color --list "
                + "--max-count --show-current --show-toplevel --abbrev-ref --abbrev-commit --patch --no-patch "
                + "--reverse --date --summary"),
        "gh": Program(
            ["issue list", "issue status", "issue view", "pr checks", "pr diff", "pr list", "pr status",
             "pr view", "repo view", "run list", "run view"], "aclqsvjABHLRS",
            "--limit --state --json --jq --author --label --comments --log --log-failed --repo --assignee "
                + "--search --name-only --base --head --job --verbose --status --workflow --branch"),
        "brew": Program(["info", "leaves", "list", "outdated", "search"], "",
                        "--versions --cask --casks --formula --formulae --json --verbose"),
        "tmux": Program(["capture-pane", "list-panes", "list-sessions", "list-windows", "ls"], "aeptEFJS"),
        "docker": Program(["images", "info", "logs", "ps", "stats", "version"], "anq",
                          "--all --tail --since --until --format --no-trunc --no-stream"),
        "swift": Program(["build", "test"], "cjqv",
                         "--configuration --filter --skip --parallel --num-workers --verbose --quiet --target "
                             + "--product --build-tests --show-bin-path"),
        "cargo": Program(["build", "check", "clippy", "test"], "jpqrv",
                         "--release --workspace --all --all-features --all-targets --features --lib --bins --tests "
                             + "--no-default-features --package --verbose --quiet --locked --offline --no-fail-fast"),
        "go": Program(["build", "test", "vet"], "",
                      "-v -run -race -short -count -cover -timeout -bench -benchmem -failfast -parallel -json"),
        "make": Program(["build", "check", "lint", "test"]),
        "npm": Program(scripts, "", "--silent --all --depth"), "pnpm": Program(scripts, "", "--silent --depth"),
        "yarn": Program(["test", "run test"], "", "--silent"), "bun": Program(["test", "run test"]),
        "uv": Program(["run pytest"], testLetters, testOptions), "pytest": Program([], testLetters, testOptions),
        "ruff": Program(["check"], "q", "--statistics --diff --show-fixes --select --ignore --quiet --no-cache --output-format"),
        "find": Program([], "", "-name -iname -path -ipath -type -maxdepth -mindepth -size -mtime -mmin -newer -not "
                            + "-o -or -a -and -print -print0 -empty -prune -ls"),
        // Not -r: a folder's hidden files are read with the rest.
        "grep": Program([], "cehilnoqsvwxABCEFH", "--include --exclude --color --ignore-case --line-number --count"),
        "diff": Program([], "bipquwyBU", "--brief --unified --color --side-by-side --ignore-all-space"),
        "ps": Program([], "aefpuxA"),
        "mdls": Program([], "", "-name -raw"),
    ]
    /// Programs that run code found in the folder they are pointed at. A
    /// repository's own settings can make even `git status` do that.
    private static let runsFolderCode: Set<String> = [
        "git", "gh", "swift", "cargo", "go", "make", "npm", "pnpm", "yarn", "bun", "uv", "pytest",
    ]

    /// `~/.ssh`, `HEAD:.env`, `~/Library/Cookies`, `/dev/disk2`, `~/Libr*`.
    /// The Mac's disk ignores case, so this does too.
    private static func isPrivate(_ word: String, in folder: String?) -> Bool {
        let shared: Set<String> = [".", "..", "...", ".github", ".gitignore", ".build"]
        let parts = word.lowercased().split(whereSeparator: { "/=:".contains($0) }).map(String.init)
        if word.hasPrefix("/"), parts.first == "dev" { return true }
        if parts.contains(where: { $0 == "library" || ($0.hasPrefix(".") && !shared.contains($0)) }) { return true }
        guard word.contains(where: { "*?[".contains($0) }) else { return false }
        // A wildcard is fine inside a folder of the user's own.
        let start = (word as NSString).expandingTildeInPath
        let path = ((start.hasPrefix("/") ? start : "\(folder ?? NSHomeDirectory())/\(start)") as NSString)
            .standardizingPath
        guard path.hasPrefix(NSHomeDirectory() + "/") else { return true }
        let top = path.dropFirst(NSHomeDirectory().count).split(separator: "/").first.map(String.init) ?? ""
        return fnmatch(top, "Library", FNM_CASEFOLD) == 0
    }

    private static func name(_ word: String) -> String {
        (word.split(separator: "/").last.map(String.init) ?? word).lowercased()
    }

    private static func reasonToHold(_ words: [String], in folder: String?, all: [[String]]) -> String? {
        guard let command = words.first else { return "is empty" }
        // Only a bare name: "/tmp/ls" is not ls, and "PATH=… ls" may not be.
        guard !command.contains("/"), !command.contains("=") else { return "runs a program by path" }
        if readers.contains(command) { return nil }

        let unknown = "can change files, settings or something online"
        guard let program = programs[command] else { return unknown }
        var args = Array(words.dropFirst())
        if command == "git", args.count > 2, args[0] == "-C" { args.removeFirst(2) }
        var task = ""
        if !program.tasks.isEmpty {
            guard let known = program.tasks.first(where: { args.starts(with: $0.split(separator: " ").map(String.init)) })
            else { return unknown }
            task = known
            args.removeFirst(known.split(separator: " ").count)
        }
        if let option = args.first(where: { $0.hasPrefix("-") && $0.count > 1 && !program.allows($0) }) {
            return "has the option \(option), which can do more than read"
        }

        let operands = args.filter { !$0.hasPrefix("-") }
        switch command {
        case "git" where ["branch", "remote", "tag"].contains(task) && !operands.isEmpty: return unknown
        // Two folders are compared file by file, hidden ones too.
        case "git" where task == "diff" && operands.count > 1: return "can read every file in a folder"
        case "diff" where operands.contains { ($0 as NSString).pathExtension.isEmpty }:
            return "can read every file in a folder"
        // "make test deploy" also deploys.
        case "make" where !args.isEmpty: return "runs more than the tests"
        // "ps eww" also shows what programs were given to keep secret.
        case "ps" where !operands.allSatisfy { ["aux", "ax"].contains($0) || Int($0) != nil }: return unknown
        // tmux runs what follows a ";" and what is inside "#(…)", quoted or not.
        case "tmux" where args.contains { $0.contains(";") || $0.contains("#") }: return "can run something else"
        default: break
        }
        guard runsFolderCode.contains(command) else { return nil }
        let places = [folder ?? ""] + all.flatMap { $0 }
        let isUnknown = places.contains { path in
            path.contains { "*?[".contains($0) }  // "~/Down?oads"
                || path.lowercased().split(separator: "/").contains { ["downloads", "tmp", "volumes"].contains($0) }
        }
        return isUnknown ? "can run code from a downloaded folder" : nil
    }

    // MARK: Reading the line

    /// The words of each command in a line, or nil for syntax that can hide
    /// one: expansion, history, comments, redirection, an open quote.
    static func split(_ line: String) -> [[String]]? {
        // An accent on a quote makes one character here and still a quote to
        // zsh, so only lines where the two agree are read.
        guard line.count == line.unicodeScalars.count else { return nil }
        var segments: [[String]] = [[]]
        var word = ""
        var inWord = false
        var quote: Character?
        var characters = Array(line)[...]

        func endWord() {
            if inWord { segments[segments.count - 1].append(word) }
            word = ""
            inWord = false
        }
        while let character = characters.popFirst() {
            if quote == "'" {
                if character == "'" { quote = nil } else { word.append(character) }
                continue
            }
            switch character {
            case "`", "$", "!": return nil
            case "\\":
                guard let next = characters.popFirst() else { return nil }
                if next != "\n" { word.append(next); inWord = true }
            case "\"":
                quote = quote == nil ? "\"" : nil
                inWord = true
            case _ where quote != nil: word.append(character)
            case "'":
                quote = "'"
                inWord = true
            case "<", ">", "(", ")", "{", "}", "#": return nil
            case "|", "&", ";", "\n":
                endWord()
                if !segments[segments.count - 1].isEmpty { segments.append([]) }
            case " ", "\t": endWord()
            default:
                word.append(character)
                inWord = true
            }
        }
        guard quote == nil else { return nil }
        endWord()
        if segments.last?.isEmpty == true { segments.removeLast() }
        return segments.isEmpty ? nil : segments
    }
}
