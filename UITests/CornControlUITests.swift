import AppKit
import XCTest

/// Drives CornControl.app against a dev daemon. Run through `UITests/ui-test.sh`, which starts the daemon
/// and passes `CORN_DEV_DIR` (its store) and `CORNCTL_FEED`: a file the script rewrites every second with
/// the output of `cornctl --dev DIR status`, `list` and `filters` (the sandboxed test runner can read files but can't
/// reach the daemon itself). Screenshots are attachments; the script exports them.
@MainActor
final class CornControlUITests: XCTestCase {
    var app: XCUIApplication!
    /// The window's width before a test narrowed it.
    var restoreWidth: CGFloat?
    let env = ProcessInfo.processInfo.environment

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard let dir = env["CORN_DEV_DIR"] else { throw XCTSkip("CORN_DEV_DIR is not set; run UITests/ui-test.sh") }
        app = XCUIApplication()
        app.launchArguments = ["--dev", dir]
        app.launch()
    }

    override func tearDown() {
        // A test that narrowed the window widens it again, so the next launch doesn't open it narrow.
        if let width = restoreWidth, let window = app?.windows["corn-control"], window.exists {
            Self.resize(window, by: width - window.frame.width)
        }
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
        press(app.buttons["schedule.mode.On a schedule"])
        press(app.buttons["schedule.addSegment"])  // today
        replace(app.textFields["segment.0.from"], with: "00:00")
        replace(app.textFields["segment.0.to"], with: "24:00")
        press(app.buttons["lock.kind.Delay"])
        replace(app.textFields["lock.delay"], with: "1")
        shot("editor-schedule-lock", of: app.sheets.firstMatch)
        press(app.buttons["editor.save"])
        let focusActivity = app.staticTexts["block.activity.Focus"]
        XCTAssertTrue(focusActivity.waitForExistence(timeout: 5))
        // Today's segment runs to midnight: the row says until when, with a countdown.
        XCTAssertTrue(wait { (focusActivity.value as? String ?? "").hasPrefix("blocking until 00:00 · ") }, "\(focusActivity.value ?? "")")
        for part in ["Focus: blocking · locked", "social.example", "video.example",
                     "exceptions (1): social.example/help", "Calculator.app (com.apple.calculator)"] {
            XCTAssertTrue(wait { self.cornctl().contains(part) }, "\(part) missing in:\n\(cornctl())")
        }

        // The locked block can't be switched off in the list: switching it off would loosen it.
        let toggle = element("block.toggle.Focus")
        XCTAssertTrue(wait { !toggle.isEnabled })
        XCTAssertTrue(cornctl().contains("Focus: blocking"))

        // Its editor opens stricter-only: no removals, no new exceptions, no switching off, no delete;
        // removing an exception stays offered. A shortened segment is flagged before Save, which stays
        // disabled until the change is taken back.
        press(app.buttons["block.edit.Focus"])
        let banner = app.staticTexts["editor.locked"]
        XCTAssertTrue(banner.waitForExistence(timeout: 5))
        for id in ["sites.remove.video.example", "sites.remove.social.example", "apps.remove.Calculator.app (com.apple.calculator)",
                   "exceptions.add", "segment.0.remove", "editor.delete"] {
            assertDisabled(app.buttons[id])
        }
        assertDisabled(element("editor.enabled"))
        // Moving the segment to another day isn't offered: the day menu holds only its own day.
        let day = app.popUpButtons["segment.0.day"]
        press(day)
        let today = day.value as? String ?? ""
        XCTAssertTrue(day.menuItems[today].waitForExistence(timeout: 5))
        for other in ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"] where other != today {
            XCTAssertFalse(day.menuItems[other].exists, other)
        }
        app.typeKey(.escape, modifierFlags: [])
        reveal(app.staticTexts["exceptions.locked"])
        reveal(app.buttons["exceptions.remove.social.example/help"])
        XCTAssertTrue(app.buttons["exceptions.remove.social.example/help"].isEnabled)
        let save = app.buttons["editor.save"]
        replace(app.textFields["segment.0.to"], with: "23:00")
        let loosens = app.staticTexts["schedule.loosens"]
        XCTAssertTrue(loosens.waitForExistence(timeout: 5))
        XCTAssertEqual(loosens.value as? String, "This loosens a locked block")
        XCTAssertTrue(app.buttons["schedule.unlock"].exists)
        XCTAssertFalse(save.isEnabled)
        // The flagged section offers no further loosening: the segment still can't be removed.
        assertDisabled(app.buttons["segment.0.remove"])
        shot("editor-locked", of: app.sheets.firstMatch)
        // An empty end time breaks the draft but unlocks nothing elsewhere.
        replace(app.textFields["segment.0.to"], with: "")
        app.textFields["segment.0.to"].typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(wait { !save.isEnabled })
        assertDisabled(app.buttons["sites.remove.video.example"])
        assertDisabled(element("editor.enabled"))
        // Weaker lock kinds are greyed out, not only refused (a delay lock takes neither None nor Random text).
        for kind in ["None", "Random text"] { assertDisabled(app.buttons["lock.kind.\(kind)"]) }
        XCTAssertTrue(app.buttons["lock.kind.Delay"].isEnabled)
        XCTAssertTrue(app.buttons["schedule.mode.Always"].isEnabled, "always on is stricter")
        replace(app.textFields["segment.0.to"], with: "24:00")
        XCTAssertTrue(wait { !loosens.exists })
        XCTAssertTrue(save.isEnabled)

        // Adding a site saves without an unlock.
        type("news.example", into: app.textViews["sites.input"])
        press(app.buttons["sites.add"])
        press(save)
        XCTAssertTrue(wait { !save.exists }, app.staticTexts["editor.error"].value as? String ?? "editor still open")
        XCTAssertTrue(wait { self.cornctl().contains("news.example") }, cornctl())

        // The banner offers a delay unlock: once the countdown ends, the same editor offers full editing
        // and the site can be removed.
        press(app.buttons["block.edit.Focus"])
        XCTAssertTrue(banner.waitForExistence(timeout: 5))
        press(app.buttons["editor.locked.unlock"])
        let countdown = app.staticTexts["unlock.countdown"]
        XCTAssertTrue(countdown.waitForExistence(timeout: 5))
        assertCountdown(countdown)
        shot("unlock-delay", of: app.sheets.firstMatch)
        XCTAssertTrue(app.staticTexts["unlock.unlocked"].waitForExistence(timeout: 90))
        press(app.buttons["unlock.close"])
        XCTAssertTrue(wait { !banner.exists })
        for id in ["sites.remove.video.example", "apps.remove.Calculator.app (com.apple.calculator)", "segment.0.remove",
                   "editor.delete"] {
            reveal(app.buttons[id])
            XCTAssertTrue(app.buttons[id].isEnabled, id)
        }
        reveal(element("editor.enabled"))
        XCTAssertTrue(element("editor.enabled").isEnabled)
        XCTAssertFalse(app.staticTexts["exceptions.locked"].exists)
        type("social.example/about", into: app.textViews["exceptions.input"])
        XCTAssertTrue(app.buttons["exceptions.add"].isEnabled)
        press(app.buttons["sites.remove.video.example"])
        press(app.buttons["editor.save"])
        XCTAssertTrue(wait { !self.app.buttons["editor.save"].exists })
        XCTAssertTrue(wait {
            let out = self.cornctl()
            return out.contains("Focus: blocking") && out.contains("news.example") && !out.contains("video.example")
        }, cornctl())
        XCTAssertTrue(toggle.isEnabled)

        // Random-text lock: paste is refused, a wrong entry clears the field, the right text unlocks.
        press(app.buttons["list.new"])
        type("Typing", into: app.textFields["editor.name"])
        type("typing.example", into: app.textViews["sites.input"])
        press(app.buttons["sites.add"])
        press(app.buttons["lock.kind.Random text"])
        replace(app.textFields["lock.length"], with: "8")
        press(app.buttons["editor.save"])
        XCTAssertTrue(app.buttons["block.unlock.Typing"].waitForExistence(timeout: 5))
        XCTAssertTrue(wait { (self.app.staticTexts["block.activity.Typing"].value as? String) == "blocking (no end)" })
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
        XCTAssertTrue(wait { (answer.value as? String) == "Typing unlocked until you lock it again" }, "\(answer.value ?? "")")
        press(app.buttons["unlock.close"])
        XCTAssertTrue(wait { self.cornctl().contains("Typing: blocking · unlocked · lock again any time") }, cornctl())

        shot("list", of: app.windows["corn-control"])

        // The menu bar item lists the active blocks.
        let item = app.statusItems.firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()
        let focusItem = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Focus: blocking until 00:00 · ")).firstMatch
        XCTAssertTrue(focusItem.waitForExistence(timeout: 5))
        XCTAssertTrue(app.menuItems["Typing: blocking (no end)"].exists)
        XCTAssertTrue(app.menuItems["Open corn-control"].exists)
        // Updates: offered in the menu bar item and the app menu; a dev build never reaches the feed, so disabled.
        let updatesItem = item.menuItems["Check for Updates…"]
        XCTAssertTrue(updatesItem.exists)
        XCTAssertFalse(updatesItem.isEnabled)
        shot("menu", of: nil)
        app.typeKey(.escape, modifierFlags: [])
        let appMenu = app.menuBars.menuBarItems["CornControl"]
        appMenu.click()
        XCTAssertTrue(appMenu.menuItems["Check for Updates…"].waitForExistence(timeout: 5))
        shot("app-menu", of: nil)
        app.typeKey(.escape, modifierFlags: [])
    }

    /// An unlock has no end (D181): the list and the editor show the block unlocked with `Lock again`,
    /// which locks it with its random-text lock as before.
    func testAnUnlockedBlockStaysUnlockedUntilLockedAgain() throws {
        press(app.buttons["list.new"])
        type("Again", into: app.textFields["editor.name"])
        type("again.example", into: app.textViews["sites.input"])
        press(app.buttons["sites.add"])
        press(app.buttons["lock.kind.Random text"])
        replace(app.textFields["lock.length"], with: "4")
        press(app.buttons["editor.save"])
        let unlock = app.buttons["block.unlock.Again"], lockAgain = app.buttons["block.lockAgain.Again"]
        let lock = element("block.lock.Again")
        XCTAssertTrue(unlock.waitForExistence(timeout: 5))
        XCTAssertTrue(wait { (lock.value as? String) == "locked" }, "\(lock.value ?? "")")
        XCTAssertFalse(lockAgain.exists)

        // Unlocked: no time left, `Lock again` in place of `Unlock…`.
        try unlockByTyping(unlock, answer: "Again unlocked until you lock it again")
        XCTAssertTrue(wait { (lock.value as? String) == "unlocked · lock again any time" }, "\(lock.value ?? "")")
        XCTAssertTrue(lockAgain.waitForExistence(timeout: 5))
        XCTAssertFalse(unlock.exists)
        XCTAssertTrue(wait { self.cornctl().contains("Again: blocking · unlocked · lock again any time") }, cornctl())
        shot("list-unlocked", of: app.windows["corn-control"])

        // The editor says so and locks again: it turns stricter-only at once.
        press(app.buttons["block.edit.Again"])
        XCTAssertTrue(app.staticTexts["editor.unlocked"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["editor.locked"].exists)
        shot("editor-unlocked", of: app.sheets.firstMatch)
        press(app.buttons["editor.lockAgain"])
        XCTAssertTrue(app.staticTexts["editor.locked"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["editor.unlocked"].exists)
        assertDisabled(app.buttons["editor.delete"])
        press(app.buttons["editor.cancel"])
        XCTAssertTrue(wait { (lock.value as? String) == "locked" }, "\(lock.value ?? "")")
        XCTAssertTrue(unlock.waitForExistence(timeout: 5))
        XCTAssertFalse(lockAgain.exists)
        XCTAssertTrue(wait { self.cornctl().contains("Again: blocking · locked") }, cornctl())

        // The same lock holds again (a new text); `Lock again` in the list locks it once more.
        try unlockByTyping(unlock, answer: "Again unlocked until you lock it again")
        XCTAssertTrue(lockAgain.waitForExistence(timeout: 5))
        press(lockAgain)
        XCTAssertTrue(wait { (self.element("list.message").value as? String) == "Again locked again" })
        XCTAssertTrue(wait { (lock.value as? String) == "locked" }, "\(lock.value ?? "")")
        XCTAssertTrue(unlock.waitForExistence(timeout: 5))
        XCTAssertTrue(wait { self.cornctl().contains("Again: blocking · locked") }, cornctl())
    }

    /// Opens the unlock sheet with `button`, types its random-text challenge and closes the sheet.
    func unlockByTyping(_ button: XCUIElement, answer expected: String) throws {
        press(button)
        let challenge = app.staticTexts["unlock.challenge"]
        XCTAssertTrue(challenge.waitForExistence(timeout: 5))
        let text = try XCTUnwrap(challenge.value as? String)
        let input = app.textFields["unlock.input"]
        input.click()
        input.typeText(text)
        press(app.buttons["unlock.submit"])
        let answer = app.staticTexts["unlock.answer"]
        XCTAssertTrue(wait { (answer.value as? String) == expected }, "\(answer.value ?? "")")
        press(app.buttons["unlock.close"])
    }

    /// A multi-day segment ending at midnight and a URL-wide rule survive an edit of a locked block; a
    /// 500-word hidden challenge scrolls inside the unlock sheet while its field and buttons stay usable.
    func testEditingKeepsWhatWasNotEditedAndLongChallengesFit() throws {
        press(app.buttons["list.new"])
        type("Weekend", into: app.textFields["editor.name"])
        type("*item=42*\nweekend.example", into: app.textViews["sites.input"])
        press(app.buttons["sites.add"])
        XCTAssertTrue(app.buttons["sites.remove.*item=42*"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["sites.problem"].exists)
        // Friday 18:00 to Monday 00:00.
        press(app.buttons["schedule.mode.On a schedule"])
        press(app.buttons["schedule.addSegment"])
        pick("Friday", in: app.popUpButtons["segment.0.day"])
        replace(app.textFields["segment.0.from"], with: "18:00")
        pick("Monday", in: app.popUpButtons["segment.0.endDay"])
        replace(app.textFields["segment.0.to"], with: "00:00")
        press(app.buttons["lock.kind.Random text"])
        replace(app.textFields["lock.length"], with: "500")
        pick("words", in: app.popUpButtons["lock.textKind"])
        press(app.descendants(matching: .any).matching(identifier: "lock.hidden").firstMatch)  // checkbox or switch
        press(app.buttons["editor.save"])
        XCTAssertTrue(wait { !self.app.buttons["editor.save"].exists })
        let segment = "Fri 18:00–+3d 00:00"
        for part in ["Weekend · locked", "sites (2): *item=42*, weekend.example", segment, "random text 500 words, hidden"] {
            XCTAssertTrue(wait { self.cornctl().contains(part) }, "\(part) missing in:\n\(cornctl())")
        }

        // Reopened, the row reads Friday 18:00 to Sunday 24:00; renaming the locked block and adding a
        // site leaves the segment and the URL-wide rule as they were.
        press(app.buttons["block.edit.Weekend"])
        XCTAssertEqual(app.popUpButtons["segment.0.endDay"].value as? String, "Sunday")
        XCTAssertEqual(app.textFields["segment.0.to"].value as? String, "24:00")
        replace(app.textFields["editor.name"], with: "Weekend off")
        type("later.example", into: app.textViews["sites.input"])
        press(app.buttons["sites.add"])
        press(app.buttons["editor.save"])
        XCTAssertTrue(wait { !self.app.buttons["editor.save"].exists },
                      app.staticTexts["editor.error"].value as? String ?? "editor still open")
        XCTAssertTrue(wait {
            let out = self.cornctl()
            return out.contains("Weekend off · locked") && out.contains("later.example") && out.contains(segment)
                && out.contains("*item=42*")
        }, cornctl())

        // The 500-word challenge: a bounded region scrolls; the field and buttons stay on screen.
        press(app.buttons["block.unlock.Weekend off"])
        let challenge = app.staticTexts["unlock.challenge"]
        XCTAssertTrue(challenge.waitForExistence(timeout: 5))
        let text = try XCTUnwrap(challenge.value as? String)
        XCTAssertEqual(text.split(separator: " ").count, 500)
        let sheet = app.sheets.firstMatch
        let region = app.scrollViews["unlock.challengeScroll"]
        let input = app.textFields["unlock.input"]
        let submit = app.buttons["unlock.submit"], close = app.buttons["unlock.close"]
        XCTAssertLessThanOrEqual(region.frame.height, 260)
        XCTAssertLessThanOrEqual(sheet.frame.height, 620, "the sheet must fit a normal-height window")
        XCTAssertGreaterThan(challenge.frame.height, region.frame.height, "the challenge should need scrolling")
        for element in [input, submit, close] {
            XCTAssertTrue(element.isHittable, "\(element) is not usable")
            XCTAssertTrue(sheet.frame.contains(element.frame), "\(element) is outside the sheet")
        }
        region.scroll(byDeltaX: 0, deltaY: -4000)
        XCTAssertTrue(input.isHittable)
        shot("unlock-long", of: sheet)

        // Hidden mode: typing is blind, the count shows progress, a wrong entry clears it.
        let count = app.staticTexts["unlock.typedCount"]
        XCTAssertTrue(count.exists)
        func typed(_ n: Int) -> String { "Hidden while you type: \(n.formatted()) of \(text.count.formatted()) characters" }
        XCTAssertEqual(count.value as? String, typed(0))
        input.click()
        input.typeText("abcde")
        XCTAssertTrue(wait { (count.value as? String) == typed(5) },
                      "\(count.value ?? "")")
        shot("unlock-hidden", of: sheet)
        press(submit)
        let answer = app.staticTexts["unlock.answer"]
        XCTAssertTrue(wait { (answer.value as? String) == "Refused: wrong text for Weekend off" }, "\(answer.value ?? "")")
        XCTAssertTrue(wait { (count.value as? String) == typed(0) })
        press(close)
    }

    // MARK: Helpers

    /// The element with `identifier`, whatever its type (a toggle shows as a checkbox or a switch).
    func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Scrolls `element` into view and checks it can't be used.
    func assertDisabled(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        reveal(element)
        XCTAssertFalse(element.isEnabled, "\(element) should be disabled", file: file, line: line)
    }

    /// A delay of 1 minute shows `1:00` in its first second, then `0:59` down to `0:00`.
    func assertCountdown(_ countdown: XCUIElement) {
        let value = countdown.value as? String ?? ""
        XCTAssertNotNil(value.range(of: #"^You can loosen Focus in (1:00|0:[0-5][0-9])$"#, options: .regularExpression), value)
    }

    func clipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Filters seeded by the script: Protection (always locked), "Ads & trackers" (off, no lock) and
    /// "Custom" (on, random-text lock), each with a list from the script's local fixture server. A filter
    /// without a lock goes on and off, gets an allowlist entry, and its list shows its entry count once
    /// fetched; the locked ones say why they can't be loosened.
    func testFiltersAreSwitchedAndAllowlistedThroughTheDaemon() throws {
        press(app.radioGroups["main.section"].radioButtons["Filters"])
        let ads = "Ads & trackers"
        XCTAssertTrue(app.checkBoxes["filter.toggle.\(ads)"].waitForExistence(timeout: 5))

        // Protection: always locked, says why, and switching it off is refused without an unlock offer.
        XCTAssertTrue(wait { (self.app.staticTexts["filter.lock.Protection"].value as? String) == "always locked" })
        XCTAssertTrue(app.staticTexts["filter.why.Protection"].exists)
        XCTAssertFalse(app.buttons["filter.unlock.Protection"].exists)
        press(app.checkBoxes["filter.toggle.Protection"])
        let message = app.staticTexts["filters.message"]
        XCTAssertTrue(wait { (message.value as? String) == "Refused: Protection stays locked; this change loosens it" },
                      "\(message.value ?? "")")
        XCTAssertFalse(app.buttons["filters.unlock"].exists)
        // Its editor says it is always locked and offers no Delete or Unlock.
        press(app.buttons["filter.edit.Protection"])
        reveal(app.staticTexts["editor.alwaysLocked"])
        XCTAssertFalse(app.buttons["editor.delete"].exists)
        XCTAssertFalse(app.buttons["lock.kind.None"].exists)
        press(app.buttons["editor.cancel"])
        XCTAssertTrue(wait { !self.app.buttons["editor.cancel"].exists })
        // Its list (on since the start) shows the fixture's entry count and when it was fetched.
        XCTAssertTrue(wait(timeout: 15) {
            (self.app.staticTexts["filter.list.Protection.0"].value as? String ?? "").contains("2 entries · refreshed")
        }, "\(app.staticTexts["filter.list.Protection.0"].value ?? "")")

        // Ads & trackers: off and never fetched; on fetches its list; off again is allowed (no lock).
        XCTAssertTrue((app.staticTexts["filter.list.\(ads).0"].value as? String ?? "").contains("not fetched yet"))
        press(app.checkBoxes["filter.toggle.\(ads)"])
        XCTAssertTrue(wait { self.cornctl().contains("\(ads): on") }, cornctl())
        XCTAssertTrue(wait(timeout: 15) {
            (self.app.staticTexts["filter.list.\(ads).0"].value as? String ?? "").contains("3 entries · refreshed")
        }, "\(app.staticTexts["filter.list.\(ads).0"].value ?? "")")
        XCTAssertTrue(wait { self.cornctl().contains("3 entries · refreshed") }, cornctl())
        press(app.buttons["filters.refresh"])
        XCTAssertTrue(wait { (message.value as? String ?? "").hasPrefix("refreshing the lists of 3 filters") },
                      "\(message.value ?? "")")
        press(app.checkBoxes["filter.toggle.\(ads)"])
        XCTAssertTrue(wait { self.cornctl().contains("\(ads): off") }, cornctl())
        XCTAssertEqual(app.staticTexts["filter.state.\(ads)"].value as? String, "off")

        // An allowlist entry: a bad line is refused in the editor, a good one is saved through the daemon.
        press(app.buttons["filter.edit.\(ads)"])
        type("not a domain", into: app.textViews["allowlist.input"])
        press(app.buttons["allowlist.add"])
        XCTAssertTrue(app.staticTexts["allowlist.problem"].waitForExistence(timeout: 5))
        replace(app.textViews["allowlist.input"], with: "Partner.Example")
        press(app.buttons["allowlist.add"])
        XCTAssertTrue(app.buttons["allowlist.remove.partner.example"].waitForExistence(timeout: 5))
        shot("filter-editor", of: app.sheets.firstMatch)
        press(app.buttons["editor.save"])
        XCTAssertTrue(wait { !self.app.buttons["editor.save"].exists })
        XCTAssertTrue(wait { self.cornctl().contains("allowlist: partner.example") }, cornctl())

        // Custom is locked: switching it off is refused in the daemon's words, with the same unlock prompt
        // as a block (a random-text challenge).
        press(app.checkBoxes["filter.toggle.Custom"])
        XCTAssertTrue(wait { (message.value as? String) == "Refused: Custom is locked and this change loosens it; unlock it first" },
                      "\(message.value ?? "")")
        XCTAssertTrue(wait { self.cornctl().contains("Custom: on") }, cornctl())
        shot("filters", of: app.windows["corn-control"])
        press(app.buttons["filters.unlock"])
        let challenge = app.staticTexts["unlock.challenge"]
        XCTAssertTrue(challenge.waitForExistence(timeout: 5))
        XCTAssertEqual((challenge.value as? String)?.count, 6)
        shot("filter-unlock", of: app.sheets.firstMatch)
        press(app.buttons["unlock.close"])
        XCTAssertTrue(wait { !challenge.exists })
    }

    /// The script made the daemon's backstop close Calculator once under the "Apps" block (since switched
    /// off). The Statistics view shows that stop for every period: the block's numbers, its top app, both
    /// charts, the stop's group in the one list of stops (which opens to the stop), and a bar's tooltip;
    /// blocks without stops say so.
    func testStatisticsShowTheStopTheDaemonCounted() throws {
        press(app.radioGroups["main.section"].radioButtons["Statistics"])
        let period = app.radioGroups["stats.period"]
        XCTAssertTrue(period.waitForExistence(timeout: 5))
        let apps = app.staticTexts["stats.block.Apps"]
        for name in ["7 days", "Today", "30 days"] {
            press(period.radioButtons[name])
            XCTAssertTrue(wait { (apps.value as? String) == "1 stop · 0 sites · 1 app" }, "\(name): \(apps.value ?? "")")
            XCTAssertEqual(app.staticTexts["stats.apps.Apps"].value as? String, "Top apps: Calculator 1")
            XCTAssertFalse(app.staticTexts["stats.sites.Apps"].exists)
            // One list of stops (Today runs of a block, else per day and block) holds the stop in one row of
            // its block. (A browser the daemon closed while the agent was silent can show as a group of its own.)
            XCTAssertTrue(appsRow("stats.stops.").waitForExistence(timeout: 5), name)
            XCTAssertEqual(appsRows("stats.").count, 1, name)
            XCTAssertEqual(app.descendants(matching: .any)["stats.day.0"].exists, name != "Today", name)
            XCTAssertTrue(app.descendants(matching: .any)["stats.dailyChart"].exists)
            // One legend entry per block with stops, by its own label.
            XCTAssertTrue(app.descendants(matching: .any)["stats.legend.Apps"].exists, name)
            XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'stats.legend.'")).count, 1, name)
            XCTAssertTrue(app.descendants(matching: .any)["stats.hourChart"].exists)
            XCTAssertFalse(app.staticTexts["stats.empty"].exists)
        }
        // Blocks made by the other tests have no stops.
        for block in app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'stats.block.'")).allElementsBoundByIndex
        where block.identifier != "stats.block.Apps" {
            XCTAssertEqual(block.value as? String, "0 stops · 0 sites · 0 apps", block.identifier)
        }
        press(period.radioButtons["7 days"])
        XCTAssertTrue(wait { (apps.value as? String) == "1 stop · 0 sites · 1 app" })
        shot("statistics", of: app.windows["corn-control"])

        // A group opens to its stops: the app and the time.
        let group = appsRow("stats.stops.")
        scrollStatistics(to: group)
        group.click()
        let stop = app.descendants(matching: .any)["\(group.identifier).stop.0"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertTrue(stop.label.hasSuffix("  Calculator"), stop.label)
        shot("statistics-expanded", of: app.windows["corn-control"])

        // Today's one bar fills the day chart: hovering it names the block, its stop and the app.
        press(period.radioButtons["Today"])
        XCTAssertTrue(wait { (apps.value as? String) == "1 stop · 0 sites · 1 app" })
        let chart = app.descendants(matching: .any)["stats.dailyChart"]
        let tooltip = app.descendants(matching: .any)["stats.tooltip"]
        scrollStatistics(to: chart)
        chart.hover()
        XCTAssertTrue(tooltip.waitForExistence(timeout: 5))
        XCTAssertTrue(tooltip.label.hasPrefix("Apps · 1 stop  "), tooltip.label)
        XCTAssertTrue(tooltip.label.hasSuffix("  Apps: Calculator 1"), tooltip.label)
        shot("statistics-tooltip", of: app.windows["corn-control"])
    }

    /// A synthetic report (`--stats-sample`: two blocks stopped in every hour of today, the recent stops
    /// keep only today's afternoon) in the narrowest window. Hovering each block of the day's two-block bar
    /// names the block drawn in that color under the pointer; the hour tooltips wrap their long site names,
    /// stay inside the chart and the window at either edge, and say when no sites are left for an hour.
    func testStatisticsTooltipsNameTheBlockUnderThePointerAndStayInside() throws {
        app.terminate()
        app.launchArguments += ["--stats-sample"]
        app.launch()
        let window = app.windows["corn-control"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        restoreWidth = window.frame.width
        Self.resize(window, by: 300 - window.frame.width)
        XCTAssertLessThanOrEqual(window.frame.width, 640, "the window should be at its narrowest")
        press(app.radioGroups["main.section"].radioButtons["Statistics"])
        press(app.radioGroups["stats.period"].radioButtons["Today"])
        XCTAssertTrue(wait { (self.app.staticTexts["stats.block.Sample apps"].value as? String) == "24 stops · 0 sites · 24 apps" })

        // The day chart's one bar holds both blocks: the color under the pointer is the block it names.
        let daily = app.descendants(matching: .any)["stats.dailyChart"]
        let tooltip = app.descendants(matching: .any)["stats.tooltip"]
        scrollStatistics(to: daily)
        app.radioGroups["stats.period"].hover()
        let colors = bar(in: daily, atX: 0.45)
        XCTAssertNotNil(colors.blue, "no blue (first block) segment in the bar")
        XCTAssertNotNil(colors.orange, "no orange (second block) segment in the bar")
        for (y, prefix) in [(colors.blue, "Sample sites · 48 stops  "), (colors.orange, "Sample apps · 24 stops  ")] {
            guard let y else { continue }
            daily.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0)).withOffset(CGVector(dx: 0, dy: y)).hover()
            XCTAssertTrue(wait { tooltip.exists && tooltip.label.hasPrefix(prefix) }, "\(prefix): \(tooltip.exists ? tooltip.label : "none")")
            if prefix.hasPrefix("Sample apps") { shot("statistics-tooltip-top", of: window) }
        }

        // Hour tooltips at both edges of the hour chart, in a 620 pt window.
        let hourly = app.descendants(matching: .any)["stats.hourChart"]
        scrollStatistics(to: hourly)
        for (x, kept) in [(0.04, false), (0.88, true)] {
            hourly.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).hover()
            XCTAssertTrue(wait { tooltip.exists && tooltip.label.contains(" stop") }, "hour at \(x)")
            let label = tooltip.label
            XCTAssertEqual(label.contains("No sites or apps: these stops are older than the recent stops kept"), !kept, label)
            if kept && label.hasPrefix("Sample sites") {
                XCTAssertTrue(label.contains("Sites: a-rather-long-synthetic-site-name.example 1"), label)
            }
            let f = tooltip.frame, chart = hourly.frame, w = window.frame
            XCTAssertTrue(f.minX >= chart.minX && f.maxX <= chart.maxX, "tooltip \(f) outside the chart \(chart)")
            XCTAssertTrue(f.minX >= w.minX && f.maxX <= w.maxX, "tooltip \(f) outside the window \(w)")
            XCTAssertLessThanOrEqual(f.width, 282, "tooltip \(f) wider than its limit")
            shot(kept ? "statistics-tooltip-right" : "statistics-tooltip-left", of: window)
        }
    }

    /// Drags the window's bottom right corner `dx` points across (its minimum width stops it).
    static func resize(_ window: XCUIElement, by dx: CGFloat) {
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -2, dy: -2))
        corner.press(forDuration: 0.3, thenDragTo: corner.withOffset(CGVector(dx: dx, dy: 0)))
    }

    /// Where along a vertical line at `x` (0...1 across `element`) a blue and an orange segment are drawn:
    /// the middle of each, in points from the element's top; `nil` when there is none.
    func bar(in element: XCUIElement, atX x: CGFloat) -> (blue: CGFloat?, orange: CGFloat?) {
        let image = element.screenshot().image
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return (nil, nil) }
        let bitmap = NSBitmapImageRep(cgImage: cg)
        let scale = CGFloat(cg.height) / element.frame.height
        let column = Int(x * CGFloat(cg.width))
        var blue: [Int] = [], orange: [Int] = []
        for row in 0..<cg.height {
            guard let c = bitmap.colorAt(x: column, y: row)?.usingColorSpace(.sRGB) else { continue }
            if c.blueComponent - c.redComponent > 0.4 { blue.append(row) }
            if c.redComponent - c.blueComponent > 0.4 { orange.append(row) }
        }
        func middle(_ rows: [Int]) -> CGFloat? { rows.count < 4 ? nil : CGFloat(rows[rows.count / 2]) / scale }
        return (middle(blue), middle(orange))
    }

    /// The statistics' group rows of the "Apps" block whose identifiers start with `prefix`.
    func appsRows(_ prefix: String) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND NOT identifier CONTAINS '.stop.' AND label BEGINSWITH 'Apps · 1 · '", prefix))
    }

    func appsRow(_ prefix: String) -> XCUIElement { appsRows(prefix).firstMatch }

    /// Scrolls the statistics until `element` is inside the window's view of them.
    func scrollStatistics(to element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), "\(element) missing")
        let scroll = app.scrollViews.containing(.any, identifier: "stats.hourChart").firstMatch
        for _ in 0..<60 {
            let f = element.frame, v = scroll.frame
            if f.minY >= v.minY && f.maxY <= v.maxY { break }
            scroll.scroll(byDeltaX: 0, deltaY: f.minY < v.minY ? 40 : -40)
        }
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
            // Outside the form (a banner or the footer): nothing to scroll.
            let id = element.identifier
            if !id.isEmpty, !scroll.descendants(matching: element.elementType).matching(identifier: id).firstMatch.exists { return }
            for _ in 0..<40 {
                let f = element.frame, v = scroll.frame
                if f.minY >= v.minY && f.maxY <= v.maxY { break }
                scroll.scroll(byDeltaX: 0, deltaY: f.minY < v.minY ? 40 : -40)
            }
        }
    }

    /// Chooses `item` in a pop-up button.
    func pick(_ item: String, in popUp: XCUIElement) {
        press(popUp)
        let entry = popUp.menuItems[item]
        XCTAssertTrue(entry.waitForExistence(timeout: 5), "\(item) missing in \(popUp)")
        entry.click()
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

    /// The latest `cornctl status`, `list` and `filters` output from the script's feed.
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
