import XCTest

/// Opt-in. Run against a dedicated disposable host with Integration/project/python.
/// Only pass a throwaway password. XCTest may record keyboard events in its logs.
final class RemoteFlowTests: XCTestCase {
    @MainActor func testPyrightOverSSH() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["CAIRN_TEST_HOST"], let fingerprint = env["CAIRN_TEST_FINGERPRINT"],
              let password = env["CAIRN_TEST_PASSWORD"] else { throw XCTSkip("No SSH fixture configured") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        func tap(_ label: String, timeout: TimeInterval = 10) {
            let element = app.buttons[label].firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: timeout), label)
            element.tap()
        }
        if !app.buttons["Open Remote Folder"].waitForExistence(timeout: 3) {
            tap("Project Actions")
            tap("Projects")
        }
        tap("Open Remote Folder")
        func enter(_ label: String, _ value: String) {
            let field = app.textFields[label].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.tap()
            if label == "Port" { field.typeText(XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue) }
            field.typeText(value)
        }
        enter("Host", host)
        enter("Port", env["CAIRN_TEST_PORT"] ?? "22")
        enter("Username", env["CAIRN_TEST_USER"] ?? "reader")
        let secure = app.secureTextFields.firstMatch
        secure.tap()
        secure.typeText(password)
        enter("Absolute folder path", env["CAIRN_TEST_ROOT"] ?? "/home/reader/project")
        if !app.buttons["Connect"].isHittable { app.swipeUp() }
        tap("Connect")
        if app.buttons["Trust and Connect"].waitForExistence(timeout: 3) {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fingerprint)).firstMatch.exists)
            tap("Trust and Connect")
        }
        if app.navigationBars["calc.py"].waitForExistence(timeout: 2) {
            app.navigationBars["calc.py"].buttons["BackButton"].tap()
        }
        if !app.navigationBars["main.py"].exists { tap("main.py") }
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Outline"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        // 'twice' in the first line of main.py at the default reader font.
        editor.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 208, dy: 21)).tap()
        tap("Enable remote analysis")
        tap("Enable for this session")
        let hit = app.buttons.matching(NSPredicate(format: "label CONTAINS 'calc.py:1:5' AND label CONTAINS 'pyright'")).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 45))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.lifetime = .keepAlways
        add(attachment)
        hit.tap()
        XCTAssertTrue(app.navigationBars["calc.py"].waitForExistence(timeout: 8))
    }
}
