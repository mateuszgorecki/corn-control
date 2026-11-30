import AppKit
import XCTest

/// Drives CornControl.app against a dev daemon. Run through `UITests/ui-test.sh`, which starts the daemon
/// and passes `CORN_DEV_DIR` (its store) and `CORNCTL_FEED`: a file the script rewrites every second with
/// the output of `cornctl --dev DIR status` and `list` (the sandboxed test runner can read files but can't
/// reach the daemon itself). Screenshots are attachments; the script exports them.
@MainActor
final class CornControlUITests: XCTestCase {
    var app: XCUIApplication!
    let env = ProcessInfo.processInfo.environment

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard let dir = env["CORN_DEV_DIR"] else { throw XCTSkip("CORN_DEV_DIR is not set; run UITests/ui-test.sh") }
        app = XCUIApplication()
        app.launchArguments = ["--dev", dir]
        app.launch()
    }

    override func tearDown() {
        app?.terminate()
    }

    func testBlocksAreSetUpAndUnlockedThroughTheDaemon() throws {
        // A block with two sites (one with an exception), an app and a segment covering now, delay-locked.
        press(app.buttons["list.new"])
        type("Focus", into: app.textFields["editor.name"])
        type("social.example\nvideo.example", into: app.textViews["sites.input"])
        press(app.buttons["sites.add"])
        type("social.example/help", into: app.textViews["exceptions.input"])
        press(app.buttons["exceptions.add"])
        addApp("/System/Applications/Calculator.app")
        XCTAssertTrue(app.staticTexts["Calculator.app (com.apple.calculator)"].waitForExistence(timeout: 5))
        reveal(app.textFields["editor.name"])
        shot("editor", of: app.sheets.firstMatch)
        press(app.radioGroups["schedule.mode"].radioButtons["On a schedule"])
        press(app.buttons["schedule.addSegment"])  // today
        replace(app.textFields["segment.0.from"], with: "00:00")
        replace(app.textFields["segment.0.to"], with: "24:00")
        press(app.radioGroups["lock.kind"].radioButtons["Delay"])
        replace(app.textFields["lock.delay"], with: "1")
        shot("editor-schedule-lock", of: app.sheets.firstMatch)
        press(app.buttons["editor.save"])
        XCTAssertTrue(app.staticTexts["block.activity.Focus"].waitForExistence(timeout: 5))
        for part in ["Focus: blocking · locked", "social.example", "video.example",
                     "exceptions (1): social.example/help", "Calculator.app (com.apple.calculator)"] {
            XCTAssertTrue(wait { self.cornctl().contains(part) }, "\(part) missing in:\n\(cornctl())")
        }

        // Switching the locked block off is refused in the list, which offers to unlock it.
        press(app.checkBoxes["block.toggle.Focus"])
        let listMessage = app.staticTexts["list.message"]
        XCTAssertTrue(listMessage.waitForExistence(timeout: 5))
        XCTAssertEqual(listMessage.value as? String, "Refused: Focus is locked and this change loosens it; unlock it first")
        XCTAssertTrue(app.buttons["list.unlock"].exists)
        XCTAssertTrue(cornctl().contains("Focus: blocking"))

        // Removing a site from the locked block is refused with the daemon's words; the editor offers to
        // unlock (which starts the delay); adding a site works.
        press(app.buttons["block.edit.Focus"])
        press(app.buttons["sites.remove.video.example"])
        press(app.buttons["editor.save"])
        let error = app.staticTexts["editor.error"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.value as? String, "Refused: Focus is locked and this change loosens it; unlock it first")
        shot("editor-refused", of: app.sheets.firstMatch)
        press(app.buttons["editor.unlock"])
        let countdown = app.staticTexts["unlock.countdown"]
        XCTAssertTrue(countdown.waitForExistence(timeout: 5))
        assertCountdown(countdown)
        app.buttons["unlock.close"].click()
        XCTAssertTrue(wait { !countdown.exists })
        press(app.buttons["editor.cancel"])
        press(app.buttons["block.edit.Focus"])
        type("news.example", into: app.textViews["sites.input"])
        press(app.buttons["sites.add"])
        press(app.buttons["editor.save"])
        XCTAssertTrue(wait { !self.app.buttons["editor.save"].exists })
        XCTAssertTrue(wait { self.cornctl().contains("news.example") }, cornctl())

        // Delay unlock: the countdown shows, and once it ends the site can be removed.
        press(app.buttons["block.unlock.Focus"])
        XCTAssertTrue(countdown.waitForExistence(timeout: 5))
        assertCountdown(countdown)
        shot("unlock-delay", of: app.sheets.firstMatch)
        XCTAssertTrue(app.staticTexts["unlock.unlocked"].waitForExistence(timeout: 90))
        press(app.buttons["unlock.close"])
        press(app.buttons["block.edit.Focus"])
        press(app.buttons["sites.remove.video.example"])
        press(app.buttons["editor.save"])
        XCTAssertTrue(wait { !self.app.buttons["editor.save"].exists })
        XCTAssertTrue(wait {
            let out = self.cornctl()
            return out.contains("Focus: blocking") && out.contains("news.example") && !out.contains("video.example")
        }, cornctl())

        // Random-text lock: paste is refused, a wrong entry clears the field, the right text unlocks.
        press(app.buttons["list.new"])
        type("Typing", into: app.textFields["editor.name"])
        type("typing.example", into: app.textViews["sites.input"])
        press(app.buttons["sites.add"])
        press(app.radioGroups["lock.kind"].radioButtons["Random text"])
        replace(app.textFields["lock.length"], with: "8")
        press(app.buttons["editor.save"])
        XCTAssertTrue(app.buttons["block.unlock.Typing"].waitForExistence(timeout: 5))
        press(app.buttons["block.unlock.Typing"])
        let challenge = app.staticTexts["unlock.challenge"]
        XCTAssertTrue(challenge.waitForExistence(timeout: 5))
        let text = try XCTUnwrap(challenge.value as? String)
        XCTAssertEqual(text.count, 8)
        let input = app.textFields["unlock.input"]
        let answer = app.staticTexts["unlock.answer"]
        // Paste into the empty field, over a select-all of typed text, and of a single character.
        clipboard(text)
        input.click()
        input.typeKey("v", modifierFlags: .command)
        XCTAssertTrue(answer.waitForExistence(timeout: 5))
        XCTAssertEqual(answer.value as? String, "Pasting is disabled; type the text.")
        XCTAssertEqual(input.value as? String ?? "", "")
        input.typeText("zzzzzzzz")
        input.typeKey("a", modifierFlags: .command)
        input.typeKey("v", modifierFlags: .command)
        XCTAssertEqual(input.value as? String, "zzzzzzzz")
        input.typeKey("a", modifierFlags: .command)
        input.typeKey(.delete, modifierFlags: [])
        XCTAssertEqual(input.value as? String ?? "", "")
        clipboard(String(text.prefix(1)))
        input.typeKey("v", modifierFlags: .command)
        XCTAssertEqual(input.value as? String ?? "", "")
        clipboard(text)
        // Edit > Paste from the menu bar is refused too.
        app.menuBars.menuBarItems["Edit"].click()
        app.menuBars.menuItems["Paste"].click()
        XCTAssertEqual(input.value as? String ?? "", "")
        input.typeText("wrong")
        XCTAssertEqual(input.value as? String, "wrong")
        press(app.buttons["unlock.submit"])
        XCTAssertTrue(wait { (answer.value as? String) == "Refused: wrong text for Typing" }, "\(answer.value ?? "")")
        XCTAssertEqual(input.value as? String ?? "", "")
        input.typeText(text)
        shot("unlock-text", of: app.sheets.firstMatch)
        press(app.buttons["unlock.submit"])
        XCTAssertTrue(wait { (answer.value as? String ?? "").hasPrefix("Typing unlocked until") }, "\(answer.value ?? "")")
        press(app.buttons["unlock.close"])
        XCTAssertTrue(wait { self.cornctl().contains("Typing: blocking · unlocked until") }, cornctl())

        shot("list", of: app.windows["corn-control"])

        // The menu bar item lists the active blocks.
        let item = app.statusItems.firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()
        XCTAssertTrue(app.menuItems["Focus: active now: blocking"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.menuItems["Typing: active now: blocking"].exists)
        XCTAssertTrue(app.menuItems["Open corn-control"].exists)
        shot("menu", of: nil)
        app.typeKey(.escape, modifierFlags: [])
    }

    // MARK: Helpers

    /// A delay of 1 minute shows `1:00` in its first second, then `0:59` down to `0:00`.
    func assertCountdown(_ countdown: XCUIElement) {
        let value = countdown.value as? String ?? ""
        XCTAssertNotNil(value.range(of: #"^You can loosen Focus in (1:00|0:[0-5][0-9])$"#, options: .regularExpression), value)
    }

    func clipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Scrolls the open sheet's form until `element` is inside it, then clicks it.
    func press(_ element: XCUIElement) {
        reveal(element)
        element.click()
    }

    /// Scrolls the open sheet's form until `element` is inside it.
    func reveal(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), "\(element) missing")
        let sheet = app.sheets.firstMatch
        if sheet.exists, sheet.scrollViews.firstMatch.exists {
            let scroll = sheet.scrollViews.firstMatch
            for _ in 0..<40 {
                let f = element.frame, v = scroll.frame
                if f.minY >= v.minY && f.maxY <= v.maxY { break }
                scroll.scroll(byDeltaX: 0, deltaY: f.minY < v.minY ? 40 : -40)
            }
        }
    }

    func type(_ text: String, into element: XCUIElement) {
        press(element)
        element.typeText(text)
    }

    func replace(_ field: XCUIElement, with text: String) {
        press(field)
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
    }

    /// Picks an app in the open panel through "Go to Folder".
    func addApp(_ path: String) {
        press(app.buttons["apps.addApp"])
        let open = app.dialogs["open-panel"].buttons["OKButton"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(path + "\n")
        XCTAssertTrue(wait { open.isEnabled })
        open.click()
    }

    func wait(timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }

    /// The latest `cornctl status` and `list` output from the script's feed.
    func cornctl() -> String {
        guard let path = env["CORNCTL_FEED"] else { return "CORNCTL_FEED is not set" }
        return (try? String(contentsOfFile: path, encoding: .utf8)) ?? "can't read \(path)"
    }

    /// Keeps a screenshot of `element` (the whole screen for `nil`) as an attachment named `name`.
    func shot(_ name: String, of element: XCUIElement?) {
        let s = element?.screenshot() ?? XCUIScreen.main.screenshot()
        let a = XCTAttachment(screenshot: s)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
