import Darwin
import Foundation
import SQLite3

/// Resolves an agent pane's human-readable conversation/session title from either its live
/// terminal OSC 0/2 title or lightweight local session metadata (for agents that do not publish
/// conversation names via OSC 0/2).
enum AgentSessionTitle {
    private static let placeholderTitle = "\u{1F47B}" // ghost emoji default title

    private static let genericShellNames: Set<String> = [
        "zsh", "-zsh", "bash", "-bash", "fish", "-fish", "sh", "-sh", "nu", "pwsh", "tmux"
    ]

    private static let cliSubcommands: Set<String> = [
        "resume", "chat", "exec", "run", "mcp", "acp", "conversations", "login", "auth"
    ]

    private static let posixRootPrefixes: [String] = [
        "/Users/", "/home/", "/var/", "/private/", "/tmp/", "/opt/",
        "/etc/", "/usr/", "/Library/", "/Applications/", "/Volumes/", "/System/", "/nix/"
    ]

    private static let decorativePrefixScalars: Set<Unicode.Scalar> = [
        "\u{2733}", // eight spoked asterisk
        "\u{2726}", // black four pointed star
        "\u{2727}", // white four pointed star
        "\u{25C7}", // white diamond
        "\u{25C6}", // black diamond
        "\u{25CF}", // black circle
        "\u{25CB}", // white circle
        "\u{25D0}", // circle with left half black
        "\u{25D3}", // circle with upper half black
        "\u{25D1}", // circle with right half black
        "\u{25D2}", // circle with lower half black
        "\u{25CC}", // dotted circle
        "\u{2713}", // check mark
        "\u{2717}", // ballot x
        "\u{25B8}", // black right-pointing small triangle
        "\u{25BE}", // black down-pointing small triangle
        "\u{2022}", // bullet
        "*"
    ]

    private static let maxAnnotationFileBytes = 65_536

    // MARK: - Sanitization and OSC 0/2 extraction

    /// Cleans a candidate session title and rejects empty strings, the default ghost placeholder,
    /// and bare agent/process names.
    static func nonGeneric(_ raw: String?, agentName: String,
                           processNames: [String] = []) -> String? {
        guard let raw else { return nil }
        let cleaned = ProgramStatusReport.displayText(raw)
        guard !cleaned.isEmpty, cleaned != placeholderTitle else { return nil }
        if cleaned.caseInsensitiveCompare(agentName) == .orderedSame { return nil }
        if processNames.contains(where: { cleaned.caseInsensitiveCompare($0) == .orderedSame }) {
            return nil
        }
        return cleaned
    }

    /// Extracts a conversation/session title from a terminal's OSC 0/2 title while filtering out
    /// shell prompts, paths, bare shell names, and bare agent/process names.
    static func fromTerminalTitle(_ raw: String?, agentName: String,
                                  processNames: [String] = [],
                                  cwd: String? = nil) -> String? {
        guard let raw else { return nil }
        let cleaned = ProgramStatusReport.displayText(raw)
        guard !cleaned.isEmpty, cleaned != placeholderTitle else { return nil }

        let stripped: String
        switch extractPiOrOMPTitle(cleaned, cwd: cwd) {
        case .generic:
            return nil
        case .title(let extracted):
            stripped = extracted
        case .notMatched:
            stripped = stripLeadingDecorativeGlyph(cleaned)
        }

        guard let candidate = nonGeneric(stripped, agentName: agentName,
                                         processNames: processNames) else {
            return nil
        }

        if genericShellNames.contains(candidate.lowercased()) { return nil }
        if hasUserHostPrefix(candidate) { return nil }
        if matchesWorkingDirectory(candidate, cwd: cwd) { return nil }
        if isGenericPathTitle(candidate) { return nil }
        if isAgentCommandInvocation(candidate, processNames: processNames) { return nil }

        return candidate
    }

    private enum PiTitleResult {
        case notMatched
        case generic
        case title(String)
    }

    /// Normalizes `pi` (`"\u{03C0} - <sessionName> - <cwdBasename>"` / `"\u{03C0} - <cwdBasename>"`)
    /// and `omp` (`"\u{03C0}: <label>"`, `"\u{03C0} > <label>"`, `"\u{03C0} : <label>"`,
    /// `"\u{03C0} ! <label>"`, `"\u{03C0} <braille> <label>"`) OSC 0/2 titles.
    private static func extractPiOrOMPTitle(_ text: String, cwd: String?) -> PiTitleResult {
        let cwdBasename: String? = {
            guard let cwd, !cwd.isEmpty else { return nil }
            let base = (cwd as NSString).lastPathComponent
            return base.isEmpty ? nil : base
        }()

        // `pi` format: "\u{03C0} - <cwdBasename>" (unnamed) or
        // "\u{03C0} - <sessionName> - <cwdBasename>" (named).
        let piPrefix = "\u{03C0} - "
        if text.hasPrefix(piPrefix) {
            var rest = String(text.dropFirst(piPrefix.count)).trimmingCharacters(in: .whitespaces)
            if let base = cwdBasename {
                if rest == base { return .generic }
                let suffix = " - " + base
                if rest.hasSuffix(suffix) {
                    rest = String(rest.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                }
            }
            return rest.isEmpty ? .generic : .title(rest)
        }

        // `omp` format: "\u{03C0}: <label>" or "\u{03C0} [<indicator>] <label>" where <indicator>
        // is ">", ":", "!", or a braille spinner scalar (0x2800...0x28FF).
        let scalars = text.unicodeScalars
        guard let first = scalars.first, first == "\u{03C0}" else { return .notMatched }
        var idx = scalars.index(after: scalars.startIndex)
        guard idx < scalars.endIndex else { return .notMatched }

        var rawLabel: String?
        if scalars[idx] == ":" {
            idx = scalars.index(after: idx)
            if idx < scalars.endIndex, scalars[idx].properties.isWhitespace {
                while idx < scalars.endIndex, scalars[idx].properties.isWhitespace {
                    idx = scalars.index(after: idx)
                }
                rawLabel = String(scalars[idx...])
            }
        } else if scalars[idx].properties.isWhitespace {
            while idx < scalars.endIndex, scalars[idx].properties.isWhitespace {
                idx = scalars.index(after: idx)
            }
            if idx < scalars.endIndex {
                let indicator = scalars[idx]
                let isStateIndicator = indicator == ">" || indicator == ":" || indicator == "!"
                    || (0x2800...0x28FF).contains(indicator.value)
                if isStateIndicator {
                    let afterIndicator = scalars.index(after: idx)
                    if afterIndicator < scalars.endIndex, scalars[afterIndicator].properties.isWhitespace {
                        var next = afterIndicator
                        while next < scalars.endIndex, scalars[next].properties.isWhitespace {
                            next = scalars.index(after: next)
                        }
                        idx = next
                    }
                }
                rawLabel = String(scalars[idx...])
            }
        }

        guard let label = rawLabel?.trimmingCharacters(in: .whitespaces) else { return .notMatched }
        if label.isEmpty { return .generic }
        if let base = cwdBasename, label == base { return .generic }
        return .title(label)
    }

    /// Resolves the best session title for a pane: authoritative `status.sessionTitle` (from
    /// local session metadata or OSC 7501) first, falling back to the live terminal OSC 0/2 title.
    static func resolve(terminalTitle: String?, status: AgentStatus,
                        processNames: [String] = [], cwd: String? = nil) -> String? {
        nonGeneric(status.sessionTitle, agentName: status.name, processNames: processNames)
            ?? fromTerminalTitle(terminalTitle, agentName: status.name,
                                 processNames: processNames, cwd: cwd)
    }

    private static func isAgentCommandInvocation(_ text: String, processNames: [String]) -> Bool {
        guard !processNames.isEmpty else { return false }
        let tokens = text.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return false }

        var idx = 0
        while idx < tokens.count {
            let token = tokens[idx]
            if token == "env" {
                idx += 1
                continue
            }
            if isEnvAssignment(token) {
                idx += 1
                continue
            }
            break
        }
        guard idx < tokens.count else { return false }

        let cmdBase = (String(tokens[idx]) as NSString).lastPathComponent
        guard processNames.contains(where: { cmdBase.caseInsensitiveCompare($0) == .orderedSame }) else {
            return false
        }

        let args = tokens[(idx + 1)...]
        if args.isEmpty { return true }
        if args.contains(where: { $0.hasPrefix("-") }) { return true }
        if let firstArg = args.first, cliSubcommands.contains(firstArg.lowercased()) {
            return true
        }
        return false
    }

