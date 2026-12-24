import AppKit

/// The process-level session (spec v9 §2): everything that should exist exactly once per process
/// lives here - loading config.toml and the **single** watcher on it, the shared `KeybindingMap`,
/// the one `SystemStatsService`, the global settings (file manager / link-opener / browser pane
/// settings / the extension switch / theme and engine overlay), and the ownership ledger behind the
/// process-wide `NSApp.presentationOptions` used by non-native fullscreen.
///
/// How the work is split with `ScreenRegistry` (which is why the two are not one class): the
/// registry answers "which screens exist, and which screen does this action land on", while this
/// class answers "what is the one piece of state every screen shares". Their lifetimes match but
/// their responsibilities are orthogonal; the registry is held separately by other App-level
/// collaborators (the extension host aggregator), and folding the config and fullscreen ledger into
/// it would tie those together.
///
/// Ownership chain: AppDelegate -> AppSession -> ScreenRegistry -> MainWindowController. A
/// controller's back-reference to this object has to be `unowned` (see
/// `MainWindowController.session`), otherwise it is a retain cycle.
@MainActor
final class AppSession {
    let screens: ScreenRegistry
    let themeManager: ThemeManager
    /// The one system-stats poller in the process (a 2s Timer plus NWPathMonitor plus
    /// CoreAudio/IOKit), injected into every screen's RootView. Back when each screen had its own,
    /// N windows meant N pollers.
    let stats = SystemStatsService()

    /// The updater (Sparkle behind a custom driver). Created by AppDelegate before the session, so
    /// the gate decides once; every screen's status bar observes `updates.viewModel`.
    let updates: UpdateController

    /// The sheet behind the indicator. Built eagerly in `init` (not `lazy`): its own init is what
    /// subscribes to `updates.viewModel.$state`, and a manual "Check for Updates…" that finds
    /// something has to open the sheet on its own, with nobody having clicked the indicator yet
    /// to force a `lazy` property into existence first.
    let updateSheet: UpdateSheet

    /// The session archive (multi-screen v5): the single entry point for reading from disk,
    /// migration, and debounced writes
    let sessionStore: SessionStore

    /// Per-pane screen content kept between launches (session restore), in the `restore/`
    /// directory next to the session archive (`RestoreStore.directory(forState:)`), so a
    /// `--state-file` override moves it too. nil on a test host that injected neither a state URL
    /// nor a directory: the tests must never export into, or delete, the user's real `restore/`
    /// directory (the same policy as `SessionStore.writesAllowed`).
    let restoreStore: RestoreStore?

    /// The consent gate and the server for the control plane (the CLI and AI agents). On by
    /// default, in ask mode; `applyGlobalConfig` starts and stops it when `[control]` changes, so
    /// editing the config and saving takes effect immediately with no restart.
    let controlConsent: ControlConsent
    let controlServer: ControlServer
    /// Only a test that explicitly injected a socket path (in a temp directory) is allowed to
    /// really bind: the test host must never take over the socket of the QuickTerm the user is
    /// actually running (the same policy as SessionStore.writesAllowed).
    private let controlAllowed: Bool

    /// The most recently applied config (a new screen takes it from here instead of reading the
    /// file itself)
    private(set) var settings = ConfigStore.Settings()

    /// The shared keybinding table. Controllers only read it (`MainWindowController.keybindings` is
    /// a computed property); on reload we swap in a new one here and every screen is in sync at
    /// once - a controller never rebuilds its own.
    private(set) var keybindings = KeybindingMap()

    /// Global settings (derived from the config, nothing to do with a window): the same-named
    /// properties on the controller are computed properties forwarding to here.
    var fileManagerCommand = FileManagerLaunch.defaultProgram
    /// Where a Cmd+clicked link in a terminal opens: browser-pane = in a browser pane,
    /// system = in the system default browser
    var linkOpener = "browser-pane"

    /// How many times `applyGlobalConfig` has run (a counter the tests assert on: one reload must
    /// bump it by exactly 1, no matter how many screens exist)
    private(set) var globalConfigApplyCount = 0

