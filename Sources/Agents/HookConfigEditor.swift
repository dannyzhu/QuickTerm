import Foundation

/// **The JSON editor** (plan §2.6): the only code in QuickTerm that writes into another program's
/// configuration file.
///
/// Everything here follows from one sentence — *we are a guest in that file*:
///
/// - **read, edit, write back**; never regenerate. Every key, every value and every hook entry the
///   user wrote themselves survives, including their own entry in the same event group as ours.
/// - **the top level must be an object.** A file holding an array, a string, or nothing that
///   parses is refused with `bad_request` and *not one byte is written* — an agent's settings file
///   that we cannot read is a file we must not replace.
/// - **our entries are the ones carrying the marker** (`HookScript.isOurs`), so uninstall takes
///   away exactly what install put there and nothing else.
/// - **the write is atomic and preserves the file's mode**; a config file that is itself a symlink
///   is followed to its destination, because dotfiles repositories symlink `settings.json` and an
///   atomic rename onto the link would quietly replace the link with a plain file.
/// - **no backup file.** `hooks uninstall` is the revert, and a `settings.json.bak` left in a
///   directory another program scans is its own kind of damage.
struct HookConfigEditor {
    /// The file as the user names it (the symlink, when it is one).
    let url: URL
    let shape: HookConfigShape
    /// Our command string — `'<script>' <agent id>` — the thing written and the thing matched.
    let command: String

