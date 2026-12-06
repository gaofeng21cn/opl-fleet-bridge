import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = OPLGeminiCompanionMenuDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
