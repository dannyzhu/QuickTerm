import AppKit
import OSLog

/// `~/.config/quickterm/config.toml` (spec §4.7): a minimal TOML subset (`[section]` groups
/// plus the `[keybinds]` and `[ghostty]` sections, the latter passed through verbatim).
///
/// **The settings themselves are declared in the `ConfigSchema` registry** (group, type, range,
/// default value, the English and Chinese help text, the legacy spellings). Three jobs are left
/// here: writing the registry's values into `Settings` (`ConfigBindings`), laying down the
/// template and filling in missing keys, and rewriting one key in place.
enum ConfigStore {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.danny.quickterm",
                               category: "Config")

    static var configURL: URL { ConfigPaths.defaultConfigURL }

    /// **For test injection only**: the control plane's `workspace count` rewrites the config
    /// file, and a test host must never touch the user's real
    /// ~/.config/quickterm/config.toml.
    nonisolated(unsafe) static var configURLOverride: URL?

    /// The file we actually read and write.
    static var activeConfigURL: URL { configURLOverride ?? configURL }

    enum RewriteError: Error, CustomStringConvertible {
        case unreadable(String)
        case unwritable(String)
        case unknownKey(String)

        var description: String {
            switch self {
            // English on purpose, like every other CLI-facing string: this description is
            // handed back over the control socket (`quickterm workspace count` reports it),
            // and the CLI speaks English in both UI languages.
            case .unreadable(let path): "cannot read \(path)"
            case .unwritable(let path): "cannot write \(path)"
            case .unknownKey(let key): "\(key) is not a key in the config registry"
            }
        }
    }

    /// The template is rendered from the registry; there is no second, hand-written copy.
    static var template: String { ConfigSchema.template }

    /// Each setting's block in the template (the assignment line plus the continuation lines of
    /// a multi-line help text); reused when filling in missing keys.
    static var templateKeyBlocks: [(spec: ConfigKeySpec, lines: [String])] { ConfigSchema.templateKeyBlocks }

    // MARK: Rewriting in place

    /// Rewrite **one key from the registry** in place (`workspaces = 8`), leaving everything else,
    /// comments included, exactly as it was.
    ///
    /// Four rules:
    /// - Recognize **every spelling** of the key: the current one (`[workspace] workspaces`) and
    ///   the old flat one both count, and whichever the user wrote is the one we edit, so an
    ///   upgrade never reshuffles someone's file;
    /// - a commented-out key is replaced by a live line (every key in the template is commented
    ///   out);
    /// - not found anywhere in the file -> append it at the end of the group it belongs to,
    ///   creating that group if the file does not have it;
    /// - one write to disk. The existing `AppSession.installConfigWatcher` picks it up and hot
    ///   reloads; the caller **must not** also apply the value itself (two paths into effect =
    ///   two keymap rebuilds and one race).
    static func rewrite(key: String, value: String) throws {
        guard let spec = ConfigSchema.spec(named: key) else { throw RewriteError.unknownKey(key) }
        let url = activeConfigURL
        var text = (try? String(contentsOf: url, encoding: .utf8))
        if text == nil {
            // The file does not exist yet (a fresh install): lay down the template first, then
            // edit it.
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? template.write(to: url, atomically: true, encoding: .utf8)
            text = try? String(contentsOf: url, encoding: .utf8)
        }
        guard let content = text else { throw RewriteError.unreadable(url.path) }

        var lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var canonicalHit: Int?
        var legacyHit: (index: Int, name: String)?
        for (index, ref) in assignments(in: lines) {
            guard ref.spec.id == spec.id else { continue }
            if ref.ref == spec.canonical {
                if canonicalHit == nil { canonicalHit = index }
            } else if legacyHit == nil {
                legacyHit = (index, ref.ref.name)
            }
        }
        if let index = canonicalHit {
            lines[index] = "\(spec.key) = \(value)"
        } else if let hit = legacyHit {
            lines[hit.index] = "\(hit.name) = \(value)"
        } else {
            lines = insert(blocks: [spec.section.rawValue: ["\(spec.key) = \(value)"]], into: lines)
        }
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            throw RewriteError.unwritable(url.path)
        }
    }

    // MARK: Filling in the template

    /// Guarantee that the config file exists and lists every setting ("every setting must be
    /// written down in the config file"):
    /// - file missing -> write the whole template, creating the directory too;
    /// - file present -> fill in the missing keys (commented out, at their default value, at the
    ///   end of the group they belong to, creating that group if needed), leaving existing
    ///   settings untouched. **A legacy spelling also counts as "already there"**: an old config
    ///   file written flat does not get a duplicate entry added.
    /// Idempotent; returns whether anything was written. Called at startup and when the settings
    /// are opened.
    @discardableResult
    static func ensureTemplateKeys(at url: URL = activeConfigURL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try template.write(to: url, atomically: true, encoding: .utf8)
                return true
            } catch { return false }
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let mentioned = Set(assignments(in: lines).map(\.1.spec.id))
        let missing = ConfigSchema.keys.filter { !mentioned.contains($0.id) }
        guard !missing.isEmpty else { return false }

        // Copy the template block verbatim, continuation lines of multi-line help included, so
        // what gets filled in is word for word what a fresh install would have written.
        let templateBlock = Dictionary(uniqueKeysWithValues:
            ConfigSchema.templateKeyBlocks.map { ($0.spec.id, $0.lines) })
        var blocks: [String: [String]] = [:]
        for spec in missing {
            blocks[spec.section.rawValue, default: []]
                .append(contentsOf: templateBlock[spec.id] ?? spec.templateBlock())
        }
        let out = insert(blocks: blocks, into: lines)
        do {
            try out.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch { return false }
    }

    /// The banner above the auto-filled block, in the active UI language — the same rule the
    /// template comments follow.
    static var autofillBanner: String {
        ConfigSchema.templateLanguage == .zh
            ? "# —— QuickTerm 新增配置项（自动补全，注释 = 默认值）——"
            : "# —— New QuickTerm settings (filled in automatically; commented out = the default) ——"
    }

    /// Insert lines into a config file, grouped by section: the section exists -> append at the
    /// end of it; the section is missing -> create it, ahead of the two free-form sections
    /// `[keybinds]` and `[ghostty]`. Everything after those is passed through verbatim, so a
    /// setting parked below `[ghostty]` would read as if it were meant for the engine.
    private static func insert(blocks: [String: [String]], into lines: [String]) -> [String] {
        var pending = blocks
        var out: [String] = []
        var section = ""

        func flush(_ name: String) {
            guard let block = pending.removeValue(forKey: name) else { return }
            var trailing: [String] = []
            while out.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { trailing.append(out.removeLast()) }
            out.append(contentsOf: [autofillBanner] + block)
            out.append(contentsOf: trailing.isEmpty ? [""] : trailing)
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
                flush(section)   // the previous section just ended
                section = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            }
            out.append(line)
        }
        flush(section)

        guard !pending.isEmpty else { return out }
        // Whatever is left belongs to sections the file does not have at all: create them in
        // registry order.
        var fresh: [String] = []
        for sectionCase in ConfigSection.allCases {
            guard let block = pending.removeValue(forKey: sectionCase.rawValue) else { continue }
            // Header plus section note: a freshly created group has to look like the template a
            // fresh install writes, not a bare [control] on its own — that note is where the
            // socket's path is written down.
            fresh.append(contentsOf: ConfigSchema.sectionHeaderLines(sectionCase))
            fresh.append(contentsOf: block)
            fresh.append("")
        }
        let freeform = ["keybinds", "ghostty"].map { "[\($0)]" }
        if let index = out.firstIndex(where: { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return freeform.contains { trimmed.hasPrefix($0) }
        }) {
            out.insert(contentsOf: fresh, at: index)
        } else {
            if out.last?.isEmpty == true { out.removeLast() }
            out.append(contentsOf: [""] + fresh)
        }
        return out
    }

    /// Every assignment to a registry key on **any line** of a config file, commented-out lines
    /// included. Both the template fill-in and the in-place rewrite go through this: "is this key
    /// already written in the file" gets to have exactly one answer.
    private static func assignments(in lines: [String]) -> [(Int, (ref: ConfigKeyRef, spec: ConfigKeySpec))] {
        var out: [(Int, (ref: ConfigKeyRef, spec: ConfigKeySpec))] = []
        var section = ""
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
                section = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
                continue
            }
            var body = Substring(trimmed)
            if body.hasPrefix("#") { body = body.dropFirst().drop(while: { $0 == " " }) }
            guard let eq = body.firstIndex(of: "=") else { continue }
            let name = body[..<eq].trimmingCharacters(in: .whitespaces)
            let ref = ConfigKeyRef(section, name)
            guard let spec = ConfigSchema.byRef[ref] else { continue }
            out.append((index, (ref, spec)))
        }
        return out
    }

    // MARK: Settings

    struct Settings: Equatable {
        /// UI language (`[general] language`): auto (follow the system) | en | zh.
        /// **UI only**: the program logs and the quickterm CLI are always English.
        var language: String = "auto"
        /// `[general] confirm-system-quit`: whether macOS logout, restart or shutdown still asks
        /// for confirmation when panes are open (on by default).
        var confirmSystemQuit: Bool = true
        var themeName: String?
        var workspaces: Int = 5
        /// Terminal padding inside a pane, in pt, injected as the engine's window-padding-x/y.
        /// Default 8: tight text breathing room. It no longer has to leave room for the agent
        /// status strip — the strip reserves its own dedicated band (`[agents] strip-height`).
        var panePadding: Int = 8
        /// Columns visible per screen in the scrolling layout. nil = unset, in which case the
        /// menu selection / UserDefaults decides, defaulting to 2.
        var visibleColumns: Int?
        /// Pane background opacity (0.5–1.0, default 0.92 = the inactive baseline); text is
        /// never affected.
        var paneOpacity: Double = 0.92
        /// Effective background opacity of the focused pane (0.5–1.0, default 0.98).
        var activeOpacity: Double = 0.98
        /// Top status bar background opacity (0.0–1.0, default 0.75); governed by the
        /// Cmd+Backspace master switch.
        var barOpacity: Double = 0.75
        /// Opacity of the thin dwindle divider (0.0–1.0, default 0.2; 0 hides it).
        var dividerOpacity: Double = 0.2
        /// Padding on every side of every pane (pt, 0–20, default 5 = the original scrolling
        /// value, which puts 10 between neighbours). Identical for scrolling, dwindle and
        /// floating panes.
        var paneGap: Int = 5
        /// Gaussian blur radius for inactive panes (0–10pt, default 2.5) — the frosted look.
        var inactiveBlur: Double = 2.5
        /// Gaussian blur strength behind overlay panels (0.0–1.0, default 0.2 = 20%; 0 disables blur).
        var overlayBlur: Double = 0.2
        /// Draw the title on a pane's top border (on by default). Only titles that were set
        /// explicitly are drawn, truncated to 20 characters.
        var paneTitle: Bool = true
        /// Show the name in the workspace pill (on by default). Only workspaces that were given
        /// a name show one, truncated to 12 characters.
        var workspaceTitle: Bool = true
        var swapAnimationDuration: Double = 0.5
        /// The file manager program the `file-manager` action runs in a new pane. A bare name is
        /// looked up in PATH and in the usual install directories; an absolute path also works.
        var fileManagerCommand: String = FileManagerLaunch.defaultProgram
        var watchGhosttyConfig: Bool = true
        /// `[terminal] zmodem`: intercept `sz` / `rz` (ZMODEM) handshakes in terminal panes.
        var zmodem: Bool = true
        /// Browser panes: home page, search template, user agent ("safari" to masquerade,
        /// "webkit" not to, or a custom string) and the Web Inspector.
        var browserHome: String = "https://www.google.com"
        var browserSearch: String = "https://www.google.com/search?q=%s"
        var browserUserAgent: String = "safari"
        var browserInspectable: Bool = false
        var browserTabBar: String = "always"
        var browserTabWidth: Int = 200
        var browserTabMinWidth: Int = 80
        /// Whether browser panes load WebExtensions. Turning it off unloads all of them, and new
        /// tabs get no controller attached either.
        var browserExtensions: Bool = true
        /// Download directory for browser panes (`~` is expanded; falls back to ~/Downloads when
        /// it is not a real directory).
        var browserDownloadDir: String = "~/Downloads"
        var linkOpener: String = "browser-pane"
        /// `[control] socket` (formerly `enabled`): false means we do not listen at all.
        /// **On** by default.
        var controlSocket: Bool = true
        /// `[control] mcp`: false makes `quickterm mcp` refuse to serve. **On** by default.
        /// Kept separate from `socket` because the two have different attack surfaces: a user may
        /// well want the CLI for themselves while wanting no MCP host — and every web page or CI
        /// log that host reads — to be able to connect.
        var controlMCP: Bool = true
        var controlMode: String = "ask"
        var controlExposeBrowser: String = "token"
        var controlSendText: Bool = false
        var controlCaptureText: Bool = false
        /// `[agents]` — agent awareness (plan §2.10). `AgentSettings` is built from these eight
        /// in `AppSession.applyGlobalConfig`; the registry never reads the config itself.
        var agentsDetect: Bool = true
        var agentsEnabled: [String] = ["antigravity", "claude-code", "codex", "cursor", "gemini", "grok", "kiro-cli", "omp", "pi"]
        var agentsHookDetail: String = "lifecycle"
        var agentsAutoInstallHooks: String = "ask"
        var agentsInfoStrip: Bool = true
        /// The dedicated status strip's reserved height (pt) and text size (pt).
        var agentsStripHeight: Int = AgentSettings.defaultStripHeight
        var agentsStripFontSize: Int = AgentSettings.defaultStripFontSize
        /// The status bar's three colours, each already normalised to `#rrggbb` by the schema.
        var agentsStripBackground: String = AgentSettings.defaultStripBackground
        var agentsStripAttention: String = AgentSettings.defaultStripAttention
        var agentsStripText: String = AgentSettings.defaultStripText
        /// `[agents] program-status`: read OSC 7501 reports at all. Pushed to
        /// `ProgramStatusRouter.isEnabled` in `AppSession.applyGlobalConfig`.
        var programStatus: Bool = true
        /// `[notifications]` — the notification centre (spec §3.5). `NoticeSettings` is built
        /// from these seven in `AppSession.applyGlobalConfig`; the centre never reads the config
        /// itself.
        var notificationsSystem: String = "inactive"
        var notificationsSystemBody: String = "composed"
        var notificationsDockBadge: Bool = true
        var notificationsPaneMark: Bool = true
        var notificationsWorkspaceCount: Bool = true
        /// A bare bell is not a notice by default (owner's decision).
        var notificationsBell: String = "ignore"
        var notificationsCommandFinished: String = "long"
        /// A finished agent turn posts an info notice when the pane is not active.
        var notificationsDone: Bool = true
        /// Off by default: writes the notification/agent-state decision path to a file for debugging.
        var notificationsDiagnosticLog: Bool = false
        /// `[updates]` — the updater's two switches; `UpdateSettings` is built from them in
        /// `AppSession.applyGlobalConfig`.
        var updatesCheck: Bool = true
        var updatesInstall: Bool = false
        /// `[restore]` — session restore. `restoreContent` / `restoreLines` / `restoreEncrypt`
        /// are read by `RestoreExporter` at quit; `restoreAgentResume` by the agent resume offer.
        var restoreContent: Bool = true
        var restoreLines: Int = 5000
        var restoreEncrypt: Bool = true
        var restoreAgentResume: Bool = true
        var overrides: [WMAction: KeyCombo] = [:]
        var unbound: Set<WMAction> = []
        var ghosttyPassthrough: String = ""
    }

    static func load() -> Settings {
        guard let toml = try? String(contentsOf: activeConfigURL, encoding: .utf8) else {
            return Settings()
        }
        let result = parseDetailed(toml)
        // A line whose value is not valid is dropped and the default kept. **Say so out loud**:
        // a spelling like `[control] socket = off` used to be silently read as "on", leaving the
        // user believing they had turned it off.
        for note in result.diagnostics {
            logger.warning("Config line had no effect: \(note.messageEN, privacy: .public)")
        }
        return result.settings
    }

    static func parse(_ toml: String) -> Settings { parseDetailed(toml).settings }

    /// Parse, plus the lines that **had no effect** (a future settings window will show each of
    /// them on the tab it belongs to).
    static func parseDetailed(_ toml: String) -> (settings: Settings, diagnostics: [ConfigDiagnostic]) {
        var settings = Settings()
        let scan = ConfigTOML.scan(toml)
        let resolved = ConfigSchema.resolveDetailed(scan)
        for (id, value) in resolved.values {
            ConfigBindings.table[id]?(value, &settings)
        }
        // [keybinds] is not part of the registry: its key names are the action list, see
        // WMAction.
        for entry in scan.entries where entry.section == "keybinds" {
            guard let action = WMAction(rawValue: entry.key) else { continue }
            if entry.value.lowercased() == "none" {
                settings.unbound.insert(action)
            } else if let combo = KeyCombo.parse(entry.value) {
                settings.overrides[action] = combo
            }
        }
        settings.ghosttyPassthrough = scan.ghostty.joined(separator: "\n")
        return (settings, resolved.diagnostics)
    }
}

