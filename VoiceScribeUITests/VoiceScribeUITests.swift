import XCTest

/// Drives the real app through the accessibility layer. These stay away from anything that
/// records audio (microphone permission) or calls a provider API (uses the user's keys).
final class VoiceScribeUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["Press Record or double-click to type"].waitForExistence(timeout: 10))
    }

    override func tearDownWithError() throws {
        app.terminate()
    }

    private var editor: XCUIElement { app.textViews.firstMatch }

    /// The editor is read-only until it is double-clicked.
    private func startEditing() {
        editor.doubleClick()
        XCTAssertTrue(app.staticTexts["Editing · Esc to finish"].waitForExistence(timeout: 3))
    }

    /// Clicking the status text lands outside the editor. The mouse monitor turns that into
    /// resigning first responder, which ends edit mode so bare keys and menu shortcuts work again.
    private func clickOutsideEditor() {
        let editing = app.staticTexts["Editing · Esc to finish"]
        (editing.exists ? editing : app.staticTexts["Ready"]).click()
    }

    @MainActor
    func testLaunchShowsIdleState() throws {
        XCTAssertTrue(app.buttons["Record"].exists)
        XCTAssertFalse(app.buttons["Stop"].exists)
        XCTAssertTrue(app.staticTexts["0 words · 0 chars"].exists)
    }

    @MainActor
    func testSingleClickKeepsEditorReadOnly() throws {
        editor.click()
        // None of these are shortcuts, so with a writable editor they would be typed.
        app.typeText("xyz")
        XCTAssertEqual(editor.value as? String, "")
        XCTAssertTrue(app.staticTexts["Press Record or double-click to type"].exists)
        XCTAssertTrue(app.staticTexts["Ready"].exists, "a single click must not enter edit mode")
    }

    @MainActor
    func testDoubleClickEnablesTypingWithoutTriggeringBareKeys() throws {
        startEditing()
        // "a", "r" and Space are bare-key shortcuts; in edit mode they must type normally.
        editor.typeText("a r test")
        XCTAssertEqual(editor.value as? String, "a r test")
        XCTAssertTrue(app.staticTexts["3 words · 8 chars"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Stop"].exists, "typing must not start a recording")
        XCTAssertTrue(app.buttons["Refine"].exists, "content phase shows the Refine button")
    }

    @MainActor
    func testEscapeLeavesEditModeAndRestoresShortcuts() throws {
        startEditing()
        editor.typeText("hello")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Ready"].waitForExistence(timeout: 3), "Escape ends edit mode")

        app.typeText("xyz")
        XCTAssertEqual(editor.value as? String, "hello", "the editor is read-only again")

        app.typeKey("c", modifierFlags: .option)
        XCTAssertTrue(app.staticTexts["Copied to clipboard ✓"].waitForExistence(timeout: 3))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "hello")
    }

    @MainActor
    func testOptionCCopiesEditorText() throws {
        startEditing()
        editor.typeText("copy me")
        clickOutsideEditor()
        app.typeKey("c", modifierFlags: .option)
        XCTAssertTrue(app.staticTexts["Copied to clipboard ✓"].waitForExistence(timeout: 3))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "copy me")
    }

    @MainActor
    func testCommandDeleteClearsEditor() throws {
        startEditing()
        editor.typeText("to be cleared")
        clickOutsideEditor()
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Press Record or double-click to type"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["0 words · 0 chars"].exists)
    }

    @MainActor
    func testCommandDeleteWhileEditingClearsAndLeavesEditMode() throws {
        startEditing()
        editor.typeText("to be cleared")
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Press Record or double-click to type"].waitForExistence(timeout: 3))
        XCTAssertEqual(editor.value as? String, "")
        XCTAssertTrue(app.staticTexts["Ready"].exists, "Clear leaves edit mode so Space records right away")
    }

    @MainActor
    func testUndoWorksWhileEditing() throws {
        startEditing()
        editor.typeText("undo me")
        XCTAssertEqual(editor.value as? String, "undo me")
        app.typeKey("z", modifierFlags: .command)
        // Typing may be coalesced into one or several undo groups; either way the text shrinks.
        let afterUndo = editor.value as? String ?? "undo me"
        XCTAssertNotEqual(afterUndo, "undo me", "⌘Z must reach the editor's own undo manager")
        XCTAssertTrue("undo me".hasPrefix(afterUndo))
    }

    /// Selects Deepgram with a launch argument: argument-domain defaults are never written back,
    /// so the user's own provider stays selected. Test Connection is not pressed (it would use the key).
    @MainActor
    func testDeepgramShowsItsBadgeAndOwnSettings() throws {
        app.terminate()
        app.launchArguments = ["-sttProvider", "deepgram"]
        app.launch()
        // The badge is a button (a click tests the connection), but this test never clicks it: that would use the key.
        XCTAssertTrue(app.buttons["Deepgram Nova-3"].waitForExistence(timeout: 10), "status bar badge")

        app.typeKey(",", modifierFlags: .command)
        let transcriptionTab = app.toolbars.buttons["Transcription"]
        XCTAssertTrue(transcriptionTab.waitForExistence(timeout: 5))
        transcriptionTab.click()

        // A grouped Form draws the toggle as a switch with its label as separate text.
        XCTAssertTrue(app.staticTexts["Show live transcript while recording"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.switches.firstMatch.exists)
        XCTAssertTrue(app.textFields["Keyterms"].exists || app.staticTexts["Keyterms"].exists)
        XCTAssertTrue(app.buttons["Test Connection"].exists)
        XCTAssertTrue(app.staticTexts["Deepgram streaming — the text is ready the moment you stop"].exists)
        XCTAssertFalse(app.textFields["Port"].exists || app.staticTexts["Ekko Server"].exists,
                       "Deepgram's settings replace Ekko's server section")
        app.typeKey("w", modifierFlags: .command)
    }

    /// Ekko's live mode shows its two toggles; upload mode hides them. The mode is chosen with a launch
    /// argument (argument-domain defaults are never written back). Test Connection is not pressed: in
    /// live mode it would take one of Ekko's 4 stream slots.
    @MainActor
    func testEkkoLiveModeShowsItsOwnSettings() throws {
        let liveToggle = "Show live transcript while recording"
        let fillerToggle = "Remove filler words and stutters"
        for (mode, showsToggles) in [("stream", true), ("upload", false)] {
            app.terminate()
            app.launchArguments = ["-sttProvider", "ekko", "-ekkoMode", mode]
            app.launch()
            XCTAssertTrue(app.buttons["Ekko"].waitForExistence(timeout: 10), "status bar badge")

            app.typeKey(",", modifierFlags: .command)
            let transcriptionTab = app.toolbars.buttons["Transcription"]
            XCTAssertTrue(transcriptionTab.waitForExistence(timeout: 5))
            transcriptionTab.click()

            XCTAssertTrue(app.staticTexts["Ekko Server"].waitForExistence(timeout: 3), mode)
            XCTAssertTrue(app.buttons["Test Connection"].exists, mode)
            XCTAssertEqual(app.staticTexts[liveToggle].exists, showsToggles, mode)
            XCTAssertEqual(app.staticTexts[fillerToggle].exists, showsToggles, mode)
            app.typeKey("w", modifierFlags: .command)
        }
    }

    /// Clicking the Ekko badge re-runs the /healthz GET the app already sends at launch (no key, no
    /// audio). The server may be up or down, so either outcome passes; the status text must report one.
    @MainActor
    func testClickingTheEkkoBadgeChecksTheServer() throws {
        app.terminate()
        app.launchArguments = ["-sttProvider", "ekko"]
        app.launch()
        let badge = app.buttons["Ekko"]
        XCTAssertTrue(badge.waitForExistence(timeout: 10))

        badge.click()
        let passed = app.staticTexts["Ekko connected ✓"]
        let failed = app.staticTexts["Ekko check failed"]
        let reported = NSPredicate { _, _ in passed.exists || failed.exists }
        wait(for: [XCTNSPredicateExpectation(predicate: reported, object: nil)], timeout: 10)
    }

    @MainActor
    func testBareKeysWithEmptyEditorDoNothingHarmful() throws {
        // With no content, A and R are no-ops (Space would record, so it is not pressed here).
        clickOutsideEditor()
        app.typeKey("a", modifierFlags: [])
        app.typeKey("r", modifierFlags: [])
        XCTAssertFalse(app.buttons["Stop"].exists)
        XCTAssertTrue(app.staticTexts["Ready"].exists)
    }
}
