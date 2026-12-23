import ApplicationServices
import Foundation

enum ActionUICapability {
    static let axFocus = "AXFocus"
    static let axPress = kAXPressAction as String
    static let cuaClick = "CuaClick"
}

enum ActionUISnapshotSource: String {
    case native
    case cua
    case cuaVisual = "cua_visual"
}

/// One element of a window, framework-neutral. `ActionUIRefs` writes these out
/// for the planner; only the host keeps the AXUIElement behind each one, and
/// with it the ability to act.
struct ActionUIElement: Equatable {
    let index: Int
    let parentIndex: Int?
    let depth: Int
    let role: String
    let label: String?
    let frame: CGRect?
    let actions: [String]
    let enabled: Bool
    /// Generic active-context evidence. A matching label without either flag
    /// can be a sidebar row, search result, or other available destination;
    /// it does not prove that destination is currently open.
    let selected: Bool
    let focused: Bool
    let inWebContent: Bool
    /// Native-only semantic state. `settable` lists only target states the
    /// element can be put into NOW, never its current state.
    let toggle: ActionToggleState?
    let expanded: Bool?
    let settable: [ActionUISetState]

    init(
        index: Int,
        parentIndex: Int?,
        depth: Int,
        role: String,
        label: String?,
        frame: CGRect?,
        actions: [String],
        enabled: Bool = true,
        selected: Bool = false,
        focused: Bool = false,
        inWebContent: Bool = false,
        toggle: ActionToggleState? = nil,
        expanded: Bool? = nil,
        settable: [ActionUISetState] = []
    ) {
        self.index = index
        self.parentIndex = parentIndex
        self.depth = depth
        self.role = role
        self.label = label
        self.frame = frame
        self.actions = actions
        self.enabled = enabled
        self.selected = selected
        self.focused = focused
        self.inWebContent = inWebContent
        self.toggle = toggle
        self.expanded = expanded
        self.settable = settable
    }

    /// The same record with a different capability list (background hosts
    /// strip AXFocus) or a different settable list (container selection is
    /// known only after the walk).
    func replacing(
        actions: [String]? = nil, settable: [ActionUISetState]? = nil
    ) -> ActionUIElement {
        ActionUIElement(
            index: index, parentIndex: parentIndex, depth: depth,
            role: role, label: label, frame: frame,
            actions: actions ?? self.actions, enabled: enabled,
            selected: selected, focused: focused,
            inWebContent: inWebContent, toggle: toggle,
            expanded: expanded, settable: settable ?? self.settable)
    }

}

struct ActionUISnapshot: Equatable {
    let id: String
    let source: ActionUISnapshotSource
    let appName: String
    let bundleID: String
    let windowTitle: String
    let windowID: Int?
    let complete: Bool
    let elements: [ActionUIElement]
    /// Present only on find-scoped trees, which grant navigation only.
    let scope: ActionUIScope?
    /// The target app's bounded menu bar (native snapshots only).
    let menuBar: ActionMenuBar?

    init(id: String, source: ActionUISnapshotSource = .native,
         appName: String, bundleID: String,
         windowTitle: String, windowID: Int? = nil, complete: Bool,
         elements: [ActionUIElement],
         scope: ActionUIScope? = nil,
         menuBar: ActionMenuBar? = nil) {
        self.id = id
        self.source = source
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.windowID = windowID
        self.complete = complete
        self.elements = elements
        self.scope = scope
        self.menuBar = menuBar
    }

    var isFindScoped: Bool { scope?.isFind == true }

    func withMenuBar(_ value: ActionMenuBar?) -> ActionUISnapshot {
        ActionUISnapshot(
            id: id, source: source, appName: appName, bundleID: bundleID,
            windowTitle: windowTitle, windowID: windowID, complete: complete,
            elements: elements, scope: scope, menuBar: value)
    }
}

/// A snapshot plus the local capabilities it describes. AX references never
/// cross the process boundary and are invalidated after any UI-changing step.
struct ScreenActionUISnapshot {
    let observation: ActionUISnapshot
    let applicationElement: AXUIElement
    let focusedWindow: AXUIElement
    let elementsByIndex: [Int: AXUIElement]
    let pressReadbacks: [Int: ScreenAXReadback]
    /// Local-only compare values captured with the retained AX elements. They
    /// never enter the serializable observation or planner prompt.
    let writeBaselines: [Int: String]

    init(
        observation: ActionUISnapshot,
        applicationElement: AXUIElement,
        focusedWindow: AXUIElement,
        elementsByIndex: [Int: AXUIElement],
        pressReadbacks: [Int: ScreenAXReadback] = [:],
        writeBaselines: [Int: String] = [:]
    ) {
        self.observation = observation
        self.applicationElement = applicationElement
        self.focusedWindow = focusedWindow
        self.elementsByIndex = elementsByIndex
        self.pressReadbacks = pressReadbacks
        self.writeBaselines = writeBaselines
    }

    /// Same retained capabilities, different serializable observation
    /// (menu bar attached after the walk).
    func replacingObservation(_ value: ActionUISnapshot) -> ScreenActionUISnapshot {
        ScreenActionUISnapshot(
            observation: value, applicationElement: applicationElement,
            focusedWindow: focusedWindow, elementsByIndex: elementsByIndex,
            pressReadbacks: pressReadbacks, writeBaselines: writeBaselines)
    }
}