/// Registry entry -> the `Settings` field it writes. **Assignment only, no validation**: the
/// type, the range and the out-of-range behavior are all declared in `ConfigSchema` and enforced
/// in one place. If this table checked anything a second time, the two could once again drift
/// apart. `ConfigSchemaTests.testEveryKeyHasABinding` pins the two tables to each other.
enum ConfigBindings {
    typealias Write = (ConfigValue, inout ConfigStore.Settings) -> Void

    static let table: [String: Write] = [
        "general.language": { v, s in v.stringValue.map { s.language = $0 } },
        "general.confirm-system-quit": { v, s in v.boolValue.map { s.confirmSystemQuit = $0 } },
        "appearance.theme": { v, s in s.themeName = v.stringValue },
        "appearance.pane-opacity": { v, s in v.doubleValue.map { s.paneOpacity = $0 } },
        "appearance.active-opacity": { v, s in v.doubleValue.map { s.activeOpacity = $0 } },
        "appearance.bar-opacity": { v, s in v.doubleValue.map { s.barOpacity = $0 } },
        "appearance.divider-opacity": { v, s in v.doubleValue.map { s.dividerOpacity = $0 } },
        "appearance.inactive-blur": { v, s in v.doubleValue.map { s.inactiveBlur = $0 } },
        "appearance.overlay-blur": { v, s in v.doubleValue.map { s.overlayBlur = $0 } },
        "appearance.pane-padding": { v, s in v.intValue.map { s.panePadding = $0 } },
        "appearance.pane-gap": { v, s in v.intValue.map { s.paneGap = $0 } },
        "appearance.pane-title": { v, s in v.boolValue.map { s.paneTitle = $0 } },
        "appearance.workspace-title": { v, s in v.boolValue.map { s.workspaceTitle = $0 } },
        "appearance.swap-animation-duration": { v, s in v.doubleValue.map { s.swapAnimationDuration = $0 } },
        "workspace.workspaces": { v, s in v.intValue.map { s.workspaces = $0 } },
        "workspace.visible-columns": { v, s in s.visibleColumns = v.intValue },
        "terminal.file-manager-command": { v, s in v.stringValue.map { s.fileManagerCommand = $0 } },
        "terminal.watch-ghostty-config": { v, s in v.boolValue.map { s.watchGhosttyConfig = $0 } },
        "terminal.zmodem": { v, s in v.boolValue.map { s.zmodem = $0 } },
        "browser.home": { v, s in v.stringValue.map { s.browserHome = $0 } },
        "browser.search": { v, s in v.stringValue.map { s.browserSearch = $0 } },
        "browser.user-agent": { v, s in v.stringValue.map { s.browserUserAgent = $0 } },
        "browser.inspectable": { v, s in v.boolValue.map { s.browserInspectable = $0 } },
        "browser.tab-bar": { v, s in v.stringValue.map { s.browserTabBar = $0 } },
        "browser.tab-width": { v, s in v.intValue.map { s.browserTabWidth = $0 } },
        "browser.tab-min-width": { v, s in v.intValue.map { s.browserTabMinWidth = $0 } },
        "browser.extensions": { v, s in v.boolValue.map { s.browserExtensions = $0 } },
        "browser.download-dir": { v, s in v.stringValue.map { s.browserDownloadDir = $0 } },
        "browser.link-opener": { v, s in v.stringValue.map { s.linkOpener = $0 } },
        "control.socket": { v, s in v.boolValue.map { s.controlSocket = $0 } },
        "control.mcp": { v, s in v.boolValue.map { s.controlMCP = $0 } },
        "control.mode": { v, s in v.stringValue.map { s.controlMode = $0 } },
        "control.expose-browser": { v, s in v.stringValue.map { s.controlExposeBrowser = $0 } },
        "control.send-text": { v, s in v.boolValue.map { s.controlSendText = $0 } },
        "control.capture-text": { v, s in v.boolValue.map { s.controlCaptureText = $0 } },
        "notifications.system": { v, s in v.stringValue.map { s.notificationsSystem = $0 } },
        "notifications.system-body": { v, s in v.stringValue.map { s.notificationsSystemBody = $0 } },
        "notifications.dock-badge": { v, s in v.boolValue.map { s.notificationsDockBadge = $0 } },
        "notifications.pane-mark": { v, s in v.boolValue.map { s.notificationsPaneMark = $0 } },
        "notifications.workspace-count": { v, s in v.boolValue.map { s.notificationsWorkspaceCount = $0 } },
        "notifications.bell": { v, s in v.stringValue.map { s.notificationsBell = $0 } },
        "notifications.command-finished": { v, s in v.stringValue.map { s.notificationsCommandFinished = $0 } },
        "notifications.done": { v, s in v.boolValue.map { s.notificationsDone = $0 } },
        "notifications.diagnostic-log": { v, s in v.boolValue.map { s.notificationsDiagnosticLog = $0 } },
        "agents.detect": { v, s in v.boolValue.map { s.agentsDetect = $0 } },
        "agents.enabled": { v, s in v.stringsValue.map { s.agentsEnabled = $0 } },
        "agents.hook-detail": { v, s in v.stringValue.map { s.agentsHookDetail = $0 } },
        "agents.auto-install-hooks": { v, s in v.stringValue.map { s.agentsAutoInstallHooks = $0 } },
        "agents.info-strip": { v, s in v.boolValue.map { s.agentsInfoStrip = $0 } },
        "agents.strip-height": { v, s in v.intValue.map { s.agentsStripHeight = $0 } },
        "agents.strip-font-size": { v, s in v.intValue.map { s.agentsStripFontSize = $0 } },
        "agents.strip-background": { v, s in v.stringValue.map { s.agentsStripBackground = $0 } },
        "agents.strip-attention": { v, s in v.stringValue.map { s.agentsStripAttention = $0 } },
        "agents.strip-text": { v, s in v.stringValue.map { s.agentsStripText = $0 } },
        "agents.program-status": { v, s in v.boolValue.map { s.programStatus = $0 } },
        "updates.check": { v, s in v.boolValue.map { s.updatesCheck = $0 } },
        "updates.install": { v, s in v.boolValue.map { s.updatesInstall = $0 } },
        "restore.content": { v, s in v.boolValue.map { s.restoreContent = $0 } },
        "restore.lines": { v, s in v.intValue.map { s.restoreLines = $0 } },
        "restore.encrypt": { v, s in v.boolValue.map { s.restoreEncrypt = $0 } },
        "restore.agent-resume": { v, s in v.boolValue.map { s.restoreAgentResume = $0 } },
    ]
}

