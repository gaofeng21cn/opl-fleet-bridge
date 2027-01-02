import AppKit
import BridgePanels
import OPLFleetAgentCore
import Security
import ServiceManagement
import SwiftUI

@MainActor
final class MonitorStore: ObservableObject {
  private var bridgeDelivery: Task<Void, Never>?
  @Published private(set) var snapshot: UsageSnapshot
  @Published private(set) var sourceBreakdowns: [UsageSourceBreakdown]
  @Published private(set) var codexEnabled: Bool
  @Published private(set) var antigravityEnabled: Bool
  @Published private(set) var isRefreshing = false
  @Published private(set) var launchAtLoginEnabled = false
  @Published private(set) var selectedWindow: MetricWindow
  @Published private(set) var refreshCadence: RefreshCadence
  @Published private(set) var settingsError: String?
  @Published private(set) var ambientEnabled: Bool
  @Published private(set) var ambientAutoDiscover: Bool
  @Published private(set) var ambientManualURL: String
  @Published private(set) var ambientPet: AmbientOpsPetChoice
  @Published private(set) var ambientMachineID: String
  @Published private(set) var ambientConnection: AmbientOpsConnectionState = .disabled

  @Published private(set) var fuelStatuses: [AgentFuelStatus] = []
  @Published private(set) var geminiAppActiveTasks = 0
  @Published private(set) var gatewaySnapshot: FleetGatewaySlotPayload?
  @Published private(set) var bridgeState: FleetBridgeState
  @Published private(set) var bridgeCooperationEnabled: Bool
  @Published var bridgeSelectedTab: FleetBridgeTab = .fuel
  @Published var fleetNotificationsEnabled: Bool

  let sessionsURL: URL
  let antigravityBrainRoots: [URL]

  private let userDefaults: UserDefaults
  private let enableGatewayIntegration: Bool
  private let enableFleetBridgeIntegration: Bool
  private let fleetBridgeBus: FleetBridgeBus
  private let fuelCollector: DualTrackFuelCollector
  private let scanner: MultiSourceSessionScanner
  private let ambientPetCatalog: AmbientOpsPetAssetCatalog
  private let hardwareFingerprint: String?
  private let hostNameProvider: @Sendable () -> String
  private let observationStore = AmbientOpsMachineObservationStore()
  private let ambientDiscovery = AmbientOpsDiscovery()
  private let ambientKeychain: AmbientOpsKeychain
  private let gatewayStatusClient: AmbientOpsGatewayStatusClient
  private var ambientConflictDetector = AmbientOpsIdentityConflictDetector()
  private var runtimeIdentityMigrationCount = 0
  private var pendingRefresh = false
  private var pendingQuotaCacheInvalidation = false
  private var refreshLoop: Task<Void, Never>?
  private var bridgeWatcher: FleetBridgeDirectoryWatcher?
  private var bridgeHeartbeatLoop: Task<Void, Never>?
  private var ambientPushTask: Task<Void, Never>?
  private var ambientRetryTask: Task<Void, Never>?
  private var ambientFailureCount = 0
  private var ambientBearerTokenRejected = false
  private var ambientService: AmbientOpsService?
  private var ambientPairingSession: AmbientOpsPairingSession?
  private var ambientPairingEndpoint: URL?
  private var openedAmbientPairingRequestID: String?
  private var lastObservedSnapshot: AmbientOpsAgentSnapshot?
  private var latestObservation: AmbientOpsMachineObservation?
  private var antigravityDesktopSnapshot: UsageSnapshot?
  private var antigravityCLISnapshot: UsageSnapshot?
  private var lastPublishedAgentPayload: FleetAgentSlotPayload?
  private var lastBridgePublishAt: Date = .distantPast
  private var directServer: AmbientOpsDirectServer?
  private var hostTelemetry = HostTelemetrySampler()
  private let crommaSessionCounter = CrommaCodeSessionCounter(
    sessionsFileURL: CrommaCodeSessionCounter.defaultSessionsFileURL())
  private let geminiAppTaskCounter: GeminiAppTaskSessionCounter
  private var ambientPetTracker = AmbientOpsPetTracker()
  private let matrixRelay = MatrixCockpitRelay()

  private static let selectedWindowDefaultsKey = "selectedMetricWindow"
  private static let refreshCadenceDefaultsKey = "refreshCadenceSeconds"
  private static let ambientEnabledDefaultsKey = "ambientOpsEnabled"
  private static let ambientAutoDiscoverDefaultsKey = "ambientOpsAutoDiscover"
  private static let ambientManualURLDefaultsKey = "ambientOpsManualURL"
  private static let ambientInstanceIDDefaultsKey = "ambientOpsInstanceID"
  private static let ambientPetDefaultsKey = "ambientOpsPet"
  private static let legacyAmbientMigrationDefaultsKey = "ambientOpsLegacySettingsMigratedV1"

