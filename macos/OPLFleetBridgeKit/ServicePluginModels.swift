#if os(macOS)
import Foundation
import OPLMacMenuBarKit

public enum ServicePluginCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case infrastructure = "infrastructure"
    case telemetry = "telemetry"
    case daemon = "daemon"
    case personal = "personal"
    case scheduled = "scheduled"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .infrastructure: return "基础设施"
        case .telemetry: return "遥测上报"
        case .daemon: return "常驻服务"
        case .personal: return "本机工具"
        case .scheduled: return "定时任务"
        }
    }

    public var sortOrder: Int {
        switch self {
        case .infrastructure: return 0
        case .telemetry: return 1
        case .daemon: return 2
        case .personal: return 3
        case .scheduled: return 4
        }
    }
}

public enum ServicePluginDriver: String, Codable, Equatable, Sendable {
    case process = "process"
    case launchd = "launchd"

    public var badgeTitle: String {
        switch self {
        case .process: return "进程托管"
        case .launchd: return "Launchd"
        }
    }
}

public struct ServicePluginProcessSpec: Codable, Equatable, Sendable {
    public var name: String
    public var executable: String
    public var arguments: [String]
    public var workingDirectory: String?
    public var environment: [String: String]
    public var logPath: String?
    public var stderrLogPath: String?
    public var restartDelaySeconds: Double

    enum CodingKeys: String, CodingKey {
        case name
        case executable
        case arguments
        case workingDirectory = "working_directory"
        case environment
        case logPath = "log_path"
        case stderrLogPath = "stderr_log_path"
        case restartDelaySeconds = "restart_delay_seconds"
    }

    public init(
        name: String,
        executable: String,
        arguments: [String] = [],
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        logPath: String? = nil,
        stderrLogPath: String? = nil,
        restartDelaySeconds: Double = 3.0
    ) {
        self.name = name
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.logPath = logPath
        self.stderrLogPath = stderrLogPath
        self.restartDelaySeconds = restartDelaySeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.executable = try c.decode(String.self, forKey: .executable)
        self.arguments = try c.decodeIfPresent([String].self, forKey: .arguments) ?? []
        self.workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
        self.environment = try c.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        self.logPath = try c.decodeIfPresent(String.self, forKey: .logPath)
        self.stderrLogPath = try c.decodeIfPresent(String.self, forKey: .stderrLogPath)
        self.restartDelaySeconds = max(1.0, try c.decodeIfPresent(Double.self, forKey: .restartDelaySeconds) ?? 3.0)
    }
}

public struct ServicePluginLaunchdSpec: Codable, Equatable, Sendable {
    public var label: String
    public var plistPath: String?
    public var kind: String?
    public var allowRunNow: Bool
    public var runNowCommand: [String]?

    enum CodingKeys: String, CodingKey {
        case label
        case plistPath = "plist_path"
        case kind
        case allowRunNow = "allow_run_now"
        case runNowCommand = "run_now_command"
    }

    public init(
        label: String,
        plistPath: String? = nil,
        kind: String? = nil,
        allowRunNow: Bool = false,
        runNowCommand: [String]? = nil
    ) {
        self.label = label
        self.plistPath = plistPath
        self.kind = kind
        self.allowRunNow = allowRunNow
        self.runNowCommand = runNowCommand
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.label = try c.decode(String.self, forKey: .label)
        self.plistPath = try c.decodeIfPresent(String.self, forKey: .plistPath)
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind)
        self.allowRunNow = try c.decodeIfPresent(Bool.self, forKey: .allowRunNow) ?? false
        self.runNowCommand = try c.decodeIfPresent([String].self, forKey: .runNowCommand)
    }
}

public struct ServicePluginEndpoint: Codable, Equatable, Sendable {
    public var host: String
    public var port: Int
    public var label: String?

    public init(host: String, port: Int, label: String? = nil) {
        self.host = host
        self.port = port
        self.label = label
    }
}

