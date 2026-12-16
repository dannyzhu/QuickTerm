import AppKit
import XCTest
@testable import QuickTerm

/// `RestoreExporter`: which panes get a file at quit, how big it may be, and what is cleaned up.
/// Panes are real surfaces (never in a window); the engine read is replaced by a closure.
@MainActor
final class RestoreExporterTests: XCTestCase {
    private var dir: URL!
    private var store: RestoreStore!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-export-\(UUID().uuidString)")
        store = RestoreStore(directory: dir, keyStore: MemoryRestoreKeyStore())
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func pane() throws -> Ghostty.SurfaceView {
        let appDelegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        return Ghostty.SurfaceView(try XCTUnwrap(appDelegate.ghostty.app), baseConfig: nil)
    }

    private func content(_ pane: Ghostty.SurfaceView) -> Data {
        Data("screen of \(pane.id.uuidString)\r\n".utf8)
    }

    func testExportWritesOneFilePerPane() throws {
        let panes = [try pane(), try pane()]
        var asked: [Int] = []
        RestoreExporter.export(panes: panes, settings: ConfigStore.Settings(), store: store) { pane, lines in
            asked.append(lines)
            return self.content(pane)
        }
        XCTAssertEqual(asked, [5000, 5000], "the read asks for `[restore] lines` rows")
        XCTAssertEqual(store.files().count, 2)
        XCTAssertEqual(Set(store.files().map(\.pathExtension)), ["qtr"], "encrypted by default")
        for pane in panes {
            XCTAssertEqual(store.take(pane: pane.id), content(pane))
        }
    }

    func testPlainWhenEncryptionIsOff() throws {
        let only = try pane()
        var settings = ConfigStore.Settings()
        settings.restoreEncrypt = false
        settings.restoreLines = 123
        var asked = 0
        RestoreExporter.export(panes: [only], settings: settings, store: store) { pane, lines in
            asked = lines
            return self.content(pane)
        }
        XCTAssertEqual(asked, 123)
        XCTAssertEqual(store.files().map(\.pathExtension), ["vt"])
    }

    func testAlternateScreenPaneGetsNoFile() throws {
        let normal = try pane(), fullScreen = try pane()
        RestoreExporter.export(panes: [normal, fullScreen], settings: ConfigStore.Settings(),
                               store: store) { pane, _ in
            pane === fullScreen ? nil : self.content(pane)
        }
        XCTAssertEqual(store.files().count, 1)
        XCTAssertNil(store.take(pane: fullScreen.id))
        XCTAssertNotNil(store.take(pane: normal.id))
    }

    func testAlternateScreenDropsAnOlderFileForThatPane() throws {
        let fullScreen = try pane()
        try store.write(Data("old".utf8), pane: fullScreen.id, encrypt: true)
        RestoreExporter.export(panes: [fullScreen], settings: ConfigStore.Settings(), store: store) { _, _ in nil }
        XCTAssertTrue(store.files().isEmpty, "a pane that exported nothing keeps no stale content")
    }

    func testExportIsCappedAtTheByteLimit() throws {
        let only = try pane()
        // About 5 MiB of numbered lines; the last one is unique.
        var text = ""
        var i = 0
        while text.utf8.count < 5 * 1024 * 1024 {
            text += "line \(i) \(String(repeating: "x", count: 80))\r\n"
            i += 1
        }
        let lastLine = "the very last line \(i)\r\n"
        text += lastLine
        let input = Data(text.utf8)
        RestoreExporter.export(panes: [only], settings: ConfigStore.Settings(), store: store) { _, _ in input }
        let stored = try XCTUnwrap(store.take(pane: only.id), "a capped export must still be readable")
        XCTAssertLessThanOrEqual(stored.count, RestoreExporter.maxBytes)
        XCTAssertTrue(stored.count > RestoreExporter.maxBytes - 200, "only the head is dropped, not more")
        XCTAssertTrue(stored.suffix(lastLine.utf8.count).elementsEqual(Data(lastLine.utf8)),
                      "the tail is kept: the export ends with the input's last line")
        XCTAssertTrue(stored.starts(with: Data("line ".utf8)), "the cut lands on a line start")
    }

    func testExactlyMaxBytesIsReadable() throws {
        let only = try pane()
        let input = Data(repeating: UInt8(ascii: "a"), count: RestoreExporter.maxBytes)
        RestoreExporter.export(panes: [only], settings: ConfigStore.Settings(), store: store) { _, _ in input }
        XCTAssertEqual(store.take(pane: only.id), input)
    }

