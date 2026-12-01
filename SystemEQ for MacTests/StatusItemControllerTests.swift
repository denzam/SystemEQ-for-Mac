//
//  StatusItemControllerTests.swift
//  SystemEQ for MacTests
//

import AppKit
@testable import SystemEQ_for_Mac
import XCTest

@MainActor
final class StatusItemControllerTests: XCTestCase {
    func testTogglingVisibilityDoesNotRecurse() {
        let key = "showMenuBarIcon"
        let original = UserDefaults.standard.object(forKey: key) as? Bool
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let controller = StatusItemController()
        controller.install()
        defer { controller.uninstall() }

        for visible in [true, false, true, false] {
            UserDefaults.standard.set(visible, forKey: key)
            controller.refreshVisibility()
            XCTAssertEqual(controller.isMenuBarIconVisible, visible)
        }
    }

    func testExternalDefaultsChangeRefreshesVisibility() {
        let key = "showMenuBarIcon"
        let original = UserDefaults.standard.object(forKey: key) as? Bool
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let controller = StatusItemController()
        controller.install()
        defer { controller.uninstall() }

        UserDefaults.standard.set(false, forKey: key)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(controller.isMenuBarIconVisible, false)

        UserDefaults.standard.set(true, forKey: key)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(controller.isMenuBarIconVisible, true)
    }

    func testInstallIsIdempotent() {
        let controller = StatusItemController()
        controller.install()
        controller.install()
        defer { controller.uninstall() }

        XCTAssertNotNil(controller.isMenuBarIconVisible)
    }
}