public struct ServicePluginHealthSpec: Codable, Equatable, Sendable {
    public var type: String
    public var url: String?
    public var host: String?
    public var port: Int?
    public var endpoints: [ServicePluginEndpoint]?
    public var receiptPath: String?
    public var staleHours: Double?
    public var timeoutSeconds: Double?

    enum CodingKeys: String, CodingKey {
        case type
        case url
        case host
        case port
        case endpoints
        case receiptPath = "receipt_path"
        case staleHours = "stale_hours"
        case timeoutSeconds = "timeout_seconds"
    }

    public init(
        type: String,
        url: String? = nil,
        host: String? = nil,
        port: Int? = nil,
        endpoints: [ServicePluginEndpoint]? = nil,
        receiptPath: String? = nil,
        staleHours: Double? = nil,
        timeoutSeconds: Double? = nil
    ) {
        self.type = type
        self.url = url
        self.host = host
        self.port = port
        self.endpoints = endpoints
        self.receiptPath = receiptPath
        self.staleHours = staleHours
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct ServicePluginManifest: Codable, Equatable, Identifiable, Sendable {
    public var schema: String?
    public var id: String
    public var title: String
    public var summary: String
    public var category: ServicePluginCategory
    public var symbol: String?
    public var enabledByDefault: Bool
    public var driver: ServicePluginDriver
    public var processes: [ServicePluginProcessSpec]
    public var launchd: ServicePluginLaunchdSpec?
    public var health: ServicePluginHealthSpec?
    public var logPath: String?
    public var webURL: String?
    public var webLabel: String?

    enum CodingKeys: String, CodingKey {
        case schema
        case id
        case title
        case summary
        case category
        case symbol
        case enabledByDefault = "enabled_by_default"
        case driver
        case processes
        case launchd
        case health
        case logPath = "log_path"
        case webURL = "web_url"
        case webLabel = "web_label"
    }

    public init(
        schema: String? = "opl.fleet.bridge.service_plugin.v1",
        id: String,
        title: String,
        summary: String,
        category: ServicePluginCategory,
        symbol: String? = nil,
        enabledByDefault: Bool = true,
        driver: ServicePluginDriver,
        processes: [ServicePluginProcessSpec] = [],
        launchd: ServicePluginLaunchdSpec? = nil,
        health: ServicePluginHealthSpec? = nil,
        logPath: String? = nil,
        webURL: String? = nil,
        webLabel: String? = nil
    ) {
        self.schema = schema
        self.id = id
        self.title = title
        self.summary = summary
        self.category = category
        self.symbol = symbol
        self.enabledByDefault = enabledByDefault
        self.driver = driver
        self.processes = processes
        self.launchd = launchd
        self.health = health
        self.logPath = logPath
        self.webURL = webURL
        self.webLabel = webLabel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schema = try c.decodeIfPresent(String.self, forKey: .schema)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.category = try c.decodeIfPresent(ServicePluginCategory.self, forKey: .category) ?? .personal
        self.symbol = try c.decodeIfPresent(String.self, forKey: .symbol)
        self.enabledByDefault = try c.decodeIfPresent(Bool.self, forKey: .enabledByDefault) ?? true
        self.driver = try c.decode(ServicePluginDriver.self, forKey: .driver)
        self.processes = try c.decodeIfPresent([ServicePluginProcessSpec].self, forKey: .processes) ?? []
        self.launchd = try c.decodeIfPresent(ServicePluginLaunchdSpec.self, forKey: .launchd)
        self.health = try c.decodeIfPresent(ServicePluginHealthSpec.self, forKey: .health)
        self.logPath = try c.decodeIfPresent(String.self, forKey: .logPath)
        self.webURL = try c.decodeIfPresent(String.self, forKey: .webURL)
        self.webLabel = try c.decodeIfPresent(String.self, forKey: .webLabel)
    }

    public static func validatedWebURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return nil
        }
        return components.url
    }

    public var resolvedWebURL: URL? {
        Self.validatedWebURL(webURL)
    }

    public var resolvedWebURLString: String? {
        resolvedWebURL?.absoluteString
    }

