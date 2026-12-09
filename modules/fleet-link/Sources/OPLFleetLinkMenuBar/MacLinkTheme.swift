#if os(macOS)
import AppKit
import SwiftUI

/// System-native semantic surface and adaptive Swiss blue accent tokens aligned with OPLMacMenuBarKit.
enum MacLinkTheme {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1)
            : NSColor(red: 0.012, green: 0.412, blue: 0.631, alpha: 1)
    })
    static let attention = Color.orange
    static let muted = Color.secondary
}
#endif
