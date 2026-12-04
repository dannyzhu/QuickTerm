import XCTest
import AppKit
@testable import QuickTerm

/// Process-level session (spec v9 §2): the global vs. per-window split of a config reload, the shared
/// keybinding map and system-stats service, the ref-counted presentationOptions behind non-native
/// fullscreen, and surface scaling under mixed DPI.
/// Every case in here has to close the screens it opened and hand key back to the first screen, or it
/// poisons the cases that run after it.
@MainActor
final class AppSessionTests: XCTestCase {
    private var app: AppDelegate {
        get throws { try XCTUnwrap(NSApp.delegate as? AppDelegate) }
    }

    private func spin(_ seconds: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func withSecondScreen(
        _ body: (AppDelegate, AppSession, MainWindowController, MainWindowController) throws -> Void
    ) throws {
        let app = try self.app
        let session = try XCTUnwrap(app.session)
        let primary = try XCTUnwrap(app.screens.primary)
        let second = app.newScreen(on: NSScreen.main)
        spin()
        defer {
            if app.controllers.contains(where: { $0 === second }) { app.closeScreen(second) }
            primary.window?.makeKeyAndOrderFront(nil)
            spin()
        }
        try body(app, session, primary, second)
    }

    // MARK: Config reload: the global half runs once, the window half once per screen

    func testGlobalConfigAppliesOncePerReloadWhileEveryScreenUpdates() throws {
        try withSecondScreen { app, session, primary, second in
            let real = ConfigStore.load()
            defer { app.applyConfigToAllScreens(real) }
            var bumped = real
            bumped.workspaces = 7
            let before = session.globalConfigApplyCount
            app.applyConfigToAllScreens(bumped)
            XCTAssertEqual(session.globalConfigApplyCount, before + 1,
                           "one reload runs the global half (keybinding map / engine overlay / global browser"
                           + " settings) exactly once, however many screens are open")
            XCTAssertEqual(primary.model.layouts.count, 7, "the window half has to land on the first screen")
            XCTAssertEqual(second.model.layouts.count, 7, "the window half has to land on the second screen too")
            XCTAssertEqual(session.settings.workspaces, 7, "the session remembers the config that was applied last")
        }
    }

    /// A freshly opened screen takes the config straight out of the session: no second read from disk, no
    /// keybinding map built on its own.
    func testNewScreenPicksUpSessionSettingsWithoutReloadingFromDisk() throws {
        let app = try self.app
        let session = try XCTUnwrap(app.session)
        let primary = try XCTUnwrap(app.screens.primary)
        let real = ConfigStore.load()
        var bumped = real
        bumped.workspaces = 8
        app.applyConfigToAllScreens(bumped)
        let afterApply = session.globalConfigApplyCount
        let second = app.newScreen(on: NSScreen.main)
        spin()
        defer {
            app.closeScreen(second)
            app.applyConfigToAllScreens(real)
            primary.window?.makeKeyAndOrderFront(nil)
            spin()
        }
        XCTAssertEqual(second.model.layouts.count, 8, "a new screen starts from the config held by the session")
        XCTAssertEqual(session.globalConfigApplyCount, afterApply,
                       "opening a screen must not run the global config again (otherwise every new window"
                       + " rewrites the engine overlay)")
    }

    // MARK: Launch overrides: arguments as well as variables

    /// **Why arguments exist at all.** A binary exec'd from a shell is not an app as far as
    /// `UNUserNotificationCenter` is concerned — no LaunchServices registration, so banners are
    /// refused — which made every notification smoke test measure the wrong thing. The launch that
    /// *is* a real one is `open -n -a QuickTerm.app --args …`, and `open` passes arguments but no
    /// environment. So each of the three variables gained a switch with the same meaning.
    func testLaunchOverridesReadArgumentsAndFallBackToTheEnvironment() {
        typealias Overrides = AppDelegate.LaunchOverrides

        // Arguments alone, in the form `open --args` produces: two argv entries per switch.
        let fromArguments = Overrides(
            arguments: ["QuickTerm", "--config-file", "/tmp/c.toml",
                        "--state-file", "/tmp/s.json", "--control-socket", "/tmp/q.sock",
                        "--log-file", "/tmp/d.log"],
            environment: [:])
        XCTAssertEqual(fromArguments.configFile, "/tmp/c.toml")
        XCTAssertEqual(fromArguments.stateFile, "/tmp/s.json")
        XCTAssertEqual(fromArguments.controlSocket, "/tmp/q.sock")
        XCTAssertEqual(fromArguments.logFile, "/tmp/d.log")

        // `--switch=value` is typed just as often, and means the same thing.
        XCTAssertEqual(Overrides(arguments: ["QuickTerm", "--config-file=/tmp/c.toml"],
                                 environment: [:]).configFile,
                       "/tmp/c.toml")
        XCTAssertEqual(Overrides(arguments: ["QuickTerm", "--log-file=/tmp/d.log"],
                                 environment: [:]).logFile,
                       "/tmp/d.log")

        // No arguments: the variables still work, exactly as they did before.
        let fromEnvironment = Overrides(
            arguments: ["QuickTerm"],
            environment: ["QUICKTERM_CONFIG_FILE": "/tmp/env.toml",
                          "QUICKTERM_STATE_FILE": "/tmp/env.json",
                          "QUICKTERM_CONTROL_SOCKET": "/tmp/env.sock",
                          "QUICKTERM_LOG_FILE": "/tmp/env.log"])
        XCTAssertEqual(fromEnvironment.configFile, "/tmp/env.toml")
        XCTAssertEqual(fromEnvironment.stateFile, "/tmp/env.json")
        XCTAssertEqual(fromEnvironment.controlSocket, "/tmp/env.sock")
        XCTAssertEqual(fromEnvironment.logFile, "/tmp/env.log")

        // Both: the argument wins. The variable is ambient — inherited from whatever shell or CI
        // job exported it — while the argument was typed for this launch.
        let both = Overrides(
            arguments: ["QuickTerm", "--state-file", "/tmp/arg.json", "--log-file", "/tmp/arg.log"],
            environment: ["QUICKTERM_STATE_FILE": "/tmp/env.json",
                          "QUICKTERM_CONFIG_FILE": "/tmp/env.toml",
                          "QUICKTERM_LOG_FILE": "/tmp/env.log"])
        XCTAssertEqual(both.stateFile, "/tmp/arg.json", "the argument was typed for this launch")
        XCTAssertEqual(both.logFile, "/tmp/arg.log")
        XCTAssertEqual(both.configFile, "/tmp/env.toml",
                       "and it overrides only the one it names")

        // Nothing anywhere = nothing: the single-instance behaviour the user's own app runs with.
        let none = Overrides(arguments: ["QuickTerm"], environment: [:])
        XCTAssertNil(none.configFile)
        XCTAssertNil(none.stateFile)
        XCTAssertNil(none.controlSocket)
        XCTAssertNil(none.logFile)
        XCTAssertNil(none.configURL)
        XCTAssertNil(none.stateURL)
        XCTAssertNil(none.controlSocketPath)
        XCTAssertNil(none.logURL)
    }

    /// The edges that would silently point a second instance at the user's real files: an empty
    /// value, and a switch with nothing behind it at all.
    /// The end-to-end build: Sparkle relaunches the app after an install with no arguments, so
    /// the overrides of the last launch that named any ride across the relaunch in the build's
    /// own defaults domain. A shipped build never calls this (UPDATE_E2E only).
    func testLaunchOverridesRideAcrossASparkleRelaunchInTheirOwnDefaultsDomain() throws {
        typealias Overrides = AppDelegate.LaunchOverrides
        let suite = "dev.danny.quickterm.tests.launch-overrides.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let bare = Overrides(arguments: ["QuickTerm"], environment: [:])
        XCTAssertTrue(bare.isEmpty)
        // Nothing stored yet: a bare launch stays bare.
        XCTAssertEqual(bare.reconciled(with: defaults), bare)

        // A launch that names overrides stores the whole set and keeps its own values, from
        // arguments and environment alike.
        let scratch = Overrides(
            arguments: ["QuickTerm", "--config-file", "/tmp/e2e/config.toml",
                        "--state-file", "/tmp/e2e/state.json",
                        "--update-feed-url", "https://example.invalid/e2e/appcast.xml"],
            environment: ["QUICKTERM_CONTROL_SOCKET": "/tmp/e2e/control.sock"])
        XCTAssertFalse(scratch.isEmpty)
        XCTAssertEqual(scratch.reconciled(with: defaults), scratch)

        // Sparkle's relaunch carries no arguments: the bare launch takes the stored set back.
        XCTAssertEqual(bare.reconciled(with: defaults), scratch)

        // A later launch that names a different set replaces the stored one, including the
        // switches it leaves out.
        let other = Overrides(arguments: ["QuickTerm", "--state-file", "/tmp/other/state.json"],
                              environment: [:])
        XCTAssertEqual(other.reconciled(with: defaults), other)
        XCTAssertEqual(bare.reconciled(with: defaults), other)
        XCTAssertNil(bare.reconciled(with: defaults).updateFeed)
    }

    func testAnEmptyLaunchOverrideIsNoOverride() {
        typealias Overrides = AppDelegate.LaunchOverrides

        // An empty variable has always meant "unset"; an empty argument has to mean the same, or
        // `--config-file ""` would point the config at the current directory.
        XCTAssertNil(Overrides(arguments: ["QuickTerm", "--config-file", ""],
                               environment: [:]).configFile)
        XCTAssertNil(Overrides(arguments: ["QuickTerm", "--config-file="],
                               environment: [:]).configFile)
        XCTAssertNil(Overrides(arguments: ["QuickTerm"],
                               environment: ["QUICKTERM_CONFIG_FILE": ""]).configFile)

        // A trailing switch with no value falls back to the variable rather than crashing on the
        // index after the end.
        XCTAssertEqual(Overrides(arguments: ["QuickTerm", "--state-file"],
                                 environment: ["QUICKTERM_STATE_FILE": "/tmp/env.json"]).stateFile,
                       "/tmp/env.json")

        // `~` is expanded on the argument road too — that is the road where no shell has done it.
        let home = Overrides(arguments: ["QuickTerm", "--control-socket", "~/q.sock"],
                             environment: [:])
        XCTAssertEqual(home.controlSocketPath, NSHomeDirectory() + "/q.sock")
        XCTAssertEqual(Overrides(arguments: ["QuickTerm", "--state-file", "~/s.json"],
                                 environment: [:]).stateURL,
                       URL(fileURLWithPath: NSHomeDirectory() + "/s.json"))
        XCTAssertEqual(Overrides(arguments: ["QuickTerm", "--log-file", "~/d.log"],
                                 environment: [:]).logURL,
                       URL(fileURLWithPath: NSHomeDirectory() + "/d.log"))
    }

    func testDiagnosticLogAndEngineOverlayOverridesStayOutOfDefaultPaths() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("quickterm-isolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let customLog = dir.appendingPathComponent("diagnostics.log")
        let customOverlay = dir.appendingPathComponent("engine-overlay.conf")

        let prevLogOverride = DiagnosticLog.shared.urlOverride
        let prevLogEnabled = DiagnosticLog.shared.isEnabled
        let prevOverlayOverride = EngineOverlay.urlOverride
        defer {
            DiagnosticLog.shared.isEnabled = prevLogEnabled
            DiagnosticLog.shared.urlOverride = prevLogOverride
            EngineOverlay.urlOverride = prevOverlayOverride
            try? FileManager.default.removeItem(at: dir)
        }

        DiagnosticLog.shared.urlOverride = customLog
        DiagnosticLog.shared.isEnabled = true
        DiagnosticLog.shared.note("test", "isolated log entry")
        XCTAssertEqual(DiagnosticLog.shared.url, customLog)
        XCTAssertNotEqual(DiagnosticLog.shared.url, DiagnosticLog.defaultURL)
        let logText = try String(contentsOf: customLog, encoding: .utf8)
        XCTAssertTrue(logText.contains("isolated log entry"))

        EngineOverlay.urlOverride = customOverlay
        let written = EngineOverlay.install(extra: "# test override")
        XCTAssertEqual(written, customOverlay.path)
        XCTAssertEqual(EngineOverlay.url, customOverlay)
        XCTAssertEqual(SessionStore.defaultURL.deletingLastPathComponent(),
                       EngineOverlay.defaultURL.deletingLastPathComponent(),
                       "overriding EngineOverlay must not shift SessionStore.defaultURL")
        let overlayText = try String(contentsOf: customOverlay, encoding: .utf8)
        XCTAssertTrue(overlayText.contains("# test override"))
    }

    // MARK: Shared process-level services

    func testScreensShareOneStatsServiceAndOneKeybindingMap() throws {
        try withSecondScreen { app, session, primary, second in
            XCTAssertTrue(primary.stats === second.stats,
                          "there is exactly one stats service per process (one per screen would mean N 2s"
                          + " polling loops and N NWPathMonitors)")
            XCTAssertTrue(primary.stats === session.stats)

            let real = ConfigStore.load()
            defer { app.applyConfigToAllScreens(real) }
            var bumped = real
            bumped.overrides[.newTerminal] = KeyCombo(key: "y", [.command, .shift])
            let before = session.globalConfigApplyCount
            app.applyConfigToAllScreens(bumped)
            XCTAssertEqual(session.globalConfigApplyCount, before + 1, "the session rebuilds the keybinding map once, for everyone")
            for (name, controller) in [("first", primary), ("second", second)] {
                XCTAssertEqual(controller.keybindings.action(key: "y", modifiers: [.command, .shift])?.action,
                               .newTerminal, "the \(name) screen reads the keybinding map held by the session")
                XCTAssertNil(controller.keybindings.action(key: "return", modifiers: .command),
                             "the \(name) screen must not keep its own stale map")
            }
        }
    }

    // MARK: Non-native fullscreen: a per-window savedFrame plus ref-counted presentationOptions

    func testFullscreenPresentationOptionsAreRefCountedPerScreen() throws {
        try XCTSkipIf(NSScreen.main == nil, "non-native fullscreen is a no-op with no display attached")
        let app = try self.app
        let session = try XCTUnwrap(app.session)
        let primary = try XCTUnwrap(app.screens.primary)
        let a = app.newScreen(on: NSScreen.main)
        spin()
        let b = app.newScreen(on: NSScreen.main)
        spin()
        defer {
            for controller in [a, b] where app.controllers.contains(where: { $0 === controller }) {
                app.closeScreen(controller)
            }
            NSApp.presentationOptions = []
            primary.window?.makeKeyAndOrderFront(nil)
            spin()
        }

        a.perform(.toggleFullscreen)
        XCTAssertTrue(a.isSimpleFullscreen)
        XCTAssertTrue(NSApp.presentationOptions.contains(.autoHideMenuBar), "A goes fullscreen -> hide the menu bar")

        b.perform(.toggleFullscreen)
        XCTAssertEqual(session.fullscreenScreenCount, 2)
        // Simulate AppKit rewriting presentationOptions on a window switch: when B becomes key it has to
        // pull them back according to the ledger. Call the delegate method directly rather than going
        // through makeKeyAndOrderFront: a test host is not guaranteed to actually get key (see the key
        // checks in ScreenRegistryTests), so driving this from a real key switch is flaky.
        // Setting the options here bypasses acquire/release, so GhosttyEmbed's own count is untouched and
        // the releases further down still balance.
        NSApp.presentationOptions = []
        b.windowDidBecomeKey(Foundation.Notification(name: NSWindow.didBecomeKeyNotification, object: b.window))
        XCTAssertTrue(NSApp.presentationOptions.contains(.autoHideMenuBar),
                      "a screen is still fullscreen -> a key switch has to hide the menu bar again")
        XCTAssertTrue(NSApp.presentationOptions.contains(.autoHideDock),
                      "a screen is still fullscreen -> a key switch has to hide the Dock again")

        a.perform(.toggleFullscreen)   // A leaves fullscreen, B stays in it
        XCTAssertFalse(a.isSimpleFullscreen)
        XCTAssertTrue(b.isSimpleFullscreen)
        XCTAssertEqual(session.fullscreenScreenCount, 1)
        XCTAssertTrue(NSApp.presentationOptions.contains(.autoHideMenuBar),
                      "A leaving fullscreen must not give the menu bar back: B is still fullscreen")

        XCTAssertTrue(app.closeScreen(b))   // Close B while it is fullscreen: it releases only its own share
        spin(0.2)
        XCTAssertEqual(session.fullscreenScreenCount, 0)
        XCTAssertFalse(NSApp.presentationOptions.contains(.autoHideMenuBar),
                       "closing the last fullscreen screen has to give the Dock and the menu bar back")
        XCTAssertFalse(NSApp.presentationOptions.contains(.autoHideDock))

        // The other direction: with an empty ledger a key switch has to give both of them up, or the menu
        // bar stays hidden for good once A leaves fullscreen.
        NSApp.presentationOptions = [.autoHideDock, .autoHideMenuBar]
        a.windowDidBecomeKey(Foundation.Notification(name: NSWindow.didBecomeKeyNotification, object: a.window))
        XCTAssertFalse(NSApp.presentationOptions.contains(.autoHideMenuBar), "empty ledger -> the menu bar comes back")
        XCTAssertFalse(NSApp.presentationOptions.contains(.autoHideDock), "empty ledger -> the Dock comes back")

        XCTAssertTrue(app.closeScreen(a))
        spin(0.5)
    }

    /// Each window keeps its own savedFrame: A going fullscreen must not move B's window, and leaving
    /// fullscreen puts each one back to its own frame.
    func testSavedFrameIsPerScreen() throws {
        try XCTSkipIf(NSScreen.main == nil, "non-native fullscreen is a no-op with no display attached")
        try withSecondScreen { app, session, primary, second in
            defer {
                if second.isSimpleFullscreen { second.perform(.toggleFullscreen) }
                NSApp.presentationOptions = []
            }
            let primaryFrame = try XCTUnwrap(primary.window?.frame)
            let secondFrame = try XCTUnwrap(second.window?.frame)
            second.perform(.toggleFullscreen)
            XCTAssertTrue(second.isSimpleFullscreen)
            XCTAssertFalse(primary.isSimpleFullscreen, "fullscreen is per window")
            XCTAssertEqual(primary.window?.frame, primaryFrame, "the other screen's window must not be touched")
            second.perform(.toggleFullscreen)
            XCTAssertEqual(second.window?.frame, secondFrame, "leaving fullscreen restores its own savedFrame")
        }
    }

    // MARK: Mixed DPI: a surface's backing scale follows the display its own window sits on

    /// A surface is built in init, when it is not in any window yet, so scale_factor can only be seeded from
    /// the main display. Once it is mounted in a window that seeded value has to be corrected, or a new pane
    /// on a second display with a different DPI renders at the wrong scale.
    /// On a single display there is no way to tell which display's scale was picked up, so this case only
    /// proves the correction ran at all; the value itself is guarded by the two-display case below.
    func testSurfaceAdoptsItsOwnWindowBackingScaleAfterMount() throws {
        let app = try self.app
        let primary = try XCTUnwrap(app.screens.primary)
        spin(0.4)
        let surface = try XCTUnwrap(primary.paneList.compactMap { $0 as? Ghostty.SurfaceView }.first)
        let window = try XCTUnwrap(surface.window)
        XCTAssertEqual(surface.appliedBackingScale, window.backingScaleFactor, accuracy: 0.001,
                       "after mounting, the surface's backing scale must equal its own window's")
        // AppKit fires viewDidChangeBackingProperties by itself when the view is inserted into a window, so
        // on a single display the assertion above holds on system behavior alone. The next one is what
        // actually catches whether the explicit refresh inside viewDidMoveToWindow ran.
        XCTAssertGreaterThanOrEqual(surface.mountBackingRefreshCount, 1,
                                    "viewDidMoveToWindow has to push one backing correction of its own")
    }

    func testSurfaceOnSecondaryDisplayUsesThatDisplaysScale() throws {
        let all = NSScreen.screens
        try XCTSkipIf(all.count < 2, "only one display attached, mixed DPI cannot be verified")
        let app = try self.app
        let primary = try XCTUnwrap(app.screens.primary)
        let target = try XCTUnwrap(all.first { $0 !== NSScreen.main })
        let second = app.newScreen(on: target)
        spin(0.8)
        defer {
            app.closeScreen(second)
            primary.window?.makeKeyAndOrderFront(nil)
            spin()
        }
        let surface = try XCTUnwrap(second.paneList.compactMap { $0 as? Ghostty.SurfaceView }.first)
        let window = try XCTUnwrap(surface.window)
        let screen = try XCTUnwrap(window.screen)
        XCTAssertEqual(surface.appliedBackingScale, screen.backingScaleFactor, accuracy: 0.001,
                       "a window on a non-main display must render its panes at that display's scale")
    }
}
