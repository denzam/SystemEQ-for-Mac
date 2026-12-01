//
//  FeatureRegistryTests.swift
//  SystemEQ for MacTests
//

@testable import SystemEQ_for_Mac
import XCTest

final class FeatureRegistryTests: XCTestCase {
    func testSensitiveFeaturesAreFailClosed() {
        let registry = FeatureRegistry()

        XCTAssertFalse(registry.isEnabled(.personalized))
        XCTAssertFalse(registry.isEnabled(.phoneMicCalibration))
    }

    func testCoreFeaturesRemainEnabled() {
        let registry = FeatureRegistry()

        XCTAssertTrue(registry.isEnabled(.calibration))
        XCTAssertTrue(registry.isEnabled(.autoeq))
        XCTAssertTrue(registry.isEnabled(.routing))
        XCTAssertTrue(registry.isEnabled(.settings))
        XCTAssertTrue(registry.isEnabled(.visualizer))
    }

    func testMissingFeatureEntriesAreDisabled() {
        let registry = FeatureRegistry(features: [
            Feature(id: .calibration, title: "Calibration", enabled: true, order: 1),
        ])

        XCTAssertFalse(registry.isEnabled(.personalized))
        XCTAssertFalse(registry.isEnabled(.phoneMicCalibration))
    }
}
