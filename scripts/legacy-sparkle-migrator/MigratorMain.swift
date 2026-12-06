import AppKit
import Foundation

private let bridgeURL = URL(fileURLWithPath: "/Applications/OPL Fleet Bridge.app")
private let bridgeBundleID = "io.github.gaofeng21cn.opl-fleet-bridge"
private let team = "SVVC4TA784"
private let releaseDMG = "https://github.com/gaofeng21cn/opl-fleet-bridge/releases/latest/download/OPL-Fleet-Bridge.dmg"

private struct MigrationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@discardableResult
private func run(_ executable: String, _ arguments: [String]) throws -> Data {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw MigrationError(message: "\(URL(fileURLWithPath: executable).lastPathComponent) 退出状态 \(process.terminationStatus)")
    }
    return data
}

private func verify(_ url: URL, app: Bool) throws {
    let certificate = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
    let requirement = app ? certificate + " and identifier \"\(bridgeBundleID)\"" : certificate
    let options = app ? ["--deep", "--strict"] : ["--strict"]
    try run("/usr/bin/codesign", ["--verify"] + options + ["-R", "=" + requirement, url.path])
}

private func downloadAndInstall() throws {
    guard let installer = Bundle.main.url(forResource: "install-from-opl-app", withExtension: "sh") else {
        throw MigrationError(message: "过渡包缺少安装组件")
    }
    if FileManager.default.fileExists(atPath: bridgeURL.path) {
        try verify(bridgeURL, app: true)
        try run("/bin/bash", [installer.path, bridgeURL.path])
        return
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let dmg = directory.appendingPathComponent("OPL-Fleet-Bridge.dmg")
    let mount = directory.appendingPathComponent("mount")
    try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
    try run("/usr/bin/curl", ["--fail", "--silent", "--show-error", "--location", "--proto", "=https",
                               "--proto-redir", "=https", "--max-time", "600", "-o", dmg.path, releaseDMG])
    try verify(dmg, app: false)
    try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, dmg.path])
    defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path]) }
    let candidate = mount.appendingPathComponent("OPL Fleet Bridge.app")
    try verify(candidate, app: true)
    try run("/bin/bash", [installer.path, candidate.path])
}

private func waitForBridge() throws {
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
        if NSRunningApplication.runningApplications(withBundleIdentifier: bridgeBundleID)
            .contains(where: { $0.bundleURL?.path == bridgeURL.path && $0.isFinishedLaunching }) {
            return
        }
        Thread.sleep(forTimeInterval: 0.25)
    }
    throw MigrationError(message: "OPL Fleet Bridge 尚未启动")
}

private func cleanUpLegacy() throws {
    let fm = FileManager.default
    let identifier = Bundle.main.bundleIdentifier
    if identifier == "io.github.gaofeng21cn.opl-fleet-host" {
        let state = URL(fileURLWithPath: "/tmp/opl-gemini-companion/daemon.json")
        if let data = try? Data(contentsOf: state),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let pid = object["pid"] as? Int32, pid > 0, kill(pid, 0) == 0 || errno == EPERM,
           let arguments = try? run("/bin/ps", ["-ww", "-p", String(pid), "-o", "command="]),
           String(decoding: arguments, as: UTF8.self).contains(Bundle.main.bundlePath + "/") {
            throw MigrationError(message: "舰桥已启动，仍在原应用目录运行的守护进程已保留。守护进程退出后可重新打开过渡包完成清理。")
        }
    }
    let services: [String: [String]] = [
        "io.github.gaofeng21cn.opl-fleet-link": ["com.onepersonlab.link-host"],
    ]
    for label in services[identifier ?? ""] ?? [] {
        let plist = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        guard fm.fileExists(atPath: plist.path) else { continue }
        _ = try? run("/bin/launchctl", ["bootout", "gui/\(getuid())", plist.path])
        try fm.trashItem(at: plist, resultingItemURL: nil)
    }
    let legacy = Bundle.main.bundleURL
    guard legacy.pathExtension == "app", legacy.path != bridgeURL.path else { return }
    try fm.trashItem(at: legacy, resultingItemURL: nil)
}

@main
enum Migrator {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let notice = NSAlert()
        do {
            try downloadAndInstall()
            try waitForBridge()
            try cleanUpLegacy()
            notice.messageText = "已迁移到 OPL Fleet Bridge"
            notice.informativeText = "舰桥已启动。原应用已移入废纸篓，账户和配对配置沿用原位置。"
        } catch {
            notice.messageText = "OPL Fleet Bridge 迁移需要继续"
            notice.informativeText = error.localizedDescription
        }
        app.activate(ignoringOtherApps: true)
        notice.runModal()
    }
}