    public var resolvedWebLabel: String? {
        guard let trimmed = webLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public var resolvedSymbol: String {
        if let symbol, !symbol.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return symbol
        }
        switch category {
        case .infrastructure: return "server.rack"
        case .telemetry: return "antenna.radiowaves.left.and.right"
        case .daemon: return "bolt.horizontal.circle"
        case .personal: return "wrench.and.screwdriver"
        case .scheduled: return "clock.arrow.circlepath"
        }
    }
}

public enum ServicePluginHealthState: String, Codable, Equatable, Sendable {
    case healthy = "healthy"
    case degraded = "degraded"
    case failed = "failed"
    case starting = "starting"
    case stopped = "stopped"

    public var isAttention: Bool {
        self == .failed || self == .degraded
    }
}

public struct ServicePluginRuntimeStatus: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var summary: String
    public var category: ServicePluginCategory
    public var symbol: String
    public var driver: ServicePluginDriver
    public var enabled: Bool
    public var state: ServicePluginHealthState
    public var detail: String
    public var pids: [Int32]
    public var logPath: String?
    public var webURL: String?
    public var webLabel: String?
    public var canRestart: Bool
    public var canRunNow: Bool
    public var updatedAt: Date

    public init(
        id: String,
        title: String,
        summary: String,
        category: ServicePluginCategory,
        symbol: String,
        driver: ServicePluginDriver,
        enabled: Bool,
        state: ServicePluginHealthState,
        detail: String,
        pids: [Int32] = [],
        logPath: String? = nil,
        webURL: String? = nil,
        webLabel: String? = nil,
        canRestart: Bool = false,
        canRunNow: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.category = category
        self.symbol = symbol
        self.driver = driver
        self.enabled = enabled
        self.state = state
        self.detail = detail
        self.pids = pids
        self.logPath = logPath
        self.webURL = webURL
        self.webLabel = webLabel
        self.canRestart = canRestart
        self.canRunNow = canRunNow
        self.updatedAt = updatedAt
    }

    public var resolvedWebURL: URL? {
        ServicePluginManifest.validatedWebURL(webURL)
    }

    public var webEndpointBadge: String? {
        guard let url = resolvedWebURL,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let scheme = components.scheme?.lowercased()
        if let port = components.port {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefaultPort {
                return ":\(port)"
            }
        }
        if let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            return host
        }
        return nil
    }

    public var resolvedWebChipTitle: String {
        let base: String = {
            if let label = webLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                return label
            }
            return title
        }()
        if let badge = webEndpointBadge, badge.hasPrefix(":"), !base.contains(badge) {
            return "\(base) \(badge)"
        }
        return base
    }
}

public struct ServicePluginSnapshot: Codable, Equatable, Sendable {
    public var schema: String
    public var updatedAt: Date
    public var bridgePid: Int32
    public var plugins: [ServicePluginRuntimeStatus]

    enum CodingKeys: String, CodingKey {
        case schema
        case updatedAt = "updated_at"
        case bridgePid = "bridge_pid"
        case plugins
    }

    public init(
        schema: String = "opl.fleet.bridge.service_plugins.v1",
        updatedAt: Date = Date(),
        bridgePid: Int32,
        plugins: [ServicePluginRuntimeStatus]
    ) {
        self.schema = schema
        self.updatedAt = updatedAt
        self.bridgePid = bridgePid
        self.plugins = plugins
    }
}

private struct ServicePluginStateEnvelope: Codable {
    var schema: String = "opl.fleet.bridge.service_plugins_state.v1"
    var enabled: [String: Bool]
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case schema
        case enabled
        case updatedAt = "updated_at"
    }
}

public struct ServicePluginConfigStore: Sendable {
    public let pluginsDirectoryURLs: [URL]
    public var pluginsDirectoryURL: URL {
        pluginsDirectoryURLs.first ?? Self.defaultPluginsDirectoryURL()
    }
    public let stateFileURL: URL
    public let statusSnapshotFileURL: URL

