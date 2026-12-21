import AppKit
import SwiftUI

/// The real icon of an installed app. Every place the interface names an
/// app (mode rules, History rows, the HUD, pickers) shows this, not a symbol.
enum AppIcon {
    private static let cache = NSCache<NSString, NSImage>()

    /// nil when no app with that bundle identifier is installed.
    static func image(forBundleID bundleID: String) -> NSImage? {
        let key = bundleID.lowercased() as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        cache.setObject(icon, forKey: key)
        return icon
    }

    static func image(forApplicationAt url: URL) -> NSImage {
        NSWorkspace.shared.icon(forFile: url.path)
    }
}

/// An app's icon at a fixed size; a quiet placeholder when it isn't installed.
struct AppIconImage: View {
    let bundleID: String
    var size: CGFloat = 16

    var body: some View {
        Group {
            if let image = AppIcon.image(forBundleID: bundleID) {
                Image(nsImage: image).resizable().interpolation(.high)
            } else {
                Image(systemName: "app.dashed").resizable().scaledToFit()
                    .foregroundStyle(.tertiary).padding(size * 0.08)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension Notification.Name {
    /// A mode was renamed in Modes. `userInfo`: `from` and `to` (names).
    /// The Dictionary moves that mode's scoped words and rules with it.
    static let veloraModeRenamed = Notification.Name("VeloraModeRenamed")
    /// The set of modes or one mode's rules changed on disk (saved, deleted,
    /// reset). The HUD, hotkeys and Dictionary scope picker reload from it.
    static let veloraModesChanged = Notification.Name("VeloraModesChanged")
}