  init(
    codexHome: URL = SessionScanner.defaultCodexHome(),
    antigravityBrainRoots: [URL] = AntigravitySessionScanner.defaultBrainRoots(),
    geminiTasksURL: URL? = nil,
    userDefaults: UserDefaults = .standard,
    legacyAmbientDefaults: [String: Any]? = nil,
    enableGatewayIntegration: Bool = true,
    enableFleetBridgeIntegration: Bool? = nil,
    fleetBridgeBus: FleetBridgeBus = FleetBridgeBus(),
    fuelCollector: DualTrackFuelCollector? = nil,
    hardwareFingerprint: String? = AmbientOpsMachineIdentity.currentHardwareFingerprint(),
    hostNameProvider: @escaping @Sendable () -> String = {
      Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    },
    ambientKeychain: AmbientOpsKeychain? = nil,
    gatewayStatusClient: AmbientOpsGatewayStatusClient = AmbientOpsGatewayStatusClient()
  ) {
    self.userDefaults = userDefaults
    self.enableGatewayIntegration = enableGatewayIntegration
    self.enableFleetBridgeIntegration = enableFleetBridgeIntegration ?? enableGatewayIntegration
    self.fleetBridgeBus = fleetBridgeBus
    self.fuelCollector = fuelCollector ?? DualTrackFuelCollector(codexHome: codexHome)
    self.geminiAppTaskCounter = GeminiAppTaskSessionCounter(
      tasksRootURL: geminiTasksURL ?? GeminiAppTaskSessionCounter.defaultTasksRootURL()
    )
    self.hardwareFingerprint = hardwareFingerprint
    self.hostNameProvider = hostNameProvider
    let resolvedKeychain = ambientKeychain ?? AmbientOpsKeychain()
    self.ambientKeychain = resolvedKeychain
    self.gatewayStatusClient = gatewayStatusClient

    let effectiveLegacy = legacyAmbientDefaults ?? (
      userDefaults === UserDefaults.standard && Bundle.main.bundleIdentifier != AmbientOpsMachineIdentity.defaultsDomain
        ? UserDefaults.standard.persistentDomain(forName: AmbientOpsMachineIdentity.defaultsDomain)
        : nil
    )
    Self.migrateLegacyAmbientDefaultsIfNeeded(into: userDefaults, from: effectiveLegacy)

    let sharedPrefs = fleetBridgeBus.readPreferences()
    bridgeCooperationEnabled = sharedPrefs.cooperationEnabled
    bridgeState = FleetBridgeElection.evaluate(
      selfSlot: .agent,
      cooperationEnabled: sharedPrefs.cooperationEnabled,
      stripMode: sharedPrefs.stripMode,
      slots: [:]
    )
    fleetNotificationsEnabled = FleetBridgeNotificationRouter.shared.notificationsEnabled

    selectedWindow = userDefaults.string(forKey: Self.selectedWindowDefaultsKey).flatMap(MetricWindow.init(rawValue:)) ?? .oneMinute
    refreshCadence = RefreshCadence(rawValue: userDefaults.double(forKey: Self.refreshCadenceDefaultsKey)) ?? .fifteenSeconds
    let initialCodex = userDefaults.object(forKey: UsageSourceConfiguration.codexEnabledDefaultsKey) as? Bool ?? true
    let initialAgy = userDefaults.object(forKey: UsageSourceConfiguration.antigravityEnabledDefaultsKey) as? Bool ?? true
    codexEnabled = initialCodex
    antigravityEnabled = initialAgy
    ambientEnabled = userDefaults.object(forKey: Self.ambientEnabledDefaultsKey) as? Bool ?? true
    ambientAutoDiscover = userDefaults.object(forKey: Self.ambientAutoDiscoverDefaultsKey) as? Bool ?? true
    ambientManualURL = userDefaults.string(forKey: Self.ambientManualURLDefaultsKey) ?? ""
    ambientPet = AmbientOpsPetChoice(savedValue: userDefaults.string(forKey: Self.ambientPetDefaultsKey))

    let idRes = AmbientOpsMachineIdentity.resolvePersistedMachineID(
      savedMachineID: userDefaults.string(forKey: AmbientOpsMachineIdentity.machineIDDefaultsKey),
      savedHardwareFingerprint: userDefaults.string(forKey: AmbientOpsMachineIdentity.hardwareFingerprintDefaultsKey),
      currentHardwareFingerprint: hardwareFingerprint,
      hostName: hostNameProvider()
    )
    ambientMachineID = idRes.machineID
    if idRes.shouldPersist {
      userDefaults.set(idRes.machineID, forKey: AmbientOpsMachineIdentity.machineIDDefaultsKey)
      if let fp = idRes.hardwareFingerprint {
        userDefaults.set(fp, forKey: AmbientOpsMachineIdentity.hardwareFingerprintDefaultsKey)
      }
    }
    if idRes.migratedFromAnotherHost, enableGatewayIntegration { try? resolvedKeychain.resetDeviceKey() }

    let config = UsageSourceConfiguration(
      codexEnabled: initialCodex,
      antigravityEnabled: initialAgy,
      codexHome: codexHome,
      antigravityBrainRoots: antigravityBrainRoots
    )
    scanner = MultiSourceSessionScanner(configuration: config)
    ambientPetCatalog = AmbientOpsPetAssetCatalog(codexHome: codexHome)
    sessionsURL = codexHome.appendingPathComponent("sessions", isDirectory: true)
    self.antigravityBrainRoots = config.antigravityBrainRoots
    let initialMulti = MultiSourceUsageSnapshot.empty(at: Date(), codexEnabled: initialCodex, antigravityEnabled: initialAgy, status: .ready)
    snapshot = initialMulti.combined
    sourceBreakdowns = initialMulti.sources

    let hostName = hostNameProvider()
    if enableGatewayIntegration,
      let identity = try? AmbientOpsMachineIdentity(
        machineID: idRes.machineID,
        machineName: hostName.isEmpty ? idRes.machineID : hostName,
        platform: "macOS"
      )
    {
      directServer = AmbientOpsDirectServer(
        observationStore: observationStore,
        identity: identity,
        serverVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
      )
      refreshLaunchAtLoginStatus()
      configureAmbientDiscovery()
    }
  }