extension KeyCombo {
    /// Parse the "cmd+shift+left" form (the [keybinds] value format from spec §4.7).
    static func parse(_ text: String) -> KeyCombo? {
        var flags: NSEvent.ModifierFlags = []
        var key: String?
        for part in text.lowercased().split(separator: "+").map(String.init) {
            switch part {
            case "cmd", "command", "super": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "alt", "option", "opt": flags.insert(.option)
            case "ctrl", "control": flags.insert(.control)
            default: key = part
            }
        }
        guard let key, !key.isEmpty else { return nil }
        return KeyCombo(key: key, flags)
    }
}

/// Directory-level file watching, which also catches the atomic replace an editor does on save,
/// and hot reloads from it.
final class ConfigWatcher {
    private var source: DispatchSourceFileSystemObject?
    private let fd: Int32

    init?(directory: URL, onChange: @escaping () -> Void) {
        fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write], queue: .main)
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { [fd] in close(fd) }
        source.resume()
        self.source = source
    }

    deinit { source?.cancel() }
}

/// **Watches the user's Ghostty config files** (`[terminal] watch-ghostty-config`), so a saved
/// `~/.config/ghostty/config` takes effect without Cmd+Shift+, or a restart.
///
/// It watches the *directories* of every path libghostty would read
/// (`GhosttyDefaultConfig.userConfigCandidates`), for the same reason `ConfigWatcher` does: an
/// editor that saves by atomic replace never writes to the old file. A directory that does not
/// exist yet is covered by watching its nearest existing parent, and the set is rebuilt after
/// every event, so creating `~/.config/ghostty/` and then the file in it is caught too (the
/// fallback config then steps aside on the very next reload).
///
/// Reloads only when the **content** of the files the engine would load changed: a save fires
/// several events, and a directory event also fires for unrelated files next to the config.
final class GhosttyConfigWatcher {
    private var sources: [DispatchSourceFileSystemObject] = []
    private var lastSnapshot: String
    private let onChange: () -> Void
    private let snapshot: () -> String
    private let directories: () -> [URL]
    private var pending = false

