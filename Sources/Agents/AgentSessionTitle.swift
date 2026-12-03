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
    /// - Codex: inspects open vnode descriptors for `.codex/thread-writer-locks/<id>.lock`.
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

    private static func lookupCodexActiveSessionID(pids: [pid_t],
                                                   homeDirectory: URL) -> String? {
        let locksDir = homeDirectory.appendingPathComponent(".codex/thread-writer-locks",
                                                            isDirectory: true)
        let lockPrefixes = directoryPrefixes(for: locksDir)

        for pid in pids where pid > 0 {
            var lockMatches: [(fd: Int32, sessionID: String)] = []
            for entry in openVnodePaths(pid: pid) {
                if let stem = matchSessionStem(path: entry.path, prefixes: lockPrefixes,
                                               suffix: ".lock") {
                    lockMatches.append((fd: entry.fd, sessionID: stem))
                }
            }
            if let newest = lockMatches.max(by: { $0.fd < $1.fd }) {
                return newest.sessionID
            }
        }
        return nil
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