  static func migrateLegacyAmbientDefaultsIfNeeded(into target: UserDefaults, from legacy: [String: Any]?) {
    guard !target.bool(forKey: legacyAmbientMigrationDefaultsKey), let legacy else { return }
    defer { target.set(true, forKey: legacyAmbientMigrationDefaultsKey) }
    if target.object(forKey: ambientEnabledDefaultsKey) == nil, let v = legacy[ambientEnabledDefaultsKey] as? Bool {
      target.set(v, forKey: ambientEnabledDefaultsKey)
    }
    let rawManual = (legacy[ambientManualURLDefaultsKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if target.object(forKey: ambientManualURLDefaultsKey) == nil, AmbientOpsManualEndpoint.resolve(rawManual) != nil {
      target.set(rawManual, forKey: ambientManualURLDefaultsKey)
    }
    if target.object(forKey: ambientAutoDiscoverDefaultsKey) == nil, let auto = legacy[ambientAutoDiscoverDefaultsKey] as? Bool {
      let eff = target.string(forKey: ambientManualURLDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if auto || AmbientOpsManualEndpoint.resolve(eff) != nil { target.set(auto, forKey: ambientAutoDiscoverDefaultsKey) }
    }
    for key in [ambientInstanceIDDefaultsKey, ambientPetDefaultsKey] {
      if target.object(forKey: key) == nil, let v = (legacy[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
        target.set(v, forKey: key)
      }
    }
  }

  var defaultAmbientMachineID: String { AmbientOpsMachineIdentity.defaultLocalMachineID(hostName: hostNameProvider()) }
  var shouldInsertMenuBarItem: Bool { !enableFleetBridgeIntegration || bridgeState.shouldShowStatusItem }

  private func currentLocalIdentity(for machineID: String? = nil) -> AmbientOpsMachineIdentity? {
    let id = machineID ?? ambientMachineID
    let host = hostNameProvider()
    return try? AmbientOpsMachineIdentity(machineID: id, machineName: host.isEmpty ? id : host, platform: "macOS")
  }

  var menuBarTitle: String {
    guard codexEnabled || antigravityEnabled, snapshot.status == .ready else { return "-- t/s" }
    return "\(RateFormatter.compact(selectedWindow.metrics(from: snapshot).tokensPerSecond)) t/s"
  }

  func isSourceEnabled(_ source: UsageSourceKind) -> Bool { source == .codex ? codexEnabled : antigravityEnabled }
  func breakdown(for source: UsageSourceKind) -> UsageSourceBreakdown? { sourceBreakdowns.first { $0.source == source } }

  func setSourceEnabled(_ enabled: Bool, for source: UsageSourceKind) {
    guard enabled != isSourceEnabled(source) else { return }
    if source == .codex {
      codexEnabled = enabled
      userDefaults.set(enabled, forKey: UsageSourceConfiguration.codexEnabledDefaultsKey)
    } else {
      antigravityEnabled = enabled
      userDefaults.set(enabled, forKey: UsageSourceConfiguration.antigravityEnabledDefaultsKey)
    }
    Task {
      await scanner.setEnabled(enabled, for: source)
      await refresh()
    }
  }

  func setBridgeCooperationEnabled(_ enabled: Bool) {
    bridgeCooperationEnabled = enabled
    var prefs = fleetBridgeBus.readPreferences()
    prefs.cooperationEnabled = enabled
    try? fleetBridgeBus.writePreferences(prefs)
    syncFleetBridgeHeartbeat()
  }

  func setBridgeStripMode(_ mode: FleetBridgeStripMode) {
    var prefs = fleetBridgeBus.readPreferences()
    prefs.stripMode = mode
    try? fleetBridgeBus.writePreferences(prefs)
    syncFleetBridgeHeartbeat()
  }

  func requestLeaderOpenPopover(tab: FleetBridgeTab) {
    guard bridgeState.leaderSlot != .agent else { return }
    try? fleetBridgeBus.enqueueAction(
      FleetBridgeActionCommand(targetSlot: bridgeState.leaderSlot, action: "open_bridge_popover", arguments: ["tab": tab.rawValue])
    )
  }

  func revealStandaloneMenuBarIcon() {
    if !shouldInsertMenuBarItem { requestLeaderOpenPopover(tab: .fuel) }
  }

  func setFleetNotificationsEnabled(_ enabled: Bool) {
    FleetBridgeNotificationRouter.shared.notificationsEnabled = enabled
    fleetNotificationsEnabled = enabled
  }

  func sendBridgeAction(_ command: FleetBridgeActionCommand) {
    if command.targetSlot == .agent {
      applyBridgeAction(command)
      updateBridgeAgentPayload(now: Date())
      return
    }
    try? fleetBridgeBus.enqueueAction(command)
    if command.action == "open_gateway_window" || command.action == "sign_in" {
      let activate = command.action == "open_gateway_window"
      if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.onepersonlab.codex-model-manager") {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        NSWorkspace.shared.openApplication(at: url, configuration: cfg)
      } else {
        launchInstalledApp(named: ["CodexModelManager.app"], activates: activate)
      }
    } else if command.action == "open_opl_app" || command.action == "open_flow_dashboard" {
      launchInstalledApp(named: ["One Person Lab.app"], activates: true)
    } else if command.action == "open_link_pairing" || command.action == "launch_link_app" {
      launchInstalledApp(named: ["OPL Fleet Link.app", "OPL Link.app"], activates: false)
    }
  }

  func openGatewayConfigurator() { sendBridgeAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "open_gateway_window")) }

  private func launchInstalledApp(named candidates: [String], activates: Bool = true) {
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = activates
    let roots = ["/" + "Applications", "\(NSHomeDirectory())/Applications"]
    for name in candidates {
      for root in roots {
        let path = "\(root)/\(name)"
        if FileManager.default.fileExists(atPath: path) {
          NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: cfg)
          return
        }
      }
    }
  }

  func start() {
    guard refreshLoop == nil else { return }
    if ambientEnabled { directServer?.start() } else { directServer?.stop() }
    if enableGatewayIntegration { refreshAmbientConfiguration() }
    updateBridgeAgentPayload(now: Date())
    scheduleRefreshLoop()
    scheduleBridgeHeartbeatLoopIfNeeded()
  }

  func stop() {
    refreshLoop?.cancel(); refreshLoop = nil
    bridgeWatcher?.stop(); bridgeWatcher = nil
    bridgeHeartbeatLoop?.cancel(); bridgeHeartbeatLoop = nil
    ambientPushTask?.cancel(); ambientPushTask = nil
    ambientRetryTask?.cancel(); ambientRetryTask = nil
    directServer?.stop()
    ambientDiscovery.stop()
    matrixRelay.stop()
    if enableFleetBridgeIntegration { fleetBridgeBus.removeSlot(.agent) }
  }