    private static func isEnvAssignment(_ token: Substring) -> Bool {
        guard !token.hasPrefix("-"), let eq = token.firstIndex(of: "=") else { return false }
        let name = token[..<eq]
        guard let first = name.unicodeScalars.first else { return false }
        let validStart = (0x41...0x5A).contains(first.value) || (0x61...0x7A).contains(first.value)
            || first.value == 0x5F
        guard validStart else { return false }
        return name.unicodeScalars.allSatisfy { s in
            (0x30...0x39).contains(s.value) || (0x41...0x5A).contains(s.value)
                || (0x61...0x7A).contains(s.value) || s.value == 0x5F
        }
    }

    private static func stripLeadingDecorativeGlyph(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let first = scalars.first else { return text }
        let isBraille = (0x2800...0x28FF).contains(first.value)
        guard isBraille || decorativePrefixScalars.contains(first) else { return text }

        var idx = scalars.index(after: scalars.startIndex)
        while idx < scalars.endIndex, (0xFE0E...0xFE0F).contains(scalars[idx].value) {
            idx = scalars.index(after: idx)
        }
        guard idx < scalars.endIndex, scalars[idx].properties.isWhitespace else { return text }
        while idx < scalars.endIndex, scalars[idx].properties.isWhitespace {
            idx = scalars.index(after: idx)
        }
        return String(scalars[idx...])
    }

    private static func hasUserHostPrefix(_ text: String) -> Bool {
        guard let colon = text.firstIndex(of: ":") else { return false }
        let prefix = text[..<colon]
        guard let at = prefix.firstIndex(of: "@") else { return false }
        let user = prefix[..<at]
        let host = prefix[prefix.index(after: at)...]
        guard !user.isEmpty, !host.isEmpty else { return false }
        return user.allSatisfy(isUserHostScalar) && host.allSatisfy(isUserHostScalar)
    }

    private static func isUserHostScalar(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return false
        }
        let v = scalar.value
        return (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
            || v == 0x2E || v == 0x5F || v == 0x2D
    }

    private static func matchesWorkingDirectory(_ candidate: String, cwd: String?) -> Bool {
        guard let cwd, !cwd.isEmpty else { return false }
        if candidate == cwd { return true }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if candidate == "~" && cwd == home { return true }
        if candidate.hasPrefix("~/") {
            let expanded = home + String(candidate.dropFirst())
            if expanded == cwd { return true }
        }
        return false
    }

    private static func isGenericPathTitle(_ text: String) -> Bool {
        if text == "~" || text.hasPrefix("~/") || text == "/" { return true }
        return posixRootPrefixes.contains(where: { text.hasPrefix($0) })
    }

    // MARK: - Local session metadata lookup

    @MainActor
    static func lookupActiveSessionID(agent: String, pids: [pid_t]) -> String? {
        let home = HookInstaller.homeOverride ?? FileManager.default.homeDirectoryForCurrentUser
        return lookupActiveSessionID(agent: agent, pids: pids, homeDirectory: home)
    }

    /// Discovers the live session ID of a running agent process before or without hooks:
    /// - Antigravity: inspects open vnode descriptors for `presence/<id>.lock` or `conversations/<id>.db`.
    /// - Claude Code: reads `~/.claude/sessions/<pid>.json`.
    /// - Codex: inspects open vnode descriptors for `.codex/thread-writer-locks/<id>.lock` and
    ///   `.codex/sessions/.../rollout-*-<id>.jsonl`, resolves Multi-Agent v2 sub-agents to their
    ///   root CLI parent thread, and ignores unmaterialized startup locks when Codex metadata
    ///   storage exists.
    /// - Cursor: inspects open vnode descriptors for `.cursor/chats/<hash>/<id>/store.db{,-wal}`.
    /// - Grok: reads `~/.grok/active_sessions.json` and falls back to open vnode descriptors under
    ///   `.grok/sessions/<encodedCwd>/<id>/`.
    /// - Kiro CLI: reads `~/.kiro/session-leases/<sessionID>.lease` matching `pid` or `parentPid`.
    /// - OMP: resolves the controlling TTY via `proc_bsdinfo` and reads
    ///   `~/.omp/agent/terminal-sessions/<ttyName>`.
    static func lookupActiveSessionID(agent: String, pids: [pid_t],
                                      homeDirectory: URL) -> String? {
        guard !pids.isEmpty else { return nil }
        switch agent {
        case "antigravity":
            return lookupAntigravityActiveSessionID(pids: pids, homeDirectory: homeDirectory)
        case "claude-code":
            return lookupClaudeActiveSessionID(pids: pids, homeDirectory: homeDirectory)
        case "codex":
            return lookupCodexActiveSessionID(pids: pids, homeDirectory: homeDirectory)
        case "cursor":
            return lookupCursorActiveSessionID(pids: pids, homeDirectory: homeDirectory)
        case "grok":
            return lookupGrokActiveSessionID(pids: pids, homeDirectory: homeDirectory)
        case "kiro-cli":
            return lookupKiroActiveSessionID(pids: pids, homeDirectory: homeDirectory)
        case "omp":
            return lookupOMPActiveSessionID(pids: pids, homeDirectory: homeDirectory)
        default:
            return nil
        }
    }

    private static func readRegularFileData(at url: URL) -> Data? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = attrs[.size] as? NSNumber,
              size.intValue > 0, size.intValue <= maxAnnotationFileBytes else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    private static func openVnodePaths(pid: pid_t) -> [(fd: Int32, path: String)] {
        guard pid > 0 else { return [] }
        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let vnodeSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)

