import BridgePanels
import Foundation
import XCTest

@MainActor
final class FleetBridgePowerPolicyTests: XCTestCase {
    private final class FakeAssertionDriver: FleetBridgeSleepAssertionDriver {
        var isHeld = false
        var acquireCount = 0
        var releaseCount = 0
        var lastReason: String?

        func acquireIdleSystemSleepAssertion(reason: String) -> Bool {
            acquireCount += 1
            isHeld = true
            lastReason = reason
            return true
        }

        func releaseIdleSystemSleepAssertion() {
            if isHeld {
                releaseCount += 1
            }
            isHeld = false
        }
    }

    func testOnDemandStaysIdleUntilActiveHostJobRuns() {
        var source: FleetBridgePowerSource = .acPower
        let driver = FakeAssertionDriver()
        let manager = FleetBridgePowerManager(
            powerSourceProvider: { source },
            assertionDriver: driver,
            observeSystemPowerSource: false
        )
        manager.start()
        manager.reconcile(mode: .onDemand, activeHostJobCount: 0)
        XCTAssertFalse(manager.isPreventingIdleSleep)
        XCTAssertFalse(driver.isHeld)
        XCTAssertEqual(driver.acquireCount, 0)

        source = .battery
        manager.handlePowerSourceChanged()
        XCTAssertFalse(manager.isPreventingIdleSleep)
        XCTAssertEqual(driver.acquireCount, 0)

        // Active host job temporarily prevents idle sleep even on battery.
        manager.reconcile(mode: .onDemand, activeHostJobCount: 1)
        XCTAssertTrue(manager.isPreventingIdleSleep)
        XCTAssertTrue(driver.isHeld)
        XCTAssertEqual(driver.acquireCount, 1)

        manager.reconcile(mode: .onDemand, activeHostJobCount: 0)
        XCTAssertFalse(manager.isPreventingIdleSleep)
        XCTAssertFalse(driver.isHeld)
        XCTAssertEqual(driver.releaseCount, 1)
    }

    func testWhilePluggedInReactsImmediatelyToPlugUnplugAndUnknownSource() {
        var source: FleetBridgePowerSource = .acPower
        let driver = FakeAssertionDriver()
        let manager = FleetBridgePowerManager(
            powerSourceProvider: { source },
            assertionDriver: driver,
            observeSystemPowerSource: false
        )
        manager.start()
        manager.reconcile(mode: .whilePluggedIn, activeHostJobCount: 0)
        XCTAssertTrue(manager.isPreventingIdleSleep)
        XCTAssertTrue(driver.isHeld)
        XCTAssertEqual(driver.acquireCount, 1)

        // Unplugging immediately releases assertion.
        source = .battery
        manager.handlePowerSourceChanged()
        XCTAssertFalse(manager.isPreventingIdleSleep)
        XCTAssertFalse(driver.isHeld)
        XCTAssertEqual(driver.releaseCount, 1)

        // Unknown source fails safe and never holds assertion.
        source = .unknown
        manager.handlePowerSourceChanged()
        XCTAssertFalse(manager.isPreventingIdleSleep)
        XCTAssertFalse(driver.isHeld)

        // Plugging back in re-acquires assertion immediately.
        source = .acPower
        manager.handlePowerSourceChanged()
        XCTAssertTrue(manager.isPreventingIdleSleep)
        XCTAssertTrue(driver.isHeld)
        XCTAssertEqual(driver.acquireCount, 2)

        // Switching back to on-demand releases immediately even while plugged in.
        manager.reconcile(mode: .onDemand, activeHostJobCount: 0)
        XCTAssertFalse(manager.isPreventingIdleSleep)
        XCTAssertFalse(driver.isHeld)
        XCTAssertEqual(driver.releaseCount, 2)
    }

    func testStopTerminallyReleasesAndSealsLateCallbacks() {
        var source: FleetBridgePowerSource = .acPower
        let driver = FakeAssertionDriver()
        let manager = FleetBridgePowerManager(
            powerSourceProvider: { source },
            assertionDriver: driver,
            observeSystemPowerSource: false
        )
        manager.start()
        manager.reconcile(mode: .whilePluggedIn, activeHostJobCount: 1)
        XCTAssertTrue(manager.isPreventingIdleSleep)
        XCTAssertTrue(driver.isHeld)

        manager.stop()
        XCTAssertFalse(manager.isPreventingIdleSleep)
        XCTAssertFalse(driver.isHeld)
        XCTAssertEqual(driver.releaseCount, 1)

        source = .acPower
        manager.reconcile(mode: .whilePluggedIn, activeHostJobCount: 2)
        manager.handlePowerSourceChanged()
        XCTAssertFalse(manager.isPreventingIdleSleep)
        XCTAssertFalse(driver.isHeld)
        XCTAssertEqual(driver.acquireCount, 1)
    }
}