  func setRefreshCadence(_ cadence: RefreshCadence) {
    guard cadence != refreshCadence else { return }
    refreshCadence = cadence
    userDefaults.set(cadence.rawValue, forKey: Self.refreshCadenceDefaultsKey)
    scheduleRefreshLoop()
    updateBridgeAgentPayload(now: Date())
  }

  func setMetricWindow(_ window: MetricWindow) {
    guard window != selectedWindow else { return }
    selectedWindow = window
    userDefaults.set(window.rawValue, forKey: Self.selectedWindowDefaultsKey)
    updateBridgeAgentPayload(now: Date())
  }

  private func scheduleRefreshLoop() {
    refreshLoop?.cancel()
    let cadence = refreshCadence
    refreshLoop = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        await self.refresh()
        try? await Task.sleep(for: .seconds(cadence.rawValue))
      }
    }
  }

  private func scheduleBridgeHeartbeatLoopIfNeeded() {
    guard enableFleetBridgeIntegration, bridgeHeartbeatLoop == nil else { return }
    bridgeWatcher = FleetBridgeDirectoryWatcher(bus: fleetBridgeBus) { [weak self] in
      self?.syncFleetBridgeHeartbeat(publishHeartbeat: false)
    }
    bridgeHeartbeatLoop = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled, let self else { return }
        self.syncFleetBridgeHeartbeat()
      }
    }
  }

  private func applyBridgeAction(_ cmd: FleetBridgeActionCommand) {
    switch cmd.action {
    case "refresh_fuel": Task { await self.forceRefresh() }
    case "set_metric_window":
      if let win = cmd.arguments["window"].flatMap(MetricWindow.init(rawValue:)) { setMetricWindow(win) }
    case "set_refresh_cadence":
      if let cad = cmd.arguments["seconds"].flatMap(Double.init).flatMap(RefreshCadence.init(rawValue:)) { setRefreshCadence(cad) }
    case "set_source_enabled":
      if let src = cmd.arguments["source"].flatMap(UsageSourceKind.init(rawValue:)) { setSourceEnabled(cmd.arguments["enabled"] == "true", for: src) }
    case "open_codex_sessions": openSessionsDirectory()
    case "open_agy_sessions": openAntigravityDirectory()
    case "set_launch_at_login": setLaunchAtLogin(cmd.arguments["enabled"] == "true")
    case "set_ambient_enabled": setAmbientEnabled(cmd.arguments["enabled"] == "true")
    case "set_ambient_autodiscover": setAmbientAutoDiscover(cmd.arguments["enabled"] == "true")
    case "set_ambient_manual_url":
      if let url = cmd.arguments["url"] { setAmbientManualURL(url) }
    case "rediscover_ambient": rediscoverAmbientOps()
    case "open_ambient_pairing": openAmbientPairingApproval()
    case "set_ambient_pet":
      if let raw = cmd.arguments["pet"] { setAmbientPet(AmbientOpsPetChoice(savedValue: raw)) }
    case "reset_ambient_machine_id": resetAmbientMachineID()
    default: break
    }
  }

  private func publishAgentEnvelope(_ payload: FleetAgentSlotPayload, now: Date) {
    try? fleetBridgeBus.publishSlot(
      FleetBridgeSlotEnvelope(
        slotId: .agent,
        priority: EmbeddedLifecycle.enabled ? FleetBridgeSlotID.bridge.defaultPriority : nil,
        appName: OPLFleetAgentProtocol.productName,
        updatedAt: now,
        agent: payload
      )
    )
    lastBridgePublishAt = now
  }

  private func syncFleetBridgeHeartbeat(now: Date = Date(), publishHeartbeat: Bool = true) {
    guard enableFleetBridgeIntegration else { return }
    let prefs = fleetBridgeBus.readPreferences()
    if prefs.cooperationEnabled != bridgeCooperationEnabled { bridgeCooperationEnabled = prefs.cooperationEnabled }
    if bridgeDelivery == nil && fleetBridgeBus.hasPendingActions(for: .agent) {
      bridgeDelivery = Task { [weak self] in
        guard let self else { return }
        defer { self.bridgeDelivery = nil }
        let count = await self.fleetBridgeBus.processActions(for: .agent) { cmd in
          if cmd.action == "refresh_fuel" { await self.forceRefresh() } else { self.applyBridgeAction(cmd) }
        }
        if count > 0 { self.updateBridgeAgentPayload(now: Date()) }
      }
    }
    if publishHeartbeat && now.timeIntervalSince(lastBridgePublishAt) >= 3 {
      if let payload = lastPublishedAgentPayload {
        publishAgentEnvelope(payload, now: now)
      } else {
        updateBridgeAgentPayload(now: now)
        return
      }
    }
    let slots = fleetBridgeBus.readActiveSlots(now: now)
    gatewaySnapshot = slots[.gateway]?.gateway
    bridgeState = FleetBridgeElection.evaluate(
      selfSlot: .agent, cooperationEnabled: bridgeCooperationEnabled, stripMode: prefs.stripMode, slots: slots
    )
  }

  private func updateBridgeAgentPayload(now: Date, precollectedFuel: ([AgentFuelStatus], Int)? = nil) {
    let initialSlots = enableFleetBridgeIntegration ? fleetBridgeBus.readActiveSlots(now: now) : [:]
    let gw = initialSlots[.gateway]?.gateway ?? fleetBridgeBus.readFallbackGatewayPayload()
    gatewaySnapshot = gw
    if let precollectedFuel {
      fuelStatuses = precollectedFuel.0
      geminiAppActiveTasks = precollectedFuel.1
    }

    let metrics = selectedWindow.metrics(from: snapshot)
    let codexSnap = breakdown(for: .codex)?.snapshot
    let agyDesktopSnap = antigravityDesktopSnapshot ?? breakdown(for: .antigravity)?.snapshot
    let agyCLISnap = antigravityCLISnapshot
    let iso = ISO8601DateFormatter()
    let mapWindow: (SubscriptionRateWindow) -> FuelWindowGauge = { w in
      FuelWindowGauge(label: w.label, usedPercent: w.usedPercent, resetsAtISO: w.resetsAt.map { iso.string(from: $0) }, resetHint: w.resetHint)
    }
    let mappedProviders: [ProviderFuelItem] = fuelStatuses.map { item in
      let mode: FuelBillingMode = switch item.billingMode {
      case .oplGatewayAPIKey: .oplGatewayAPIKey
      case .officialSubscription: .officialSubscription
      case .customAPIKey: .customAPIKey
      case .unconfigured: .unconfigured
      }
      let (tps, active): (Double?, Int) = switch item.providerID {
      case FuelProviderID.codex: (codexEnabled ? codexSnap.map { selectedWindow.metrics(from: $0).tokensPerSecond } : nil, codexSnap?.activeSessions ?? 0)
      case FuelProviderID.antigravity, "agy": (antigravityEnabled ? agyDesktopSnap.map { selectedWindow.metrics(from: $0).tokensPerSecond } : nil, agyDesktopSnap?.activeSessions ?? 0)
      case FuelProviderID.antigravityCLI: (antigravityEnabled ? agyCLISnap.map { selectedWindow.metrics(from: $0).tokensPerSecond } : nil, agyCLISnap?.activeSessions ?? 0)
      case FuelProviderID.geminiApp: (nil, geminiAppActiveTasks)
      default: (nil, 0)
      }
      return ProviderFuelItem(
        providerId: item.providerID, displayName: item.displayName, billingMode: mode,
        accountOrEndpointLabel: item.accountOrEndpointLabel,
        primaryWindow: item.primaryWindow.map(mapWindow), secondaryWindow: item.secondaryWindow.map(mapWindow),
        gatewayGroupSlug: item.gatewayGroupSlug, tokensPerSecond: tps, activeSessions: active,
        backupSubscriptionAvailable: item.backupSubscriptionAvailable
      )
    }

    let mappedSources: [AgentUsageSourceItem] = UsageSourceKind.allCases.map { src in
      let enabled = isSourceEnabled(src)
      let bd = breakdown(for: src)
      let ready = (bd?.snapshot.status ?? .ready) == .ready
      let active = bd?.snapshot.activeSessions ?? 0
      let srcTps = bd.map { selectedWindow.metrics(from: $0.snapshot).tokensPerSecond } ?? 0
      return AgentUsageSourceItem(
        sourceId: src.rawValue, displayName: src.displayName, enabled: enabled, ready: ready,
        statusLabel: !enabled ? "已停用" : (ready ? "\(active) 个活跃会话" : "未检测到会话目录"),
        tokensPerSecond: (enabled && ready) ? srcTps : 0, activeSessions: active
      )
    }

    var isCockpitErr = false
    if case .failed = ambientConnection { isCockpitErr = true }
    let cockpitItem = AgentCockpitSettingsItem(
      enabled: ambientEnabled, autoDiscover: ambientAutoDiscover, manualURL: ambientManualURL,
      endpointDisplay: ambientConnection.endpoint?.absoluteString, statusLabel: ambientConnection.label,
      isLive: ambientConnection.isLive, hasError: isCockpitErr, needsPairingApproval: ambientConnection.pairingApprovalURL != nil,
      petValue: ambientPet.rawValue,
      petOptions: AmbientOpsPetChoice.allCases.map { BridgeSelectOption(value: $0.rawValue, label: $0.label) },
      machineId: ambientMachineID, canResetMachineId: ambientMachineID != defaultAmbientMachineID
    )

    let agentPayload = FleetAgentSlotPayload(
      tokensPerSecond: metrics.tokensPerSecond, inputTokensPerSecond: metrics.inputTokensPerSecond,
      cachedInputTokensPerSecond: metrics.cachedInputTokensPerSecond, outputTokensPerSecond: metrics.outputTokensPerSecond,
      reasoningTokensPerSecond: metrics.reasoningTokensPerSecond, requestsPerMinute: metrics.requestsPerMinute,
      activeSessions: snapshot.activeSessions, cacheRatio: metrics.cacheRatio,
      windowLabel: selectedWindow.rawValue, availableWindows: MetricWindow.allCases.map(\.rawValue),
      refreshCadenceSeconds: Int(refreshCadence.rawValue), sources: mappedSources, providers: mappedProviders,
      cockpitStatusLabel: ambientEnabled ? ambientConnection.label : nil, cockpit: cockpitItem,
      launchAtLoginEnabled: launchAtLoginEnabled
    )
    lastPublishedAgentPayload = agentPayload
    guard enableFleetBridgeIntegration else { return }
    publishAgentEnvelope(agentPayload, now: now)
    let activeSlots = fleetBridgeBus.readActiveSlots(now: now)
    gatewaySnapshot = activeSlots[.gateway]?.gateway ?? gw
    let prefs = fleetBridgeBus.readPreferences()
    bridgeCooperationEnabled = prefs.cooperationEnabled
    bridgeState = FleetBridgeElection.evaluate(
      selfSlot: .agent, cooperationEnabled: prefs.cooperationEnabled, stripMode: prefs.stripMode, slots: activeSlots
    )
  }

  func forceRefresh(now: Date? = nil) async {
    pendingQuotaCacheInvalidation = true
    await refresh(now: now)
  }

  func refresh(now: Date? = nil) async {
    if isRefreshing { pendingRefresh = true; return }
    isRefreshing = true
    defer { isRefreshing = false }

    repeat {
      pendingRefresh = false
      let invalidate = pendingQuotaCacheInvalidation
      pendingQuotaCacheInvalidation = false
      let effectiveNow = now ?? Date()
      let multi = await scanner.refresh(now: effectiveNow)
      snapshot = multi.combined
      sourceBreakdowns = multi.sources
      antigravityDesktopSnapshot = multi.antigravityDesktop
      antigravityCLISnapshot = multi.antigravityCLI
      let slotsForFuel = enableFleetBridgeIntegration ? fleetBridgeBus.readActiveSlots(now: effectiveNow) : [:]
      let routingModes = (slotsForFuel[.gateway]?.gateway ?? fleetBridgeBus.readFallbackGatewayPayload())?.agentRoutingModes ?? [:]
      let collector = fuelCollector, taskCounter = geminiAppTaskCounter
      let offMainFuel = await Task.detached(priority: .utility) {
        if invalidate { collector.invalidateQuotaCaches() }
        return (collector.collect(gatewayRoutingModes: routingModes, now: effectiveNow), taskCounter.activeSessionCount(now: effectiveNow))
      }.value
      updateBridgeAgentPayload(now: effectiveNow, precollectedFuel: offMainFuel)

      guard enableGatewayIntegration, let identity = currentLocalIdentity() else { continue }
      directServer?.updateIdentity(identity)
      let petAsset = ambientPet == .localCodex ? await ambientPetCatalog.currentAsset() : nil
      let payload = AmbientOpsAgentSnapshot(
        usage: multi.combined, identity: identity, fallback: lastObservedSnapshot,
        cpuPercent: hostTelemetry.sampleCPUPercent(), memoryPercent: hostTelemetry.sampleMemoryPercent(),
        network: await observationStore.currentNetwork(),
        pet: petAsset.map { ambientPetTracker.snapshot(definition: $0.definition, usage: multi.combined) },
        harnesses: AmbientOpsAgentSnapshot.harnessesBreakdown(
          from: multi, crommaActiveByHarness: crommaSessionCounter.activeSessionsByHarness(now: multi.combined.generatedAt)
        )
      )
      let observation = AmbientOpsMachineObservation(identity: identity, snapshot: payload, petAsset: petAsset)
      latestObservation = observation
      if multi.combined.status == .ready { lastObservedSnapshot = payload }
      await observationStore.update(observation)
      pushAmbient(observation)
    } while pendingRefresh
  }

  private func resetAmbientTransportState() {
    resetAmbientPairing()
    ambientRetryTask?.cancel(); ambientRetryTask = nil; ambientFailureCount = 0
    ambientDiscovery.resetPushFailures()
    ambientConflictDetector.reset()
  }

  func setAmbientEnabled(_ enabled: Bool) {
    ambientEnabled = enabled
    userDefaults.set(enabled, forKey: Self.ambientEnabledDefaultsKey)
    if enabled { directServer?.start() } else { directServer?.stop() }
    resetAmbientTransportState()
    refreshAmbientConfiguration()
    if enabled { Task { await self.refresh() } }
  }

  func setAmbientAutoDiscover(_ enabled: Bool) {
    ambientAutoDiscover = enabled
    userDefaults.set(enabled, forKey: Self.ambientAutoDiscoverDefaultsKey)
    ambientService = nil
    resetAmbientTransportState()
    refreshAmbientConfiguration()
    Task { await self.refresh() }
  }

  func setAmbientManualURL(_ value: String) {
    ambientManualURL = value
    userDefaults.set(value, forKey: Self.ambientManualURLDefaultsKey)
    guard !ambientAutoDiscover else { return }
    resetAmbientTransportState()
    refreshAmbientConfiguration()
  }

  func setAmbientPet(_ pet: AmbientOpsPetChoice) {
    guard pet != ambientPet else { return }
    ambientPet = pet
    ambientPetTracker = AmbientOpsPetTracker()
    userDefaults.set(pet.rawValue, forKey: Self.ambientPetDefaultsKey)
    Task { await self.refresh() }
  }

  func rediscoverAmbientOps() {
    userDefaults.removeObject(forKey: Self.ambientInstanceIDDefaultsKey)
    ambientService = nil
    resetAmbientTransportState()
    ambientDiscovery.stop()
    refreshAmbientConfiguration()
  }

  func resetAmbientMachineID() { applyAmbientMachineID(defaultAmbientMachineID, rotateDeviceKey: true) }

  private func applyAmbientMachineID(_ newMachineID: String, rotateDeviceKey: Bool) {
    guard AmbientOpsMachineIdentity.isValidMachineID(newMachineID) else { return }
    let changed = newMachineID != ambientMachineID
    ambientMachineID = newMachineID
    userDefaults.set(newMachineID, forKey: AmbientOpsMachineIdentity.machineIDDefaultsKey)
    if let fp = hardwareFingerprint { userDefaults.set(fp, forKey: AmbientOpsMachineIdentity.hardwareFingerprintDefaultsKey) }
    guard changed else { return }
    if rotateDeviceKey, enableGatewayIntegration { try? ambientKeychain.resetDeviceKey() }
    resetAmbientTransportState()
    ambientBearerTokenRejected = false
    if let id = currentLocalIdentity(for: newMachineID) { directServer?.updateIdentity(id) }
    Task { await self.refresh() }
  }

  func openAmbientPairingApproval() { if let url = ambientConnection.pairingApprovalURL { NSWorkspace.shared.open(url) } }
  func openSessionsDirectory() { NSWorkspace.shared.open(sessionsURL) }

  func openAntigravityDirectory() {
    if let existing = antigravityBrainRoots.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
      NSWorkspace.shared.open(existing); return
    }
    if let first = antigravityBrainRoots.first {
      let parent = first.deletingLastPathComponent()
      NSWorkspace.shared.open(FileManager.default.fileExists(atPath: parent.path) ? parent : first)
    }
  }

  func refreshLaunchAtLoginStatus() { launchAtLoginEnabled = SMAppService.mainApp.status == .enabled }

  func setLaunchAtLogin(_ enabled: Bool) {
    do {
      if enabled, SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
      else if !enabled, SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
      settingsError = nil
    } catch { settingsError = error.localizedDescription }
    refreshLaunchAtLoginStatus()
  }

  func quit() { stop(); NSApplication.shared.terminate(nil) }

  private func configureAmbientDiscovery() {
    ambientDiscovery.onStatusChanged = { [weak self] _ in
      guard let self, ambientEnabled, ambientAutoDiscover, ambientService == nil else { return }
      ambientConnection = .discovering
    }
    ambientDiscovery.onServiceResolved = { [weak self] service in
      guard let self, ambientEnabled, ambientAutoDiscover else { return }
      if ambientService?.endpoint != service.endpoint {
        resetAmbientPairing(); ambientBearerTokenRejected = false; ambientConflictDetector.reset()
      }
      ambientService = service
      userDefaults.set(service.instanceID, forKey: Self.ambientInstanceIDDefaultsKey)
      ambientConnection = .ready(name: service.name, endpoint: service.endpoint)
      if let latestObservation { pushAmbient(latestObservation) }
    }
  }

  private func refreshAmbientConfiguration() {
    ambientPushTask?.cancel(); ambientPushTask = nil
    ambientRetryTask?.cancel(); ambientRetryTask = nil; ambientFailureCount = 0
    ambientBearerTokenRejected = false
    guard ambientEnabled else {
      ambientDiscovery.stop(); matrixRelay.stop(); ambientConnection = .disabled; return
    }
    if ambientAutoDiscover {
      ambientConnection = ambientService.map { .ready(name: $0.name, endpoint: $0.endpoint) } ?? .discovering
      ambientDiscovery.start(preferredInstanceID: userDefaults.string(forKey: Self.ambientInstanceIDDefaultsKey))
      return
    }
    ambientDiscovery.stop()
    guard let endpoint = AmbientOpsManualEndpoint.resolve(ambientManualURL) else {
      ambientConnection = .failed(message: "请输入有效的 HTTP(S) 地址"); return
    }
    ambientConnection = .ready(name: endpoint.host ?? OPLFleetAgentProtocol.gatewayProductName, endpoint: endpoint)
  }

  private func pushAmbient(_ observation: AmbientOpsMachineObservation) {
    guard ambientEnabled, ambientPushTask == nil, ambientRetryTask == nil else { return }
    let service = ambientService
    let endpoint = ambientAutoDiscover ? service?.endpoint : AmbientOpsManualEndpoint.resolve(ambientManualURL)
    let name = ambientAutoDiscover
      ? (service?.name ?? OPLFleetAgentProtocol.gatewayProductName)
      : (endpoint?.host ?? OPLFleetAgentProtocol.gatewayProductName)
    guard let endpoint else { return }
    ambientPushTask = Task { [weak self] in
      guard let self else { return }
      defer { ambientPushTask = nil }
      ambientConnection = .pushing(name: name, endpoint: endpoint)
      do {
        let pairingOK = AmbientOpsAuthenticationPolicy.allowsDevicePairing(
          autoDiscover: ambientAutoDiscover, discoveredServiceSupportsPairing: service?.supportsPairing
        )
        var token: String?
        if !ambientBearerTokenRejected {
          do { token = try await ambientKeychain.tokenAsync() }
          catch let err as AmbientOpsKeychainError {
            if pairingOK, case .readFailed(_, let st) = err, st == errSecInteractionNotAllowed || st == errSecAuthFailed {
              ambientBearerTokenRejected = true
            } else { throw err }
          }
        }
        if token == nil, ambientAutoDiscover, !pairingOK {
          ambientConnection = .failed(message: "此 \(OPLFleetAgentProtocol.gatewayProductName) 不支持安全配对"); return
        }
        let identity = observation.identity, payload = observation.snapshot, petAsset = observation.petAsset
        if runtimeIdentityMigrationCount < 2,
          ambientConflictDetector.shouldCheck(endpoint: endpoint, identity: identity, now: Date()),
          let machines = await gatewayStatusClient.fetchMachines(endpoint: endpoint)
        {
          try Task.checkCancellation()
          if ambientMachineID == identity.machineID,
            case .migrate(let nextID) = ambientConflictDetector.evaluate(
              machines: machines, currentIdentity: identity, defaultLocalMachineID: defaultAmbientMachineID,
              hardwareFingerprint: hardwareFingerprint, now: Date()
            )
          {
            runtimeIdentityMigrationCount += 1
            applyAmbientMachineID(nextID, rotateDeviceKey: true)
            return
          }
        }
        var acceptedBearer: String?, acceptedKey: AmbientOpsDeviceKey?
        if let token {
          let req = try AmbientOpsPushRequest(endpoint: endpoint, token: token, identity: identity)
          do {
            try await AmbientOpsPushClient(request: req).push(payload, petAsset: petAsset)
            acceptedBearer = token
          } catch let err as AmbientOpsPushError where pairingOK && (err == .server(401) || err == .server(403)) {
            ambientBearerTokenRejected = true
            let key = try await ambientKeychain.deviceKeyAsync()
            try await pushSignedAmbient(payload, petAsset: petAsset, endpoint: endpoint, name: name, identity: identity, deviceKey: key)
            acceptedKey = key
          }
        } else {
          let key = try await ambientKeychain.deviceKeyAsync()
          try await pushSignedAmbient(payload, petAsset: petAsset, endpoint: endpoint, name: name, identity: identity, deviceKey: key)
          acceptedKey = key
        }
        ambientRetryTask?.cancel(); ambientRetryTask = nil; ambientFailureCount = 0
        ambientDiscovery.resetPushFailures()
        ambientConflictDetector.recordAcceptedPush(endpoint: endpoint, identity: identity, generatedAt: payload.generatedAt)
        ambientConnection = .live(name: name, endpoint: endpoint, pushedAt: Date())
        matrixRelay.configure(endpoint: endpoint, identity: identity, bearerToken: acceptedBearer, deviceKey: acceptedKey)
      } catch is CancellationError {
        return
      } catch AmbientOpsPairingError.rejected {
        ambientConnection = .failed(message: "配对请求已拒绝 · 请重新发现后重试")
      } catch {
        if let fallback = AmbientOpsManualEndpoint.httpFallback(for: error, endpoint: endpoint, autoDiscover: ambientAutoDiscover) {
          ambientManualURL = fallback.absoluteString
          userDefaults.set(ambientManualURL, forKey: Self.ambientManualURLDefaultsKey)
          resetAmbientTransportState()
          ambientConnection = .ready(name: fallback.host ?? name, endpoint: fallback)
          ambientPushTask = nil
          Task { await self.refresh() }
          return
        }
        ambientConnection = .failed(message: "推送失败：\(error.localizedDescription)")
        scheduleAmbientRetry(behavior: AmbientOpsRetryBehavior.behavior(for: error, autoDiscover: ambientAutoDiscover), failedService: service)
      }
    }
  }

  private func pushSignedAmbient(
    _ payload: AmbientOpsAgentSnapshot, petAsset: AmbientOpsPetAsset?, endpoint: URL,
    name: String, identity: AmbientOpsMachineIdentity, deviceKey: AmbientOpsDeviceKey
  ) async throws {
    let client = AmbientOpsPushClient(signedRequest: try AmbientOpsSignedPushRequest(endpoint: endpoint, deviceKey: deviceKey, identity: identity))
    do {
      try await client.push(payload, petAsset: petAsset)
      resetAmbientPairing()
    } catch let error as AmbientOpsPushError where error == .server(401) || error == .server(403) {
      try await awaitAmbientPairing(endpoint: endpoint, name: name, identity: identity, deviceKey: deviceKey)
      ambientConnection = .pushing(name: name, endpoint: endpoint)
      try await client.push(payload, petAsset: petAsset)
      resetAmbientPairing()
    }
  }

  private func awaitAmbientPairing(
    endpoint: URL, name: String, identity: AmbientOpsMachineIdentity, deviceKey: AmbientOpsDeviceKey
  ) async throws {
    let client = AmbientOpsPairingClient()
    if ambientPairingEndpoint != endpoint { resetAmbientPairing(); ambientPairingEndpoint = endpoint }
    var pairing = ambientPairingSession
    if pairing == nil { pairing = try await client.begin(endpoint: endpoint, identity: identity, deviceKey: deviceKey) }
    while let current = pairing {
      ambientPairingSession = current
      switch current.status {
      case "approved": return
      case "rejected": throw AmbientOpsPairingError.rejected
      case "pending":
        let approvalURL = try AmbientOpsPairingClient.approvalURL(endpoint: endpoint, pairing: current)
        ambientConnection = .pairing(name: name, endpoint: endpoint, verificationCode: try deviceKey.verificationCode, approvalURL: approvalURL)
        if openedAmbientPairingRequestID != current.requestID {
          openedAmbientPairingRequestID = current.requestID
          NSWorkspace.shared.open(approvalURL)
        }
        try await Task.sleep(for: .seconds(max(1, min(current.pollAfterSeconds, 10))))
        pairing = try await client.get(endpoint: endpoint, requestID: current.requestID)
      default: throw AmbientOpsPairingError.invalidResponse
      }
    }
    throw AmbientOpsPairingError.expired
  }

  private func resetAmbientPairing() {
    ambientPairingSession = nil; ambientPairingEndpoint = nil; openedAmbientPairingRequestID = nil
  }

  private func scheduleAmbientRetry(behavior: AmbientOpsRetryBehavior, failedService: AmbientOpsService?) {
    ambientRetryTask?.cancel()
    ambientFailureCount += 1
    if behavior == .rediscover, ambientAutoDiscover {
      resetAmbientPairing()
      if let failedService { ambientService = ambientDiscovery.recordPushFailure(for: failedService) }
    }
    let delay = (ambientAutoDiscover && ambientService != nil) ? 1 : AmbientOpsRetryPolicy.delay(forFailureCount: ambientFailureCount)
    ambientRetryTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      guard let self, ambientEnabled else { return }
      ambientRetryTask = nil
      if behavior == .rediscover, ambientAutoDiscover, ambientService == nil {
        ambientService = ambientDiscovery.retryFailedEndpoints()
      }
      if let latestObservation { pushAmbient(latestObservation) }
    }
  }
}