    /// What the engine would load right now, in load order: the path and content of each user
    /// file. A change in either (a file appearing, disappearing or being edited) is a change.
    static func currentSnapshot() -> String {
        GhosttyDefaultConfig.userConfigFiles().map { url in
            url.path + "\n" + ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        }.joined(separator: "\n\u{0}\n")
    }

    /// The directories to watch: each candidate's own directory, or its nearest existing parent.
    static func watchedDirectories() -> [URL] {
        let fm = FileManager.default
        var seen = Set<String>()
        var out: [URL] = []
        for file in GhosttyDefaultConfig.userConfigCandidates() {
            var dir = file.deletingLastPathComponent()
            var isDir: ObjCBool = false
            while !(fm.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue),
                  dir.pathComponents.count > 1 {
                dir = dir.deletingLastPathComponent()
            }
            if seen.insert(dir.path).inserted { out.append(dir) }
        }
        return out
    }

    init(snapshot: @escaping () -> String = GhosttyConfigWatcher.currentSnapshot,
         directories: @escaping () -> [URL] = GhosttyConfigWatcher.watchedDirectories,
         onChange: @escaping () -> Void) {
        self.snapshot = snapshot
        self.directories = directories
        self.onChange = onChange
        lastSnapshot = snapshot()
        rewatch()
    }

    deinit { for source in sources { source.cancel() } }

    private func rewatch() {
        for source in sources { source.cancel() }
        sources = directories().compactMap { dir in
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            source.setEventHandler { [weak self] in self?.scheduleCheck() }
            source.setCancelHandler { close(fd) }
            source.resume()
            return source
        }
    }

    /// One check per burst: an atomic save is a create, a rename and a delete in quick succession.
    private func scheduleCheck() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.pending = false
            self.check()
        }
    }

    /// Reload when the content changed. Public for the tests, which drive it without waiting on
    /// the file system.
    func check() {
        rewatch()   // a directory may have appeared (or gone) since the last event
        let now = snapshot()
        guard now != lastSnapshot else { return }
        lastSnapshot = now
        onChange()
    }
}