    static let writeOptions: JSONSerialization.WritingOptions =
        [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

    /// First line of QuickTerm's standalone Pi Coding Agent extension file. Files without this
    /// header are treated as user-authored and never overwritten.
    static let piExtensionHeader = "// quickterm-pi-extension v1"

    /// Escape a string as a double-quoted JS/TS string literal without escaping `/`.
    static func jsStringLiteral(_ raw: String) -> String {
        var out = "\""
        for ch in raw {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        out += "\""
        return out
    }

    /// Deterministic standalone Pi extension that reports the persisted TUI `session_id` to
    /// QuickTerm's hook script without affecting live OSC 7501 status reporting.
    static func piExtensionSource(command: String) -> String {
        let parsed = HookScript.parseCommand(command)
        let scriptPath = parsed?.scriptPath ?? command
        let agentID = parsed?.agent ?? "pi"
        return """
        \(piExtensionHeader)
        // Installed by QuickTerm. Reports the active TUI session id to the QuickTerm pane it runs in.
        // @ts-nocheck

        import { spawn } from "node:child_process";
        import { existsSync } from "node:fs";

        const SCRIPT_PATH = \(jsStringLiteral(scriptPath));
        const AGENT_ID = \(jsStringLiteral(agentID));

        function hasQuickTermEnv(): boolean {
          return Boolean(
            process.env.QUICKTERM_SOCKET &&
            process.env.QUICKTERM_PANE &&
            process.env.QUICKTERM_PANE_TOKEN,
          );
        }

        function sendEvent(payload: Record<string, string>): void {
          try {
            const child = spawn("/bin/sh", [SCRIPT_PATH, AGENT_ID], {
              stdio: ["pipe", "ignore", "ignore"],
            });
            child.on("error", () => {});
            child.stdin?.on("error", () => {});
            child.stdin?.end(JSON.stringify(payload));
            child.unref();
          } catch {
            // Never disrupt a turn in pi.
          }
        }

        export default function (pi) {
          if (!hasQuickTermEnv()) return;

          let rootSession = false;
          let lastReportedSessionId: string | undefined;

          function syncSession(ctx: any, clearWhenUnpersisted: boolean): void {
            if (!rootSession) return;
            try {
              const persisted = ctx?.sessionManager?.isPersisted?.() !== false;
              const file = ctx?.sessionManager?.getSessionFile?.();
              const hasFile = persisted && typeof file === "string" && file.length > 0 && existsSync(file);
              if (!hasFile) {
                if (clearWhenUnpersisted && lastReportedSessionId !== undefined) {
                  lastReportedSessionId = undefined;
                  sendEvent({ hook_event_name: "session_start", status: "clear" });
                }
                return;
              }
              const id = ctx?.sessionManager?.getSessionId?.();
              if (typeof id !== "string" || id.length === 0 || id === lastReportedSessionId) return;
              lastReportedSessionId = id;
              sendEvent({ hook_event_name: "session_start", session_id: id });
            } catch {
              // Never disrupt a turn in pi.
            }
          }

          pi.on("session_start", (_event, ctx) => {
            if (ctx?.mode !== "tui") return;
            rootSession = true;
            syncSession(ctx, true);
          });

          pi.on("message_start", (_event, ctx) => {
            syncSession(ctx, false);
          });

          pi.on("agent_settled", (_event, ctx) => {
            syncSession(ctx, false);
          });
        }

        """
    }

    // MARK: Reading

    /// The file's top-level object, or nil when the file does not exist yet.
    func read() throws -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        // An empty file is a file somebody's editor has just created: treat it as "no hooks yet"
        // rather than as corruption, because refusing it would leave the user with no way forward
        // except deleting a file they can see is empty.
        if data.isEmpty { return [:] }
        if shape.layout == .piExtension {
            guard let text = String(data: data, encoding: .utf8),
                  text.hasPrefix(Self.piExtensionHeader) else {
                throw ControlErrorBody(
                    .badRequest, "\(url.path) was not written by QuickTerm, so QuickTerm will not edit it",
                    hint: "Fix or move the file and run quickterm hooks install again — nothing was written.")
            }
            return HookScript.isOurs(command: text) ? ["events": ["session_start"], "text": text] : [:]
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: data),
              let object = parsed as? [String: Any] else {
            throw ControlErrorBody(
                .badRequest, "\(url.path) is not a JSON object, so QuickTerm will not edit it",
                hint: "Fix or move the file and run quickterm hooks install again — nothing was written.")
        }
        switch shape.layout {
        case .flat:
            // A flat file whose `hooks` is not a list is not the shape we know how to edit, and
            // replacing it with one would throw the user's hooks away.
            if let hooks = object["hooks"], !(hooks is [Any]) {
                throw ControlErrorBody(
                    .badRequest, "\(url.path) has a hooks value that is not a list, so QuickTerm will not edit it",
                    hint: "Fix or move the file and run quickterm hooks install again — nothing was written.")
            }
        case .namedBlock(let blockName):
            if let existing = object[blockName], !(existing is [String: Any]) {
                throw ControlErrorBody(
                    .badRequest, "\(url.path) has a \(blockName) value that is not an object, so QuickTerm will not edit it",
                    hint: "Fix or move the file and run quickterm hooks install again — nothing was written.")
            }
        case .eventList, .grouped:
            if let hooks = object["hooks"], !(hooks is [String: Any]) {
                throw ControlErrorBody(
                    .badRequest, "\(url.path) has a hooks value that is not an object, so QuickTerm will not edit it",
                    hint: "Fix or move the file and run quickterm hooks install again — nothing was written.")
            }
        case .piExtension:
            break
        }
        return object
    }

    /// Which hook events currently hold an entry of ours. Unordered — the caller sorts by the
    /// rule file's own order, so `hooks status` reads the way the rule file reads.
    func ownedEvents(in root: [String: Any]) -> Set<String> {
        var out: Set<String> = []
        switch shape.layout {
        case .flat:
            for entry in root["hooks"] as? [Any] ?? [] where Self.isOursFlat(entry) {
                if let trigger = (entry as? [String: Any])?["trigger"] as? String { out.insert(trigger) }
            }
            return out
        case .namedBlock:
            for (_, blockAny) in root {
                guard let block = blockAny as? [String: Any] else { continue }
                for (event, value) in block where event != "enabled" {
                    guard let items = value as? [Any] else { continue }
                    if Self.holdsOursNamedBlock(items) { out.insert(event) }
                }
            }
            return out
        case .eventList:
            for (event, value) in root["hooks"] as? [String: Any] ?? [:] {
                if (value as? [Any] ?? []).contains(where: Self.isOurs) { out.insert(event) }
            }
            return out
        case .grouped:
            for (event, value) in root["hooks"] as? [String: Any] ?? [:] {
                for group in value as? [Any] ?? [] {
                    let entries = (group as? [String: Any])?["hooks"] as? [Any] ?? []
                    if entries.contains(where: Self.isOurs) { out.insert(event) }
                }
            }
            return out
        case .piExtension:
            return Set(root["events"] as? [String] ?? [])
        }
    }

    private static func isOurs(_ entry: Any) -> Bool {
        guard let entry = entry as? [String: Any], let command = entry["command"] as? String else { return false }
        return HookScript.isOurs(command: command)
    }

    /// A flat entry carries its command one level down, in `action.command`.
    private static func isOursFlat(_ entry: Any) -> Bool {
        guard let action = (entry as? [String: Any])?["action"] as? [String: Any],
              let command = action["command"] as? String else { return false }
        return HookScript.isOurs(command: command)
    }

    // MARK: Editing (pure: a document in, a document out)

    /// Our entries on exactly `events` and nowhere else.
    ///
    /// An event that already holds one of ours has it **replaced in place**, which is what makes a
    /// changed `hook-detail`, a moved app bundle or a second install a rewrite rather than a
    /// second copy. An event of the other tier loses ours, which is what makes
    /// `tools` -> `lifecycle` actually take the tool hooks away.
    func installing(events: [String], into root: [String: Any]) -> [String: Any] {
        switch shape.layout {
        case .flat:
            return installingFlat(events: events, into: root)
        case .namedBlock(let blockName):
            return installingNamedBlock(blockName: blockName, events: events, into: root)
        case .eventList:
            return installingEventList(events: events, into: root)
        case .piExtension:
            return ["events": events, "text": Self.piExtensionSource(command: command)]
        case .grouped:
            break
        }
        var root = root
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        let wanted = Set(events)
        let fresh = shape.entry(command: command)

        // Events of the tier keep our entry **where it already is** — a rewrite, not a second
        // copy, so the order of the user's groups never shuffles under them and `hook-detail`
        // changes do not accumulate. Events outside the tier lose ours entirely, which is what
        // makes `tools` -> `lifecycle` actually take the tool hooks away.
        for (event, value) in hooks {
            guard let groups = value as? [Any] else { continue }
            if wanted.contains(event) {
                hooks[event] = Self.replacing(groups, with: fresh)
            } else {
                let left = Self.stripped(groups)
                if left.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = left }
            }
        }
        for event in events {
            var groups = hooks[event] as? [Any] ?? []
            if !Self.holdsOurs(groups) {
                groups.append(["hooks": [fresh]] as [String: Any])
            }
            hooks[event] = groups
        }
        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }
        return root
    }

    private static func holdsOurs(_ groups: [Any]) -> Bool {
        groups.contains { group in
            ((group as? [String: Any])?["hooks"] as? [Any] ?? []).contains(where: isOurs)
        }
    }

    /// The first of our entries replaced in place; any further one dropped (a file that already
    /// held two of ours is tidied rather than grown).
    private static func replacing(_ groups: [Any], with fresh: [String: Any]) -> [Any] {
        var out: [Any] = []
        var replaced = false
        for group in groups {
            guard var group = group as? [String: Any], let entries = group["hooks"] as? [Any] else {
                out.append(group)
                continue
            }
            var left: [Any] = []
            for entry in entries {
                guard isOurs(entry) else {
                    left.append(entry)
                    continue
                }
                if !replaced {
                    left.append(fresh)
                    replaced = true
                }
            }
            if left.isEmpty { continue }
            group["hooks"] = left
            out.append(group)
        }
        return out
    }

    /// The flat form of `installing`: the same rules over one list. Our entry for a trigger of the
    /// tier is replaced where it stands, a second one for the same trigger is dropped, ours for a
    /// trigger outside the tier is dropped, and a trigger still missing is appended. Everything
    /// that is not ours keeps its place, and a `version` the file already names is left alone.
    private func installingFlat(events: [String], into root: [String: Any]) -> [String: Any] {
        var root = root
        let wanted = Set(events)
        var placed: Set<String> = []
        var out: [Any] = []
        for entry in root["hooks"] as? [Any] ?? [] {
            guard Self.isOursFlat(entry) else {
                out.append(entry)
                continue
            }
            guard let trigger = (entry as? [String: Any])?["trigger"] as? String,
                  wanted.contains(trigger), !placed.contains(trigger) else { continue }
            out.append(shape.flatEntry(command: command, trigger: trigger))
            placed.insert(trigger)
        }
        for event in events where !placed.contains(event) {
            out.append(shape.flatEntry(command: command, trigger: event))
            placed.insert(event)
        }
        root["hooks"] = out
        if root["version"] == nil, let version = shape.version { root["version"] = version }
        return root
    }

    /// The named-block form of `installing` (Antigravity's `~/.gemini/config/hooks.json`).
    ///
    /// Top-level keys are named hook blocks (`"quickterm": { "<Event>": [...] }`). Every other
    /// top-level user block is preserved (stripping only stray entries carrying our marker, and
    /// dropping a block only if it held nothing else). Inside `blockName`, non-tool events hold
    /// flat handler arrays (`[entry]`) while `PreToolUse` and `PostToolUse` hold matcher groups
    /// (`[{"matcher": "*", "hooks": [entry]}]`).
    private func installingNamedBlock(blockName: String, events: [String], into root: [String: Any]) -> [String: Any] {
        var root = root
        for (key, value) in root where key != blockName {
            guard let other = value as? [String: Any] else { continue }
            let (left, removed) = Self.strippedBlock(other)
            if removed {
                if left.isEmpty {
                    root.removeValue(forKey: key)
                } else {
                    root[key] = left
                }
            }
        }

        var block = root[blockName] as? [String: Any] ?? [:]
        let wanted = Set(events)
        let fresh = shape.entry(command: command)

        for (event, value) in block where event != "enabled" {
            guard let items = value as? [Any] else { continue }
            if wanted.contains(event) {
                block[event] = Self.isNamedBlockToolEvent(event)
                    ? Self.replacingNamedBlockTool(items, with: fresh)
                    : Self.replacingNamedBlockFlat(items, with: fresh)
            } else if Self.holdsOursNamedBlock(items) {
                let left = Self.strippedNamedBlock(items)
                if left.isEmpty {
                    block.removeValue(forKey: event)
                } else {
                    block[event] = left
                }
            }
        }
        for event in events {
            var items = block[event] as? [Any] ?? []
            if !Self.holdsOursNamedBlock(items) {
                if Self.isNamedBlockToolEvent(event) {
                    items.append(["matcher": "*", "hooks": [fresh]] as [String: Any])
                } else {
                    items.append(fresh)
                }
            }
            block[event] = items
        }
        if block.isEmpty {
            root.removeValue(forKey: blockName)
        } else {
            root[blockName] = block
        }
        return root
    }

    /// The event-list form of `installing` (Cursor CLI's `~/.cursor/hooks.json`).
    ///
    /// Each key under `hooks` holds a flat array of command entries (`hooks.<Event> -> [entry]`).
    /// For wanted events, the first of our entries is replaced in place and any duplicate of ours
    /// is dropped while all third-party entries keep their exact order; missing wanted events get
    /// our entry appended. Events outside the tier lose ours, dropping the event key if nothing
    /// remains. A top-level numeric `version` is written only when absent.
    private func installingEventList(events: [String], into root: [String: Any]) -> [String: Any] {
        var root = root
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        let wanted = Set(events)
        let fresh = shape.entry(command: command)

        for (event, value) in hooks {
            guard let items = value as? [Any] else { continue }
            if wanted.contains(event) {
                hooks[event] = Self.replacingEventList(items, with: fresh)
            } else {
                let left = items.filter { !Self.isOurs($0) }
                if left.isEmpty {
                    hooks.removeValue(forKey: event)
                } else {
                    hooks[event] = left
                }
            }
        }
        for event in events {
            var items = hooks[event] as? [Any] ?? []
            if !items.contains(where: Self.isOurs) {
                items.append(fresh)
            }
            hooks[event] = items
        }
        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }
        if root["version"] == nil, let version = shape.numericVersion {
            root["version"] = version
        }
        return root
    }

    private static func replacingEventList(_ items: [Any], with fresh: [String: Any]) -> [Any] {
        var out: [Any] = []
        var replaced = false
        for item in items {
            guard isOurs(item) else {
                out.append(item)
                continue
            }
            if !replaced {
                out.append(fresh)
                replaced = true
            }
        }
        return out
    }

    /// Ours removed from every event; the user's own entries, groups and events untouched.
    func uninstalling(from root: [String: Any]) -> [String: Any] {
        switch shape.layout {
        case .flat:
            var root = root
            guard let hooks = root["hooks"] as? [Any] else { return root }
            root["hooks"] = hooks.filter { !Self.isOursFlat($0) }
            return root
        case .namedBlock:
            var root = root
            for (key, value) in root {
                guard let block = value as? [String: Any] else { continue }
                let (left, removed) = Self.strippedBlock(block)
                if removed {
                    if left.isEmpty {
                        root.removeValue(forKey: key)
                    } else {
                        root[key] = left
                    }
                }
            }
            return root
        case .eventList:
            var root = root
            guard var hooks = root["hooks"] as? [String: Any] else { return root }
            for (event, value) in hooks {
                guard let items = value as? [Any] else { continue }
                let left = items.filter { !Self.isOurs($0) }
                if left.isEmpty {
                    hooks.removeValue(forKey: event)
                } else {
                    hooks[event] = left
                }
            }
            if hooks.isEmpty {
                root.removeValue(forKey: "hooks")
            } else {
                root["hooks"] = hooks
            }
            return root
        case .grouped:
            var root = root
            guard var hooks = root["hooks"] as? [String: Any] else { return root }
            for (event, value) in hooks {
                guard let groups = value as? [Any] else { continue }
                let left = Self.stripped(groups)
                if left.isEmpty {
                    hooks.removeValue(forKey: event)
                } else {
                    hooks[event] = left
                }
            }
            if hooks.isEmpty {
                root.removeValue(forKey: "hooks")
            } else {
                root["hooks"] = hooks
            }
            return root
        case .piExtension:
            return [:]
        }
    }

    private static func isNamedBlockToolEvent(_ event: String) -> Bool {
        event == "PreToolUse" || event == "PostToolUse"
    }

    private static func holdsOursNamedBlock(_ items: [Any]) -> Bool {
        items.contains { item in
            if isOurs(item) { return true }
            return ((item as? [String: Any])?["hooks"] as? [Any] ?? []).contains(where: isOurs)
        }
    }

    private static func replacingNamedBlockFlat(_ items: [Any], with fresh: [String: Any]) -> [Any] {
        var out: [Any] = []
        var replaced = false
        for item in items {
            if isOurs(item) {
                if !replaced {
                    out.append(fresh)
                    replaced = true
                }
                continue
            }
            if var group = item as? [String: Any], let entries = group["hooks"] as? [Any] {
                let left = entries.filter { !isOurs($0) }
                if left.count == entries.count {
                    out.append(group)
                } else if !left.isEmpty {
                    group["hooks"] = left
                    out.append(group)
                }
                continue
            }
            out.append(item)
        }
        return out
    }

    private static func replacingNamedBlockTool(_ items: [Any], with fresh: [String: Any]) -> [Any] {
        var out: [Any] = []
        var replaced = false
        for item in items {
            if isOurs(item) { continue }
            guard var group = item as? [String: Any], let entries = group["hooks"] as? [Any],
                  entries.contains(where: isOurs) else {
                out.append(item)
                continue
            }
            var left: [Any] = []
            for entry in entries {
                guard isOurs(entry) else {
                    left.append(entry)
                    continue
                }
                if !replaced {
                    left.append(fresh)
                    replaced = true
                }
            }
            if left.isEmpty { continue }
            group["hooks"] = left
            out.append(group)
        }
        return out
    }

    private static func strippedNamedBlock(_ items: [Any]) -> [Any] {
        var out: [Any] = []
        for item in items {
            if isOurs(item) { continue }
            guard var group = item as? [String: Any], let entries = group["hooks"] as? [Any],
                  entries.contains(where: isOurs) else {
                out.append(item)
                continue
            }
            let left = entries.filter { !isOurs($0) }
            if !left.isEmpty {
                group["hooks"] = left
                out.append(group)
            }
        }
        return out
    }

    private static func strippedBlock(_ block: [String: Any]) -> (block: [String: Any], removedAny: Bool) {
        var block = block
        var removedAny = false
        for (event, value) in block where event != "enabled" {
            guard let items = value as? [Any], holdsOursNamedBlock(items) else { continue }
            removedAny = true
            let left = strippedNamedBlock(items)
            if left.isEmpty {
                block.removeValue(forKey: event)
            } else {
                block[event] = left
            }
        }
        return (block, removedAny)
    }

    /// One event's groups with our entries taken out, and any group that held nothing but ours
    /// dropped. A group of the user's own that also held one of ours keeps everything else it had
    /// — matcher included.
    private static func stripped(_ groups: [Any]) -> [Any] {
        var out: [Any] = []
        for group in groups {
            guard var group = group as? [String: Any], let entries = group["hooks"] as? [Any] else {
                out.append(group)
                continue
            }
            let left = entries.filter { !isOurs($0) }
            if left.count == entries.count {
                out.append(group)
            } else if !left.isEmpty {
                group["hooks"] = left
                out.append(group)
            }
            // else: the group held only ours — drop it rather than leave `{"hooks": []}` behind.
        }
        return out
    }

    /// After `uninstalling`, should the file go rather than be written back? Only for standalone
    /// files QuickTerm creates in a `hooks/` directory (kiro-cli's
    /// `~/.kiro/hooks/quickterm-agent-state.json` and Grok's
    /// `~/.grok/hooks/quickterm-agent-state.json`), and only when the file holds nothing at all
    /// any more: no hook entry and no top-level key besides `version` and `hooks`. A file that
    /// still holds anything that is not ours is written back instead, never deleted.
    func isLeftEmpty(_ root: [String: Any]) -> Bool {
        guard shape.standalone else { return false }
        if let hooks = root["hooks"] {
            if let list = hooks as? [Any] {
                guard list.isEmpty else { return false }
            } else if let dict = hooks as? [String: Any] {
                guard dict.isEmpty else { return false }
            } else {
                return false
            }
        }
        return Set(root.keys).isSubset(of: ["version", "hooks"])
    }

    /// Delete the file. A config path that is a symlink is never removed here: the link (and the
    /// file it names, which may live in a dotfiles repository) belongs to the user, so the caller
    /// writes the emptied document through it instead. Returns false when nothing was removed.
    @discardableResult
    func remove() throws -> Bool {
        guard !HookScript.isSymlink(url.path) else { return false }
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw ControlErrorBody(.failed, "Could not remove \(url.path) (\(error.localizedDescription))")
        }
        return true
    }

    // MARK: Writing

    /// Serialize `root` in this editor's file format (UTF-8 TypeScript for `.piExtension`,
    /// pretty-printed JSON for all other shapes).
    func serialize(_ root: [String: Any]) throws -> Data {
        if shape.layout == .piExtension {
            return Data(((root["text"] as? String) ?? "").utf8)
        }
        return try Self.serialize(root)
    }

    static func serialize(_ root: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: root, options: writeOptions)
        // A settings file is a text file people open in an editor: end it with a newline.
        if data.last != 0x0A { data.append(0x0A) }
        return data
    }

    /// Write `data` over the file: same directory, `rename(2)`, original mode preserved.
    ///
    /// Returns false when the bytes on disk are already exactly these — which is how "install
    /// twice changes nothing" becomes a property of the file rather than a promise of the caller.
    @discardableResult
    func write(_ data: Data) throws -> Bool {
        let manager = FileManager.default
        let target = Self.resolvingLink(url)
        if let existing = manager.contents(atPath: target.path), existing == data { return false }

        let directory = target.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let mode = (try? manager.attributesOfItem(atPath: target.path))?[.posixPermissions] as? Int
        let temp = directory.appendingPathComponent(".quickterm-hooks.\(UUID().uuidString).tmp")
        try data.write(to: temp, options: .atomic)
        try manager.setAttributes([.posixPermissions: mode ?? 0o644], ofItemAtPath: temp.path)
        guard rename(temp.path, target.path) == 0 else {
            try? manager.removeItem(at: temp)
            throw ControlErrorBody(.failed, "Could not write \(target.path) (errno \(errno))")
        }
        return true
    }

    /// Follow the file's own symlink (bounded, so a link that points at itself is not a hang).
    /// Only the **file** is followed; the hook script refuses to be written through a link at all
    /// (`HookScript.write`), because that one is executed rather than read.
    static func resolvingLink(_ url: URL) -> URL {
        var current = url
        for _ in 0..<8 {
            guard let destination = try? FileManager.default
                .destinationOfSymbolicLink(atPath: current.path) else { return current }
            current = URL(fileURLWithPath: destination,
                          relativeTo: current.deletingLastPathComponent()).standardizedFileURL
        }
        return current
    }
}
