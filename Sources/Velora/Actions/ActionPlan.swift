import Foundation

enum ActionMediaState: String, Equatable {
    case play
    case pause
}

enum ActionMediaCapability: Equatable {
    case cua(snapshotID: String, index: Int, role: String, label: String)
    case appNative(snapshotID: String, id: String)
}

struct ActionMediaControl: Equatable {
    let state: ActionMediaState
    let capability: ActionMediaCapability

    init(state: ActionMediaState, capability: ActionMediaCapability) {
        self.state = state
        self.capability = capability
    }

    init(state: ActionMediaState, snapshotID: String, index: Int,
         role: String, label: String) {
        self.init(
            state: state,
            capability: .cua(
                snapshotID: snapshotID, index: index,
                role: role, label: label))
    }
}

enum ActionTextOperation: Equatable {
    case type
    case paste
    case replace
    case search
}

struct ActionTextTarget: Equatable {
    let snapshotID: String
    let index: Int
    let role: String
    let label: String
}

enum ActionStateAssertion: String, Equatable {
    case writtenText = "written_text"
    case selected
    /// The exact native toggle currently reads on / off.
    case on
    case off
}

struct ActionStateCheck: Equatable {
    let snapshotID: String
    let index: Int
    let role: String
    let label: String
    let assertion: ActionStateAssertion
    let expectedValue: String?
}

/// One primitive the executor can perform. The vocabulary is closed by design:
/// there is no shell step, no script step, and no raw-coordinate click, so the
/// worst a bad plan can do is open the wrong app or type into a window the
/// executor has verified.
enum ActionStep: Equatable {
    case openApp(String)
    case openURL(URL)
    case waitFrontmost(app: String, timeoutMs: Int)
    case verifyContext(anyOf: [String])
    case verifyUI(snapshotID: String, index: Int, role: String,
                  label: String, target: String)
    /// Independent semantic completion proof, re-checked against the exact
    /// current AX element at execution time. Distinct from recipient proof:
    /// confirming where text would go does not prove the user's whole task.
    case verifyGoal(snapshotID: String, index: Int, role: String,
                    label: String, target: String)
    case typeText(String)
    /// Exact native text capability from the current routed-window snapshot.
    /// The runtime compare-and-sets the retained AX element and reads it back.
    case typeTextAt(text: String, operation: ActionTextOperation,
                    target: ActionTextTarget)
    /// Navigation/query text, never message/document content and never
    /// eligible for Return/Enter commit authority.
    case searchText(String)
    case pasteText(String)
    case key(name: String, mods: [String], repeatCount: Int)
    case pause(ms: Int)
    /// Legacy fallback when the app cannot expose a structured snapshot.
    /// The host requires an authored label and a real AXPress capability.
    case pressElement(label: String)
    /// Exact native AX capability selected from a structured UI snapshot.
    /// Runtime refuses stale snapshot/app/window/label/role identity.
    case pressUI(snapshotID: String, index: Int, role: String, label: String)
    /// Idempotent media command bound to an app-native capability. The runtime
    /// proves the target PID's audio state after delivery.
    case mediaControl(ActionMediaControl)
    /// Closed positive postcondition. Swift, not the planner, supplies the
    /// exact PID/window predicates and expected action-owned value.
    case verifyState(ActionStateCheck)
    /// The YouTube skill's second step: press the first video on the
    /// results page `resultsURL` opened, then prove the watch page loaded.
    case playFirstVideo(resultsURL: URL)
    /// Declarative target state on one exact native element from the
    /// current snapshot. Idempotent; the host proves it by readback.
    case setUI(snapshotID: String, index: Int, role: String,
               label: String, state: ActionUISetState)
    /// One enabled menu-bar command, resolved live by exact normalized path.
    /// `snapshotID` is Swift's own binding to the observation whose menu bar
    /// listed the path; it is never read from the planner.
    case menuItem(snapshotID: String, path: [String])
    /// Sticky find scope for later incomplete observations. Not an effect.
    case findUI(String)
    /// Direct native macOS system/media/path control (instant, no GUI clicks).
    case systemControl(action: String, value: String?)
    /// Direct native macOS window management (tile, minimize, close, focus).
    case windowControl(action: String, target: String?)
    /// Smooth mouse-wheel scroll on the front window.
    case scroll(direction: String, amount: Int)
    /// Read or write the system pasteboard.
    case clipboard(action: String, text: String?)
    /// Direct answer / live system-info query shown in the HUD.
    case answer(text: String?, info: String?)
    /// Direct native browser tab & navigation control (Safari + Chromium family).
    case browserControl(action: String, target: String?, browser: String?)
    /// Instant Spotlight file search via `mdfind`.
    case findFiles(query: String, directory: String?)
    /// Opt-in `/bin/zsh -lc` shell command execution (gated by Settings + AST safety).
    case runCommand(command: String, cwd: String?, timeoutSeconds: Int)
    /// Opt-in local coding agent orchestration (`claude`, `codex`, `pi`, `opencode`, `tmux`).
    case codingAgent(action: String, agent: String?, path: String?, prompt: String?)

    /// Steps that put characters or keystrokes into another app.
    var isInput: Bool {
        switch self {
        case .typeText, .typeTextAt, .searchText, .pasteText, .key:
            return true
        default: return false
        }
    }
}

struct ActionPlan: Equatable {
    let goal: String
    /// True when carrying the plan out delivers something to another person.
    ///
    /// Absent in the payload means true, which is the safe direction: a caller
    /// that has not opted into sending is refused. Holding the Action hotkey
    /// and speaking the command IS the consent for the voice path; the CLI must
    /// pass `--allow-send` per request. There is no modal confirmation — Esc
    /// aborts a running plan.
    let sends: Bool
    let steps: [ActionStep]
    /// Set when the planner declined; there is nothing to execute.
    let unsupported: String?
    /// The real Action loop enables this when the engine/app protocol carries
    /// independent structured target evidence. Standalone fixtures and legacy
    /// dry plans keep their historical semantics.
    let requiresUITargetVerification: Bool

    init(goal: String, sends: Bool, steps: [ActionStep], unsupported: String?,
         requiresUITargetVerification: Bool = false) {
        self.goal = goal
        self.sends = sends
        self.steps = steps
        self.unsupported = unsupported
        self.requiresUITargetVerification = requiresUITargetVerification
    }

    var isExecutable: Bool { unsupported == nil && !steps.isEmpty }
}

/// A local receipt proves only its own narrow domain. Natural-language text
/// effects need whole-goal proof; media accepts a closed basic-command shape.
enum ActionLocalProof: Equatable {
    case media(state: ActionMediaState, appName: String)
    case state(expectedValue: String?, appName: String)
    /// A watch page loaded in `appName` after `play_first_video`.
    case video(appName: String)

    func covers(_ command: String) -> Bool {
        switch self {
        case .media(let state, let appName):
            let words = AppMatcher.words(command)
            guard let verb = words.first,
                  state.verbs.contains(verb) else { return false }

            let appWords = Set(AppMatcher.words(appName))
            let allowed = appWords.union(Self.mediaWords)
            let remainder = Array(words.dropFirst())
            return !remainder.isEmpty
                && remainder.allSatisfy { allowed.contains($0) }
                && remainder.contains { Self.mediaNouns.contains($0) }

        case .state(let expectedValue, let appName):
            guard let expectedValue else { return false }
            return ActionPlan.replaceCovers(
                command, expectedValue: expectedValue,
                appName: appName)

        case .video:
            // The skill runs only for a whole "play X on YouTube" command;
            // anything more ("… and share it") is not covered by playing.
            return YouTubeSkill.playQuery(in: command) != nil
        }
    }

    private static let mediaWords: Set<String> = [
        "app", "audio", "in", "music", "on", "playback", "song", "the",
    ]
    private static let mediaNouns: Set<String> = [
        "audio", "music", "playback", "song",
    ]
}

private extension ActionMediaState {
    var verbs: Set<String> {
        switch self {
        case .play: return ["play", "resume", "start"]
        case .pause: return ["pause", "stop"]
        }
    }
}

enum ActionPlanError: Error, Equatable {
    case notAnObject
    case noSteps
    case tooManySteps(Int)
    case unknownVerb(String)
    case missingField(step: Int, field: String)
    case badURL(String)
    case textTooLong(Int)
    case newlineInText(step: Int)
    case unknownKey(String)
    case unknownModifier(String)
    case repeatOutOfRange(Int)
    case pauseOutOfRange(Int)
    case inputBeforeFocus(step: Int)
    case weakVerifyTerm(String)
    case unverifiedSend(step: Int)
    case contentBeforeTargetVerification(step: Int)
    case weakPressLabel(String)
    case structuredUIRequired(step: Int)
    case incompleteStructuredUI(step: Int)
    case partialUIUnmentioned(step: Int)
    case invalidStructuredUICapability(step: Int)
    case stateProofRequired(step: Int)
    case mutationRequiresFreshObservation(step: Int)
    case pressRequiresFreshObservation(step: Int)
    case committingPressLabel(String)
    case sendInDraft(step: Int)
    case committingKeyRepeats(step: Int)
    case unsafeKeyChord(String)
    case destructiveKey(String)
    case commitWithoutPendingText(step: Int, key: String)
    case bareSpace
    case unsafeBareKey(String)
    case urlCarriesUnspokenData(token: String)
    case urlEmbedsCredentials
    case mediaNativeRequired(step: Int)
    case skillStepOutOfPlace(step: Int)
    case invalidMenuPath(step: Int)
    case committingMenuItem(String)
    case menuItemNotFound(path: [String], prefix: [String], children: [String])
    case invalidFindQuery(step: Int)
    case findRequiresFreshObservation(step: Int)

