import XCTest

final class VerusMetalInterfaceTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testPrimaryTabsAndMiningInputsAreAccessible() {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(app.staticTexts["VerusMetal"].waitForExistence(timeout: 10))

        let miningTab = app.tabBars.buttons["Mining"]
        XCTAssertTrue(miningTab.exists)
        miningTab.tap()

        XCTAssertTrue(app.textFields["poolAddressField"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["walletAddressField"].exists)
        XCTAssertTrue(app.buttons["startMiningButton"].exists)

        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.exists)
        settingsTab.tap()
        XCTAssertTrue(app.descendants(matching: .any)["appearancePicker"].waitForExistence(timeout: 5))

        let darkOption = app.buttons["Dark"]
        XCTAssertTrue(darkOption.exists)
        darkOption.tap()
        XCTAssertTrue(darkOption.isSelected)

        let overviewTab = app.tabBars.buttons["Overview"]
        overviewTab.tap()
        XCTAssertTrue(app.staticTexts["GPU hashrate"].waitForExistence(timeout: 5))
    }
}