    func testExportPrunesClosedPanes() throws {
        let open = try pane()
        let closed = UUID()
        try store.write(Data("closed".utf8), pane: closed, encrypt: true)
        RestoreExporter.export(panes: [open], settings: ConfigStore.Settings(), store: store) { pane, _ in
            self.content(pane)
        }
        XCTAssertEqual(store.files().count, 1)
        XCTAssertNil(store.take(pane: closed))
        XCTAssertNotNil(store.take(pane: open.id))
    }

    func testContentOffRemovesEverything() throws {
        let only = try pane()
        try store.write(Data("old".utf8), pane: UUID(), encrypt: false)
        try store.write(Data("old".utf8), pane: only.id, encrypt: true)
        var settings = ConfigStore.Settings()
        settings.restoreContent = false
        var reads = 0
        RestoreExporter.export(panes: [only], settings: settings, store: store) { _, _ in
            reads += 1
            return Data("new".utf8)
        }
        XCTAssertEqual(reads, 0, "with content off nothing is read from the engine")
        XCTAssertTrue(store.files().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "the whole directory is gone")
    }

    /// Spec decision 11: the config apply path deletes at once when content is off, and leaves
    /// the store alone otherwise.
    func testApplyingContentOffDeletesImmediately() throws {
        try store.write(Data("old".utf8), pane: UUID(), encrypt: true)
        RestoreExporter.applyContentSetting(ConfigStore.Settings(), store: store)
        XCTAssertEqual(store.files().count, 1, "content on: nothing is touched")
        var off = ConfigStore.Settings()
        off.restoreContent = false
        RestoreExporter.applyContentSetting(off, store: store)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    /// Quitting by closing the last screen exports, then `applicationWillTerminate` runs with an
    /// empty model; the second call must not prune what the first one wrote.
    func testTheSessionExportsOncePerProcess() throws {
        let registry = ScreenRegistry()
        let session = AppSession(screens: registry, themeManager: ThemeManager(),
                                 stateURL: dir.appendingPathComponent("state.json"),
                                 restoreDirectory: dir, restoreKeyStore: MemoryRestoreKeyStore())
        defer {
            session.controlServer.stop()
            // The export arms the quit-time save for the whole process; a test host must disarm it.
            AgentResume.quitSaveStarted = false
            // The session pointed the process-wide event bus at its own registry; hand it back.
            if let app = NSApp.delegate as? AppDelegate { ControlEventBus.shared.attach(screens: app.screens) }
        }
        let restoreStore = try XCTUnwrap(session.restoreStore, "an injected directory enables the store on a test host")
        try restoreStore.write(Data("stale".utf8), pane: UUID(), encrypt: false)
        session.exportRestoreContentOnce()
        XCTAssertTrue(session.restoreExported)
        XCTAssertTrue(restoreStore.files().isEmpty, "no panes open: the first export prunes the stale file")
        let kept = UUID()
        try restoreStore.write(Data("first export".utf8), pane: kept, encrypt: false)
        session.exportRestoreContentOnce()
        XCTAssertEqual(restoreStore.files().count, 1, "the second call is a no-op")
    }

    /// Closing the last screen exports, but the app can keep running (an About panel or a Web
    /// Inspector is still open). A screen opened then clears both flags: the real quit exports
    /// again, and saves made in between write no agent records.
    func testANewScreenCancelsTheQuitExport() throws {
        let registry = ScreenRegistry()
        let session = AppSession(screens: registry, themeManager: ThemeManager(),
                                 stateURL: dir.appendingPathComponent("state.json"),
                                 restoreDirectory: dir, restoreKeyStore: MemoryRestoreKeyStore())
        defer {
            session.controlServer.stop()
            AgentResume.quitSaveStarted = false
            if let app = NSApp.delegate as? AppDelegate { ControlEventBus.shared.attach(screens: app.screens) }
        }
        let restoreStore = try XCTUnwrap(session.restoreStore)
        session.exportRestoreContentOnce()
        XCTAssertTrue(session.restoreExported)
        XCTAssertTrue(AgentResume.quitSaveStarted)

        session.cancelQuitExport()
        XCTAssertFalse(session.restoreExported)
        XCTAssertFalse(AgentResume.quitSaveStarted, "a mid-run save writes no agentResume key again")

        try restoreStore.write(Data("stale".utf8), pane: UUID(), encrypt: false)
        session.exportRestoreContentOnce()
        XCTAssertTrue(restoreStore.files().isEmpty, "the next quit exports (here: prunes) again")
    }

    /// The new-screen path is where the cancel happens.
    func testNewScreenCallsTheCancel() throws {
        let app = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let previous = AgentResume.quitSaveStarted
        defer { AgentResume.quitSaveStarted = previous }
        AgentResume.quitSaveStarted = true
        let screen = app.newScreen(on: NSScreen.main)
        defer { app.closeScreen(screen, confirmed: true) }
        XCTAssertFalse(AgentResume.quitSaveStarted)
    }

    /// Final review I2: the restore directory follows the session archive, so a second instance
    /// started with `--state-file` never prunes or deletes the user's real `restore/` directory.
    func testRestoreDirectoryFollowsTheStateFile() throws {
        let registry = ScreenRegistry()
        let session = AppSession(screens: registry, themeManager: ThemeManager(),
                                 stateURL: dir.appendingPathComponent("state.json"))
        defer {
            session.controlServer.stop()
            if let app = NSApp.delegate as? AppDelegate { ControlEventBus.shared.attach(screens: app.screens) }
        }
        let restoreStore = try XCTUnwrap(session.restoreStore, "an overridden state file enables the store")
        XCTAssertEqual(restoreStore.directory.standardizedFileURL,
                       dir.appendingPathComponent("restore", isDirectory: true).standardizedFileURL)
        try restoreStore.write(Data("plain".utf8), pane: UUID(), encrypt: false)
        XCTAssertEqual(restoreStore.files().map { $0.deletingLastPathComponent().standardizedFileURL },
                       [dir.appendingPathComponent("restore", isDirectory: true).standardizedFileURL])
        // No key store was injected: on a test host that is a store with no key, never the keychain.
        XCTAssertThrowsError(try restoreStore.write(Data("secret".utf8), pane: UUID(), encrypt: true))

        // `content = false` acts on this same store, so it deletes the overridden directory only.
        var off = ConfigStore.Settings()
        off.restoreContent = false
        RestoreExporter.applyContentSetting(off, store: restoreStore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: restoreStore.directory.path))
    }

