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
        XCTAssertFalse(registry.isEnabled(.qrCalibrationSession))
        XCTAssertFalse(registry.isEnabled(.subjectiveRoomTuning))
        XCTAssertFalse(registry.isEnabled(.resonanceFinder))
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
        XCTAssertFalse(registry.isEnabled(.qrCalibrationSession))
        XCTAssertFalse(registry.isEnabled(.subjectiveRoomTuning))
        XCTAssertFalse(registry.isEnabled(.resonanceFinder))
    }

    func testMalformedFeaturesJSONIsRejected() {
        XCTAssertNil(FeatureRegistry.decodeFeatures(Data("not-json".utf8)))
    }

    func testPartialFeaturesJSONDisablesMissingSensitiveFeatures() throws {
        let data = Data(
            """
            {"features":[{"id":"calibration","title":"Calibration","enabled":true,"order":1}]}
            """.utf8
        )
        let features = try XCTUnwrap(FeatureRegistry.decodeFeatures(data))
        let registry = FeatureRegistry(features: features)

        XCTAssertFalse(registry.isEnabled(.personalized))
        XCTAssertFalse(registry.isEnabled(.phoneMicCalibration))
        XCTAssertFalse(registry.isEnabled(.qrCalibrationSession))
        XCTAssertFalse(registry.isEnabled(.subjectiveRoomTuning))
        XCTAssertFalse(registry.isEnabled(.resonanceFinder))
    }
}