        let byteCount = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard byteCount > 0 else { return [] }
        let capacity = Int(byteCount) / fdStride + 16
        var fds = Array(repeating: proc_fdinfo(), count: capacity)
        let actual = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(capacity * fdStride))
        guard actual > 0 else { return [] }
        let count = Int(actual) / fdStride

        var entries: [(fd: Int32, path: String)] = []
        for i in 0..<count where fds[i].proc_fdtype == PROX_FDTYPE_VNODE {
            var vinfo = vnode_fdinfowithpath()
            let read = proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDVNODEPATHINFO,
                                      &vinfo, vnodeSize)
            guard read == vnodeSize else { continue }
            let path = withUnsafePointer(to: &vinfo.pvip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            entries.append((fd: fds[i].proc_fd, path: path))
        }
        return entries
    }

    private static func lookupAntigravityActiveSessionID(pids: [pid_t],
                                                         homeDirectory: URL) -> String? {
        let baseURL = homeDirectory.appendingPathComponent(".gemini/antigravity-cli",
                                                           isDirectory: true)
        let presencePrefixes = directoryPrefixes(for: baseURL.appendingPathComponent("presence", isDirectory: true))
        let conversationPrefixes = directoryPrefixes(for: baseURL.appendingPathComponent("conversations", isDirectory: true))

        for pid in pids where pid > 0 {
            var lockMatches: [(fd: Int32, sessionID: String)] = []
            var dbMatches: [(fd: Int32, sessionID: String)] = []
            for entry in openVnodePaths(pid: pid) {
                if let stem = matchSessionStem(path: entry.path, prefixes: presencePrefixes, suffix: ".lock") {
                    lockMatches.append((fd: entry.fd, sessionID: stem))
                } else if let stem = matchSessionStem(path: entry.path, prefixes: conversationPrefixes, suffix: ".db") {
                    dbMatches.append((fd: entry.fd, sessionID: stem))
                }
            }
            if let newest = lockMatches.max(by: { $0.fd < $1.fd }) {
                return newest.sessionID
            }
            if let newest = dbMatches.max(by: { $0.fd < $1.fd }) {
                return newest.sessionID
            }
        }
        return nil
    }

    private enum CodexThreadInfo: Equatable {
        case root(updatedAtMs: Int64)
        case subagent(parentThreadID: String?)
        case unmaterialized
    }

    /// Normalizes a live session ID reported by a hook or launch argument. For Codex, maps
    /// Multi-Agent v2 sub-agent threads back to their root CLI parent thread (or `nil` for
    /// parentless sub-agents such as standalone review/guardian runs).
    @MainActor
    static func normalizeSessionID(agent: String, sessionID: String) -> String? {
        let home = HookInstaller.homeOverride ?? FileManager.default.homeDirectoryForCurrentUser
        return normalizeSessionID(agent: agent, sessionID: sessionID, homeDirectory: home)
    }

    static func normalizeSessionID(agent: String, sessionID: String,
                                   homeDirectory: URL) -> String? {
        guard agent == "codex", AgentResume.isValidSessionID(sessionID) else {
            return sessionID
        }
        let codexDir = homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        let dbURLs = codexStateDatabaseURLs(codexDir: codexDir)
        switch codexThreadInfo(sessionID: sessionID, dbURLs: dbURLs,
                               openRolloutPath: nil, codexDir: codexDir) {
        case .root, .unmaterialized:
            return sessionID
        case .subagent:
            return resolveCodexRootSessionID(from: sessionID, dbURLs: dbURLs,
                                             openRolloutPaths: [:], codexDir: codexDir)
        }
    }

    /// Sanitizes a session ID decoded from persisted session restore state at launch. For Codex,
    /// heals persisted sub-agent IDs to their root parent ID and drops unmaterialized blank
    /// startup UUIDs when local Codex metadata storage exists so resume falls back to `--last`.
    @MainActor
    static func sanitizeRestoredSessionID(agent: String, sessionID: String) -> String? {
        let home = HookInstaller.homeOverride ?? FileManager.default.homeDirectoryForCurrentUser
        return sanitizeRestoredSessionID(agent: agent, sessionID: sessionID, homeDirectory: home)
    }

    static func sanitizeRestoredSessionID(agent: String, sessionID: String,
                                          homeDirectory: URL) -> String? {
        guard AgentResume.isValidSessionID(sessionID) else { return nil }
        guard agent == "codex" else { return sessionID }
        let codexDir = homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        let dbURLs = codexStateDatabaseURLs(codexDir: codexDir)
        let hasMetadataStore = !dbURLs.isEmpty
            || FileManager.default.fileExists(atPath: codexDir.appendingPathComponent("sessions").path)
        switch codexThreadInfo(sessionID: sessionID, dbURLs: dbURLs,
                               openRolloutPath: nil, codexDir: codexDir) {
        case .root:
            return sessionID
        case .subagent:
            return resolveCodexRootSessionID(from: sessionID, dbURLs: dbURLs,
                                             openRolloutPaths: [:], codexDir: codexDir)
        case .unmaterialized:
            return hasMetadataStore ? nil : sessionID
        }
    }

    private static func lookupCodexActiveSessionID(pids: [pid_t],
                                                   homeDirectory: URL) -> String? {
        let codexDir = homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        let locksDir = codexDir.appendingPathComponent("thread-writer-locks", isDirectory: true)
        let lockPrefixes = directoryPrefixes(for: locksDir)
        let sessionPrefixes = directoryPrefixes(for: codexDir.appendingPathComponent("sessions", isDirectory: true))
            + directoryPrefixes(for: codexDir.appendingPathComponent("archived_sessions", isDirectory: true))
        let dbURLs = codexStateDatabaseURLs(codexDir: codexDir)
        let hasMetadataStore = !dbURLs.isEmpty
            || FileManager.default.fileExists(atPath: codexDir.appendingPathComponent("sessions").path)

        for pid in pids where pid > 0 {
            var locksByID: [String: (fd: Int32, path: String)] = [:]
            var rolloutsByID: [String: (fd: Int32, path: String)] = [:]
            for entry in openVnodePaths(pid: pid) {
                if let stem = matchSessionStem(path: entry.path, prefixes: lockPrefixes,
                                               suffix: ".lock") {
                    if let existing = locksByID[stem], existing.fd >= entry.fd { continue }
                    locksByID[stem] = (fd: entry.fd, path: entry.path)
                } else if let stem = extractCodexRolloutSessionID(path: entry.path,
                                                                  prefixes: sessionPrefixes) {
                    if let existing = rolloutsByID[stem], existing.fd >= entry.fd { continue }
                    rolloutsByID[stem] = (fd: entry.fd, path: entry.path)
                }
            }

            var candidateIDs: [String] = []
            var seenCandidates: Set<String> = []
            for id in locksByID.keys where seenCandidates.insert(id).inserted {
                candidateIDs.append(id)
            }
            for id in rolloutsByID.keys where seenCandidates.insert(id).inserted {
                candidateIDs.append(id)
            }
            guard !candidateIDs.isEmpty else { continue }

            let openRolloutPaths = rolloutsByID.mapValues(\.path)
            var rootUpdatedAtMs: [String: Int64] = [:]
            var unmaterializedIDs: [String] = []

            for candidateID in candidateIDs {
                switch codexThreadInfo(sessionID: candidateID, dbURLs: dbURLs,
                                       openRolloutPath: openRolloutPaths[candidateID],
                                       codexDir: codexDir) {
                case .root(let updatedAtMs):
                    rootUpdatedAtMs[candidateID] = max(rootUpdatedAtMs[candidateID] ?? 0, updatedAtMs)
                case .subagent:
                    if let rootID = resolveCodexRootSessionID(from: candidateID, dbURLs: dbURLs,
                                                              openRolloutPaths: openRolloutPaths,
                                                              codexDir: codexDir) {
                        if rootUpdatedAtMs[rootID] == nil {
                            if case .root(let rootMs) = codexThreadInfo(
                                sessionID: rootID, dbURLs: dbURLs,
                                openRolloutPath: openRolloutPaths[rootID],
                                codexDir: codexDir
                            ) {
                                rootUpdatedAtMs[rootID] = rootMs
                            } else {
                                rootUpdatedAtMs[rootID] = 0
                            }
                        }
                    }
                case .unmaterialized:
                    unmaterializedIDs.append(candidateID)
                }
            }

            if !rootUpdatedAtMs.isEmpty {
                let best = rootUpdatedAtMs.keys.max { lhs, rhs in
                    codexRootRank(lhs, updatedAtMs: rootUpdatedAtMs[lhs] ?? 0,
                                  locksByID: locksByID, rolloutsByID: rolloutsByID)
                    < codexRootRank(rhs, updatedAtMs: rootUpdatedAtMs[rhs] ?? 0,
                                    locksByID: locksByID, rolloutsByID: rolloutsByID)
                }
                if let best { return best }
            } else if !hasMetadataStore {
                let best = unmaterializedIDs.max { lhs, rhs in
                    let lMtime = fileModificationTimeMs(locksByID[lhs]?.path)
                    let rMtime = fileModificationTimeMs(locksByID[rhs]?.path)
                    let lFD = locksByID[lhs]?.fd ?? -1
                    let rFD = locksByID[rhs]?.fd ?? -1
                    return (lMtime, lFD) < (rMtime, rFD)
                }
                if let best { return best }
            }
        }
        return nil
    }

    private static func codexRootRank(
        _ sessionID: String,
        updatedAtMs: Int64,
        locksByID: [String: (fd: Int32, path: String)],
        rolloutsByID: [String: (fd: Int32, path: String)]
    ) -> (Int, Int64, Int32) {
        let hasOpenRollout = rolloutsByID[sessionID] != nil ? 1 : 0
        let lockMtime = fileModificationTimeMs(locksByID[sessionID]?.path)
        let rolloutMtime = fileModificationTimeMs(rolloutsByID[sessionID]?.path)
        let activityMs = max(updatedAtMs, max(lockMtime, rolloutMtime))
        let maxFD = max(locksByID[sessionID]?.fd ?? -1, rolloutsByID[sessionID]?.fd ?? -1)
        return (hasOpenRollout, activityMs, maxFD)
    }

    private static func codexStateDatabaseURLs(codexDir: URL) -> [URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: codexDir, includingPropertiesForKeys: [.isRegularFileKey], options: []
        ) else {
            return []
        }
        var ranked: [(version: Int, url: URL)] = []
        for url in entries {
            let name = url.lastPathComponent
            if name == "state.sqlite" {
                ranked.append((0, url))
                continue
            }
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite") else { continue }
            let middle = name.dropFirst("state_".count).dropLast(".sqlite".count)
            guard !middle.isEmpty, let version = Int(middle) else { continue }
            ranked.append((version, url))
        }
        return ranked.sorted { $0.version > $1.version }.map(\.url)
    }

    private static func codexThreadInfo(sessionID: String, dbURLs: [URL],
                                        openRolloutPath: String?, codexDir: URL) -> CodexThreadInfo {
        for dbURL in dbURLs {
            if let info = readCodexThreadInfoFromSQLite(dbURL: dbURL, sessionID: sessionID) {
                return info
            }
        }
        if let openRolloutPath,
           let info = readCodexRolloutSessionMeta(at: URL(fileURLWithPath: openRolloutPath),
                                                  expectedID: sessionID) {
            return info
        }
        if let rolloutURL = findCodexRolloutFile(sessionID: sessionID, codexDir: codexDir),
           let info = readCodexRolloutSessionMeta(at: rolloutURL, expectedID: sessionID) {
            return info
        }
        return .unmaterialized
    }

    private static func resolveCodexRootSessionID(from sessionID: String, dbURLs: [URL],
                                                  openRolloutPaths: [String: String],
                                                  codexDir: URL) -> String? {
        var visited: Set<String> = [sessionID]
        var current = sessionID
        for _ in 0..<8 {
            switch codexThreadInfo(sessionID: current, dbURLs: dbURLs,
                                   openRolloutPath: openRolloutPaths[current],
                                   codexDir: codexDir) {
            case .root:
                return current
            case .subagent(let parent):
                guard let parent, AgentResume.isValidSessionID(parent),
                      visited.insert(parent).inserted else {
                    return nil
                }
                current = parent
            case .unmaterialized:
                return current != sessionID ? current : nil
            }
        }
        return nil
    }

    private static func readCodexThreadInfoFromSQLite(dbURL: URL,
                                                      sessionID: String) -> CodexThreadInfo? {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 20)

        var columns: Set<String> = []
        var pragmaStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(threads);", -1, &pragmaStmt, nil) == SQLITE_OK,
           let pragmaStmt {
            defer { sqlite3_finalize(pragmaStmt) }
            while sqlite3_step(pragmaStmt) == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(pragmaStmt, 1) {
                    columns.insert(String(cString: namePtr))
                }
            }
        }
        guard columns.contains("id"), columns.contains("source") else { return nil }

        let sql = """
        SELECT source,
               \(columns.contains("thread_source") ? "thread_source" : "NULL"),
               \(columns.contains("attached_thread_parent_id") ? "attached_thread_parent_id" : "NULL"),
               \(columns.contains("agent_path") ? "agent_path" : "NULL"),
               \(columns.contains("rollout_path") ? "rollout_path" : "NULL"),
               \(columns.contains("recency_at_ms") ? "recency_at_ms" : "0"),
               \(columns.contains("updated_at_ms") ? "updated_at_ms" : "0"),
               \(columns.contains("updated_at") ? "updated_at" : "0"),
               \(columns.contains("created_at") ? "created_at" : "0")
        FROM threads WHERE id = ?1 LIMIT 1;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt, 1, (sessionID as NSString).utf8String, -1, transient) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }

        func textColumn(_ index: Int32) -> String? {
            guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
                  let ptr = sqlite3_column_text(stmt, index) else { return nil }
            let value = String(cString: ptr)
            return value.isEmpty ? nil : value
        }
        func int64Column(_ index: Int32) -> Int64 {
            sqlite3_column_type(stmt, index) == SQLITE_NULL ? 0 : sqlite3_column_int64(stmt, index)
        }

        let sourceRaw = textColumn(0)
        let threadSource = textColumn(1)
        let attachedParent = textColumn(2)
        let agentPath = textColumn(3)
        let rolloutPath = textColumn(4)
        let recencyAtMs = int64Column(5)
        let updatedAtMsCol = int64Column(6)
        let updatedAtSec = int64Column(7)
        let createdAtSec = int64Column(8)

        var isSubagent = false
        var parentThreadID: String?

        if let sourceRaw, sourceRaw.hasPrefix("{"),
           let data = sourceRaw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let parsed = parseCodexSourceObject(json)
            if parsed.isSubagent { isSubagent = true }
            if let parent = parsed.parentThreadID { parentThreadID = parent }
        }
        if threadSource == "subagent" || threadSource == "guardian_review" {
            isSubagent = true
        }
        if let attachedParent, AgentResume.isValidSessionID(attachedParent) {
            isSubagent = true
            if parentThreadID == nil { parentThreadID = attachedParent }
        }
        if agentPath != nil {
            isSubagent = true
        }
        if isSubagent, parentThreadID == nil, let rolloutPath,
           case .subagent(let rolloutParent)? = readCodexRolloutSessionMeta(
               at: URL(fileURLWithPath: rolloutPath), expectedID: sessionID
           ) {
            parentThreadID = rolloutParent
        }

        let validParent = parentThreadID.flatMap { AgentResume.isValidSessionID($0) ? $0 : nil }
        if isSubagent || validParent != nil {
            return .subagent(parentThreadID: validParent)
        }
        let updatedAtMs = max(max(recencyAtMs, updatedAtMsCol),
                              max(updatedAtSec * 1000, createdAtSec * 1000))
        return .root(updatedAtMs: updatedAtMs)
    }

    private static func parseCodexSourceObject(_ dict: [String: Any]) -> (isSubagent: Bool, parentThreadID: String?) {
        guard let subagentValue = dict["subagent"], !(subagentValue is NSNull) else {
            return (false, nil)
        }
        var parentID: String?
        if let subDict = subagentValue as? [String: Any] {
            if let spawn = subDict["thread_spawn"] as? [String: Any],
               let raw = spawn["parent_thread_id"] as? String,
               AgentResume.isValidSessionID(raw) {
                parentID = raw
            } else if let raw = subDict["parent_thread_id"] as? String,
                      AgentResume.isValidSessionID(raw) {
                parentID = raw
            }
        }
        return (true, parentID)
    }

    /// Reads only line 1 (`session_meta`) of a Codex rollout JSONL file using chunked reads up to
    /// 512 KB so multi-megabyte rollouts with large `base_instructions` parse reliably.
    private static func readCodexRolloutSessionMeta(at url: URL,
                                                    expectedID: String) -> CodexThreadInfo? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        let maxLineBytes = 512 * 1024
        let chunkSize = 64 * 1024
        var lineData = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while lineData.count < maxLineBytes {
            let toRead = min(chunkSize, maxLineBytes - lineData.count)
            let n = Darwin.read(fd, &buffer, toRead)
            if n <= 0 { break }
            if let nlIndex = buffer[0..<n].firstIndex(of: 0x0A) {
                lineData.append(contentsOf: buffer[0..<nlIndex])
                break
            }
            lineData.append(contentsOf: buffer[0..<n])
        }
        if lineData.last == 0x0D {
            lineData.removeLast()
        }
        guard !lineData.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              (root["type"] as? String) == "session_meta",
              let payload = root["payload"] as? [String: Any] else {
            return nil
        }

        var isSubagent = false
        var parentThreadID: String?

        if let rawParent = payload["parent_thread_id"] as? String,
           AgentResume.isValidSessionID(rawParent) {
            isSubagent = true
            parentThreadID = rawParent
        }
        if let sourceDict = payload["source"] as? [String: Any] {
            let parsed = parseCodexSourceObject(sourceDict)
            if parsed.isSubagent { isSubagent = true }
            if parentThreadID == nil, let parent = parsed.parentThreadID {
                parentThreadID = parent
            }
        }
        if let threadSource = payload["thread_source"] as? String,
           threadSource == "subagent" || threadSource == "guardian_review" {
            isSubagent = true
        }
        if let agentPath = payload["agent_path"] as? String, !agentPath.isEmpty {
            isSubagent = true
        }
        if isSubagent, parentThreadID == nil,
           let rootSessionID = payload["session_id"] as? String,
           rootSessionID != expectedID,
           AgentResume.isValidSessionID(rootSessionID) {
            parentThreadID = rootSessionID
        }

        if isSubagent || parentThreadID != nil {
            return .subagent(parentThreadID: parentThreadID)
        }
        return .root(updatedAtMs: fileModificationTimeMs(url.path))
    }

    private static func extractCodexRolloutSessionID(path: String, prefixes: [String]) -> String? {
        guard path.hasSuffix(".jsonl"),
              prefixes.contains(where: { path.hasPrefix($0) }) else {
            return nil
        }
        let fileName = (path as NSString).lastPathComponent
        let stem = String(fileName.dropLast(".jsonl".count))
        if stem.hasPrefix("rollout-") {
            guard stem.count > 37 else { return nil }
            let uuidStart = stem.index(stem.endIndex, offsetBy: -36)
            let dashIndex = stem.index(before: uuidStart)
            guard stem[dashIndex] == "-" else { return nil }
            let candidate = String(stem[uuidStart...])
            return isHyphenatedUUID(candidate) ? candidate : nil
        }
        return AgentResume.isValidSessionID(stem) ? stem : nil
    }

    private static func isHyphenatedUUID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        for (i, b) in bytes.enumerated() {
            if i == 8 || i == 13 || i == 18 || i == 23 {
                guard b == 0x2D else { return false }
            } else {
                let isHex = (0x30...0x39).contains(b) || (0x41...0x46).contains(b) || (0x61...0x66).contains(b)
                guard isHex else { return false }
            }
        }
        return true
    }

    private static func findCodexRolloutFile(sessionID: String, codexDir: URL) -> URL? {
        let exactName = "\(sessionID).jsonl"
        let rolloutSuffix = "-\(sessionID).jsonl"
        let searchRoots = [
            codexDir.appendingPathComponent("sessions", isDirectory: true),
            codexDir.appendingPathComponent("archived_sessions", isDirectory: true)
        ]
        var visited = 0
        let maxVisited = 5_000

        for root in searchRoots {
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for case let url as URL in enumerator {
                visited += 1
                if visited > maxVisited { return nil }
                let name = url.lastPathComponent
                if name == exactName || (name.hasPrefix("rollout-") && name.hasSuffix(rolloutSuffix)) {
                    if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                        return url
                    }
                }
            }
        }
        return nil
    }

    private static func fileModificationTimeMs(_ path: String?) -> Int64 {
        guard let path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let date = attrs[.modificationDate] as? Date else {
            return 0
        }
        return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }

    private static func lookupCursorActiveSessionID(pids: [pid_t],
                                                    homeDirectory: URL) -> String? {
        let chatsDir = homeDirectory.appendingPathComponent(".cursor/chats", isDirectory: true)
        let prefixes = directoryPrefixes(for: chatsDir)

        for pid in pids where pid > 0 {
            var matches: [(fd: Int32, sessionID: String)] = []
            for entry in openVnodePaths(pid: pid) {
                guard let sessionID = matchNestedSessionComponent(
                    path: entry.path,
                    prefixes: prefixes,
                    allowedLeafNames: ["store.db", "store.db-wal"]
                ) else {
                    continue
                }
                matches.append((fd: entry.fd, sessionID: sessionID))
            }
            if let newest = matches.max(by: { $0.fd < $1.fd }) {
                return newest.sessionID
            }
        }
        return nil
    }

    private struct GrokActiveSession: Decodable {
        let sessionId: String?
        let pid: Int32?

        enum CodingKeys: String, CodingKey {
            case sessionId = "session_id"
            case pid
        }
    }

    private static func lookupGrokActiveSessionID(pids: [pid_t],
                                                  homeDirectory: URL) -> String? {
        let livePIDs = Set(pids.filter { $0 > 0 })
        guard !livePIDs.isEmpty else { return nil }

        let activeURL = homeDirectory.appendingPathComponent(".grok/active_sessions.json",
                                                             isDirectory: false)
        if let data = readRegularFileData(at: activeURL),
           let entries = try? JSONDecoder().decode([GrokActiveSession].self, from: data) {
            for entry in entries.reversed() {
                guard let pid = entry.pid, livePIDs.contains(pid),
                      let sid = entry.sessionId,
                      AgentResume.isValidSessionID(sid) else {
                    continue
                }
                return sid
            }
        }

        let sessionsDir = homeDirectory.appendingPathComponent(".grok/sessions", isDirectory: true)
        let prefixes = directoryPrefixes(for: sessionsDir)
        for pid in pids where pid > 0 {
            var matches: [(fd: Int32, sessionID: String)] = []
            for entry in openVnodePaths(pid: pid) {
                guard let sessionID = matchNestedSessionComponent(
                    path: entry.path,
                    prefixes: prefixes,
                    allowedLeafNames: nil
                ) else {
                    continue
                }
                matches.append((fd: entry.fd, sessionID: sessionID))
            }
            if let newest = matches.max(by: { $0.fd < $1.fd }) {
                return newest.sessionID
            }
        }
        return nil
    }

    private static func lookupOMPActiveSessionID(pids: [pid_t],
                                                 homeDirectory: URL) -> String? {
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        for pid in pids where pid > 0 {
            var bsdInfo = proc_bsdinfo()
            let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, expectedSize)
            guard read == expectedSize else { continue }
            guard bsdInfo.e_tdev != 0, bsdInfo.e_tdev != UInt32(bitPattern: -1) else { continue }
            guard let rawTTY = devname(Int32(bitPattern: bsdInfo.e_tdev), S_IFCHR) else { continue }
            let ttyName = String(cString: rawTTY)
            if let sessionID = readOMPTerminalSessionID(ttyName: ttyName,
                                                        homeDirectory: homeDirectory) {
                return sessionID
            }
        }
        return nil
    }

    /// Reads `<home>/.omp/agent/terminal-sessions/<ttyName>` and extracts the validated session ID
    /// from line 2 (`.../<timestamp>_<sessionID>.jsonl` or `<sessionID>.jsonl`).
    static func readOMPTerminalSessionID(ttyName: String, homeDirectory: URL) -> String? {
        guard !ttyName.isEmpty, ttyName != ".", ttyName != "..", ttyName != "??",
              !ttyName.contains("/") else {
            return nil
        }
        let url = homeDirectory
            .appendingPathComponent(".omp/agent/terminal-sessions", isDirectory: true)
            .appendingPathComponent(ttyName, isDirectory: false)
        guard let data = readRegularFileData(at: url),
              let content = String(data: data, encoding: .utf8) else {
            return nil
        }
        let lines = content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count >= 2 else { return nil }
        return extractOMPSessionID(from: String(lines[1]))
    }

    private static func extractOMPSessionID(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix(".jsonl") {
            let fileName = (trimmed as NSString).lastPathComponent
            let stem = String(fileName.dropLast(".jsonl".count))
            if let underscore = stem.firstIndex(of: "_") {
                let prefix = stem[..<underscore]
                let after = String(stem[stem.index(after: underscore)...])
                if let first = prefix.utf8.first,
                   (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(first) {
                    return AgentResume.isValidSessionID(after) ? after : nil
                }
                if AgentResume.isValidSessionID(stem) { return stem }
                return AgentResume.isValidSessionID(after) ? after : nil
            }
            return AgentResume.isValidSessionID(stem) ? stem : nil
        }
        return AgentResume.isValidSessionID(trimmed) ? trimmed : nil
    }

    private struct KiroSessionLease: Decodable {
        let pid: Int32?
        let parentPid: Int32?
        let acquiredAt: String?
        let clientName: String?
    }

    private static func lookupKiroActiveSessionID(pids: [pid_t],
                                                  homeDirectory: URL) -> String? {
        let leasesDir = homeDirectory.appendingPathComponent(".kiro/session-leases", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: leasesDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let pidSet = Set(pids.filter { $0 > 0 })
        guard !pidSet.isEmpty else { return nil }

        var best: (sessionID: String, acquiredAt: String)?
        for url in entries where url.pathExtension == "lease" {
            let fileName = url.lastPathComponent
            let sessionID = String(fileName.dropLast(".lease".count))
            guard AgentResume.isValidSessionID(sessionID),
                  let data = readRegularFileData(at: url),
                  let lease = try? JSONDecoder().decode(KiroSessionLease.self, from: data),
                  lease.clientName == nil || lease.clientName == "kiro-cli" else {
                continue
            }
            let matchesPID = lease.pid.map(pidSet.contains) ?? false
            let matchesParent = lease.parentPid.map(pidSet.contains) ?? false
            guard matchesPID || matchesParent else { continue }
            let acquiredAt = lease.acquiredAt ?? ""
            if let current = best {
                if acquiredAt > current.acquiredAt
                    || (acquiredAt == current.acquiredAt && sessionID > current.sessionID) {
                    best = (sessionID, acquiredAt)
                }
            } else {
                best = (sessionID, acquiredAt)
            }
        }
        return best?.sessionID
    }

    private struct ClaudeSessionMetadata: Decodable {
        let pid: Int32?
        let sessionId: String?
        let name: String?
        let nameSource: String?
        let startedAt: Double?
        let updatedAt: Double?
    }

    private static func readClaudeSessionFile(at url: URL) -> ClaudeSessionMetadata? {
        guard let data = readRegularFileData(at: url) else { return nil }
        return try? JSONDecoder().decode(ClaudeSessionMetadata.self, from: data)
    }

    private static func lookupClaudeActiveSessionID(pids: [pid_t],
                                                    homeDirectory: URL) -> String? {
        let sessionsDir = homeDirectory.appendingPathComponent(".claude/sessions", isDirectory: true)
        for pid in pids where pid > 0 {
            let url = sessionsDir.appendingPathComponent("\(pid).json", isDirectory: false)
            guard let meta = readClaudeSessionFile(at: url),
                  meta.pid == nil || meta.pid == pid,
                  let sid = meta.sessionId,
                  AgentResume.isValidSessionID(sid) else {
                continue
            }
            return sid
        }
        return nil
    }

    private static func isProcessAlive(_ pid: Int32?) -> Bool {
        guard let pid, pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func readClaudeSessionTitle(homeDirectory: URL, sessionID: String) -> String? {
        let sessionsDir = homeDirectory.appendingPathComponent(".claude/sessions", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: sessionsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var best: (alive: Int, timestamp: Double, title: String)?
        for url in entries where url.pathExtension == "json" {
            guard let meta = readClaudeSessionFile(at: url),
                  meta.sessionId == sessionID,
                  meta.nameSource != "derived",
                  let rawName = meta.name else {
                continue
            }
            let cleaned = ProgramStatusReport.displayText(rawName)
            guard !cleaned.isEmpty else { continue }
            let alive = isProcessAlive(meta.pid) ? 1 : 0
            let ts = meta.updatedAt ?? meta.startedAt ?? 0
            if let current = best {
                if alive > current.alive || (alive == current.alive && ts > current.timestamp) {
                    best = (alive, ts, cleaned)
                }
            } else {
                best = (alive, ts, cleaned)
            }
        }
        return best?.title
    }

    private static func directoryPrefixes(for url: URL) -> [String] {
        let standardDir = url.standardizedFileURL.path
        let resolvedDir: String = {
            if let rp = Darwin.realpath(standardDir, nil) {
                defer { Darwin.free(rp) }
                return String(cString: rp)
            }
            return url.resolvingSymlinksInPath().path
        }()
        let resolvedPrefix = resolvedDir.hasSuffix("/") ? resolvedDir : resolvedDir + "/"
        let standardPrefix = standardDir.hasSuffix("/") ? standardDir : standardDir + "/"
        return resolvedPrefix == standardPrefix ? [resolvedPrefix] : [resolvedPrefix, standardPrefix]
    }

    private static func matchSessionStem(path: String, prefixes: [String], suffix: String) -> String? {
        guard path.hasSuffix(suffix) else { return nil }
        for prefix in prefixes where path.hasPrefix(prefix) {
            let tail = path.dropFirst(prefix.count)
            let stem = String(tail.dropLast(suffix.count))
            if !stem.contains("/"), AgentResume.isValidSessionID(stem) {
                return stem
            }
        }
        return nil
    }

    /// Matches `<prefix><bucket>/<sessionID>/<leaf...>` under `prefixes`, validating `<sessionID>`
    /// with `AgentResume.isValidSessionID`. When `allowedLeafNames` is non-nil, requires an exact
    /// 3-component tail whose leaf name is in the set.
    private static func matchNestedSessionComponent(path: String, prefixes: [String],
                                                    allowedLeafNames: Set<String>?) -> String? {
        for prefix in prefixes where path.hasPrefix(prefix) {
            let tail = path.dropFirst(prefix.count)
            let parts = tail.split(separator: "/", omittingEmptySubsequences: false)
            if let allowedLeafNames {
                guard parts.count == 3, !parts[0].isEmpty,
                      allowedLeafNames.contains(String(parts[2])) else {
                    continue
                }
            } else {
                guard parts.count >= 3, !parts[0].isEmpty, !parts[2].isEmpty else {
                    continue
                }
            }
            let sessionID = String(parts[1])
            if AgentResume.isValidSessionID(sessionID) {
                return sessionID
            }
        }
        return nil
    }

    private static func supportsLaunchSessionID(_ agent: String) -> Bool {
        switch agent {
        case "antigravity", "claude-code", "codex", "cursor", "grok", "kiro-cli", "omp":
            return true
        default:
            return false
        }
    }

    /// Reads the live process `argv` of `pids` to recover a session ID passed at launch (e.g.
    /// `agy --conversation=<uuid>`, `claude --resume <uuid>`, `cursor-agent --resume <uuid>`,
    /// `grok -s <uuid>`, or `omp --session <path|uuid>`).
    static func lookupLaunchSessionID(agent: String, pids: [pid_t]) -> String? {
        guard supportsLaunchSessionID(agent), !pids.isEmpty else { return nil }
        for pid in pids where pid > 0 {
            if let args = ProcessScan.arguments(of: pid),
               let sessionID = parseLaunchSessionID(arguments: args, agent: agent) {
                return sessionID
            }
        }
        return nil
    }

    /// Extracts a session ID from a shell command title (e.g. zsh `preexec` OSC 2
    /// `"agy --conversation=<uuid>"` or `"claude --resume <uuid>"`) as an immediate startup
    /// fallback before process scan completes.
    static func parseLaunchSessionID(terminalCommand: String?, agent: String,
                                     processNames: [String]) -> String? {
        guard supportsLaunchSessionID(agent),
              let terminalCommand else { return nil }
        let cleaned = ProgramStatusReport.displayText(terminalCommand)
        guard !cleaned.isEmpty,
              isAgentCommandInvocation(cleaned, processNames: processNames) else {
            return nil
        }
        let tokens = cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
        return parseLaunchSessionID(arguments: tokens, agent: agent)
    }

    /// Extracts a session ID passed via CLI resume flags (`--conversation`, `--resume`, `-r`,
    /// `--session-id`, `-s`, `--session`, `--restore`) or `codex resume <id>`.
    static func parseLaunchSessionID(arguments: [String], agent: String) -> String? {
        guard !arguments.isEmpty else { return nil }
        if agent == "codex" {
            return parseCodexResumeSubcommand(arguments: arguments)
        }
        let valueFlags: Set<String>
        let eqPrefixes: [String]
        switch agent {
        case "antigravity":
            valueFlags = ["--conversation", "-conversation", "--resume", "-resume", "-r"]
            eqPrefixes = ["--conversation=", "-conversation=", "--resume=", "-resume=", "-r="]
        case "claude-code":
            valueFlags = ["--resume", "-resume", "-r", "--session-id", "-session-id"]
            eqPrefixes = ["--resume=", "-resume=", "-r=", "--session-id=", "-session-id="]
        case "cursor":
            valueFlags = ["--resume", "-resume", "-r"]
            eqPrefixes = ["--resume=", "-resume=", "-r="]
        case "grok":
            valueFlags = ["--resume", "-resume", "-r", "--session-id", "-session-id", "-s"]
            eqPrefixes = ["--resume=", "-resume=", "-r=", "--session-id=", "-session-id=", "-s="]
        case "kiro-cli":
            valueFlags = ["--resume-id", "-resume-id"]
            eqPrefixes = ["--resume-id=", "-resume-id="]
        case "omp":
            valueFlags = ["--resume", "-resume", "-r", "--session", "-session", "--restore", "-restore"]
            eqPrefixes = ["--resume=", "-resume=", "-r=", "--session=", "-session=", "--restore=", "-restore="]
        default:
            return nil
        }

        func validated(_ raw: String) -> String? {
            if agent == "omp" {
                return extractOMPSessionID(from: raw)
            }
            return AgentResume.isValidSessionID(raw) ? raw : nil
        }

        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            for prefix in eqPrefixes where arg.hasPrefix(prefix) {
                let raw = stripMatchingQuotes(String(arg.dropFirst(prefix.count)))
                if let sessionID = validated(raw) { return sessionID }
            }
            if valueFlags.contains(arg), idx + 1 < arguments.count {
                let raw = stripMatchingQuotes(arguments[idx + 1])
                if let sessionID = validated(raw) { return sessionID }
                idx += 2
                continue
            }
            idx += 1
        }
        return nil
    }

    private static func parseCodexResumeSubcommand(arguments: [String]) -> String? {
        var idx = 1
        var resumeIndex: Int?
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "-c" || arg == "--config" {
                idx += 2
                continue
            }
            if arg == "resume" {
                resumeIndex = idx
                break
            }
            idx += 1
        }
        guard let start = resumeIndex else { return nil }
        var pos = start + 1
        while pos < arguments.count {
            let arg = arguments[pos]
            if arg == "-c" || arg == "--config" {
                pos += 2
                continue
            }
            if arg.hasPrefix("-") {
                pos += 1
                continue
            }
            let raw = stripMatchingQuotes(arg)
            return AgentResume.isValidSessionID(raw) ? raw : nil
        }
        return nil
    }

    private static func stripMatchingQuotes(_ text: String) -> String {
        guard text.count >= 2,
              let first = text.first, let last = text.last,
              (first == "\"" && last == "\"") || (first == "'" && last == "'") else {
            return text
        }
        return String(text.dropFirst().dropLast())
    }

    @MainActor
    static func lookupLocalTitle(agent: String, sessionID: String) -> String? {
        let home = HookInstaller.homeOverride ?? FileManager.default.homeDirectoryForCurrentUser
        return lookupLocalTitle(agent: agent, sessionID: sessionID, homeDirectory: home)
    }

    /// Reads an agent's local title metadata without reading any conversation transcripts.
    /// - Antigravity: `annotations/<id>.pbtxt` first for `/rename` titles, then
    ///   `conversation_summaries.db` for auto-generated / reconciled titles.
    /// - Claude Code: `~/.claude/sessions/<pid>.json` (`name`, skipping `"derived"` placeholders).
    /// - Cursor: `~/.cursor/chats/<hash>/<id>/meta.json` (`title`).
    /// - Grok: `~/.grok/sessions/*/<id>/summary.json` when `title_is_manual == true`, then
    ///   `~/.grok/sessions/session_search.sqlite` (`session_docs.title`), falling back to
    ///   `summary.json` (`generated_title` / `session_summary`).
    /// - OMP: `~/.omp/agent/history.db` (`session_titles.title`).
    static func lookupLocalTitle(agent: String, sessionID: String,
                                 homeDirectory: URL) -> String? {
        guard AgentResume.isValidSessionID(sessionID) else { return nil }
        switch agent {
        case "antigravity":
            let baseDir = homeDirectory.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
            if let renamed = readAntigravityAnnotationTitle(baseDir: baseDir, sessionID: sessionID) {
                return renamed
            }
            return readAntigravitySummaryTitle(baseDir: baseDir, sessionID: sessionID)
        case "claude-code":
            return readClaudeSessionTitle(homeDirectory: homeDirectory, sessionID: sessionID)
        case "cursor":
            return readCursorChatTitle(homeDirectory: homeDirectory, sessionID: sessionID)
        case "grok":
            return readGrokSessionTitle(homeDirectory: homeDirectory, sessionID: sessionID)
        case "omp":
            let dbURL = homeDirectory.appendingPathComponent(".omp/agent/history.db", isDirectory: false)
            return readSQLiteTitle(
                dbURL: dbURL,
                sql: "SELECT title FROM session_titles WHERE session_id = ?1 LIMIT 1;",
                sessionID: sessionID
            )
        default:
            return nil
        }
    }

    private struct CursorChatMetadata: Decodable {
        let title: String?
    }

    private static func readCursorChatTitle(homeDirectory: URL, sessionID: String) -> String? {
        let chatsDir = homeDirectory.appendingPathComponent(".cursor/chats", isDirectory: true)
        guard let workspaceDirs = try? FileManager.default.contentsOfDirectory(
            at: chatsDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for workspaceDir in workspaceDirs {
            guard (try? workspaceDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            let metaURL = workspaceDir
                .appendingPathComponent(sessionID, isDirectory: true)
                .appendingPathComponent("meta.json", isDirectory: false)
            guard let data = readRegularFileData(at: metaURL),
                  let meta = try? JSONDecoder().decode(CursorChatMetadata.self, from: data),
                  let rawTitle = meta.title else {
                continue
            }
            let cleaned = ProgramStatusReport.displayText(rawTitle)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    private struct GrokSessionSummary: Decodable {
        let generatedTitle: String?
        let sessionSummary: String?
        let titleIsManual: Bool?

        enum CodingKeys: String, CodingKey {
            case generatedTitle = "generated_title"
            case sessionSummary = "session_summary"
            case titleIsManual = "title_is_manual"
        }

        var preferredTitle: String? {
            for raw in [generatedTitle, sessionSummary] {
                if let raw {
                    let cleaned = ProgramStatusReport.displayText(raw)
                    if !cleaned.isEmpty { return cleaned }
                }
            }
            return nil
        }
    }

    private static func readGrokSessionSummary(sessionsDir: URL, sessionID: String) -> GrokSessionSummary? {
        guard let cwdDirs = try? FileManager.default.contentsOfDirectory(
            at: sessionsDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for cwdDir in cwdDirs {
            guard (try? cwdDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            let summaryURL = cwdDir
                .appendingPathComponent(sessionID, isDirectory: true)
                .appendingPathComponent("summary.json", isDirectory: false)
            guard let data = readRegularFileData(at: summaryURL),
                  let summary = try? JSONDecoder().decode(GrokSessionSummary.self, from: data) else {
                continue
            }
            return summary
        }
        return nil
    }

    private static func readGrokSessionTitle(homeDirectory: URL, sessionID: String) -> String? {
        let sessionsDir = homeDirectory.appendingPathComponent(".grok/sessions", isDirectory: true)
        let summary = readGrokSessionSummary(sessionsDir: sessionsDir, sessionID: sessionID)
        if summary?.titleIsManual == true, let manualTitle = summary?.preferredTitle {
            return manualTitle
        }
        let dbURL = sessionsDir.appendingPathComponent("session_search.sqlite", isDirectory: false)
        if let indexed = readSQLiteTitle(
            dbURL: dbURL,
            sql: "SELECT title FROM session_docs WHERE session_id = ?1 LIMIT 1;",
            sessionID: sessionID
        ) {
            return indexed
        }
        return summary?.preferredTitle
    }

    private static func readAntigravityAnnotationTitle(baseDir: URL, sessionID: String) -> String? {
        let url = baseDir.appendingPathComponent("annotations/\(sessionID).pbtxt", isDirectory: false)
        guard let data = readRegularFileData(at: url),
              let content = String(data: data, encoding: .utf8) else {
            return nil
        }
        return parseProtobufTextTitle(content)
    }

    /// Parses an unindented top-level `title: "..."` (or `'...'`) field from protobuf text format,
    /// handling C, hex (`\xHH`), and octal (`\OOO`) byte escapes into UTF-8.
    static func parseProtobufTextTitle(_ text: String) -> String? {
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            // Top-level fields start at column 0; indented lines belong to nested messages.
            guard rawLine.hasPrefix("title:") else { continue }
            var rest = rawLine.dropFirst("title:".count)
            while let first = rest.first, first == " " || first == "\t" {
                rest = rest.dropFirst()
            }
            guard let quote = rest.first, quote == "\"" || quote == "'" else { continue }
            guard let decoded = unescapeProtobufQuotedString(rest.dropFirst(), quote: quote) else {
                continue
            }
            let cleaned = ProgramStatusReport.displayText(decoded)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    private static func unescapeProtobufQuotedString(_ body: Substring, quote: Character) -> String? {
        let scalars = body.unicodeScalars
        var bytes = Data()
        var idx = scalars.startIndex

        while idx < scalars.endIndex {
            let scalar = scalars[idx]
            if Character(scalar) == quote {
                return String(data: bytes, encoding: .utf8)
            }
            if scalar != "\\" {
                for b in String(scalar).utf8 { bytes.append(b) }
                idx = scalars.index(after: idx)
                continue
            }

            idx = scalars.index(after: idx)
            guard idx < scalars.endIndex else { return nil }
            let esc = scalars[idx]
            switch esc {
            case "n":
                bytes.append(0x0A)
                idx = scalars.index(after: idx)
            case "r":
                bytes.append(0x0D)
                idx = scalars.index(after: idx)
            case "t":
                bytes.append(0x09)
                idx = scalars.index(after: idx)
            case "\\":
                bytes.append(0x5C)
                idx = scalars.index(after: idx)
            case "\"":
                bytes.append(0x22)
                idx = scalars.index(after: idx)
            case "'":
                bytes.append(0x27)
                idx = scalars.index(after: idx)
            case "x", "X":
                idx = scalars.index(after: idx)
                var value: UInt8 = 0
                var digits = 0
                while digits < 2, idx < scalars.endIndex, let d = hexValue(scalars[idx]) {
                    value = (value << 4) | d
                    digits += 1
                    idx = scalars.index(after: idx)
                }
                guard digits > 0 else { return nil }
                bytes.append(value)
            case "0"..."7":
                var value: UInt16 = 0
                var digits = 0
                while digits < 3, idx < scalars.endIndex,
                      let d = octalValue(scalars[idx]) {
                    value = (value << 3) | UInt16(d)
                    digits += 1
                    idx = scalars.index(after: idx)
                }
                bytes.append(UInt8(truncatingIfNeeded: value))
            default:
                for b in String(esc).utf8 { bytes.append(b) }
                idx = scalars.index(after: idx)
            }
        }
        return nil
    }

    private static func hexValue(_ scalar: Unicode.Scalar) -> UInt8? {
        switch scalar.value {
        case 0x30...0x39: return UInt8(scalar.value - 0x30)
        case 0x41...0x46: return UInt8(scalar.value - 0x41 + 10)
        case 0x61...0x66: return UInt8(scalar.value - 0x61 + 10)
        default: return nil
        }
    }

    private static func octalValue(_ scalar: Unicode.Scalar) -> UInt8? {
        guard (0x30...0x37).contains(scalar.value) else { return nil }
        return UInt8(scalar.value - 0x30)
    }

    private static func readAntigravitySummaryTitle(baseDir: URL, sessionID: String) -> String? {
        let dbURL = baseDir.appendingPathComponent("conversation_summaries.db", isDirectory: false)
        return readSQLiteTitle(
            dbURL: dbURL,
            sql: "SELECT title FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1;",
            sessionID: sessionID
        )
    }

    private static func readSQLiteTitle(dbURL: URL, sql: String, sessionID: String) -> String? {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 20)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt, 1, (sessionID as NSString).utf8String, -1, transient) == SQLITE_OK else {
            return nil
        }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let rawPtr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        let cleaned = ProgramStatusReport.displayText(String(cString: rawPtr))
        return cleaned.isEmpty ? nil : cleaned
    }
}