    public static func defaultPluginsDirectoryURLs(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        let home = environment["HOME"] ?? NSHomeDirectory()
        if let override = environment["OPL_FLEET_BRIDGE_PLUGINS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return [URL(fileURLWithPath: expandTilde(override, home: home), isDirectory: true)]
        }
        let homeURL = URL(fileURLWithPath: home, isDirectory: true)
        let primary = OPLPaths.configDir(
            slug: "opl-fleet-bridge",
            homeDirectory: homeURL,
            environment: environment
        ).appendingPathComponent("plugins", isDirectory: true)
        let xdgFallback = homeURL
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("opl-fleet-bridge", isDirectory: true)
            .appendingPathComponent("plugins", isDirectory: true)
        var urls = [primary]
        if !urls.contains(where: { $0.standardizedFileURL.path == xdgFallback.standardizedFileURL.path }) {
            urls.append(xdgFallback)
        }
        return urls
    }

    public static func defaultPluginsDirectoryURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        defaultPluginsDirectoryURLs(environment: environment)[0]
    }

    public init(
        pluginsDirectoryURLs: [URL] = ServicePluginConfigStore.defaultPluginsDirectoryURLs(),
        bridgeStateDirectoryURL: URL = FleetBridgeBus.defaultBaseDirectoryURL()
    ) {
        self.pluginsDirectoryURLs = pluginsDirectoryURLs.isEmpty
            ? Self.defaultPluginsDirectoryURLs()
            : pluginsDirectoryURLs
        self.stateFileURL = bridgeStateDirectoryURL.appendingPathComponent("service-plugins-state.json", isDirectory: false)
        self.statusSnapshotFileURL = bridgeStateDirectoryURL.appendingPathComponent("service-plugins-status.json", isDirectory: false)
    }

    public init(
        pluginsDirectoryURL: URL,
        bridgeStateDirectoryURL: URL = FleetBridgeBus.defaultBaseDirectoryURL()
    ) {
        self.init(
            pluginsDirectoryURLs: [pluginsDirectoryURL],
            bridgeStateDirectoryURL: bridgeStateDirectoryURL
        )
    }

    public func preferredPluginsDirectoryURL(fileManager: FileManager = .default) -> URL {
        for url in pluginsDirectoryURLs {
            if let urls = try? fileManager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ), urls.contains(where: { $0.pathExtension.lowercased() == "json" }) {
                return url
            }
        }
        for url in pluginsDirectoryURLs {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return url
            }
        }
        return pluginsDirectoryURL
    }

    public static func expandTilde(_ path: String, home: String = NSHomeDirectory()) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") {
            return home + "/" + path.dropFirst(2)
        }
        return path
    }

    public func loadManifests(fileManager: FileManager = .default) -> [ServicePluginManifest] {
        let decoder = JSONDecoder()
        var manifests: [ServicePluginManifest] = []
        var seenIDs = Set<String>()
        for directoryURL in pluginsDirectoryURLs {
            guard let urls = try? fileManager.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard url.pathExtension.lowercased() == "json",
                      let data = try? Data(contentsOf: url),
                      let manifest = try? decoder.decode(ServicePluginManifest.self, from: data),
                      !manifest.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      seenIDs.insert(manifest.id).inserted else {
                    continue
                }
                manifests.append(manifest)
            }
        }
        return manifests.sorted { lhs, rhs in
            if lhs.category.sortOrder != rhs.category.sortOrder {
                return lhs.category.sortOrder < rhs.category.sortOrder
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    public func readEnabledOverrides() -> [String: Bool] {
        guard let data = try? Data(contentsOf: stateFileURL) else {
            return [:]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let envelope = try? decoder.decode(ServicePluginStateEnvelope.self, from: data) {
            return envelope.enabled
        }
        if let raw = try? JSONDecoder().decode([String: Bool].self, from: data) {
            return raw
        }
        return [:]
    }

    public func isEnabled(_ manifest: ServicePluginManifest, overrides: [String: Bool]) -> Bool {
        overrides[manifest.id] ?? manifest.enabledByDefault
    }

    public func writeEnabledOverrides(_ overrides: [String: Bool]) throws {
        let envelope = ServicePluginStateEnvelope(enabled: overrides, updatedAt: Date())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try atomicWrite(encoder.encode(envelope), to: stateFileURL)
    }

    public func writeStatusSnapshot(_ snapshot: ServicePluginSnapshot) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try atomicWrite(encoder.encode(snapshot), to: statusSnapshotFileURL)
    }

    private func atomicWrite(_ data: Data, to targetURL: URL) throws {
        let fm = FileManager.default
        let dir = targetURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let tempURL = dir.appendingPathComponent(".\(targetURL.lastPathComponent).tmp.\(UUID().uuidString)")
        try data.write(to: tempURL)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        if fm.fileExists(atPath: targetURL.path) {
            _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: targetURL)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
    }
}

public enum ServicePluginProcessReaper {
    private struct CompiledSpec {
        let expandedExecutable: String
        let resolvedExecutable: String
        let expandedArguments: [String]
    }

    private static func canonicalPath(_ rawPath: String) -> String {
        URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Identifies live user processes matching any `ServicePluginProcessSpec` `(executable, arguments)`
    /// that are NOT owned by the current Bridge (`ownedRootPIDs` or their descendants).
    /// When `requireOrphanedParent` is `true`, only processes reparented to `launchd` (`ppid == 1`)
    /// are returned (safe startup sweep after Bridge crash / `SIGKILL`); when `false` (explicit user
    /// restart or disable), any unowned process matching the exact command signature is returned.
    public static func matchingResidualPIDs(
        for specs: [ServicePluginProcessSpec],
        home: String = NSHomeDirectory(),
        ownedRootPIDs: Set<pid_t> = [],
        requireOrphanedParent: Bool
    ) -> [pid_t] {
        guard !specs.isEmpty else { return [] }
        let compiled: [CompiledSpec] = specs.compactMap { spec in
            let exe = ServicePluginConfigStore.expandTilde(spec.executable, home: home)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !exe.isEmpty else { return nil }
            let resolved = canonicalPath(exe)
            let args = spec.arguments.map { ServicePluginConfigStore.expandTilde($0, home: home) }
            return CompiledSpec(expandedExecutable: exe, resolvedExecutable: resolved, expandedArguments: args)
        }
        guard !compiled.isEmpty else { return [] }

        let allProcs = EmbeddedLifecycle.listUserProcesses()
        guard !allProcs.isEmpty else { return [] }

        var childrenByParent: [pid_t: [pid_t]] = [:]
        for entry in allProcs {
            childrenByParent[entry.ppid, default: []].append(entry.pid)
        }

        var excluded = ownedRootPIDs
        excluded.insert(getpid())
        var queue = Array(ownedRootPIDs)
        while !queue.isEmpty {
            let next = queue.removeFirst()
            for child in childrenByParent[next] ?? [] where excluded.insert(child).inserted {
                queue.append(child)
            }
        }

        var matched: [pid_t] = []
        for entry in allProcs {
            let pid = entry.pid
            guard pid > 1, !excluded.contains(pid) else { continue }
            if requireOrphanedParent && entry.ppid != 1 {
                continue
            }
            let argv = FleetBridgeRuntime.arguments(pid: pid)
            guard !argv.isEmpty else { continue }
            let candidateArgs = Array(argv.dropFirst())
            let argv0 = argv[0]
            let execPath = FleetBridgeRuntime.executablePath(pid: pid)

            let isMatch = compiled.contains { spec in
                guard candidateArgs == spec.expandedArguments else { return false }
                if argv0 == spec.expandedExecutable || argv0 == spec.resolvedExecutable {
                    return true
                }
                if let execPath, (execPath == spec.expandedExecutable || execPath == spec.resolvedExecutable) {
                    return true
                }
                if argv0.hasPrefix("/") && canonicalPath(argv0) == spec.resolvedExecutable {
                    return true
                }
                if let execPath, canonicalPath(execPath) == spec.resolvedExecutable {
                    return true
                }
                return false
            }
            if isMatch {
                matched.append(pid)
            }
        }
        return matched.sorted()
    }
}
#endif
