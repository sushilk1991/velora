import Foundation

/// The microphone chooser's value and the row that keeps an unplugged chosen
/// mic selected. Without that row no menu item carries the selection's tag,
/// so nothing is checked and SwiftUI logs an invalid selection; Settings and
/// the pill keep the same row.
enum HomeMicrophone {
    static let unpluggedRowTitle = "Chosen Microphone (Not Connected)"

    static func value(selected uid: String?, devices: [AudioInputDevices.Device]) -> String {
        guard let uid else {
            return "System Default"
        }

        return devices.first { $0.uid == uid }?.name ?? "Microphone Not Connected"
    }

    /// The chosen mic's id when it is not connected, for its own row.
    static func unplugged(selected uid: String?, devices: [AudioInputDevices.Device]) -> String? {
        guard let uid, !devices.contains(where: { $0.uid == uid }) else {
            return nil
        }

        return uid
    }
}

/// The chooser's rows, each with the `String?` its binding holds: System
/// Default (nil), every connected mic, and the chosen one while it is
/// unplugged.
enum HomeMicrophoneRows {
    /// One row's title and the microphone id it selects.
    struct Row: Equatable {
        let title: String
        let uid: String?
    }

    static let systemDefault = Row(title: "System Default", uid: nil)

    /// The rows below the divider: every connected mic, then the chosen
    /// one while it is unplugged.
    ///
    ///     System Default                          nil
    ///     ──────────────
    ///     MacBook Pro Microphone                  "builtin"
    ///     Chosen Microphone (Not Connected)       "usb-gone"
    static func choices(selected: String?, devices: [AudioInputDevices.Device]) -> [Row] {
        var rows = devices.map { Row(title: $0.name, uid: $0.uid) }
        if let uid = HomeMicrophone.unplugged(selected: selected, devices: devices) {
            rows.append(Row(title: HomeMicrophone.unpluggedRowTitle, uid: uid))
        }
        return rows
    }
}