    /// The one config.toml watcher in the process
    private var configWatcher: ConfigWatcher?
    /// Present while `[terminal] watch-ghostty-config` is on (the default).
    private var ghosttyConfigWatcher: GhosttyConfigWatcher?
    /// Deduplicate by content: saving from an editor fires several filesystem events in a row.
    private var lastConfigContent: String?

    /// The screens currently in non-native fullscreen (a per-window refcount ledger; see the MARK
    /// further down)
    private var fullscreenOwners = Set<ObjectIdentifier>()

    /// Debounce for display configuration changes (plugging a display in or out, waking, changing
    /// resolution): a single plug event fires several notifications in a row.
    static let screenChangeDebounce: TimeInterval = 0.5
    private var screenParametersObserver: Any?
    private var pendingScreenReflow: DispatchWorkItem?
    /// Injectable display topology for deterministic multi-display hot-plug tests. nil in
    /// production, where `NSScreen.screens` and `NSScreen.main` are read directly.
    var displayTopologyOverride: (() -> DisplayTopology)?
    /// Display UUIDs present at the last settled display configuration, used to keep continuing
    /// sibling monitors of the same model from impersonating an unplugged one.
    private var settledDisplayUUIDs: Set<String> = DisplayTopology.current().uuids
    private var displayReconfigRegistered = false
    /// Per-display remembered scrolling `visibleColumns` preferences.
    var displayColumns = DisplayColumnPreferences()

    /// True while a display hot-plug, wake or resolution change is still settling.
    var isScreenReflowPending: Bool { pendingScreenReflow != nil }

    init(screens: ScreenRegistry, themeManager: ThemeManager, stateURL: URL? = nil,
         controlSocketPath: String? = nil, updates: UpdateController = UpdateController(enabled: false),
         restoreDirectory: URL? = nil, restoreKeyStore: RestoreKeyStore? = nil) {
        self.screens = screens
        self.themeManager = themeManager
        self.updates = updates
        self.updateSheet = UpdateSheet(controller: updates)
        let sessionStore = SessionStore(screens: screens, url: stateURL)
        self.sessionStore = sessionStore
        if !AppDelegate.isRunningTests, stateURL == nil,
           let data = UserDefaults.standard.data(forKey: DisplayColumnPreferences.userDefaultsKey),
           let decoded = try? JSONDecoder().decode([DisplayColumnPreference].self, from: data) {
            self.displayColumns = DisplayColumnPreferences(entries: decoded)
        }
        // The key store goes with the directory: a test host never reaches the real keychain
        // unless a test hands it a key store of its own.
        self.restoreStore = stateURL != nil || restoreDirectory != nil || !AppDelegate.isRunningTests
            ? RestoreStore(directory: restoreDirectory ?? RestoreStore.directory(forState: sessionStore.url),
                           keyStore: restoreKeyStore
                               ?? (AppDelegate.isRunningTests ? NoRestoreKeyStore() : KeychainRestoreKeyStore()))
            : nil
        let consent = ControlConsent(screens: screens)
        self.controlConsent = consent
        self.controlServer = ControlServer(screens: screens, consent: consent,
                                           socketPath: controlSocketPath)
        self.controlAllowed = controlSocketPath != nil || !AppDelegate.isRunningTests
        // Hook the event bus up to the registry and take "right now" as the baseline: without
        // that, the first scan reports every screen and every pane that already exists as if it had
        // just been created.
        ControlEventBus.shared.attach(screens: screens)
        // `showSheet` is a nonisolated `() -> Void` on the plain-class `UpdateController`, but
        // `UpdateSheet.present()` is `@MainActor`. Sparkle (and the app's own UI) only ever calls
        // it from the main thread, so `assumeIsolated` is correct rather than a `Task { @MainActor
        // in ... }` hop, which would show the sheet a run-loop turn late.
        updates.showSheet = { [weak self] in
            MainActor.assumeIsolated { self?.updateSheet.present() }
        }
        sessionStore.displayColumnsProvider = { [weak self] in
            self?.displayColumns.entries ?? []
        }
    }

    deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
        if displayReconfigRegistered {
            CGDisplayRemoveReconfigurationCallback(
                Self.displayReconfigurationCallback,
                Unmanaged.passUnretained(self).toOpaque())
        }
    }

    // MARK: Display hot-plug (spec v9 §3.5)

    /// CoreGraphics fires this with `.beginConfigurationFlag` *before* WindowServer moves any
    /// window off a disconnecting display, so scheduling the reflow here marks
    /// `isScreenReflowPending` ahead of AppKit's evacuation `windowDidMove` notifications.
    private static let displayReconfigurationCallback: CGDisplayReconfigurationCallBack = { _, _, userInfo in
        guard let userInfo else { return }
        let session = Unmanaged<AppSession>.fromOpaque(userInfo).takeUnretainedValue()
        if Thread.isMainThread {
            MainActor.assumeIsolated { session.scheduleScreenReflow() }
        } else {
            DispatchQueue.main.async { session.scheduleScreenReflow() }
        }
    }

    /// Snapshot the current connected display topology (or the test override when installed).
    func currentTopology() -> (topology: DisplayTopology, realScreens: [NSScreen]?) {
        if let displayTopologyOverride {
            return (displayTopologyOverride(), nil)
        }
        let liveScreens = NSScreen.screens
        let descriptors = liveScreens.map(DisplayDescriptor.init(screen:))
        let main = NSScreen.main.map(DisplayDescriptor.init(screen:)) ?? descriptors.first
        return (DisplayTopology(displays: descriptors, main: main), liveScreens)
    }

    /// Refresh the baseline of connected display UUIDs (used when tests swap topology overrides).
    func syncDisplayBaseline() {
        settledDisplayUUIDs = currentTopology().topology.uuids
    }

    /// UUIDs that must not be matched by a `localizedName` fallback for `controller`: displays
    /// that remained continuously connected plus displays already claimed by another screen.
    func excludedDisplayUUIDs(for controller: MainWindowController, in topology: DisplayTopology) -> Set<String> {
        let continuing = settledDisplayUUIDs.intersection(topology.uuids)
        let ownUUID = controller.placementState.preferred?.display.uuid
        let otherClaimed = Set(screens.controllers.compactMap { other -> String? in
            guard !other.isClosed, other !== controller,
                  let uuid = other.placementState.preferred?.display.uuid,
                  uuid != ownUUID else { return nil }
            return uuid
        })
        return continuing.union(otherClaimed)
    }

    /// Install the one display-change observer in the process
    func installScreenParametersObserver() {
        guard screenParametersObserver == nil else { return }
        syncDisplayBaseline()
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.scheduleScreenReflow()
        }
        if !AppDelegate.isRunningTests, !displayReconfigRegistered {
            let status = CGDisplayRegisterReconfigurationCallback(
                Self.displayReconfigurationCallback,
                Unmanaged.passUnretained(self).toOpaque())
            displayReconfigRegistered = (status == .success)
        }
    }

    /// After a 0.5s debounce, refit every screen to its home display (returning displaced screens
    /// whose display reconnected) or to a fallback display if its home display is gone.
    func scheduleScreenReflow() {
        pendingScreenReflow?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.reflowScreens() }
        pendingScreenReflow = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.screenChangeDebounce, execute: item)
    }

    /// Reconcile every screen against the settled display topology, then queue one archive save.
    func reflowScreens() {
        pendingScreenReflow = nil
        let (topology, realScreens) = currentTopology()
        let continuing = settledDisplayUUIDs.intersection(topology.uuids)
        let liveControllers = screens.controllers.filter { !$0.isClosed }
        // Snapshot preferred UUIDs before the loop so two screens sharing one display do not
        // exclude each other if the display reconnected under a new port UUID.
        let claimedByController: [(MainWindowController, String?)] = liveControllers.map {
            ($0, $0.placementState.preferred?.display.uuid)
        }
        for controller in liveControllers {
            let ownUUID = controller.placementState.preferred?.display.uuid
            let otherClaimed = Set(claimedByController.compactMap { entry -> String? in
                guard entry.0 !== controller, let uuid = entry.1, uuid != ownUUID else { return nil }
                return uuid
            })
            controller.reflowForScreenChange(
                in: topology,
                realScreens: realScreens,
                excludingUUIDs: continuing.union(otherClaimed))
        }
        settledDisplayUUIDs = topology.uuids
        sessionStore.scheduleSave()
    }

    // MARK: Per-display visible columns memory

    func displayVisibleColumns(for display: DisplayRef?) -> Int? {
        displayColumns.columns(for: display)
    }

    func recordDisplayVisibleColumns(_ columns: Int, for display: DisplayRef?) {
        guard displayColumns.record(columns: columns, for: display) else { return }
        persistDisplayColumnsToDefaultsIfNeeded()
        sessionStore.scheduleSave()
    }

    func seedDisplayVisibleColumnsIfUnset(_ columns: Int, for display: DisplayRef?) {
        guard displayColumns.seedIfUnset(columns: columns, for: display) else { return }
        persistDisplayColumnsToDefaultsIfNeeded()
        sessionStore.scheduleSave()
    }

    func restoreDisplayColumnPreferences(_ archived: [DisplayColumnPreference]?) {
        guard let archived, !archived.isEmpty else { return }
        displayColumns.mergeArchived(archived)
        persistDisplayColumnsToDefaultsIfNeeded()
    }

    private func persistDisplayColumnsToDefaultsIfNeeded() {
        guard !AppDelegate.isRunningTests,
              sessionStore.url == SessionStore.defaultURL,
              let data = try? JSONEncoder().encode(displayColumns.entries) else {
            return
        }
        UserDefaults.standard.set(data, forKey: DisplayColumnPreferences.userDefaultsKey)
    }

    // MARK: Layer 4 of the config chain (config.toml, spec §4.7)

    /// The first load at startup: fill in the template keys, read the file, apply the global
    /// settings.
    /// It has to run **before** the first screen is created: a controller's init uses `settings`
    /// directly (it no longer reads the file itself), and `visibleColumns` and the workspace count
    /// must already hold their final values before state restoration runs.
    func loadInitialConfig() {
        // **The UI language has to be settled before the template is written.** The template
        // comments (and the autofill banner) follow `[general] language`, and writing the
        // template happens a few lines below. Settling it any later means a user who pinned
        // language = "en" gets a config file full of Chinese comments — and only on their very
        // first launch, which is a bug nobody can ever reproduce again.
        // This read records no diagnostics: the real load happens at the end of this function,
        // and the "did not take effect" lines should be complained about exactly once.
        if let text = try? String(contentsOf: ConfigStore.activeConfigURL, encoding: .utf8) {
            Localization.shared.apply(configValue: ConfigStore.parse(text).language)
        }
        // Fill newly added keys into an existing config file (as comments, idempotently).
        // **The test host writes not one byte** (the same policy as `SessionStore.writesAllowed`
        // and the control socket): appending a section to the user's real
        // ~/.config/quickterm/config.toml just because a test ran is something nobody agreed to.
        // Smoke runs point QUICKTERM_CONFIG_FILE somewhere else, and that copy does get filled in.
        if !AppDelegate.isRunningTests || ConfigStore.configURLOverride != nil {
            ConfigStore.ensureTemplateKeys()
        }
        apply(ConfigStore.load())
    }

    /// Install the one directory watcher in the process (so an editor's atomic replace is caught
    /// too)
    func installConfigWatcher() {
        lastConfigContent = (try? String(contentsOf: ConfigStore.activeConfigURL, encoding: .utf8)) ?? ""
        configWatcher = ConfigWatcher(
            directory: ConfigStore.activeConfigURL.deletingLastPathComponent()
        ) { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self?.reloadConfigFile() }
        }
    }

    /// Start or stop watching the user's Ghostty config files. Never in a test host: a suite must
    /// not reload engines because the developer happened to edit their own Ghostty config.
    private func applyGhosttyConfigWatch(_ enabled: Bool) {
        guard enabled, !AppDelegate.isRunningTests else {
            ghosttyConfigWatcher = nil
            return
        }
        guard ghosttyConfigWatcher == nil else { return }
        ghosttyConfigWatcher = GhosttyConfigWatcher { [weak self] in
            AppDelegate.logger.notice("ghostty config changed on disk: reloading the engine")
            self?.themeManager.reloadEngineConfig()
        }
    }

    /// Reload only when the file content actually changed (a save fires several events), then run
    /// one apply
    func reloadConfigFile() {
        let content = (try? String(contentsOf: ConfigStore.activeConfigURL, encoding: .utf8)) ?? ""
        guard content != lastConfigContent else { return }
        lastConfigContent = content
        apply(ConfigStore.parse(content))
    }

    /// One reload = the global half **once**, plus the window half once per screen.
    /// (Back in the single-window days every controller rewrote the keybinding table, the engine
    /// overlay and the global browser settings, so N screens meant doing all of that N times.)
    func apply(_ settings: ConfigStore.Settings) {
        applyGlobalConfig(settings)
        for controller in screens.controllers { controller.applyWindowConfig(settings) }
    }

    /// Set by the first quit-time export. Quitting by closing the last screen exports there
    /// (before `windowWillClose` empties the model) and then reaches `applicationWillTerminate`
    /// too; a second run would find no panes and prune every file the first one wrote. Cleared by
    /// `cancelQuitExport` when a new screen shows the app did not quit.
    private(set) var restoreExported = false

    /// Write every terminal pane's screen to the restore store, and record which agent each pane
    /// offers to resume, at most once per process. Both quit paths call it before their final
    /// `sessionStore.saveNow()`, which writes the records into the archive.
    func exportRestoreContentOnce(
        statuses: [UUID: AgentStatus]? = nil,
        scan: (() -> ProcessScan.Result?)? = nil,
        readVT: ((Ghostty.SurfaceView, Int) -> Data?)? = nil
    ) {
        guard !restoreExported, let restoreStore else { return }
        restoreExported = true
        let panes = RestoreExporter.terminalPanes(of: screens.controllers)
        if settings.restoreAgentResume, !AppDelegate.isRunningTests {
            for pane in panes {
                _ = AgentRegistry.shared.statusRefreshingSessionTitle(pane: pane.id)
            }
        }
        // Spec decision 13: one synchronous scan, so only an agent still running now is offered.
        // A test host never walks the real process table unless a test injects `scan`.
        AgentResume.capture(
            into: panes,
            enabled: settings.restoreAgentResume,
            statuses: statuses ?? AgentRegistry.shared.allStatuses
        ) {
            if let scan { return scan() }
            return AppDelegate.isRunningTests ? nil : ProcessScanner.shared.scanSynchronously()
        }
        // The callers' next step is the final `saveNow()`: from here on a save writes the records.
        AgentResume.quitSaveStarted = true
        RestoreExporter.export(panes: panes, settings: settings, store: restoreStore) { pane, lines in
            if let readVT { return readVT(pane, lines) }
            return pane.exportVT(maxLines: lines)
        }
    }

    /// A screen opened after an export: the app did not quit after all. Closing the last screen
    /// exports before the app is committed to quitting, and the app keeps running when another
    /// window (the About panel, a Web Inspector) is still open. Clear both once-per-quit flags, so
    /// the real quit exports the panes that exist then, and saves made meanwhile write no
    /// quit-captured `agentResume` records (spec decision 13).
    func cancelQuitExport() {
        guard restoreExported || AgentResume.quitSaveStarted else { return }
        restoreExported = false
        AgentResume.quitSaveStarted = false
        for pane in RestoreExporter.terminalPanes(of: screens.controllers) {
            pane.agentResumeRecord = nil
        }
    }

    /// Export restore content, capture running-agent resume records, and flush `state.json`
    /// ahead of a modal quit confirmation. With `[general] confirm-system-quit = true` (the
    /// default), an unattended macOS upgrade or timed reboot can stall on `NSAlert.runModal()`
    /// until `loginwindow` sends `SIGKILL`, bypassing `applicationWillTerminate`; checkpointing
    /// first guarantees neither scrollback nor active agent resume offers are lost.
    func checkpointBeforeQuitConfirmation(
        statuses: [UUID: AgentStatus]? = nil,
        scan: (() -> ProcessScan.Result?)? = nil,
        readVT: ((Ghostty.SurfaceView, Int) -> Data?)? = nil
    ) {
        exportRestoreContentOnce(statuses: statuses, scan: scan, readVT: readVT)
        sessionStore.saveNow()
    }

    /// Undo a pre-confirmation quit checkpoint after the user clicks Cancel: disarm the
    /// once-per-quit flags, clear transient quit-captured `agentResumeRecord`s (leaving any
    /// unconsumed launch-time `ResumeOffer` intact), and rewrite `state.json` back to mid-run
    /// state so a later crash after an agent exits cannot offer a stale quit capture.
    func rollbackCancelledQuitExport() {
        guard restoreExported || AgentResume.quitSaveStarted else { return }
        cancelQuitExport()
        sessionStore.saveNow()
    }

    /// The process-level half: the keybinding table, the global browser pane settings, the
    /// extension switch, the theme and the engine overlay.
    /// It runs exactly once per reload - writing the engine overlay to disk triggers a hot reload
    /// on every screen, so doing it N times means N flashes.
    func applyGlobalConfig(_ settings: ConfigStore.Settings) {
        globalConfigApplyCount += 1
        self.settings = settings
        // UI language first: the menus, the consent alerts and every SwiftUI view read their
        // text from `Localization`, so saving the config switches the language live.
        // (`Localization` is idempotent on an unchanged value — no menu is rebuilt for nothing.)
        Localization.shared.apply(configValue: settings.language)
        keybindings = KeybindingMap(
            workspaceCount: settings.workspaces,
            overrides: settings.overrides,
            unbound: settings.unbound)
        fileManagerCommand = settings.fileManagerCommand
        linkOpener = settings.linkOpener
        BrowserPaneView.settings = .init(home: settings.browserHome, search: settings.browserSearch,
                                         userAgent: settings.browserUserAgent, inspectable: settings.browserInspectable,
                                         tabBar: settings.browserTabBar,
                                         tabWidth: settings.browserTabWidth, tabMinWidth: settings.browserTabMinWidth,
                                         downloadDirectory: settings.browserDownloadDir)
        BrowserExtensionManager.shared.isEnabled = settings.browserExtensions
        // The notification centre reads its switches from here, never from the config file: one
        // reload, one push, and every sink's `isEnabled` is re-derived in one place.
        NoticeCenter.shared.settings = NoticeSettings(settings)
        // The updater's two switches, same pattern: one reload, one push. Writes Sparkle's flags
        // when the updater exists, stores them otherwise.
        updates.apply(UpdateSettings(settings))
        // The diagnostic log follows `[notifications] diagnostic-log`: turning it on opens the file
        // and writes a launch marker, turning it off closes it. Pushed here for the same reason as
        // the centre's switches — one reload, one place.
        DiagnosticLog.shared.isEnabled = settings.notificationsDiagnosticLog
        // Spec decision 11: `[restore] content = false` deletes the stored content now, not at the
        // next quit. After the diagnostic log, so a failure to delete can be logged.
        if let restoreStore { RestoreExporter.applyContentSetting(settings, store: restoreStore) }
        if !settings.restoreAgentResume {
            for pane in screens.allPanes {
                (pane as? Ghostty.SurfaceView)?.dismissResumeOffer()
            }
        }
        // The agent registry reads its switches from here too, and never from the config file.
        var agents = AgentSettings(settings)
        // A test host must not edit anybody's ~/.claude/settings.json, so the one setting that
        // can write to another program's file is pinned off, whatever the config says.
        if AppDelegate.isRunningTests { agents.autoInstallHooks = "never" }
        let previousHookDetail = AgentRegistry.shared.settings.hookDetail
        AgentRegistry.shared.settings = agents
        AgentRegistry.shared.consent = controlConsent
        // `[agents] program-status`: off, and no OSC 7501 report, prompt start or reset reaches
        // the program-status store.
        ProgramStatusRouter.isEnabled = settings.programStatus
        // Owner decision Q4: a changed `[agents] hook-detail` rewrites the entries that are
        // already installed, so editing the key and saving is enough — the alternative is a config
        // key whose help text describes something that only happens at the next launch.
        // **Only when the tier really moved**: this method runs on every save of config.toml, and
        // re-reading three other programs' config files on each one is work nobody asked for.
        // The guards that keep a test host and a second copy out of the user's files live in
        // `AppDelegate.rewriteAgentHooksForChangedTier`, next to the launch self-heal they mirror.
        if agents.hookDetail != previousHookDetail {
            AppDelegate.rewriteAgentHooksForChangedTier()
        }
        // Control plane: a config hot reload starts or stops it (with enabled=false or
        // mode="off" nothing listens at all).
        var control = ControlCommandRunner.Config(settings)
        if !controlAllowed { control.socket = false }
        // The socket **must** be bound here, before session restore runs. Do not reintroduce any
        // kind of "only start listening once restore is done" gate:
        // `ControlEnvironment.socketPath` is only assigned inside `ControlServer.start()`, and both
        // the restored panes and the very first pane of a fresh launch are created
        // **synchronously** inside `restoreSession()` - the environment is baked in at the moment
        // of spawn, and starting the server afterwards cannot patch it in. Start one step late and
        // no terminal in the entire session has QUICKTERM_SOCKET / TOKEN / PANE_TOKEN.
        // "A command seeing half a world" needs no gate either: every command runs through
        // `DispatchQueue.main.async`, and `restoreSession()` runs to completion synchronously on
        // the main thread, so no queued block can slip in between.
        controlServer.apply(control)
        applyGhosttyConfigWatch(settings.watchGhosttyConfig)
        ZModemPaneController.setEnabled(settings.zmodem, panes: screens.allPanes)
        themeManager.updateFromConfig(
            passthrough: settings.ghosttyPassthrough,
            followEngine: settings.themeName == "ghostty",
            panePadding: settings.panePadding,
            paneOpacity: settings.paneOpacity,
            inactiveBlur: settings.inactiveBlur,
            overlayBlur: settings.overlayBlur,
            activeOpacity: settings.activeOpacity,
            barOpacity: settings.barOpacity,
            dividerOpacity: settings.dividerOpacity,
            paneGap: settings.paneGap,
            paneTitle: settings.paneTitle,
            workspaceTitle: settings.workspaceTitle,
            swapAnimationDuration: settings.swapAnimationDuration)
        if let name = settings.themeName, name != "ghostty",
           let theme = themeManager.themes.first(where: { $0.name == name }),
           theme != themeManager.current {
            themeManager.apply(theme)
        }
    }

    // MARK: Process-level presentationOptions for non-native fullscreen (refcounted per window)

    /// The two things fullscreen hides. They are process-level: macOS has no "hide the menu bar on
    /// this display only" API.
    private static let fullscreenOptions: [NSApplication.PresentationOptions.Element] =
        [.autoHideDock, .autoHideMenuBar]

    /// How many screens are currently in non-native fullscreen
    var fullscreenScreenCount: Int { fullscreenOwners.count }

    /// A screen enters or leaves non-native fullscreen. The ledger is updated per window before
    /// the acquire/release, so entering twice from the same window does not take an extra
    /// reference, and closing a screen (`teardown`) only gives back the reference it really held -
    /// which is what keeps A leaving fullscreen from restoring the menu bar while B is still
    /// fullscreen.
    func setSimpleFullscreen(_ on: Bool, for controller: MainWindowController) {
        let id = ObjectIdentifier(controller)
        if on {
            guard fullscreenOwners.insert(id).inserted else { return }
            for option in Self.fullscreenOptions { NSApp.acquirePresentationOption(option) }
        } else {
            guard fullscreenOwners.remove(id) != nil else { return }
            for option in Self.fullscreenOptions { NSApp.releasePresentationOption(option) }
        }
    }

    /// Recompute when the key window changes: AppKit rewrites presentationOptions on window and
    /// activation changes, so force it back to whatever the ledger says (an empty ledger means no
    /// screen is fullscreen, and the Dock and menu bar have to be handed back).
    func refreshPresentationOptions() {
        var options = NSApp.presentationOptions
        for option in Self.fullscreenOptions {
            if fullscreenOwners.isEmpty { options.remove(option) } else { options.insert(option) }
        }
        guard options != NSApp.presentationOptions else { return }
        NSApp.presentationOptions = options
    }
}