enum AmbientOpsAuthenticationPolicy {
  static func allowsDevicePairing(autoDiscover: Bool, discoveredServiceSupportsPairing: Bool?) -> Bool {
    !autoDiscover || discoveredServiceSupportsPairing == true
  }
}

enum MetricWindow: String, CaseIterable, Identifiable {
  case oneMinute = "1 分钟", fiveMinutes = "5 分钟", thirtyMinutes = "30 分钟", oneHour = "1 小时"
  var id: Self { self }
  func metrics(from snapshot: UsageSnapshot) -> WindowMetrics {
    switch self {
    case .oneMinute: snapshot.oneMinute
    case .fiveMinutes: snapshot.fiveMinutes
    case .thirtyMinutes: snapshot.thirtyMinutes
    case .oneHour: snapshot.oneHour
    }
  }
}

enum RefreshCadence: Double, CaseIterable, Identifiable {
  case fiveSeconds = 5, fifteenSeconds = 15, thirtySeconds = 30, oneMinute = 60
  var id: Self { self }
  var label: String {
    switch self {
    case .fiveSeconds: "5 秒"
    case .fifteenSeconds: "15 秒"
    case .thirtySeconds: "30 秒"
    case .oneMinute: "1 分钟"
    }
  }
}

enum RateFormatter {
  static func compact(_ value: Double) -> String {
    switch abs(value) {
    case 1_000_000...: String(format: "%.1fM", value / 1_000_000)
    case 1_000...: String(format: "%.1fk", value / 1_000)
    case 10...: String(format: "%.0f", value)
    default: String(format: "%.1f", value)
    }
  }
  static func detailed(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(abs(value) >= 1_000 ? 0 : 1)))
  }
}
