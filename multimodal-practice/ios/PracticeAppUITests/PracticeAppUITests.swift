import XCTest

final class PracticeAppUITests: XCTestCase {
    let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app.launch()
    }

    private func tap(_ id: String) {
        let control = app.buttons[id]
        XCTAssertTrue(control.waitForExistence(timeout: 5), "Missing control: " + id)
        for _ in 0..<4 where !control.isHittable { app.swipeDown() }
        for _ in 0..<4 where !control.isHittable { app.swipeUp() }
        XCTAssertTrue(control.isHittable, "Control not reachable: " + id)
        control.tap()
    }

    private func expect(_ report: String) {
        let status = app.staticTexts["state-report"]
        for _ in 0..<4 where !status.isHittable { app.swipeDown() }
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, report)
    }

    func testOwnedTouchAndFabricatedTranscriptSameGoal() {
        expect("ready | item 0 | text normal | read no")
        tap("action-open")
        tap("action-describe")
        tap("action-next")
        tap("action-magnify")
        expect("active | item 1 | text large | read yes")
        tap("reset-sample")
        expect("ready | item 0 | text normal | read no")
        tap("switch-input")
        XCTAssertEqual(app.staticTexts["input-mode"].label, "Sample transcript (not spoken input)")
        tap("action-open")
        tap("action-describe")
        tap("action-next")
        tap("action-magnify")
        expect("active | item 1 | text large | read yes")
    }

    func testPauseAndStopHoldInOwnedFixture() {
        tap("action-open")
        tap("action-next")
        tap("action-pause")
        expect("paused | item 1 | text normal | read no")
        tap("action-next")
        expect("paused | item 1 | text normal | read no")
        tap("action-resume")
        tap("action-next")
        expect("active | item 2 | text normal | read no")
        tap("action-stop")
        expect("stopped | item 2 | text normal | read no")
        tap("action-resume")
        tap("action-next")
        expect("stopped | item 2 | text normal | read no")
    }

    func testReadableNamedControls() {
        for (id, label) in [
            ("open", "Open practice"), ("describe", "Read screen"),
            ("next", "Next item"), ("magnify", "Make text bigger"),
            ("pause", "Pause"), ("resume", "Resume"), ("stop", "Stop")
        ] {
            let button = app.buttons["action-" + id]
            XCTAssertTrue(button.exists, "Missing " + id)
            XCTAssertEqual(button.label, label)
            // Existence and label are checked. Actual usability and target size still need review.
        }
    }
}