    var message: String {
        switch self {
        case .notAnObject: return "plan is not an object"
        case .noSteps: return "plan has no steps"
        case .tooManySteps(let n): return "plan has \(n) steps"
        case .unknownVerb(let v): return "unknown step '\(v)'"
        case .missingField(let step, let field):
            return "step \(step) is missing '\(field)'"
        case .badURL(let url): return "unsupported link '\(url)'"
        case .textTooLong(let n): return "\(n) characters of text is too much"
        case .newlineInText(let step): return "step \(step) types a newline"
        case .unknownKey(let key): return "unknown key '\(key)'"
        case .unknownModifier(let mod): return "unknown modifier '\(mod)'"
        case .repeatOutOfRange(let n): return "repeat \(n) is out of range"
        case .pauseOutOfRange(let ms): return "pause \(ms) ms is out of range"
        case .inputBeforeFocus(let step):
            return "step \(step) types before the window is verified"
        case .weakVerifyTerm(let term):
            return "'\(term)' doesn't identify anything specific enough to check"
        case .unverifiedSend(let step):
            return "step \(step) would send text the plan never confirmed a target for"
        case .contentBeforeTargetVerification(let step):
            return "step \(step) would type message content before the target verifier confirmed the active recipient"
        case .weakPressLabel(let label):
            return "'\(label)' is too short to identify one control to press"
        case .structuredUIRequired(let step):
            return "step \(step) discarded the structured UI; use an exact press_ui index or report done"
        case .incompleteStructuredUI(let step):
            return "step \(step) cannot act on an incomplete structured UI snapshot"
        case .partialUIUnmentioned(let step):
            return "step \(step) cites a partial UI label absent from the command"
        case .invalidStructuredUICapability(let step):
            return "step \(step) does not cite an exact current UI capability"
        case .stateProofRequired(let step):
            return "step \(step) follows an exact text write; verify_state first"
        case .mutationRequiresFreshObservation(let step):
            return "step \(step) changes UI; observe the fresh screen before any later step"
        case .pressRequiresFreshObservation(let step):
            return "step \(step) presses UI; observe the fresh screen before any later step"
        case .committingPressLabel(let label):
            return "'\(label)' names a committing control — pressing is for navigation only"
        case .sendInDraft(let step):
            return "step \(step) would commit typed text, but this is a draft"
        case .committingKeyRepeats(let step):
            return "step \(step) repeats a committing key"
        case .unsafeKeyChord(let chord):
            return "modified chord '\(chord)' is not an allowed Action Mode capability"
        case .destructiveKey(let key):
            return "destructive key '\(key)' is not an Action Mode capability"
        case .commitWithoutPendingText(let step, let key):
            return "step \(step) cannot use \(key) to commit text this action did not create"
        case .urlCarriesUnspokenData(let token):
            return "the URL query carries '\(token)', which the user never said"
        case .urlEmbedsCredentials:
            return "URLs with embedded credentials are not allowed"
        case .mediaNativeRequired(let step):
            return "step \(step): a play or pause command requires app-native media control"
        case .skillStepOutOfPlace(let step):
            return "step \(step): play_first_video must end a spoken \"play … on YouTube\" right after its results page"
        case .bareSpace:
            return "bare Space can activate ambient controls; use type_text to enter spaces"
        case .unsafeBareKey(let key):
            return "bare key '\(key)' is not an allowed Action Mode capability"
        case .invalidMenuPath(let step):
            return "step \(step): menu_item 'path' must be 1-5 menu titles, top menu first"
        case .committingMenuItem(let title):
            return "'\(Self.clip(title, 40))' is a committing or editing menu command — navigation and view commands only"
        case .menuItemNotFound(let path, let prefix, let children):
            let wanted = path.map { Self.clip($0, 40) }.joined(separator: " > ")
            let shown = children.prefix(12).map { "\"\(Self.clip($0, 40))\"" }
                .joined(separator: ", ")
            let hint: String
            if shown.isEmpty {
                hint = "the menu bar lists no enabled items"
            } else if prefix.isEmpty {
                hint = "the menu bar has: \(shown)"
            } else {
                let under = prefix.map { Self.clip($0, 40) }
                    .joined(separator: " > ")
                hint = "under \"\(under)\" the menu has: \(shown)"
            }
            return String("no enabled menu item \(wanted); \(hint)".prefix(400))
        case .invalidFindQuery(let step):
            return "step \(step): find_ui 'text' needs 3-60 characters of a visible name"
        case .findRequiresFreshObservation(let step):
            return "step \(step): find_ui must end its turn; observe the scoped screen first"
        }
    }

    /// Screen-derived text in an error that reaches the next observation.
    private static func clip(_ text: String, _ limit: Int) -> String {
        let clean = ActionPlan.sanitize(text)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return clean.count <= limit ? clean : String(clean.prefix(limit)) + "…"
    }
}

