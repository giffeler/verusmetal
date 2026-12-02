import XCTest

final class VerusMetalInterfaceTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testPrimaryTabsInputsKeyboardAndDarkMode() {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(app.staticTexts["VerusMetal"].waitForExistence(timeout: 10))

        let miningTab = app.tabBars.buttons["Mining"]
        XCTAssertTrue(miningTab.exists)
        miningTab.tap()

        let poolField = app.textFields["poolAddressField"]
        XCTAssertTrue(poolField.waitForExistence(timeout: 5))
        let walletField = app.textFields["walletAddressField"]
        XCTAssertTrue(walletField.exists)
        XCTAssertTrue(app.buttons["startMiningButton"].exists)

        poolField.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let nextKey = app.keyboards.buttons["Next"]
        if nextKey.exists { nextKey.tap() }
        walletField.tap()
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let doneButton = app.buttons["keyboardDoneButton"]
        XCTAssertTrue(doneButton.waitForExistence(timeout: 5))
        doneButton.tap()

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

        let selfTestButton = app.buttons["deviceSelfTestButton"]
        XCTAssertTrue(selfTestButton.exists)
        for _ in 0..<6 where !selfTestButton.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(selfTestButton.isHittable, "Overview content should remain reachable on compact-height iPhones.")
        selfTestButton.tap()
        let selfTestPassed = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "self-tests passed")
        ).firstMatch
        XCTAssertTrue(selfTestPassed.waitForExistence(timeout: 30),
                      "The on-device CPU/Metal self-test should complete successfully.")
    }
}
