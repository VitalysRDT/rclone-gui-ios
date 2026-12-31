//
//  DuoLayoutUITests.swift
//  Rclone GUIUITests
//
//  Folds and unfolds an iPhone Duo and checks that the UI follows.
//  Hinge tests are skipped on devices without a hinge.
//

import XCTest

@MainActor
class DuoUITestCase: XCTestCase {
    static let closed: CGFloat = 0
    static let open: CGFloat = .pi

    func launch(_ screen: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--seed-demo", "--demo-screen", screen,
            "-changelog.lastSeenVersion", "2.1.2",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
        return app
    }

    func setHinge(_ angle: CGFloat) throws {
        guard let hinge = XCUIDevice.shared.hinge else { throw XCTSkip("No hinge on this device") }
        hinge.angle = angle
        Thread.sleep(forTimeInterval: 2)
    }

    func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-tree"
        tree.lifetime = .keepAlways
        add(tree)
    }
}

final class DuoTourUITests: DuoUITestCase {
    func testTour() throws {
        for screen in ["home", "folder", "files", "transfers", "settings", "wizard", "file"] {
            try setHinge(Self.closed)
            let app = launch(screen)
            Thread.sleep(forTimeInterval: 2)
            capture(app, screen + "-closed")
            try setHinge(Self.open)
            capture(app, screen + "-open")
        }
    }
}

final class DuoFoldStateUITests: DuoUITestCase {
    func testSelectionSurvivesFold() throws {
        try setHinge(Self.open)
        let app = launch("folder")
        let select = app.buttons["Select"].firstMatch
        XCTAssertTrue(select.waitForExistence(timeout: 15))
        capture(app, "state-0-folder")
        select.tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "IMG_4821")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        // Tap the leading edge: the floating action bar may cover the row centre.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Download"].firstMatch.isEnabled, "The tap should select the file")
        capture(app, "state-1-selected-open")
        try setHinge(Self.closed)
        capture(app, "state-2-selected-closed")
        XCTAssertTrue(app.navigationBars["Photos"].exists, "The folder should stay open")
        XCTAssertTrue(app.buttons["Download"].firstMatch.isHittable)
        XCTAssertTrue(app.buttons["Download"].firstMatch.isEnabled, "The selection should survive")
        try setHinge(Self.open)
        capture(app, "state-3-selected-reopened")
        XCTAssertTrue(app.buttons["Download"].firstMatch.isEnabled)
    }
}

final class PhoneTabBarUITests: DuoUITestCase {
    func testTabBarStaysAtBottomWithoutHinge() throws {
        guard XCUIDevice.shared.hinge == nil else { throw XCTSkip("Ordinary iPhone only") }
        let app = launch("files")
        let tab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        capture(app, "phone-files")
        XCTAssertGreaterThan(tab.frame.midY, app.frame.height * 0.8)
    }
}
