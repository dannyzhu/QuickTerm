import Foundation

/// **The shapes of "a hook entry"** (plan §2.6).
///
/// Claude Code, Codex, Gemini and Grok keep hooks in the same overall structure — `hooks.<Event>`
/// is an array of *matcher groups*, each group holding a `hooks` array of entries — and differ
/// only in the details of one entry (and Grok writes a standalone file under `~/.grok/hooks/`).
/// Cursor CLI keeps flat handler arrays under `hooks.<Event>` alongside a top-level integer
/// `"version": 1`. kiro-cli (V3 engine) keeps a **flat** list instead: a standalone file in
/// `~/.kiro/hooks/` holding `{"version": "v1", "hooks": [{name, trigger, action, timeout}]}`, one
/// entry per trigger. Antigravity keeps top-level **named blocks** in
/// `~/.gemini/config/hooks.json` (`{"quickterm": {"<Event>": [...]}}`), with flat handler arrays
/// for lifecycle events and matcher groups for tool events. Those differences are data, kept here,
/// so that another agent is a rule file plus one case, and a correction to Codex's key set is one
/// value changed rather than a branch hunted through an editor.
///
/// Written **without a matcher** for grouped/eventList/flat layouts, always: a matcher would mean
/// "only for these tools", and the whole point of a state hook is to hear about all of them.
struct HookConfigShape: Equatable {
    enum Layout: Equatable {
        /// `hooks.<Event>` -> `[{matcher?, hooks: [entry]}]` (Claude Code, Codex, Gemini, Grok).
        case grouped
        /// `hooks.<Event>` -> `[entry]`, flat handler array per event key (Cursor CLI).
        case eventList
        /// `hooks` -> `[{name, trigger: <Event>, action: {type, command}, timeout}]` (kiro-cli).
        case flat
        /// `<blockName>.<Event>` -> `[entry]` or `[{matcher, hooks: [entry]}]` for tool events (Antigravity).
        case namedBlock(String)
        /// Standalone TypeScript extension in `~/.pi/agent/extensions/` (Pi Coding Agent).
        case piExtension
    }

    var layout: Layout = .grouped
    /// The flat file's top-level string `version`, written when the file does not name one yet.
    var version: String?
    /// Top-level integer `version` (Cursor CLI's `"version": 1`), written when the file does not
    /// name one yet.
    var numericVersion: Int? = nil
    /// True for standalone files QuickTerm creates in a `hooks/` directory (kiro-cli, Grok),
    /// which uninstall removes when nothing else remains in them.
    var standalone: Bool = false
    /// Claude Code's `async: true` — the agent does not wait for our process at all. Neither Codex
    /// nor Gemini documents the key, and an unknown key can fail a settings file's validation, so
    /// it is written for Claude Code alone.
    var isAsync: Bool
    /// Gemini's and kiro-cli's schemas document a `name` on a hook object; Claude Code's, Codex's,
    /// Cursor's, Grok's and Antigravity's do not.
    var entryName: String?
    /// Claude Code, Codex, Cursor, Grok, Antigravity and kiro-cli count seconds; Gemini counts
    /// milliseconds. Same five seconds.
    var timeout: Int

    static func of(_ shape: AgentRules.Shape) -> HookConfigShape {
        switch shape {
        case .antigravity:
            return HookConfigShape(layout: .namedBlock("quickterm"), isAsync: false, entryName: nil, timeout: 5)
        case .claude: return HookConfigShape(isAsync: true, entryName: nil, timeout: 5)
        case .codex: return HookConfigShape(isAsync: false, entryName: nil, timeout: 5)
        case .cursor:
            return HookConfigShape(layout: .eventList, numericVersion: 1, isAsync: false, entryName: nil,
                                   timeout: 5)
        case .gemini: return HookConfigShape(isAsync: false, entryName: "quickterm", timeout: 5000)
        case .grok:
            return HookConfigShape(layout: .grouped, standalone: true, isAsync: false, entryName: nil,
                                   timeout: 5)
        case .kiro:
            return HookConfigShape(layout: .flat, version: "v1", standalone: true, isAsync: false,
                                   entryName: "quickterm", timeout: 5)
        case .pi:
            return HookConfigShape(layout: .piExtension, standalone: true, isAsync: false,
                                   entryName: nil, timeout: 5)
        }
    }

    /// One entry: the object that lives inside a group's `hooks` array.
    func entry(command: String) -> [String: Any] {
        var entry: [String: Any] = ["type": "command", "command": command, "timeout": timeout]
        if isAsync { entry["async"] = true }
        if let entryName { entry["name"] = entryName }
        return entry
    }

    /// One flat entry (kiro-cli): the trigger is part of the entry, and the command sits inside an
    /// `action` object. Our entries are found by `action.command`, with the same marker.
    func flatEntry(command: String, trigger: String) -> [String: Any] {
        var entry: [String: Any] = ["trigger": trigger, "timeout": timeout,
                                    "action": ["type": "command", "command": command] as [String: Any]]
        if let entryName { entry["name"] = entryName }
        return entry
    }
}
