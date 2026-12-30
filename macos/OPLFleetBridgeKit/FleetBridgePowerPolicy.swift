#if os(macOS)
import Foundation
import IOKit.ps
import IOKit.pwr_mgt

public enum FleetBridgePowerSource: String, Equatable, Sendable {
    case acPower = "ac_power"
    case battery = "battery"
    case unknown = "unknown"
}

public struct FleetBridgePowerDecision: Equatable, Sendable {
    public let preventIdleSleep: Bool
    public let reason: String?

    public init(preventIdleSleep: Bool, reason: String?) {
        self.preventIdleSleep = preventIdleSleep
        self.reason = reason
    }
}

public protocol FleetBridgeSleepAssertionDriver: AnyObject {
    func acquireIdleSystemSleepAssertion(reason: String) -> Bool
    func releaseIdleSystemSleepAssertion()
}

/// Only manages `PreventUserIdleSystemSleep` — never `PreventUserIdleDisplaySleep`
/// so displays always sleep normally according to macOS Energy settings.
public final class IOKitSleepAssertionDriver: FleetBridgeSleepAssertionDriver {
    private var assertionID: IOPMAssertionID = 0
    private var isHeld = false

    public init() {}

    public func acquireIdleSystemSleepAssertion(reason: String) -> Bool {
        if isHeld { return true }
        var createdID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &createdID
        )
        guard status == kIOReturnSuccess else {
            return false
        }
        assertionID = createdID
        isHeld = true
        return true
    }

    public func releaseIdleSystemSleepAssertion() {
        guard isHeld else { return }
        _ = IOPMAssertionRelease(assertionID)
        assertionID = 0
        isHeld = false
    }

    deinit {
        releaseIdleSystemSleepAssertion()
    }
}

@MainActor
public final class FleetBridgePowerManager {
    public private(set) var isPreventingIdleSleep = false
    public private(set) var currentPowerSource: FleetBridgePowerSource = .unknown
    public private(set) var currentMode: FleetBridgeKeepAwakeMode = .onDemand
    public private(set) var currentActiveHostJobCount = 0
    public private(set) var lastActiveReason: String?

    private let powerSourceProvider: () -> FleetBridgePowerSource
    private let assertionDriver: FleetBridgeSleepAssertionDriver
    private let observeSystemPowerSource: Bool
    private var runLoopSource: CFRunLoopSource?
    private var callbackBox: CallbackBox?
    private var isStopped = false

    private final class CallbackBox {
        weak var owner: FleetBridgePowerManager?
        init(owner: FleetBridgePowerManager) {
            self.owner = owner
        }
    }

    public init(
        powerSourceProvider: @escaping () -> FleetBridgePowerSource = FleetBridgePowerManager.readLivePowerSource,
        assertionDriver: FleetBridgeSleepAssertionDriver = IOKitSleepAssertionDriver(),
        observeSystemPowerSource: Bool = true
    ) {
        self.powerSourceProvider = powerSourceProvider
        self.assertionDriver = assertionDriver
        self.observeSystemPowerSource = observeSystemPowerSource
    }

    public static func readLivePowerSource() -> FleetBridgePowerSource {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return .unknown
        }
        let sources = (IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]) ?? []
        if sources.isEmpty {
            // Desktop Macs without an internal battery (Mac mini, Mac Studio, iMac) are always AC-powered.
            return .acPower
        }
        guard let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else {
            return .unknown
        }
        if type == kIOPSACPowerValue {
            return .acPower
        }
        if type == kIOPSBatteryPowerValue {
            return .battery
        }
        return .unknown
    }

    public static func evaluate(
        mode: FleetBridgeKeepAwakeMode,
        powerSource: FleetBridgePowerSource,
        activeHostJobCount: Int,
        isStopped: Bool = false
    ) -> FleetBridgePowerDecision {
        if isStopped {
            return FleetBridgePowerDecision(preventIdleSleep: false, reason: nil)
        }
        if activeHostJobCount > 0 {
            return FleetBridgePowerDecision(
                preventIdleSleep: true,
                reason: "OPL Fleet Bridge: active remote host job"
            )
        }
        if mode == .whilePluggedIn && powerSource == .acPower {
            return FleetBridgePowerDecision(
                preventIdleSleep: true,
                reason: "OPL Fleet Bridge: keep awake while plugged in"
            )
        }
        return FleetBridgePowerDecision(preventIdleSleep: false, reason: nil)
    }

    public func start() {
        guard !isStopped else { return }
        currentPowerSource = powerSourceProvider()
        if observeSystemPowerSource && runLoopSource == nil {
            let box = CallbackBox(owner: self)
            let context = Unmanaged.passUnretained(box).toOpaque()
            if let source = IOPSNotificationCreateRunLoopSource({ ctx in
                guard let ctx else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
                Task { @MainActor in
                    box.owner?.handlePowerSourceChanged()
                }
            }, context)?.takeRetainedValue() {
                callbackBox = box
                runLoopSource = source
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            }
        }
        applyDecision()
    }

    public func reconcile(mode: FleetBridgeKeepAwakeMode, activeHostJobCount: Int) {
        guard !isStopped else { return }
        currentMode = mode
        currentActiveHostJobCount = max(0, activeHostJobCount)
        currentPowerSource = powerSourceProvider()
        applyDecision()
    }

    public func handlePowerSourceChanged() {
        guard !isStopped else { return }
        currentPowerSource = powerSourceProvider()
        applyDecision()
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        callbackBox = nil
        applyDecision()
    }

    private func applyDecision() {
        let decision = Self.evaluate(
            mode: currentMode,
            powerSource: currentPowerSource,
            activeHostJobCount: currentActiveHostJobCount,
            isStopped: isStopped
        )
        if decision.preventIdleSleep {
            let reason = decision.reason ?? "OPL Fleet Bridge: keep awake"
            let acquired = assertionDriver.acquireIdleSystemSleepAssertion(reason: reason)
            isPreventingIdleSleep = acquired
            lastActiveReason = acquired ? reason : nil
        } else {
            if isPreventingIdleSleep {
                assertionDriver.releaseIdleSystemSleepAssertion()
            } else {
                // Ensure driver never remains stuck in held state after transient inconsistency.
                assertionDriver.releaseIdleSystemSleepAssertion()
            }
            isPreventingIdleSleep = false
            lastActiveReason = nil
        }
    }
}
#endif
