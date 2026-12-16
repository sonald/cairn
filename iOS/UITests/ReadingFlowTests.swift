import XCTest

final class ReadingFlowTests: XCTestCase {
    @MainActor
    func testSampleOutlineTrailAndFrozenSearch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        func tap(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = app.descendants(matching: .any)[label].firstMatch
            XCTAssertTrue(button.exists || button.waitForExistence(timeout: 8), "Missing \(label)", file: file, line: line)
            XCTAssertTrue(button.wait(for: \.isEnabled, toEqual: true, timeout: 15), "Disabled \(label)", file: file, line: line)
            button.tap()
        }
        func row(_ text: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        }

        if !app.buttons["Explore Sample Project"].exists {
            tap("Project Actions")
            tap("Projects")
        }
        tap("Explore Sample Project")
        // A previous run can restore the sample directly to the reader.
        if app.navigationBars["main.rs"].waitForExistence(timeout: 2) {
            app.navigationBars["main.rs"].buttons["BackButton"].tap()
        }
        if !app.buttons["main.rs"].exists { tap("runner") }
        tap("main.rs")
        tap("Outline")
        let symbol = row("runner/main.rs:4")
        XCTAssertTrue(symbol.waitForExistence(timeout: 10))
        symbol.tap()
        tap("Reading")
        XCTAssertTrue(row("main.rs:4").waitForExistence(timeout: 5))
        XCTAssertTrue(row("main.rs:1").exists)
        tap("Close")

        tap("Project Actions")
        tap("Search Project")
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("println path:runner/")
        XCTAssertTrue(row("runner/main.rs:6").waitForExistence(timeout: 10))
        tap("Freeze reading set")
        XCTAssertTrue(app.navigationBars["Reading"].waitForExistence(timeout: 10))
        let collection = app.cells.containing(.button, identifier: nil).firstMatch.buttons.firstMatch
        collection.tap()
        XCTAssertTrue(row("main.rs:6").waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "println!(\"done\");")).firstMatch.exists)
    }
}