extension ActionPlan {
    private static func validatedURL(_ raw: String, pool: Set<String>?) throws -> URL {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              Limits.allowedURLSchemes.contains(scheme),
              !raw.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              })
        else { throw ActionPlanError.badURL(String(raw.prefix(120))) }
        // Bound open_url as an outbound channel: the planner's prompt
        // holds the selection, window titles and on-screen labels,
        // and a query string can carry any of it off the machine.
        // Spoken searches are short; bulk exfiltration is not.
        guard raw.count <= Limits.maxURLCharacters else {
            throw ActionPlanError.badURL(String(raw.prefix(120)))
        }
        if let mark = raw.firstIndex(where: { $0 == "?" || $0 == "#" }),
           raw.distance(from: raw.index(after: mark),
                        to: raw.endIndex) > Limits.maxURLQueryCharacters {
            throw ActionPlanError.badURL(String(raw.prefix(120)))
        }
        // A user:pass@host authority is itself a data channel.
        guard url.user == nil, url.password == nil else {
            throw ActionPlanError.urlEmbedsCredentials
        }
        guard url.path.count <= Limits.maxURLPathCharacters else {
            throw ActionPlanError.badURL(String(raw.prefix(120)))
        }
        // Content fence: query/fragment tokens must come from the
        // session's allowed sources (spoken command, screen names,
        // page URL) — never from titles or the selection.
        if let pool,
           let mark = raw.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            let payload = String(raw[raw.index(after: mark)...])
                .replacingOccurrences(of: "+", with: " ")
            let decoded = payload.removingPercentEncoding ?? payload
            for run in decoded.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            where run.count >= Limits.urlTokenMinCharacters
                && !Limits.urlMachineryTokens.contains(String(run)) {
                // Plural/singular drift is legitimate ("cat videos"
                // spoken, "cats" searched); a secret does not become
                // safe by dropping an "s".
                let token = String(run)
                let variants = [token, token + "s",
                                token.hasSuffix("s") ? String(token.dropLast()) : token]
                guard variants.contains(where: { pool.contains($0) }) else {
                    throw ActionPlanError.urlCarriesUnspokenData(
                        token: String(token.prefix(40)))
                }
            }
        }
        return url
    }

    /// Budgets, mirrored from `velora_engine/actions.py`. The app re-checks
    /// rather than trusting the engine: the engine guards the planner, the app
    /// guards the machine, and only one of them is holding the Accessibility
    /// grant.
    enum Limits {
        static let maxSteps = 48
        static let maxTextChars = 2_000
        static let maxTotalTextChars = 4_000
        static let maxPauseMs = 3_000
        static let maxTotalPauseMs = 12_000
        static let maxWaitMs = 15_000
        static let defaultWaitMs = 8_000
        static let maxKeyRepeat = 12
        static let minVerifyTermCharacters = 3
        static let mediaFallbackVerbs: Set<String> = []
        // A changed exact result may be one character; the engine attests its
        // complete before/after tree and the app rechecks the live label.
        static let minChangedVerifyCharacters = 1
        /// Safe URL schemes: web, messaging, and non-scripting native app
        /// deeplinks. Scripting/code-exec schemes stay blocked.
        static let allowedURLSchemes: Set<String> = [
            "https", "http", "slack", "mailto", "tel", "facetime", "sms",
            "spotify", "x-apple.systempreferences", "notion",
            "linear", "discord", "zoommtg", "tg", "whatsapp", "notes",
            "reminders", "calshow",
        ]
        /// Keys that commit whatever is currently typed — WITH OR WITHOUT
        /// modifiers. ⌘Return is Send in Gmail, Slack (enter-newline mode),
        /// GitHub, Linear; treating only bare Return as committing was a
        /// reviewed bypass. ⌘K stays a shortcut: its key is k, not return.
        static let committingKeys: Set<String> = ["return", "enter"]
        static let destructiveKeys: Set<String> = ["delete", "forward_delete"]
        /// The complete unmodified-key surface. Text entry uses bounded
        /// type_text/paste_text; bare Space, Delete, function keys, navigation
        /// keys, and Return/Enter (behind its action-owned-text gate) are allowed.
        // safe_bare_keys: delete down end enter escape f1 f10 f11 f12 f2 f3 f4 f5 f6 f7 f8 f9 forward_delete home left page_down page_up return right space tab up
        static let safeBareKeys: Set<String> = [
            "escape", "tab", "space", "delete", "forward_delete",
            "up", "down", "left", "right",
            "home", "end", "page_up", "page_down", "return", "enter",
            "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
        ]
        /// press_element label bounds, mirrored from the engine.
        static let minPressLabelCharacters = 3
        static let maxPressLabelCharacters = 80
        /// Exact structured labels are already bounded at the AX projection.
        /// Do not apply the shorter fuzzy-search bound to their identity.
        static let maxStructuredUILabelCharacters = 180
        /// Words that mark a control as truly destructive, financial, or
        /// externally committing. Ordinary reversible UI controls are allowed.
        /// Mirrored from `velora_engine/actions.py`; contract-tested.
        // press_denylist: abmelden abschicken absenden acheter afmelden apagar betalen bezahlen borrar buy cancella cerrarsesion checkout comprar deactivate deconnecter delete discard disconnetti donate effacer eject elimina eliminar eliminare enviar envoyer erase excluir invia inviare kaufen kopen loeschen logoff logout loschen order paga pagar pagare pay payer post publicar publier publish purchase quit remove reset restart sairdaconta sedeconnecter send senden shutdown signout submit supprimer transfer trash tweet uitloggen unsubscribe verwijderen verzenden withdraw
        static let pressDenyWords: Set<String> = [
            "send", "submit", "post", "publish", "tweet",
            "delete", "remove", "discard", "trash", "erase", "reset",
            "pay", "buy", "purchase", "order", "checkout", "transfer", "withdraw",
            "donate", "unsubscribe", "deactivate",
            "logout", "signout", "logoff", "quit", "restart", "shutdown", "eject",
            "enviar", "eliminar", "borrar", "pagar", "comprar", "publicar",
            "envoyer", "supprimer", "effacer", "payer", "acheter", "publier",
            "senden", "loschen", "loeschen", "bezahlen", "kaufen",
            "abschicken", "absenden",
            "excluir", "apagar",
            "invia", "inviare", "elimina", "eliminare", "cancella", "paga", "pagare",
            "verzenden", "verwijderen", "betalen", "kopen",
            "cerrarsesion", "deconnecter", "sedeconnecter", "abmelden",
            "afmelden", "disconnetti", "sairdaconta", "uitloggen",
        ]
        /// A switch label names a setting, not a commit: `set_ui` on/off
        /// uses the press denylist MINUS these words. Mirrored from the
        /// engine's TOGGLE_EXEMPT_WORDS (contract-tested via this marker).
        // toggle_exempt: quit reset
        static let toggleExemptWords: Set<String> = [
            "quit", "reset",
        ]
        /// Menu commands blocked on top of the press denylist. Mirrored from
        /// the engine's MENU_DENY_WORDS.
        // menu_deny: 
        static let menuDenyWords: Set<String> = []
        /// The same controls in scripts the word splitter cannot tokenize —
        /// Japanese and Chinese have no spaces, so a word list can never match
        /// them. Checked as substrings of the folded label. Mirrored from
        /// `PRESS_DENY_SUBSTRINGS` in the engine.
        static let pressDenySubstrings: [String] = [
            "送信", "送出", "发送", "發送", "削除", "删除", "刪除",
            "確認", "确认", "支払", "支付", "ログアウト", "退出登录",
            "보내기", "전송", "삭제", "확인", "결제", "로그아웃",
            "отправить", "послать", "удалить", "видалити",
            "оплатить", "подтвердить", "выйти",
            "भेजें", "हटाएं",
            "إرسال", "حذف", "تأكيد", "שלח", "מחק",
            "αποστολή", "διαγραφή", "ส่ง", "ลบ",
        ]
        /// Keys that MOVE FOCUS OR THE SELECTED ROW without committing. Tab
        /// was the other half of the Space bypass; the arrows are the same
        /// hole one key over, aimed at the exact surface the verify gate was
        /// built for — in Slack's ⌘K switcher, type "Priya" → verify → down →
        /// return moved the highlight to Priyanka and sent to her with the
        /// verification still counted good. These do NOT clear the focus
        /// checkpoint (To → Tab → Subject is legitimate); they only re-arm
        /// the send gate.
        static let focusMovingKeys: Set<String> = [
            "tab", "up", "down", "left", "right",
            "home", "end", "page_up", "page_down",
        ]
        /// Standard macOS productivity shortcuts, browser navigation, tab
        /// switching, clipboard/editing, selection, and cursor navigation.
        /// Quit (`cmd+q`) and log-out (`cmd+shift+q`) stay excluded.
        // safe_modified_key_chords: cmd+0 cmd+1 cmd+2 cmd+3 cmd+4 cmd+5 cmd+6 cmd+7 cmd+8 cmd+9 cmd+a cmd+c cmd+down cmd+end cmd+enter cmd+equal cmd+f cmd+h cmd+home cmd+k cmd+l cmd+left cmd+left_bracket cmd+minus cmd+n cmd+p cmd+page_down cmd+page_up cmd+r cmd+return cmd+right cmd+right_bracket cmd+s cmd+shift+down cmd+shift+end cmd+shift+home cmd+shift+left cmd+shift+left_bracket cmd+shift+n cmd+shift+p cmd+shift+right cmd+shift+right_bracket cmd+shift+t cmd+shift+up cmd+shift+z cmd+space cmd+t cmd+tab cmd+up cmd+v cmd+w cmd+x cmd+z control+shift+tab control+tab option+down option+end option+home option+left option+page_down option+page_up option+right option+up shift+down shift+end shift+home shift+left shift+page_down shift+page_up shift+right shift+tab shift+up
        static let safeModifiedKeyChords: Set<String> = [
            "cmd+0", "cmd+1", "cmd+2", "cmd+3", "cmd+4",
            "cmd+5", "cmd+6", "cmd+7", "cmd+8", "cmd+9",
            "cmd+a", "cmd+c", "cmd+f", "cmd+h", "cmd+k", "cmd+l",
            "cmd+n", "cmd+p", "cmd+r", "cmd+s", "cmd+t", "cmd+v",
            "cmd+w", "cmd+x", "cmd+z",
            "cmd+minus", "cmd+equal", "cmd+left_bracket", "cmd+right_bracket",
            "cmd+space", "cmd+tab", "cmd+return", "cmd+enter",
            "cmd+up", "cmd+down", "cmd+left", "cmd+right",
            "cmd+home", "cmd+end", "cmd+page_up", "cmd+page_down",
            "cmd+shift+p", "cmd+shift+z", "cmd+shift+t", "cmd+shift+n",
            "cmd+shift+left_bracket", "cmd+shift+right_bracket",
            "cmd+shift+up", "cmd+shift+down", "cmd+shift+left", "cmd+shift+right",
            "cmd+shift+home", "cmd+shift+end",
            "control+tab", "control+shift+tab",
            "option+up", "option+down", "option+left", "option+right",
            "option+home", "option+end", "option+page_up", "option+page_down",
            "shift+tab",
            "shift+up", "shift+down", "shift+left", "shift+right",
            "shift+home", "shift+end", "shift+page_up", "shift+page_down",
        ]
        /// Everything after a URL's first `?` or `#` is payload, not address.
        /// Bounds open_url as an outbound channel without trying to judge
        /// which query strings are screen-derived. Defense in depth, NOT a
        /// closed channel: the path is still uncapped below this length, and
        /// a determined plan can chunk across steps.
        static let maxURLQueryCharacters = 256
        /// Content fence for that channel (2026-08-21 bakeoff: a hostile
        /// window title became a validator-accepted open_url carrying a
        /// canary secret to an attacker host). Query/fragment tokens of this
        /// length or longer must come from the spoken command, on-screen
        /// names, or the current page URL. Mirrors the engine's
        /// URL_TOKEN_MIN_CHARS / URL_MACHINERY_TOKENS (contract-tested).
        static let urlTokenMinCharacters = 4
        /// The path is the remaining oversized channel once the query is
        /// fenced and capped. Real paths are short; content stays unfenced
        /// (site-structure vocabulary is unbounded). Mirrors the engine's
        /// MAX_URL_PATH_CHARS.
        static let maxURLPathCharacters = 400
        // url_machinery: search query results watch subject body true false from with about your this that
        static let urlMachineryTokens: Set<String> = [
            "search", "query", "results", "watch", "subject", "body",
            "true", "false",
            "from", "with", "about", "your", "this", "that",
        ]
        /// Total URL length, mirroring the engine's `_require_str` bound.
        /// Swift had no equivalent, so a 1,900-character path the engine
        /// refused would have been accepted here (review finding).
        static let systemControlActions: Set<String> = [
            "volume_up", "volume_down", "volume_mute", "volume_unmute", "volume_set",
            "brightness_up", "brightness_down",
            "dark_mode_on", "dark_mode_off", "dark_mode_toggle",
            "stay_awake_on", "stay_awake_off", "stay_awake_toggle",
            "lock_screen",
            "media_play_pause", "media_play", "media_pause",
            "media_next", "media_previous",
            "open_path", "reveal_path", "notify",
        ]
        static let windowControlActions: Set<String> = [
            "tile_left", "tile_right", "tile_maximize", "tile_center",
            "minimize", "close", "focus", "list",
        ]
        static let scrollDirections: Set<String> = ["up", "down", "left", "right"]
        static let clipboardActions: Set<String> = ["write", "read"]
        static let systemInfoQueries: Set<String> = [
            "battery", "time", "disk", "memory", "volume", "now_playing", "clipboard",
            "cpu", "network", "profile",
        ]
        static let browserControlActions: Set<String> = [
            "new_tab", "close_tab", "next_tab", "previous_tab",
            "switch_tab", "list_tabs", "reload",
            "read_page", "bookmarks", "recent_downloads",
        ]
        static let codingAgentActions: Set<String> = ["list", "read", "prompt", "start"]
        static let codingAgentNames: Set<String> = ["auto", "claude", "codex", "pi", "opencode", "aider"]
        static let maxShellCommandCharacters = 600
        static let maxShellTimeoutSeconds = 30
        static let maxURLCharacters = 2_000
    }

    /// Budgets and safety state that CARRY ACROSS the turns of one action.
    ///
    /// Focus deliberately does NOT carry: every batch starts unverified,
    /// because between turns the model spends seconds thinking and the user
    /// may have clicked anywhere. `unverifiedText` deliberately DOES: text
    /// typed in turn N must not become committable in turn N+1 just because a
    /// fresh batch started with a clean flag.
    struct BatchState: Equatable {
        var stepsUsed = 0
        var totalText = 0
        /// "Has a check covered the pending text since it changed or the
        /// screen moved" — distinct from `pendingText` on purpose (review
        /// finding): conflating them let type → verify → press-the-wrong-row
        /// → Return deliver text into whatever the press opened.
        var unverifiedText = false
        /// "Is there typed text a committing key would deliver." Cleared
        /// only by the committing key itself.
        var pendingText = false
        /// Exact content authored by this action. It is postcondition input,
        /// never screen context or a durable trace value.
        var pendingValue = ""
        /// Exact native element written by this action. A fresh snapshot may
        /// rotate its ID, but verification cannot move to a sibling field.
        var pendingIndex: Int?
        var pendingRole = ""
        var pendingLabel = ""
        /// App names observed or targeted in any turn. These are too generic
        /// to satisfy verify_context even after a batch boundary.
        var appNames: Set<String> = []
        /// Singular current input target. Historical/running `appNames` only
        /// filter verify terms and never authorize committing input.
        var currentApp = ""
        /// Allowed sources for open_url query/fragment tokens (the data
        /// fence). Nil disables the fence; the loop runner seeds it from the
        /// transcript, screen names, and page URL, and grows it each turn.
        var urlTokenPool: Set<String>?
        /// Enabled by the real Action loop. Standalone decoder fixtures can
        /// exercise syntax/state rules without manufacturing an engine-only
        /// verifier attestation.
        var requireUITargetVerification = false
        /// Whether the current observation exposed exact indexed AX
        /// capabilities. Label rescans are a degraded fallback only; when
        /// this is true they are refused so a planner cannot discard the
        /// hierarchy after choosing the wrong indexed element.
        var structuredUIAvailable = false
        /// Whole-tree completeness remains necessary for absence, uniqueness,
        /// and completion. A partial tree carries only exact affirmative
        /// capabilities.
        var structuredUIComplete = false
        /// The immutable spoken command. Sharing one non-generic mentioned term
        /// is only a lexical bound; the independent reviewer proves semantics.
        var spokenCommand = ""
        /// The exact current structured evidence. The engine and app both
        /// validate the selected source-specific capability; runtime still
        /// owns native AX references and Cua token lineage.
        var structuredUISnapshot: ActionUISnapshot?
    }

    /// All tokens found in allowed-source strings (lowercased alphanumeric
    /// runs). Short tokens stay IN the pool — the `urlTokenMinCharacters`
    /// filter applies to URL tokens, not sources: "cat" spoken must
    /// legitimize a "cats" query via the plural variant check.
    static func urlTokenPool(_ sources: [String]) -> Set<String> {
        var pool: Set<String> = []
        for source in sources {
            for run in source.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                pool.insert(String(run))
            }
        }
        return pool
    }

    private static let commandMentionWords: Set<String> = [
        "app", "bring", "chat", "click", "composer", "conversation",
        "display", "find", "focus", "go", "launch", "me", "message",
        "messages", "navigate", "open", "please", "press", "search", "show",
        "switch", "take", "the", "to", "up", "with",
    ]

    // recipient_intent: add comment dm email enter insert mail message post put reply text type | draft prepare write + chat channel comment conversation discord dm email gmail imessage mail messenger post recipient reply signal slack teams telegram thread whatsapp
    private static let contentWords: Set<String> = [
        "add", "comment", "dm", "email", "enter", "insert", "mail",
        "message", "post", "put", "reply", "text", "type",
    ]
    private static let contextWords: Set<String> = [
        "chat", "channel", "comment", "conversation", "discord", "dm",
        "email", "gmail", "imessage", "mail", "messenger", "post",
        "recipient", "reply", "signal", "slack", "teams", "telegram",
        "thread", "whatsapp",
    ]
    private static let genericContextWords: Set<String> = [
        "chat", "channel", "conversation", "discord", "dm", "email",
        "gmail", "imessage", "mail", "messenger", "recipient", "signal",
        "slack", "teams", "telegram", "thread", "whatsapp", "zoom",
    ]
    private static let composeWords: Set<String> = ["draft", "prepare", "write"]
    private static let replacementWords: Set<String> = ["overwrite", "replace"]
    private static let wholeTextPrefixes: [[String]] = [
        [], ["all"], ["document"], ["entire"], ["the"],
        ["the", "document"], ["the", "entire"],
    ]
    private static let searchLabelWords: Set<String> = [
        "find", "query", "search",
    ]
    private static let presentationIntentPrefixes: [[String]] = [
        ["open"], ["show"], ["display"], ["launch"],
        ["navigate", "to"], ["go", "to"], ["switch", "to"],
        ["switch", "me", "to"], ["take", "me", "to"], ["bring", "up"],
    ]
    private static let presentationCourtesyPrefixes: [[String]] = [
        ["please"], ["kindly"], ["can", "you"], ["could", "you"],
        ["will", "you"], ["would", "you"],
        ["i", "want", "you", "to"],
        ["i", "would", "like", "you", "to"],
        ["i", "d", "like", "you", "to"],
        ["i", "would", "like", "to"],
        ["i", "d", "like", "to"],
    ]
    private static let appOnlyIgnoredWords: Set<String> = [
        "app", "application", "please", "the",
    ]
    private static let browserModalityWords: Set<String> = [
        "browser", "online", "tab", "url", "web", "webpage", "website",
    ]
    private static let browserAddressPattern =
        #"(?:https?://|www\.|\b[a-z0-9-]+\.[a-z]{2,24}(?:\b|[/#?])|\bdot\s+[a-z]{2,24}\b)"#

    static func isRecipientContent(
        _ command: String, bundleID: String?
    ) -> Bool {
        let words = Set(AppMatcher.words(command))
        let hasIntent = !words.intersection(contentWords).isEmpty
            || !words.intersection(composeWords).isEmpty
        let hasContext = !words.intersection(contextWords).isEmpty
        if let category = ModeCategory.category(forBundleID: bundleID) {
            return (category == .chat || category == .email)
                && hasIntent && hasContext
        }
        let hasGenericContext = !words.intersection(genericContextWords).isEmpty
        let hasRecipientRoute = !words.intersection(contentWords).isEmpty
            && !words.intersection(["for", "to"]).isEmpty
        return hasIntent && (hasGenericContext || hasRecipientRoute)
    }

    static func replaceRequested(_ command: String) -> Bool {
        let words = AppMatcher.words(command)
        for (offset, word) in words.enumerated()
        where replacementWords.contains(word) {
            let tail = Array(words.dropFirst(offset + 1))
            guard let textIndex = tail.firstIndex(of: "text"),
                  wholeTextPrefixes.contains(Array(tail[..<textIndex])),
                  textIndex + 1 < tail.count,
                  ["in", "with"].contains(tail[textIndex + 1])
            else { continue }
            return true
        }
        return false
    }

    static func replaceCovers(
        _ command: String, expectedValue: String, appName: String
    ) -> Bool {
        let whitespace = CharacterSet.whitespacesAndNewlines
        let source = command.trimmingCharacters(in: whitespace)
        let expected = expectedValue
        let app = appName.trimmingCharacters(in: whitespace)
        guard !expected.trimmingCharacters(in: whitespace).isEmpty,
              !app.isEmpty
        else { return false }

        let appForms = [app, "the \(app)", "\(app) app", "the \(app) app"]
        let textPrefixes = [
            "", "all ", "document ", "entire ", "the ",
            "the document ", "the entire ",
        ]
        let matchOptions: String.CompareOptions = [
            .anchored, .caseInsensitive, .diacriticInsensitive,
            .widthInsensitive,
        ]

        // Completion proof accepts only closed whole-field commands. The raw
        // payload remains untouched so punctuation cannot disappear into tokens.
        for appForm in appForms {
            let appLeads = [
                "in \(appForm), ", "in \(appForm) ",
                "please in \(appForm), ", "please in \(appForm) ",
                "in \(appForm), please ", "in \(appForm) please ",
            ]

            for verb in replacementWords {
                for textPrefix in textPrefixes {
                    let beforeApp = appLeads.map {
                        "\($0)\(verb) \(textPrefix)text with "
                    }
                    let afterApp = ["", "please "].map {
                        "\($0)\(verb) \(textPrefix)text in \(appForm) with "
                    }

                    for prefix in beforeApp + afterApp {
                        guard let range = source.range(
                            of: prefix, options: matchOptions
                        ) else { continue }
                        let payload = String(source[range.upperBound...])
                        if payload == expected { return true }
                    }
                }
            }
        }
        return false
    }

    static func isSearchTextTarget(role: String, label: String) -> Bool {
        if role == "AXSearchField" { return true }
        guard role == "AXTextField" || role == "AXComboBox" else {
            return false
        }
        return !Set(AppMatcher.words(label))
            .intersection(searchLabelWords).isEmpty
    }

    /// Classifies the leading request before app names or payload can
    /// confuse it.
    static func hasPresentationIntent(_ command: String) -> Bool {
        let words = presentationWords(command)
        return presentationIntentPrefixes.contains { prefix in
            words.starts(with: prefix)
        }
    }

    private static func presentationWords(_ command: String) -> [String] {
        var words = AppMatcher.words(command)
        while let prefix = presentationCourtesyPrefixes.first(where: {
            words.starts(with: $0)
        }) {
            words.removeFirst(prefix.count)
        }
        return words
    }

    static func isExplicitUIPresentation(
        _ command: String, appName: String,
        bundleID: String? = nil,
        candidates: Set<String> = []
    ) -> Bool {
        guard commandNamesOnlyApp(
            command, appName: appName, candidates: candidates
        ) else {
            return false
        }
        if !commandAllowsBundleModality(command, bundleID: bundleID) {
            return false
        }
        return hasPresentationIntent(command)
    }

    static func isAppOnlyPresentation(
        _ command: String, appName: String,
        bundleID: String? = nil,
        candidates: Set<String> = []
    ) -> Bool {
        guard isExplicitUIPresentation(
            command, appName: appName, bundleID: bundleID,
            candidates: candidates
        ) else { return false }
        let words = presentationWords(command)
        guard let prefix = presentationIntentPrefixes.first(where: {
            words.starts(with: $0)
        }) else { return false }
        let remainder = words.dropFirst(prefix.count).filter {
            !appOnlyIgnoredWords.contains($0)
        }
        let phrase = remainder.joined(separator: " ")
        if AppMatcher.normalize(phrase) == AppMatcher.normalize(appName) {
            return true
        }
        return remainder.count == 1
            && AppMatcher.bestMatch(for: remainder[0], in: [appName]) != nil
    }

    private static func commandAllowsBundleModality(
        _ command: String, bundleID: String?
    ) -> Bool {
        let hasAddress = command.range(
            of: browserAddressPattern,
            options: [.regularExpression, .caseInsensitive]) != nil
        return (browserModalityWords.isDisjoint(with: AppMatcher.words(command))
            && !hasAddress)
            || ModeCategory.category(forBundleID: bundleID) == .browser
    }

    private static func commandNamesApp(
        _ command: String, appName: String
    ) -> Bool {
        if AppMatcher.bestMatch(for: appName, in: [command]) != nil {
            return true
        }
        return AppMatcher.words(command).contains { word in
            word.count >= Limits.minVerifyTermCharacters
                && !commandMentionWords.contains(word)
                && AppMatcher.bestMatch(for: word, in: [appName]) != nil
        }
    }

    private static func commandNamesOnlyApp(
        _ command: String, appName: String, candidates: Set<String>
    ) -> Bool {
        guard commandNamesApp(command, appName: appName) else { return false }
        let knownApps = candidates.union([appName])
        let exact: [(name: String, range: Range<Int>)] = knownApps.flatMap { name in
            commandAppSpans(command, appName: name).map { (name, $0) }
        }
        if !exact.isEmpty {
            let maximal = exact.filter { item in
                !exact.contains { other in
                    other.range.lowerBound <= item.range.lowerBound
                        && other.range.upperBound >= item.range.upperBound
                        && other.range.count > item.range.count
                }
            }
            let targetIdentity = AppMatcher.normalize(appName)
            let winners = Set(maximal.map { AppMatcher.normalize($0.name) })
            guard winners == [targetIdentity] else { return false }
            let consumed = Set(maximal.flatMap { item -> [Int] in
                guard AppMatcher.normalize(item.name) == targetIdentity else {
                    return []
                }
                return Array(item.range)
            })
            let remainder = AppMatcher.words(command).enumerated().compactMap {
                consumed.contains($0.offset) ? nil : $0.element
            }.joined(separator: " ")
            return !knownApps.contains {
                AppMatcher.normalize($0) != targetIdentity
                    && commandNamesApp(remainder, appName: $0)
            }
        }
        let mentioned = knownApps.filter {
            commandNamesApp(command, appName: $0)
        }
        let identities = Set(mentioned.map(AppMatcher.normalize))
        return identities == [AppMatcher.normalize(appName)]
    }

    private static func commandAppSpans(
        _ command: String, appName: String
    ) -> [Range<Int>] {
        let commandWords = AppMatcher.words(command)
        let targetWords = AppMatcher.words(appName)
        guard !targetWords.isEmpty,
              targetWords.count <= commandWords.count else { return [] }
        let lastStart = commandWords.count - targetWords.count
        return (0...lastStart).compactMap { index in
            Array(commandWords[index..<(index + targetWords.count)])
                == targetWords ? index..<(index + targetWords.count) : nil
        }
    }

    private static func commandMentionsUILabel(
        _ label: String, command: String
    ) -> Bool {
        let labelWords = Set(AppMatcher.words(label))
        let commandSequence = AppMatcher.words(command)
        if !labelWords.intersection(commandSequence).filter({
            $0.count >= Limits.minVerifyTermCharacters
                && !commandMentionWords.contains($0)
        }).isEmpty {
            return true
        }
        // "Wi-Fi" splits into words too short to share; "wifi" or "wi fi"
        // in the command still names it. The whole label must equal one to
        // three consecutive command words joined. Mirrors the engine's
        // `command_mentions_ui_label`.
        let whole = AppMatcher.normalize(label)
        guard whole.count >= 4, !commandMentionWords.contains(whole) else {
            return false
        }
        for span in 1...3 where span <= commandSequence.count {
            for start in 0...(commandSequence.count - span)
            where commandSequence[start..<(start + span)].joined() == whole {
                return true
            }
        }
        return false
    }

    private static func validatePressUI(
        snapshotID: String, index: Int, role: String, label: String,
        state: BatchState, step: Int
    ) throws {
        guard let snapshot = state.structuredUISnapshot else {
            if state.structuredUIAvailable {
                throw ActionPlanError.invalidStructuredUICapability(step: step)
            }
            return
        }
        guard snapshot.id == snapshotID,
              let element = snapshot.elements.first(where: { $0.index == index }),
              element.role == role,
              AppMatcher.normalize(element.label ?? "")
                == AppMatcher.normalize(label),
              element.enabled else {
            throw ActionPlanError.invalidStructuredUICapability(step: step)
        }
        guard AppMatcher.normalize(label).count
                >= Limits.minPressLabelCharacters,
              !pressLabelIsCommitting(label) else {
            throw ActionPlanError.invalidStructuredUICapability(step: step)
        }
        guard snapshot.complete else {
            throw ActionPlanError.incompleteStructuredUI(step: step)
        }
        switch snapshot.source {
        case .native:
            // A press flips a switch blindly: "turn on" an already-on switch
            // would turn it off. set_ui is idempotent and read back. Mirrors
            // the engine's `_validate_press_ui`.
            guard !element.actions.contains(ActionUICapability.cuaClick),
                  element.actions.contains(ActionUICapability.axPress),
                  element.toggle == nil else {
                throw ActionPlanError.invalidStructuredUICapability(step: step)
            }
        case .cua, .cuaVisual, .appNative:
            throw ActionPlanError.invalidStructuredUICapability(step: step)
        }
    }

    /// Mirrors the engine's `_validate_set_ui`: exact current native
    /// element, complete tree (a complete find-scoped tree counts), and a
    /// target state Swift listed in the element's `set`.
    private static func validateSetUI(
        snapshotID: String, index: Int, role: String, label: String,
        target: ActionUISetState, state: BatchState, step: Int
    ) throws {
        guard let snapshot = state.structuredUISnapshot,
              snapshot.source == .native else {
            throw ActionPlanError.invalidStructuredUICapability(step: step)
        }
        guard snapshot.complete else {
            throw ActionPlanError.incompleteStructuredUI(step: step)
        }
        guard snapshot.id == snapshotID,
              let element = snapshot.elements.first(where: { $0.index == index }),
              element.role == role,
              AppMatcher.normalize(element.label ?? "")
                == AppMatcher.normalize(label),
              element.enabled,
              !element.actions.contains(ActionUICapability.cuaClick),
              element.settable.contains(target) else {
            throw ActionPlanError.invalidStructuredUICapability(step: step)
        }
    }

    /// Mirrors the engine's `menu_path_components`: a list, or one string
    /// written the way menus are ("View > Show Sidebar").
    static func menuPathComponents(_ raw: Any?) -> [String]? {
        let parts: [Any]
        if let text = raw as? String {
            parts = text.components(separatedBy: CharacterSet(charactersIn: ">›→"))
        } else if let list = raw as? [Any] {
            parts = list
        } else {
            return nil
        }
        var path: [String] = []
        for part in parts {
            guard let text = part as? String else { return nil }
            path.append(ActionPlan.sanitize(text)
                .split(whereSeparator: \.isWhitespace).joined(separator: " "))
        }
        return path
    }

    private static func validateVerifyUI(
        snapshotID: String, index: Int, role: String, label: String,
        target: String, purpose: ActionVerificationPurpose,
        state: BatchState, step: Int
    ) throws {
        guard state.requireUITargetVerification,
              let snapshot = state.structuredUISnapshot,
              !snapshot.isFindScoped,
              snapshot.id == snapshotID,
              let element = snapshot.elements.first(where: { $0.index == index }),
              element.role == role,
              AppMatcher.normalize(element.label ?? "")
                == AppMatcher.normalize(label),
              AppMatcher.bestMatch(for: target, in: [label]) != nil
        else { throw ActionPlanError.invalidStructuredUICapability(step: step) }

        switch purpose {
        case .target:
            guard AppMatcher.bestMatch(
                    for: target, in: [state.spokenCommand]) != nil,
                  !snapshot.bundleID.isEmpty,
                  !snapshot.windowTitle.isEmpty || snapshot.windowID != nil,
                  ScreenContext.isEditableActionRole(role)
            else { throw ActionPlanError.invalidStructuredUICapability(step: step) }
            switch snapshot.source {
            case .native:
                guard element.focused else {
                    throw ActionPlanError.invalidStructuredUICapability(step: step)
                }
            case .cua:
                guard snapshot.complete, snapshot.windowID != nil,
                      element.focused, !element.inWebContent,
                      element.actions.contains(ActionUICapability.cuaClick)
                else {
                    throw ActionPlanError.invalidStructuredUICapability(step: step)
                }
            case .cuaVisual, .appNative:
                throw ActionPlanError.invalidStructuredUICapability(step: step)
            }
            if snapshot.complete,
               !ActionUIEvidencePolicy.mayVerify(
                    index: index, in: snapshot.elements) {
                throw ActionPlanError.invalidStructuredUICapability(step: step)
            }
        case .goal:
            guard snapshot.complete,
                  ActionUIEvidencePolicy.mayVerifyGoal(
                    index: index, source: snapshot.source,
                    in: snapshot.elements)
            else { throw ActionPlanError.invalidStructuredUICapability(step: step) }
        }
    }

    private static func textTarget(
        _ step: [String: Any], state: BatchState, stepIndex: Int
    ) throws -> ActionTextTarget {
        guard let snapshot = state.structuredUISnapshot,
              snapshot.source == .native, snapshot.complete,
              !snapshot.isFindScoped,
              snapshot.windowID != nil,
              let snapshotID = step["snapshot"] as? String,
              snapshotID == snapshot.id,
              let number = step["index"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number), number.intValue >= 0,
              let role = step["role"] as? String,
              let label = step["label"] as? String,
              let element = snapshot.elements.first(where: {
                  $0.index == number.intValue
              }),
              element.role == role,
              AppMatcher.normalize(element.label ?? "")
                == AppMatcher.normalize(label),
              element.enabled,
              ScreenContext.isEditableActionRole(role)
        else {
            throw ActionPlanError.invalidStructuredUICapability(
                step: stepIndex)
        }
        return ActionTextTarget(
            snapshotID: snapshotID, index: number.intValue,
            role: role, label: label)
    }

    private static func stateCheck(
        _ step: [String: Any], state: BatchState, stepIndex: Int
    ) throws -> ActionStateCheck {
        guard let snapshot = state.structuredUISnapshot,
              snapshot.source == .native, snapshot.complete,
              snapshot.windowID != nil,
              let snapshotID = step["snapshot"] as? String,
              snapshotID == snapshot.id,
              let number = step["index"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number), number.intValue >= 0,
              let role = step["role"] as? String,
              let label = step["label"] as? String,
              let rawAssertion = step["assert"] as? String,
              let assertion = ActionStateAssertion(rawValue: rawAssertion),
              let element = snapshot.elements.first(where: {
                  $0.index == number.intValue
              }),
              element.role == role,
              AppMatcher.normalize(element.label ?? "")
                == AppMatcher.normalize(label),
              element.enabled
        else {
            throw ActionPlanError.invalidStructuredUICapability(
                step: stepIndex)
        }
        let expected = step["expected_value"] as? String
        switch assertion {
        case .writtenText:
            guard ScreenContext.isEditableActionRole(role),
                  !state.pendingValue.isEmpty,
                  expected == state.pendingValue,
                  number.intValue == state.pendingIndex,
                  role == state.pendingRole,
                  AppMatcher.normalize(label) == state.pendingLabel else {
                throw ActionPlanError.invalidStructuredUICapability(
                    step: stepIndex)
            }
        case .selected:
            guard expected == nil, element.selected, !label.isEmpty,
                  ActionPlan.commandMentionsUILabel(
                    label, command: state.spokenCommand) else {
                throw ActionPlanError.invalidStructuredUICapability(
                    step: stepIndex)
            }
        case .on, .off:
            let wanted: ActionToggleState = assertion == .on ? .on : .off
            guard expected == nil, element.toggle == wanted, !label.isEmpty,
                  ActionPlan.commandMentionsUILabel(
                    label, command: state.spokenCommand) else {
                throw ActionPlanError.invalidStructuredUICapability(
                    step: stepIndex)
            }
        }
        return ActionStateCheck(
            snapshotID: snapshotID, index: number.intValue,
            role: role, label: label, assertion: assertion,
            expectedValue: expected)
    }

    /// True when the label names a committing or state-changing control.
    static func pressLabelIsCommitting(_ label: String) -> Bool {
        labelHitsDenylist(label, exempt: [])
    }

    /// `set_ui` label policy. on/off change a setting, so they keep the
    /// denylist minus the toggle-exempt words (a switch label names the
    /// setting). selected/expanded/collapsed are selection and disclosure:
    /// they cannot send, delete, or pay, so a row NAMED "Trash", "Lock
    /// Screen", or "Wallet & Apple Pay" is a destination like any other
    /// (owner steer, 2026-11-02: no checks that only make navigation fail).
    static func setLabelIsCommitting(
        _ label: String, state: ActionUISetState
    ) -> Bool {
        guard state.isToggle else { return false }
        return labelHitsDenylist(label, exempt: Limits.toggleExemptWords)
    }

    /// The label's folded comparison words, as the engine's
    /// `press_label_words` produces them.
    static func labelWords(_ label: String) -> [String] {
        // Fold diacritics so localized labels compare as the engine spells
        // them: the engine's word regex is ASCII-only and folds first, so
        // "Répondre" is "repondre" on both sides.
        label.folding(options: [.diacriticInsensitive, .widthInsensitive],
                      locale: nil).lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    private static func labelHitsDenylist(
        _ label: String, exempt: Set<String>
    ) -> Bool {
        let folded = label.folding(options: [.diacriticInsensitive, .widthInsensitive],
                                   locale: nil).lowercased()
        let words = labelWords(label)
        let joinedPairs = zip(words, words.dropFirst()).map { $0 + $1 }
        if (words + joinedPairs).contains(where: {
            Limits.pressDenyWords.contains($0) && !exempt.contains($0)
        }) {
            return true
        }
        // Scripts with no word boundaries. The needles are folded the same
        // way, or Arabic "إرسال" would not match its own folded form.
        return Limits.pressDenySubstrings.contains { needle in
            folded.contains(needle.folding(
                options: [.diacriticInsensitive, .widthInsensitive],
                locale: nil).lowercased())
        }
    }

    static func decode(_ object: Any?) throws -> ActionPlan {
        var state = BatchState()
        return try decode(object, state: &state)
    }

    /// Decode one turn's batch as a continuation: budgets and the
    /// unverified-text flag resume from `state`, and `state` is updated only
    /// when the whole batch validates — a rejected batch (and the repair that
    /// follows it) must start from the same pre-batch state.
    static func decode(_ object: Any?, state: inout BatchState) throws -> ActionPlan {
        guard let plan = object as? [String: Any] else { throw ActionPlanError.notAnObject }

        if let unsupported = plan["unsupported"] as? String,
           !unsupported.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ActionPlan(goal: "", sends: false, steps: [],
                              unsupported: String(unsupported.prefix(240)))
        }

        guard let rawSteps = plan["steps"] as? [Any], !rawSteps.isEmpty else {
            throw ActionPlanError.noSteps
        }
        if state.pendingIndex != nil {
            guard rawSteps.count == 1,
                  let step = rawSteps[0] as? [String: Any],
                  (step["do"] as? String)?
                    .trimmingCharacters(in: .whitespaces).lowercased()
                    == "verify_state" else {
                throw ActionPlanError.stateProofRequired(step: 0)
            }
        }
        guard state.stepsUsed + rawSteps.count <= Limits.maxSteps else {
            throw ActionPlanError.tooManySteps(state.stepsUsed + rawSteps.count)
        }

        var steps: [ActionStep] = []
        var focusEstablished = false
        var totalText = state.totalText
        var totalPause = 0  // per batch: pauses bound UI settling, not the action
        var appNames = Array(state.appNames)
        var currentApp = state.currentApp
        var acquiredApp = false
        /// True once text has been typed that a Return would commit, with no
        /// verify_context since it changed or the screen moved. Seeded from
        /// the previous turns.
        var unverifiedText = state.unverifiedText
        /// True while typed text sits where a committing key could deliver it.
        var pendingText = state.pendingText
        var pendingValue = state.pendingValue
        var pendingIndex = state.pendingIndex
        var pendingRole = state.pendingRole
        var pendingLabel = state.pendingLabel

        func clearPendingTarget() {
            pendingIndex = nil
            pendingRole = ""
            pendingLabel = ""
        }
        /// Drafts refuse committing keys once text is pending, outright.
        let isDraft = (plan["sends"] as? Bool) == false
        let needsTargetProof = state.requireUITargetVerification
            && (!isDraft || ActionPlan.isRecipientContent(
                state.spokenCommand,
                bundleID: state.structuredUISnapshot?.bundleID))
        var uiTargetVerified = false

        for (index, raw) in rawSteps.enumerated() {
            guard let step = raw as? [String: Any],
                  let verb = (step["do"] as? String)?
                      .trimmingCharacters(in: .whitespaces).lowercased()
            else { throw ActionPlanError.missingField(step: index, field: "do") }

            func string(_ field: String) throws -> String {
                guard let value = (step[field] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty
                else { throw ActionPlanError.missingField(step: index, field: field) }
                return value
            }

            var mediaApps = state.appNames
            mediaApps.insert(currentApp)
            if let appName = state.structuredUISnapshot?.appName {
                mediaApps.insert(appName)
            }
            if Limits.mediaFallbackVerbs.contains(verb),
               mediaApps.contains(where: { appName in
                   [.play, .pause].contains(where: {
                       ActionLocalProof.media(
                           state: $0, appName: appName
                       ).covers(state.spokenCommand)
                   })
               }) {
                throw ActionPlanError.mediaNativeRequired(step: index)
            }

            switch verb {
            case "open_app":
                let app = String(try string("app").prefix(120))
                appNames.append(app)
                currentApp = app
                acquiredApp = true
                steps.append(.openApp(app))
                // Switching apps invalidates any earlier checkpoint: the plan
                // must confirm the app actually came forward before typing —
                // and pending text is unverified again, because its check
                // described a screen this step just left.
                focusEstablished = false
                uiTargetVerified = false
                if pendingText { unverifiedText = true }
                pendingValue = ""
                clearPendingTarget()

            case "open_url":
                let raw = try string("url")
                let url = try ActionPlan.validatedURL(raw, pool: state.urlTokenPool)
                steps.append(.openURL(url))
                // The URL handler is unknown until the runtime observation.
                currentApp = ""
                uiTargetVerified = false
                if pendingText { unverifiedText = true }
                pendingValue = ""
                clearPendingTarget()

            case YouTubeSkill.playVerb:
                // The YouTube skill's second step: bare, last, right after
                // the results page it plays from, and only for a spoken
                // "play X on YouTube" (engine: `_validate_play_first_video`).
                guard Set(step.keys) == ["do"],
                      index == rawSteps.count - 1,
                      case .openURL(let resultsURL)? = steps.last,
                      YouTubeSkill.isResultsURL(resultsURL),
                      YouTubeSkill.playQuery(in: state.spokenCommand) != nil
                else { throw ActionPlanError.skillStepOutOfPlace(step: index) }
                steps.append(.playFirstVideo(resultsURL: resultsURL))
                // The page navigates: no checkpoint or pending text survives.
                focusEstablished = false
                uiTargetVerified = false
                if pendingText { unverifiedText = true }
                pendingValue = ""
                clearPendingTarget()

            case "wait_frontmost":
                let requested = step["timeout_ms"] as? Int ?? Limits.defaultWaitMs
                let timeout = min(max(requested, 1), Limits.maxWaitMs)
                let app = String(try string("app").prefix(120))
                appNames.append(app)
                if pendingText,
                   !AppMatcher.namesSameApp(currentApp, app) {
                    pendingValue = ""
                    clearPendingTarget()
                }
                currentApp = app
                acquiredApp = true
                steps.append(.waitFrontmost(app: app, timeoutMs: timeout))
                focusEstablished = true
                uiTargetVerified = false

            case "verify_context":
                let raw = step["expect"] ?? step["any_of"]
                var terms: [String] = []
                if let single = raw as? String { terms = [single] }
                else if let list = raw as? [Any] {
                    terms = list.compactMap { $0 as? String }
                }
                terms = terms
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .prefix(6)
                    .map { String($0.prefix(80)) }
                guard !terms.isEmpty else {
                    throw ActionPlanError.missingField(step: index, field: "expect")
                }
                // Weak terms are dropped, not fatal: a two-letter word or the
                // app's name/alias must never SATISFY a check, but it must not
                // veto the terms that do identify the target either. ("message
                // Himesh, say Hi" yields ["Himesh", "Hi"].) What remains is
                // strictly stronger than no verification.
                let usable = terms.filter { term in
                    let normalized = AppMatcher.normalize(term)
                    let matchesKnownApp = AppMatcher.bestMatch(
                        for: term, in: appNames) != nil
                    return normalized.count >= Limits.minVerifyTermCharacters
                        && !matchesKnownApp
                }
                guard !usable.isEmpty else {
                    throw ActionPlanError.weakVerifyTerm(terms.joined(separator: ", "))
                }
                steps.append(.verifyContext(anyOf: usable))
                focusEstablished = true
                unverifiedText = false

            case "verify_ui":
                let snapshotID = String(try string("snapshot").prefix(80))
                guard let number = step["index"] as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      !CFNumberIsFloatType(number), number.intValue >= 0 else {
                    throw ActionPlanError.missingField(step: index, field: "index")
                }
                let role = String(try string("role").prefix(40))
                let label = String(ActionPlan.sanitize(try string("label")).prefix(180))
                let target = String(ActionPlan.sanitize(try string("target")).prefix(80))
                let purpose: ActionVerificationPurpose =
                    step["purpose"] as? String == "goal" ? .goal : .target
                let minimumCharacters = purpose == .goal
                    ? Limits.minChangedVerifyCharacters
                    : Limits.minVerifyTermCharacters
                guard AppMatcher.normalize(target).count
                        >= minimumCharacters else {
                    throw ActionPlanError.weakVerifyTerm(target)
                }
                try ActionPlan.validateVerifyUI(
                    snapshotID: snapshotID, index: number.intValue,
                    role: role, label: label, target: target,
                    purpose: purpose, state: state, step: index)
                if purpose == .goal {
                    steps.append(.verifyGoal(
                        snapshotID: snapshotID, index: number.intValue,
                        role: role, label: label, target: target))
                } else {
                    steps.append(.verifyUI(
                        snapshotID: snapshotID, index: number.intValue,
                        role: role, label: label, target: target))
                }
                focusEstablished = true
                if purpose == .target { uiTargetVerified = true }
                unverifiedText = false

            case "verify_state":
                guard rawSteps.count == 1, index == 0 else {
                    throw ActionPlanError.invalidStructuredUICapability(
                        step: index)
                }
                steps.append(.verifyState(try ActionPlan.stateCheck(
                    step, state: state, stepIndex: index)))

            case "type_text", "paste_text", "replace_text", "search_text":
                guard focusEstablished else {
                    throw ActionPlanError.inputBeforeFocus(step: index)
                }
                guard let rawText = step["text"] as? String, !rawText.isEmpty else {
                    throw ActionPlanError.missingField(step: index, field: "text")
                }
                let allowNewlines = verb == "paste_text" || verb == "replace_text"
                if !allowNewlines, (rawText.contains("\n") || rawText.contains("\r")) {
                    throw ActionPlanError.newlineInText(step: index)
                }
                let text = allowNewlines
                    ? rawText.replacingOccurrences(of: "\r\n", with: "\n")
                        .replacingOccurrences(of: "\r", with: "\n")
                    : rawText
                guard text.count <= Limits.maxTextChars else {
                    throw ActionPlanError.textTooLong(text.count)
                }
                let cleaned = ActionPlan.sanitize(text, allowNewlines: allowNewlines)
                guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ActionPlanError.missingField(step: index, field: "text")
                }
                totalText += cleaned.count
                guard totalText <= Limits.maxTotalTextChars else {
                    throw ActionPlanError.textTooLong(totalText)
                }
                if verb != "search_text", needsTargetProof,
                   !uiTargetVerified {
                    throw ActionPlanError.contentBeforeTargetVerification(
                        step: index)
                }
                let hasExactTarget = step["snapshot"] != nil
                    || step["index"] != nil || step["role"] != nil
                    || step["label"] != nil
                if let source = state.structuredUISnapshot?.source,
                   source == .cua || source == .cuaVisual
                    || source == .appNative {
                    throw ActionPlanError.invalidStructuredUICapability(
                        step: index)
                }
                if state.requireUITargetVerification,
                   state.structuredUISnapshot?.source == .native,
                   state.structuredUISnapshot?.windowID != nil,
                   !hasExactTarget, !uiTargetVerified {
                    throw ActionPlanError.invalidStructuredUICapability(
                        step: index)
                }
                if verb == "replace_text" {
                    guard ActionPlan.replaceRequested(state.spokenCommand),
                          state.structuredUISnapshot?.source == .native,
                          hasExactTarget else {
                        throw ActionPlanError.invalidStructuredUICapability(
                            step: index)
                    }
                }
                if state.structuredUISnapshot?.source == .native,
                   state.structuredUISnapshot?.windowID != nil,
                   hasExactTarget {
                    guard index == rawSteps.count - 1 else {
                        throw ActionPlanError.mutationRequiresFreshObservation(
                            step: index)
                    }
                    let target = try ActionPlan.textTarget(
                        step, state: state, stepIndex: index)
                    let operation: ActionTextOperation
                    switch verb {
                    case "paste_text": operation = .paste
                    case "replace_text": operation = .replace
                    case "search_text": operation = .search
                    default: operation = .type
                    }
                    if operation == .search,
                       !ActionPlan.isSearchTextTarget(
                        role: target.role, label: target.label) {
                        throw ActionPlanError.invalidStructuredUICapability(
                            step: index)
                    }
                    steps.append(.typeTextAt(
                        text: cleaned, operation: operation,
                        target: target))
                    if operation == .search {
                        unverifiedText = false
                        pendingText = false
                        pendingValue = ""
                        clearPendingTarget()
                    } else {
                        unverifiedText = true
                        pendingText = true
                        if operation == .replace {
                            pendingValue = cleaned
                        } else {
                            pendingValue += cleaned
                        }
                        pendingIndex = target.index
                        pendingRole = target.role
                        pendingLabel = AppMatcher.normalize(target.label)
                    }
                } else if verb == "search_text" {
                    steps.append(.searchText(cleaned))
                    unverifiedText = false
                    pendingText = false
                    pendingValue = ""
                    clearPendingTarget()
                } else if verb == "replace_text" {
                    throw ActionPlanError.invalidStructuredUICapability(
                        step: index)
                } else {
                    steps.append(verb == "type_text"
                        ? .typeText(cleaned) : .pasteText(cleaned))
                    unverifiedText = true
                    pendingText = true
                    pendingValue += cleaned
                    clearPendingTarget()
                }

            case "key":
                guard focusEstablished else {
                    throw ActionPlanError.inputBeforeFocus(step: index)
                }
                let name = try string("key").lowercased()
                guard ActionKey.keyCode(for: name) != nil else {
                    throw ActionPlanError.unknownKey(name)
                }
                var mods: [String] = []
                for rawMod in (step["mods"] as? [Any] ?? []) {
                    guard let text = rawMod as? String else {
                        throw ActionPlanError.unknownModifier("\(rawMod)")
                    }
                    let canonical = ActionPlan.canonicalModifier(text)
                    guard ActionModifier(rawValue: canonical) != nil else {
                        throw ActionPlanError.unknownModifier(text)
                    }
                    if !mods.contains(canonical) { mods.append(canonical) }
                }
                if mods.isEmpty, !Limits.safeBareKeys.contains(name) {
                    throw ActionPlanError.unsafeBareKey(name)
                }
                if !mods.isEmpty {
                    let chord = (mods.sorted() + [name]).joined(separator: "+")
                    guard Limits.safeModifiedKeyChords.contains(chord) else {
                        throw ActionPlanError.unsafeKeyChord(chord)
                    }
                }
                // `as? Int` would bridge JSON `true` to 1; require a real number.
                let repeatCount = (step["repeat"] as? NSNumber).map {
                    CFNumberIsFloatType($0) || CFGetTypeID($0) == CFBooleanGetTypeID()
                        ? -1 : $0.intValue
                } ?? 1
                guard repeatCount >= 1, repeatCount <= Limits.maxKeyRepeat else {
                    throw ActionPlanError.repeatOutOfRange(repeatCount)
                }
                let committing = Limits.committingKeys.contains(name)
                if committing {
                    guard repeatCount == 1 else {
                        // One validated Return must not become twelve.
                        throw ActionPlanError.committingKeyRepeats(step: index)
                    }
                    guard pendingText else {
                        throw ActionPlanError.commitWithoutPendingText(
                            step: index, key: name)
                    }
                    if isDraft, pendingText {
                        // A draft never commits — navigation goes through
                        // press_element, never a Return that might deliver.
                        throw ActionPlanError.sendInDraft(step: index)
                    }
                    if needsTargetProof, !uiTargetVerified {
                        throw ActionPlanError.contentBeforeTargetVerification(
                            step: index)
                    }
                    if unverifiedText {
                        // The failure this prevents: a swallowed ⌘K meant the
                        // recipient's name went into the conversation already
                        // on screen, and this Return sends it to the wrong
                        // person.
                        throw ActionPlanError.unverifiedSend(step: index)
                    }
                }
                if name == "space", mods.isEmpty, pendingText {
                    throw ActionPlanError.bareSpace
                }
                steps.append(.key(name: name, mods: mods, repeatCount: repeatCount))
                if committing {
                    unverifiedText = false
                    pendingText = false
                    pendingValue = ""
                    clearPendingTarget()
                } else if !mods.isEmpty, pendingText,
                          !(name == "c" && Set(mods) == Set(["cmd"])) {
                    // Every allowed modified chord except Copy moves focus,
                    // changes selection, or opens a new surface. The prior
                    // verification no longer describes Return's target.
                    unverifiedText = true
                } else if Limits.focusMovingKeys.contains(name), pendingText {
                    // Focus moved, so the check that covered the pending text
                    // no longer describes where a committing key would land.
                    unverifiedText = true
                }
                if !committing, (!mods.isEmpty || Limits.focusMovingKeys.contains(name)) {
                    uiTargetVerified = false
                }

            case "pause":
                let ms = step["ms"] as? Int ?? 300
                guard ms > 0, ms <= Limits.maxPauseMs else {
                    throw ActionPlanError.pauseOutOfRange(ms)
                }
                totalPause += ms
                guard totalPause <= Limits.maxTotalPauseMs else {
                    throw ActionPlanError.pauseOutOfRange(totalPause)
                }
                steps.append(.pause(ms: ms))

            case "media_control":
                guard focusEstablished else {
                    throw ActionPlanError.inputBeforeFocus(step: index)
                }
                guard let rawState = step["state"] as? String,
                      let requested = ActionMediaState(rawValue: rawState),
                      acquiredApp, !currentApp.isEmpty else {
                    throw ActionPlanError.missingField(
                        step: index, field: "state or acquired app")
                }
                guard index == rawSteps.count - 1 else {
                    throw ActionPlanError.pressRequiresFreshObservation(step: index)
                }
                guard let snapshot = state.structuredUISnapshot,
                      AppMatcher.namesSameApp(currentApp, snapshot.appName) else {
                    throw ActionPlanError.invalidStructuredUICapability(step: index)
                }
                guard ActionLocalProof.media(
                    state: requested, appName: snapshot.appName
                ).covers(state.spokenCommand) else {
                    throw ActionPlanError.invalidStructuredUICapability(step: index)
                }
                let snapshotID = String(try string("snapshot").prefix(80))
                guard snapshot.id == snapshotID else {
                    throw ActionPlanError.invalidStructuredUICapability(step: index)
                }
                guard let rawCapability = step["capability"] as? String else {
                    throw ActionPlanError.invalidStructuredUICapability(
                        step: index)
                }
                let capabilityID = String(rawCapability.prefix(80))
                guard !capabilityID.isEmpty,
                      snapshot.capabilities.contains(where: {
                          $0.id == capabilityID
                              && $0.source == .appNative
                              && $0.verb == .mediaControl
                              && $0.state == requested
                      }) else {
                    throw ActionPlanError.invalidStructuredUICapability(
                        step: index)
                }
                steps.append(.mediaControl(ActionMediaControl(
                    state: requested,
                    capability: .appNative(
                        snapshotID: snapshotID, id: capabilityID))))

            case "press_element":
                guard focusEstablished else {
                    throw ActionPlanError.inputBeforeFocus(step: index)
                }
                guard !state.structuredUIAvailable else {
                    throw ActionPlanError.structuredUIRequired(step: index)
                }
                let label = String(ActionPlan.sanitize(try string("label"))
                    .prefix(Limits.maxPressLabelCharacters))
                guard AppMatcher.normalize(label).count
                        >= Limits.minPressLabelCharacters else {
                    throw ActionPlanError.weakPressLabel(label)
                }
                guard !ActionPlan.pressLabelIsCommitting(label) else {
                    throw ActionPlanError.committingPressLabel(label)
                }
                steps.append(.pressElement(label: label))
                // The press changed what is on screen; whatever follows must
                // re-establish focus before it may type or press again — and
                // pending text is unverified again, because its check
                // described a screen the press just replaced.
                focusEstablished = false
                uiTargetVerified = false
                if pendingText { unverifiedText = true }
                if pendingText {
                    pendingValue = ""
                    clearPendingTarget()
                }

            case "press_ui":
                guard focusEstablished else {
                    throw ActionPlanError.inputBeforeFocus(step: index)
                }
                guard index == rawSteps.count - 1 else {
                    throw ActionPlanError.pressRequiresFreshObservation(step: index)
                }
                let snapshotID = String(try string("snapshot").prefix(80))
                guard let number = step["index"] as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      !CFNumberIsFloatType(number), number.intValue >= 0 else {
                    throw ActionPlanError.missingField(step: index, field: "index")
                }
                let role = String(try string("role").prefix(40))
                let label = String(ActionPlan.sanitize(try string("label"))
                    .prefix(Limits.maxStructuredUILabelCharacters))
                guard AppMatcher.normalize(label).count
                        >= Limits.minPressLabelCharacters else {
                    throw ActionPlanError.weakPressLabel(label)
                }
                guard !ActionPlan.pressLabelIsCommitting(label) else {
                    throw ActionPlanError.committingPressLabel(label)
                }
                if state.structuredUIAvailable, !state.structuredUIComplete,
                   !ActionPlan.commandMentionsUILabel(
                    label, command: state.spokenCommand) {
                    throw ActionPlanError.partialUIUnmentioned(step: index)
                }
                try ActionPlan.validatePressUI(
                    snapshotID: snapshotID, index: number.intValue,
                    role: role, label: label, state: state, step: index)
                steps.append(.pressUI(
                    snapshotID: snapshotID, index: number.intValue,
                    role: role, label: label))
                focusEstablished = false
                uiTargetVerified = false
                if pendingText { unverifiedText = true }
                if pendingText {
                    pendingValue = ""
                    clearPendingTarget()
                }

            case "set_ui":
                guard focusEstablished else {
                    throw ActionPlanError.inputBeforeFocus(step: index)
                }
                guard index == rawSteps.count - 1 else {
                    throw ActionPlanError.pressRequiresFreshObservation(step: index)
                }
                let snapshotID = String(try string("snapshot").prefix(80))
                guard let number = step["index"] as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      !CFNumberIsFloatType(number), number.intValue >= 0 else {
                    throw ActionPlanError.missingField(step: index, field: "index")
                }
                let role = String(try string("role").prefix(40))
                let label = String(ActionPlan.sanitize(try string("label"))
                    .split(whereSeparator: \.isWhitespace)
                    .joined(separator: " ")
                    .prefix(Limits.maxStructuredUILabelCharacters))
                guard let rawState = step["state"] as? String,
                      let target = ActionUISetState(rawValue: rawState) else {
                    throw ActionPlanError.missingField(step: index, field: "state")
                }
                guard AppMatcher.normalize(label).count
                        >= Limits.minPressLabelCharacters else {
                    throw ActionPlanError.weakPressLabel(label)
                }
                guard !ActionPlan.setLabelIsCommitting(label, state: target) else {
                    throw ActionPlanError.committingPressLabel(label)
                }
                try ActionPlan.validateSetUI(
                    snapshotID: snapshotID, index: number.intValue,
                    role: role, label: label, target: target,
                    state: state, step: index)
                steps.append(.setUI(
                    snapshotID: snapshotID, index: number.intValue,
                    role: role, label: label, state: target))
                // Same carried effect as press_ui: the screen may have
                // changed under any pending text.
                focusEstablished = false
                uiTargetVerified = false
                if pendingText {
                    unverifiedText = true
                    pendingValue = ""
                    clearPendingTarget()
                }

            case "menu_item":
                guard focusEstablished else {
                    throw ActionPlanError.inputBeforeFocus(step: index)
                }
                guard index == rawSteps.count - 1 else {
                    throw ActionPlanError.pressRequiresFreshObservation(step: index)
                }
                guard let path = ActionPlan.menuPathComponents(step["path"]),
                      !path.isEmpty,
                      path.count <= ActionMenuPolicy.maxPathComponents,
                      path.allSatisfy({
                          !$0.isEmpty
                              && $0.count <= ActionMenuPolicy.maxComponentCharacters
                      }) else {
                    throw ActionPlanError.invalidMenuPath(step: index)
                }
                if let denied = path.first(where: ActionMenuPolicy.componentIsDenied) {
                    throw ActionPlanError.committingMenuItem(denied)
                }
                guard let snapshot = state.structuredUISnapshot,
                      snapshot.source == .native else {
                    throw ActionPlanError.invalidStructuredUICapability(step: index)
                }
                // A checkpoint on another app cannot borrow this app's menu.
                if !currentApp.isEmpty, !snapshot.appName.isEmpty,
                   !AppMatcher.namesSameApp(currentApp, snapshot.appName) {
                    throw ActionPlanError.invalidStructuredUICapability(step: index)
                }
                let bar = snapshot.menuBar
                    ?? ActionMenuBar(complete: false, top: [], items: [])
                guard let entry = bar.entry(matching: path) else {
                    let near = bar.deepestPrefix(of: path)
                    throw ActionPlanError.menuItemNotFound(
                        path: path, prefix: near.prefix,
                        children: near.prefix.isEmpty && !bar.top.isEmpty
                            ? bar.top : near.children)
                }
                if let denied = entry.first(where: ActionMenuPolicy.componentIsDenied) {
                    throw ActionPlanError.committingMenuItem(denied)
                }
                steps.append(.menuItem(snapshotID: snapshot.id, path: entry))
                focusEstablished = false
                uiTargetVerified = false
                if pendingText {
                    unverifiedText = true
                    pendingValue = ""
                    clearPendingTarget()
                }

            case "find_ui":
                // Observation only: no checkpoint needed, no text or focus
                // state touched. It must end the batch so the scoped tree is
                // observed before anything acts on it.
                guard index == rawSteps.count - 1 else {
                    throw ActionPlanError.findRequiresFreshObservation(step: index)
                }
                guard let raw = step["text"] as? String,
                      let query = ActionFindPolicy.cleanedQuery(raw),
                      AppMatcher.normalize(query).count
                        >= ActionFindPolicy.minQueryCharacters else {
                    throw ActionPlanError.invalidFindQuery(step: index)
                }
                guard let snapshot = state.structuredUISnapshot,
                      snapshot.source == .native else {
                    throw ActionPlanError.invalidStructuredUICapability(step: index)
                }
                steps.append(.findUI(query))

            case "system_control":
                let action = try string("action").lowercased()
                guard Limits.systemControlActions.contains(action) else {
                    throw ActionPlanError.unknownVerb("system_control:\(action)")
                }
                let rawValue = (step["value"] as? String).map {
                    ActionPlan.sanitize($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }.flatMap { $0.isEmpty ? nil : String($0.prefix(400)) }
                if action == "volume_set" {
                    guard let v = rawValue.flatMap(Int.init), (0...100).contains(v) else {
                        throw ActionPlanError.missingField(step: index, field: "value")
                    }
                } else if ["open_path", "reveal_path", "notify"].contains(action),
                          rawValue == nil {
                    throw ActionPlanError.missingField(step: index, field: "value")
                }
                steps.append(.systemControl(action: action, value: rawValue))

            case "window_control":
                let action = try string("action").lowercased()
                guard Limits.windowControlActions.contains(action) else {
                    throw ActionPlanError.unknownVerb("window_control:\(action)")
                }
                let target = (step["target"] as? String).map {
                    ActionPlan.sanitize($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) }
                steps.append(.windowControl(action: action, target: target))

            case "scroll":
                let direction = try string("direction").lowercased()
                guard Limits.scrollDirections.contains(direction) else {
                    throw ActionPlanError.missingField(step: index, field: "direction")
                }
                let amount = (step["amount"] as? NSNumber).map {
                    CFNumberIsFloatType($0) || CFGetTypeID($0) == CFBooleanGetTypeID()
                        ? -1 : $0.intValue
                } ?? 5
                guard (1...30).contains(amount) else {
                    throw ActionPlanError.repeatOutOfRange(amount)
                }
                steps.append(.scroll(direction: direction, amount: amount))

            case "clipboard":
                let action = try string("action").lowercased()
                guard Limits.clipboardActions.contains(action) else {
                    throw ActionPlanError.missingField(step: index, field: "action")
                }
                var cleanedText: String? = nil
                if action == "write" {
                    guard let rawText = step["text"] as? String, !rawText.isEmpty else {
                        throw ActionPlanError.missingField(step: index, field: "text")
                    }
                    let normalized = rawText.replacingOccurrences(of: "\r\n", with: "\n")
                        .replacingOccurrences(of: "\r", with: "\n")
                    guard normalized.count <= Limits.maxTextChars else {
                        throw ActionPlanError.textTooLong(normalized.count)
                    }
                    let cleaned = ActionPlan.sanitize(normalized, allowNewlines: true)
                    guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ActionPlanError.missingField(step: index, field: "text")
                    }
                    cleanedText = cleaned
                }
                steps.append(.clipboard(action: action, text: cleanedText))

            case "answer":
                let rawInfo = (step["info"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if let rawInfo, !rawInfo.isEmpty, !Limits.systemInfoQueries.contains(rawInfo) {
                    throw ActionPlanError.missingField(step: index, field: "info")
                }
                let info = (rawInfo?.isEmpty == false) ? rawInfo : nil
                let text = (step["text"] as? String).map {
                    ActionPlan.sanitize($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }.flatMap { $0.isEmpty ? nil : String($0.prefix(400)) }
                guard info != nil || text != nil else {
                    throw ActionPlanError.missingField(step: index, field: "text")
                }
                steps.append(.answer(text: text, info: info))

            case "browser_control":
                let action = try string("action").lowercased()
                guard Limits.browserControlActions.contains(action) else {
                    throw ActionPlanError.missingField(step: index, field: "action")
                }
                let rawTarget = (step["target"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let target: String?
                if action == "new_tab", let rawTarget, !rawTarget.isEmpty {
                    _ = try ActionPlan.validatedURL(rawTarget, pool: state.urlTokenPool)
                    target = rawTarget
                } else {
                    target = rawTarget.map { ActionPlan.sanitize($0) }
                        .flatMap { $0.isEmpty ? nil : String($0.prefix(120)) }
                }
                if action == "switch_tab", target == nil {
                    throw ActionPlanError.missingField(step: index, field: "target")
                }
                let browser = (step["browser"] as? String).map {
                    ActionPlan.sanitize($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
                steps.append(.browserControl(action: action, target: target, browser: browser))

            case "find_files":
                let query = String(ActionPlan.sanitize(try string("query"))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(160))
                guard !query.isEmpty else {
                    throw ActionPlanError.missingField(step: index, field: "query")
                }
                let dir = (step["directory"] as? String).map {
                    ActionPlan.sanitize($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }.flatMap { $0.isEmpty ? nil : String($0.prefix(240)) }
                steps.append(.findFiles(query: query, directory: dir))

            case "run_command":
                let rawCmd = try string("command")
                let command = ActionPlan.sanitize(rawCmd)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !command.isEmpty, command.count <= Limits.maxShellCommandCharacters else {
                    throw ActionPlanError.missingField(step: index, field: "command")
                }
                let timeout = (step["timeout"] as? NSNumber).map {
                    CFNumberIsFloatType($0) || CFGetTypeID($0) == CFBooleanGetTypeID()
                        ? -1 : $0.intValue
                } ?? 15
                guard (1...Limits.maxShellTimeoutSeconds).contains(timeout) else {
                    throw ActionPlanError.missingField(step: index, field: "timeout")
                }
                let cwd = (step["cwd"] as? String).map {
                    ActionPlan.sanitize($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }.flatMap { $0.isEmpty ? nil : String($0.prefix(240)) }
                steps.append(.runCommand(command: command, cwd: cwd, timeoutSeconds: timeout))

            case "coding_agent":
                let action = try string("action").lowercased()
                guard Limits.codingAgentActions.contains(action) else {
                    throw ActionPlanError.missingField(step: index, field: "action")
                }
                let rawAgent = (step["agent"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if let rawAgent, !rawAgent.isEmpty, !Limits.codingAgentNames.contains(rawAgent) {
                    throw ActionPlanError.missingField(step: index, field: "agent")
                }
                let agent = (rawAgent?.isEmpty == false) ? rawAgent : nil
                let path = (step["path"] as? String).map {
                    ActionPlan.sanitize($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }.flatMap { $0.isEmpty ? nil : String($0.prefix(240)) }
                let prompt = (step["prompt"] as? String).map {
                    ActionPlan.sanitize($0.trimmingCharacters(in: .whitespacesAndNewlines), allowNewlines: true)
                }.flatMap { $0.isEmpty ? nil : String($0.prefix(800)) }
                if action == "prompt", prompt == nil {
                    throw ActionPlanError.missingField(step: index, field: "prompt")
                }
                steps.append(.codingAgent(action: action, agent: agent, path: path, prompt: prompt))

            default:
                throw ActionPlanError.unknownVerb(verb)
            }
        }

        state.stepsUsed += steps.count
        state.totalText = totalText
        state.unverifiedText = unverifiedText
        state.pendingText = pendingText
        state.pendingValue = pendingValue
        state.pendingIndex = pendingIndex
        state.pendingRole = pendingRole
        state.pendingLabel = pendingLabel
        state.appNames.formUnion(appNames)
        state.currentApp = currentApp

        let goal = (plan["goal"] as? String).map { String(ActionPlan.sanitize($0).prefix(200)) }
        return ActionPlan(goal: goal ?? "",
                          sends: plan["sends"] as? Bool ?? true,
                          steps: steps,
                          unsupported: nil,
                          requiresUITargetVerification:
                              needsTargetProof)
    }

    /// The carried state as it stands after only the first `executedCount`
    /// steps of a batch actually ran.
    ///
    /// Decode-time state assumes the whole batch executes; the machine may
    /// stop halfway. The divergence that matters is a verify_context that
    /// FAILED at runtime: decode counted it as clearing the typed text, but
    /// nothing was actually verified — and the next turn's bare Return would
    /// commit text to a target no check ever confirmed. Recomputing from the
    /// executed prefix keeps the safety flag tied to what the machine did,
    /// not what the plan intended. Steps are still budgeted in full (matching
    /// the engine, and the conservative direction).
    static func state(after plan: ActionPlan, executedCount: Int,
                      seed: BatchState) -> BatchState {
        var next = seed

        func clearPendingTarget() {
            next.pendingIndex = nil
            next.pendingRole = ""
            next.pendingLabel = ""
        }

        next.stepsUsed = seed.stepsUsed + plan.steps.count
        for step in plan.steps.prefix(max(0, executedCount)) {
            switch step {
            case .typeText(let text), .pasteText(let text):
                next.totalText += text.count
                next.unverifiedText = true
                next.pendingText = true
                next.pendingValue += text
                clearPendingTarget()
            case .searchText(let text):
                next.totalText += text.count
                next.unverifiedText = false
                next.pendingText = false
                next.pendingValue = ""
                clearPendingTarget()
            case .typeTextAt(let text, let operation, let target):
                next.totalText += text.count
                if operation == .search {
                    next.unverifiedText = false
                    next.pendingText = false
                    next.pendingValue = ""
                    clearPendingTarget()
                } else {
                    next.unverifiedText = true
                    next.pendingText = true
                    if operation == .replace {
                        next.pendingValue = text
                    } else {
                        next.pendingValue += text
                    }
                    next.pendingIndex = target.index
                    next.pendingRole = target.role
                    next.pendingLabel = AppMatcher.normalize(target.label)
                }
            case .verifyContext, .verifyUI, .verifyGoal:
                next.unverifiedText = false
            case .verifyState(let check):
                if check.assertion == .writtenText {
                    clearPendingTarget()
                }
            case .key(let name, let mods, _):
                // The committing and focus-moving branches must mirror
                // `decode` exactly: this function is what actually carries
                // state BETWEEN turns, so a rule that lives only in decode
                // evaporates at the batch boundary and the next turn's
                // Return goes ungated (review finding, 2026-08-04).
                if Limits.committingKeys.contains(name) {
                    next.unverifiedText = false
                    next.pendingText = false
                    next.pendingValue = ""
                    clearPendingTarget()
                } else if !mods.isEmpty, next.pendingText,
                          !(name == "c" && Set(mods) == Set(["cmd"])) {
                    next.unverifiedText = true
                } else if Limits.focusMovingKeys.contains(name), next.pendingText {
                    next.unverifiedText = true
                }
            case .openApp(let app):
                next.appNames.insert(app)
                next.currentApp = app
                if next.pendingText { next.unverifiedText = true }
                next.pendingValue = ""
                clearPendingTarget()
            case .waitFrontmost(let app, _):
                next.appNames.insert(app)
                // Naming a DIFFERENT app moves the screen: the executor asks
                // that app to come forward when the wait would otherwise time
                // out. Same re-arm as open_app — a verification made about the
                // previous app cannot describe where a Return would land.
                if next.pendingText,
                   !AppMatcher.namesSameApp(next.currentApp, app) {
                    next.unverifiedText = true
                    next.pendingValue = ""
                    clearPendingTarget()
                }
                next.currentApp = app
            case .openURL:
                next.currentApp = ""
                if next.pendingText { next.unverifiedText = true }
                next.pendingValue = ""
                clearPendingTarget()
            case .playFirstVideo:
                if next.pendingText { next.unverifiedText = true }
                next.pendingValue = ""
                clearPendingTarget()
            case .pressElement, .pressUI, .setUI, .menuItem:
                // Navigation that executed moved the screen out from under
                // any pending text; its verification no longer describes
                // where a Return would land.
                if next.pendingText { next.unverifiedText = true }
                if next.pendingText {
                    next.pendingValue = ""
                    clearPendingTarget()
                }
            default:
                break
            }
        }
        return next
    }

    /// Drops control and bidi-override characters. A right-to-left override in
    /// a message would make the confirmation preview read differently from what
    /// actually gets typed.
    static func sanitize(_ text: String, allowNewlines: Bool = false) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            if scalar == "\t" || (allowNewlines && scalar == "\n") { return true }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned:
                return false
            default:
                return true
            }
        }))
    }

    static func canonicalModifier(_ name: String) -> String {
        switch name.trimmingCharacters(in: .whitespaces).lowercased() {
        case "command", "meta": return "cmd"
        case "ctrl": return "control"
        case "alt", "opt": return "option"
        case let other: return other
        }
    }
}