    /// The default archive still maps to the directory every earlier build used.
    func testDefaultStateFileMapsToTheDefaultRestoreDirectory() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        XCTAssertEqual(RestoreStore.directory(forState: SessionStore.defaultURL).standardizedFileURL.path,
                       support.appendingPathComponent("QuickTerm/restore", isDirectory: true)
                           .standardizedFileURL.path)
    }

    func testTheTestHostSessionHasNoStore() throws {
        let session = try XCTUnwrap((NSApp.delegate as? AppDelegate)?.session)
        XCTAssertNil(session.restoreStore, "the test host never touches the user's restore directory")
    }

    func testTrimmedTailHelper() {
        let data = Data("aaaa\nbbbb\ncccc\n".utf8)
        XCTAssertEqual(RestoreExporter.tail(data, maxBytes: 100), data, "under the cap: unchanged")
        XCTAssertEqual(RestoreExporter.tail(data, maxBytes: 7), Data("cccc\n".utf8), "cut after a newline")
        XCTAssertEqual(RestoreExporter.tail(Data("abcdefgh".utf8), maxBytes: 3), Data("fgh".utf8),
                       "no newline in the window: a plain byte cut")
    }

    // MARK: Pane close and screen close cleanup

    func testClosingPaneRemovesRestoreFileButMovingDoesNot() throws {
        let app = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let registry = ScreenRegistry()
        let session = AppSession(screens: registry, themeManager: ThemeManager(),
                                 stateURL: dir.appendingPathComponent("state.json"),
                                 restoreDirectory: dir, restoreKeyStore: MemoryRestoreKeyStore())
        let controller = MainWindowController(
            ghostty: app.ghostty, session: session, screen: NSScreen.main, index: 1,
            restoring: false, id: UUID(), restoredFrame: nil, restoredDisplayFrame: nil,
            inheritedDirectory: nil)
        registry.add(controller)
        defer {
            controller.window?.close()
            registry.remove(controller)
            session.controlServer.stop()
            AgentResume.quitSaveStarted = false
            ControlEventBus.shared.attach(screens: app.screens)
        }
        let restoreStore = try XCTUnwrap(session.restoreStore)
        let first = try XCTUnwrap(controller.model.allPanes.first as? Ghostty.SurfaceView)
        let second = controller.newSurface(workingDirectory: NSTemporaryDirectory())
        XCTAssertTrue(controller.insertNewPane(second))
        let third = controller.newSurface(workingDirectory: NSTemporaryDirectory())
        XCTAssertTrue(controller.insertNewPane(third))

        try restoreStore.write(content(first), pane: first.id, encrypt: true)
        try restoreStore.write(content(second), pane: second.id, encrypt: true)
        try restoreStore.write(content(third), pane: third.id, encrypt: true)

        // Moving a pane to another workspace or detaching it must NOT delete its restore file.
        controller.requestFocus(to: first)
        controller.moveFocusedPane(to: 1)
        XCTAssertEqual(restoreStore.take(pane: first.id), content(first),
                       "moving a pane across workspaces keeps its restore file")

        XCTAssertTrue(controller.controlDetach(first))
        XCTAssertEqual(restoreStore.take(pane: first.id), content(first),
                       "detaching a pane for a move keeps its restore file")

        // Closing a pane removes its restore file while leaving siblings intact.
        controller.switchWorkspace(0)
        controller.closePane(second, confirmIfNeeded: false, animated: false)
        controller.flushPendingCloses()
        XCTAssertNil(restoreStore.take(pane: second.id), "closing a pane deletes its restore file")
        XCTAssertEqual(restoreStore.take(pane: third.id), content(third), "sibling restore file stays")

        // Closing via removeFromAnyWorkspace also deletes the restore file.
        controller.removeFromAnyWorkspace(third)
        XCTAssertNil(restoreStore.take(pane: third.id))
        XCTAssertEqual(restoreStore.take(pane: first.id), content(first))
    }

    func testWindowCloseDeletesRestoreFilesUnlessQuitExportAlreadyRan() throws {
        let app = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let registry = ScreenRegistry()
        let session = AppSession(screens: registry, themeManager: ThemeManager(),
                                 stateURL: dir.appendingPathComponent("state.json"),
                                 restoreDirectory: dir, restoreKeyStore: MemoryRestoreKeyStore())
        let firstScreen = MainWindowController(
            ghostty: app.ghostty, session: session, screen: NSScreen.main, index: 1,
            restoring: false, id: UUID(), restoredFrame: nil, restoredDisplayFrame: nil,
            inheritedDirectory: nil)
        let secondScreen = MainWindowController(
            ghostty: app.ghostty, session: session, screen: NSScreen.main, index: 2,
            restoring: false, id: UUID(), restoredFrame: nil, restoredDisplayFrame: nil,
            inheritedDirectory: nil)
        registry.add(firstScreen)
        registry.add(secondScreen)
        defer {
            firstScreen.window?.close()
            secondScreen.window?.close()
            registry.remove(firstScreen)
            registry.remove(secondScreen)
            session.controlServer.stop()
            AgentResume.quitSaveStarted = false
            ControlEventBus.shared.attach(screens: app.screens)
        }
        let restoreStore = try XCTUnwrap(session.restoreStore)
        let paneA = try XCTUnwrap(firstScreen.model.allPanes.first as? Ghostty.SurfaceView)
        let paneB = try XCTUnwrap(secondScreen.model.allPanes.first as? Ghostty.SurfaceView)
        try restoreStore.write(content(paneA), pane: paneA.id, encrypt: false)
        try restoreStore.write(content(paneB), pane: paneB.id, encrypt: false)

        // Closing a non-last screen mid-run (`restoreExported == false`) deletes its panes' files.
        firstScreen.window?.close()
        registry.remove(firstScreen)
        XCTAssertNil(restoreStore.take(pane: paneA.id),
                     "closing a screen mid-run deletes its panes' restore files")
        XCTAssertEqual(restoreStore.take(pane: paneB.id), content(paneB))

        // After quit export (`restoreExported == true`), closing the last screen keeps exported files.
        session.exportRestoreContentOnce()
        try restoreStore.write(content(paneB), pane: paneB.id, encrypt: false)
        secondScreen.window?.close()
        registry.remove(secondScreen)
        XCTAssertEqual(restoreStore.take(pane: paneB.id), content(paneB),
                       "teardown after quit export must not delete freshly exported files")
    }

    /// Even with `[general] confirm-system-quit = true` (the default), checkpointing before
    /// `NSAlert.runModal()` ensures an unattended OS-upgrade `SIGKILL` during the modal dialog
    /// preserves both scrollback and running-agent resume records, while clicking Cancel rolls
    /// `state.json` back to clean mid-run state (keeping only unconsumed launch-time offers).
    func testPreConfirmationCheckpointSurvivesForceKillAndRollsBackOnCancel() throws {
        try XCTSkipIf(AgentRegistry.shared.rules["claude-code"] == nil
            || AgentRegistry.shared.rules["codex"] == nil, "bundled rules not loaded")
        let app = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let registry = ScreenRegistry()
        let stateURL = dir.appendingPathComponent("state.json")
        let session = AppSession(screens: registry, themeManager: ThemeManager(),
                                 stateURL: stateURL,
                                 restoreDirectory: dir.appendingPathComponent("restore", isDirectory: true),
                                 restoreKeyStore: MemoryRestoreKeyStore())
        let controller = MainWindowController(
            ghostty: app.ghostty, session: session, screen: NSScreen.main, index: 1,
            restoring: false, id: UUID(), restoredFrame: nil, restoredDisplayFrame: nil,
            inheritedDirectory: nil)
        registry.add(controller)
        defer {
            controller.window?.close()
            registry.remove(controller)
            session.controlServer.stop()
            AgentResume.quitSaveStarted = false
            ControlEventBus.shared.attach(screens: app.screens)
        }
        let restoreStore = try XCTUnwrap(session.restoreStore)
        let livePane = try XCTUnwrap(controller.model.allPanes.first as? Ghostty.SurfaceView)
        livePane.pwd = NSTemporaryDirectory()
        let pendingPane = controller.newSurface(workingDirectory: NSTemporaryDirectory())
        pendingPane.pwd = NSTemporaryDirectory()
        XCTAssertTrue(controller.insertNewPane(pendingPane))

        let codexRules = try XCTUnwrap(AgentRegistry.shared.rules["codex"])
        let pendingRecord = AgentResumeRecord(agent: "codex", session: "b2c3d4e5")
        pendingPane.restoredAgentResume = pendingRecord
        pendingPane.resumeOffer = try XCTUnwrap(ResumeOffer(
            record: pendingRecord, rules: codexRules, snapshot: { "" }, send: { _ in }))

        let liveRecord = AgentResumeRecord(agent: "claude-code", session: "a1b2c3d4")
        let liveStatus = AgentStatus(agent: "claude-code", name: "Claude Code", state: .idle,
                                     since: Date(timeIntervalSince1970: 1_000),
                                     evidence: .hook, sessionID: liveRecord.session)
        session.checkpointBeforeQuitConfirmation(
            statuses: [livePane.id: liveStatus],
            scan: { ProcessScan.Result(byPane: [livePane.id: AgentPresence(byRule: ["claude-code": [101]])]) },
            readVT: { pane, _ in self.content(pane) }
        )

        // Simulate SIGKILL while the quit confirmation alert is on screen: disk already has both
        // panes' scrollback and both agent resume records.
        XCTAssertEqual(restoreStore.take(pane: livePane.id), content(livePane))
        XCTAssertEqual(restoreStore.take(pane: pendingPane.id), content(pendingPane))
        let checkpointState = try XCTUnwrap(SessionStore.decode(try Data(contentsOf: stateURL)))
        let checkpointPanes = checkpointState.windows[0].layouts[0].paneList.compactMap { $0 as? Ghostty.SurfaceView }
        let checkpointByID = Dictionary(uniqueKeysWithValues: checkpointPanes.map { ($0.id, $0) })
        XCTAssertEqual(checkpointByID[livePane.id]?.restoredAgentResume, liveRecord,
                       "live running agent is checkpointed to disk before runModal()")
        XCTAssertEqual(checkpointByID[pendingPane.id]?.restoredAgentResume, pendingRecord,
                       "unconsumed ResumeOffer is also carried forward in the pre-alert checkpoint")

        // Simulate clicking Cancel: quit flags disarm, transient live capture is cleared, and
        // `state.json` is rewritten back to mid-run state (still preserving pendingPane's offer).
        session.rollbackCancelledQuitExport()
        XCTAssertFalse(session.restoreExported)
        XCTAssertFalse(AgentResume.quitSaveStarted)
        XCTAssertNil(livePane.agentResumeRecord)
        XCTAssertNil(pendingPane.agentResumeRecord)

        let rolledBackState = try XCTUnwrap(SessionStore.decode(try Data(contentsOf: stateURL)))
        let rolledBackPanes = rolledBackState.windows[0].layouts[0].paneList.compactMap { $0 as? Ghostty.SurfaceView }
        let rolledBackByID = Dictionary(uniqueKeysWithValues: rolledBackPanes.map { ($0.id, $0) })
        XCTAssertNil(rolledBackByID[livePane.id]?.restoredAgentResume,
                     "cancelled quit must not leave a transient live agent capture in state.json")
        XCTAssertEqual(rolledBackByID[pendingPane.id]?.restoredAgentResume, pendingRecord,
                       "cancelling quit preserves an unconsumed launch-time ResumeOffer in state.json")
    }
}
