import Combine
import Foundation
import IOKit.ps
import XCTest
@testable import DualDock

final class ToolBatteryTests: XCTestCase {
    func testUnavailableAndNoInternalBatteryAreDistinctFromZero() throws {
        XCTAssertEqual(ToolBatteryState.interpret([]), .notInstalled)
        XCTAssertEqual(ToolBatteryState.interpret([[kIOPSTypeKey: kIOPSUPSType]]), .notInstalled)
        XCTAssertEqual(ToolBatteryState.interpret([[kIOPSTypeKey: kIOPSInternalBatteryType,
                                                   kIOPSIsPresentKey: false]]), .notInstalled)
        XCTAssertEqual(ToolBatteryState.interpret([nil]), .unavailable)
        XCTAssertEqual(ToolBatteryState.interpret([[kIOPSTypeKey: kIOPSInternalBatteryType,
                                                   kIOPSCurrentCapacityKey: 2, kIOPSMaxCapacityKey: 0]]), .unavailable)
        let zero = ToolBatteryState.interpret([[kIOPSTypeKey: kIOPSInternalBatteryType,
                                                kIOPSCurrentCapacityKey: 0, kIOPSMaxCapacityKey: 64,
                                                kIOPSPowerSourceStateKey: kIOPSBatteryPowerValue]])
        XCTAssertEqual(zero, .reading(.init(percent: 0, powerSource: .battery, charging: false, fullyCharged: false)))
    }

    func testExternalPowerAndChargeHoldDoNotImplyChargingOrFull() throws {
        var source: [String: Any] = [kIOPSTypeKey: kIOPSInternalBatteryType,
                                     kIOPSCurrentCapacityKey: 48, kIOPSMaxCapacityKey: 64,
                                     kIOPSPowerSourceStateKey: kIOPSACPowerValue,
                                     kIOPSIsChargingKey: false, kIOPSIsChargedKey: false]
        XCTAssertEqual(ToolBatteryState.interpret([source]), .reading(.init(percent: 75, powerSource: .external,
                                                                            charging: false, fullyCharged: false)))
        source[kIOPSIsChargingKey] = true
        XCTAssertEqual(ToolBatteryState.interpret([source]).reading?.charging, true)
        source[kIOPSIsChargingKey] = false
        source[kIOPSIsChargedKey] = true
        source[kIOPSCurrentCapacityKey] = 64
        XCTAssertEqual(ToolBatteryState.interpret([source]).reading?.fullyCharged, true)
        source[kIOPSPowerSourceStateKey] = nil
        XCTAssertEqual(ToolBatteryState.interpret([source]).reading?.powerSource, .unknown)
    }

    @MainActor func testSamplerDeliversSystemAndBatteryAsOneUpdateAcrossDisplays() async throws {
        let battery = ToolBatteryState.reading(.init(percent: 26, powerSource: .battery,
                                                     charging: false, fullyCharged: false))
        let resources = SystemResourceSnapshot(memory: nil, swap: nil)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let metrics = LocalToolMetrics(directory: directory, readResources: { resources }, readBattery: { battery })
        defer { metrics.stop() }
        XCTAssertEqual(metrics.batteryState, .loading)
        var observedIntermediateState = false
        let change = metrics.objectWillChange.sink { [weak metrics] _ in
            guard let metrics else { return }
            if (metrics.systemResources == nil) != (metrics.batteryState == .loading) { observedIntermediateState = true }
        }
        metrics.setVisible(true, on: "external", system: true, battery: true, disk: false)
        metrics.setVisible(true, on: "persistent", system: true, battery: true, disk: false)
        for _ in 0..<200 where metrics.batteryState == .loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(metrics.systemResources, resources)
        XCTAssertEqual(metrics.batteryState, battery)
        XCTAssertEqual(metrics.batteryPercent, 26)
        metrics.setVisible(false, on: "external", system: true, battery: true, disk: false)
        XCTAssertEqual(metrics.batteryState, battery)
        metrics.setVisible(false, on: "persistent", system: true, battery: true, disk: false)
        XCTAssertEqual(metrics.batteryState, .loading)
        XCTAssertNil(metrics.systemResources)
        XCTAssertFalse(observedIntermediateState)
        withExtendedLifetime(change) {}
    }
}
