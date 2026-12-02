import Darwin
import Foundation
import SQLite3
import XCTest
@testable import QuickTerm

final class AgentSessionTitleTests: XCTestCase {
    private var tempHome: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickterm-session-title-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempHome {
            try? FileManager.default.removeItem(at: tempHome)
        }
        try super.tearDownWithError()
    }

    // MARK: - Terminal OSC title extraction

    func testFromTerminalTitleAcceptsRealSessionNamesAndStripsPrefixes() {
        XCTAssertEqual(
            AgentSessionTitle.fromTerminalTitle(
                "Review architecture | Voxen-MyGo",
                agentName: "Codex",
                processNames: ["codex"]
            ),
            "Review architecture | Voxen-MyGo"
        )
        XCTAssertEqual(
            AgentSessionTitle.fromTerminalTitle(
                "\u{2733} Fix auth timeout",
                agentName: "Claude Code",
                processNames: ["claude"]
            ),
            "Fix auth timeout"
        )
        XCTAssertEqual(
            AgentSessionTitle.fromTerminalTitle(
                "\u{2819} Refactor parser",
                agentName: "Claude Code",
                processNames: ["claude"]
            ),
            "Refactor parser"
        )
        XCTAssertEqual(
            AgentSessionTitle.fromTerminalTitle(
                "/swarm orchestration",
                agentName: "Antigravity",
                processNames: ["agy", "antigravity"]
            ),
            "/swarm orchestration"
        )
        XCTAssertEqual(
            AgentSessionTitle.fromTerminalTitle(
                "kiro: Getting Started With Kiro",
                agentName: "Kiro CLI",
                processNames: ["kiro-cli"]
            ),
            "kiro: Getting Started With Kiro"
        )
    }

    func testFromTerminalTitleRejectsAgentCommandLineInvocations() {
        let cases: [(String, String, [String])] = [
            ("agy --conversation=ec278d00-d2fb-49a8-89b0-30e26ef3ae8e",
             "Antigravity", ["agy", "antigravity"]),
            ("/Users/Danny/.local/bin/agy --resume ec278d00-d2fb-49a8-89b0-30e26ef3ae8e",
             "Antigravity", ["agy", "antigravity"]),
            ("/Users/Danny/.local/bin/agy",
             "Antigravity", ["agy", "antigravity"]),
            ("AGY_CLI_OSC7501=on agy -c",
             "Antigravity", ["agy", "antigravity"]),
            ("env FOO=1 agy --continue",
             "Antigravity", ["agy", "antigravity"]),
            ("claude --resume c3a1f0d2-51b8-4b6a-9a2e-6d0c1f3e8a47",
             "Claude Code", ["claude"]),
            ("codex resume 01a22568-acd2-77f0-af3d-af18021b5804",
             "Codex", ["codex"]),
            ("kiro-cli chat --resume",
             "Kiro CLI", ["kiro-cli"])
        ]
        for (raw, name, procs) in cases {
            XCTAssertNil(
                AgentSessionTitle.fromTerminalTitle(raw, agentName: name, processNames: procs),
                "Expected CLI invocation title to be rejected: \(raw)"
            )
        }
    }

    func testResolvePrefersAuthoritativeStatusSessionTitleOverTerminalTitle() {
        let status = AgentStatus(
            agent: "antigravity",
            name: "Antigravity",
            state: .unknown,
            since: Date(timeIntervalSince1970: 1_700_000_000),
            evidence: .process,
            sessionID: "ec278d00-d2fb-49a8-89b0-30e26ef3ae8e",
            sessionTitle: "Enable Full Auto Approval"
        )
        XCTAssertEqual(
            AgentSessionTitle.resolve(
                terminalTitle: "agy --conversation=ec278d00-d2fb-49a8-89b0-30e26ef3ae8e",
                status: status,
                processNames: ["agy", "antigravity"]
            ),
            "Enable Full Auto Approval"
        )
        XCTAssertEqual(
            AgentSessionTitle.resolve(
                terminalTitle: "Some Stale Window Title",
                status: status,
                processNames: ["agy", "antigravity"]
            ),
            "Enable Full Auto Approval"
        )
    }

    func testFromTerminalTitleRejectsPlaceholdersShellsPathsAndBareAgentNames() {
        let cases: [(String?, String, [String], String?)] = [
            (nil, "Codex", ["codex"], nil),
            ("", "Codex", ["codex"], nil),
            ("   ", "Codex", ["codex"], nil),
            ("\u{1F47B}", "Codex", ["codex"], nil),
            ("agy", "Antigravity", ["agy", "antigravity"], nil),
            ("Antigravity", "Antigravity", ["agy", "antigravity"], nil),
            ("Claude Code", "Claude Code", ["claude"], nil),
            ("\u{2733} Claude Code", "Claude Code", ["claude"], nil),
            ("zsh", "Codex", ["codex"], nil),
            ("-zsh", "Codex", ["codex"], nil),
            ("bash", "Codex", ["codex"], nil),
            ("Danny@MacBook:~/repo", "Codex", ["codex"], nil),
            ("~", "Codex", ["codex"], nil),
            ("~/Documents/workspace/quickterm", "Codex", ["codex"], nil),
            ("/", "Codex", ["codex"], nil),
            ("/Users/Danny/Documents/workspace/quickterm", "Codex", ["codex"], nil),
            ("custom-workdir-token", "Codex", ["codex"], "custom-workdir-token")
        ]
        for (raw, name, procs, cwd) in cases {
            XCTAssertNil(
                AgentSessionTitle.fromTerminalTitle(raw, agentName: name,
                                                    processNames: procs, cwd: cwd),
                "Expected nil for raw=\(String(describing: raw))"
            )
        }
    }

    // MARK: - Local Antigravity metadata lookup

    private func createSummaryDB(rows: [(String, String)]) throws {
        let baseDir = tempHome.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let dbURL = baseDir.appendingPathComponent("conversation_summaries.db")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let createSQL = """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT ''
        );
        """
        XCTAssertEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK)

        let insertSQL = "INSERT INTO conversation_summaries (conversation_id, title) VALUES (?1, ?2);"
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (id, title) in rows {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, transient)
            sqlite3_bind_text(stmt, 2, (title as NSString).utf8String, -1, transient)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }
    }

    private func writeAnnotation(sessionID: String, content: String) throws {
        let dir = tempHome.appendingPathComponent(".gemini/antigravity-cli/annotations", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(sessionID).pbtxt")
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    func testLookupLocalTitleReadsAnnotationsAndDecodesOctalUTF8() throws {
        let idASCII = "11111111-1111-4111-8111-111111111111"
        try writeAnnotation(sessionID: idASCII, content: """
        side_question_titles {
          title: "Nested Title Should Be Ignored"
        }
        title: "Renamed Session"
        pinned: true
        """)
        XCTAssertEqual(
            AgentSessionTitle.lookupLocalTitle(agent: "antigravity", sessionID: idASCII,
                                               homeDirectory: tempHome),
            "Renamed Session"
        )

        // Octal UTF-8 for U+4E2D U+6587 (\xE4\xB8\xAD\xE6\x96\x87)
        let idOctal = "22222222-2222-4222-8222-222222222222"
        try writeAnnotation(sessionID: idOctal, content: "title: \"\\344\\270\\255\\346\\226\\207\"\n")
        XCTAssertEqual(
            AgentSessionTitle.lookupLocalTitle(agent: "antigravity", sessionID: idOctal,
                                               homeDirectory: tempHome),
            "\u{4E2D}\u{6587}"
        )

        // Compact single-line textproto with multiple fields (no space after colon).
        let idCompact = "22222222-2222-4222-8222-222222222223"
        try writeAnnotation(sessionID: idCompact,
                            content: "title:\"Single Line Title\"  plan_execute:true")
        XCTAssertEqual(
            AgentSessionTitle.lookupLocalTitle(agent: "antigravity", sessionID: idCompact,
                                               homeDirectory: tempHome),
            "Single Line Title"
        )
    }

    func testLookupLocalTitleFallsBackToSummaryDBAndPrefersAnnotations() throws {
        let idSummaryOnly = "33333333-3333-4333-8333-333333333333"
        let idBoth = "44444444-4444-4444-8444-444444444444"
        try createSummaryDB(rows: [
            (idSummaryOnly, "Auto Summary Title"),
            (idBoth, "Older Summary Title")
        ])
        try writeAnnotation(sessionID: idBoth, content: "title: \"Fresh Renamed Title\"\n")

        XCTAssertEqual(
            AgentSessionTitle.lookupLocalTitle(agent: "antigravity", sessionID: idSummaryOnly,
                                               homeDirectory: tempHome),
            "Auto Summary Title"
        )
        XCTAssertEqual(
            AgentSessionTitle.lookupLocalTitle(agent: "antigravity", sessionID: idBoth,
                                               homeDirectory: tempHome),
            "Fresh Renamed Title"
        )
        XCTAssertNil(
            AgentSessionTitle.lookupLocalTitle(agent: "claude-code", sessionID: idSummaryOnly,
                                               homeDirectory: tempHome)
        )
    }

    func testLookupLocalTitleRejectsInvalidOrTraversalSessionIDs() throws {
        try writeAnnotation(sessionID: "secret", content: "title: \"Should Never Load\"\n")
        XCTAssertNil(
            AgentSessionTitle.lookupLocalTitle(agent: "antigravity", sessionID: "../annotations/secret",
                                               homeDirectory: tempHome)
        )
        XCTAssertNil(
            AgentSessionTitle.lookupLocalTitle(agent: "antigravity", sessionID: "",
                                               homeDirectory: tempHome)
        )
    }

    func testLookupActiveSessionIDReadsOpenPresenceLockFD() throws {
        let presenceDir = tempHome.appendingPathComponent(".gemini/antigravity-cli/presence",
                                                          isDirectory: true)
        try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
        let sessionID = "55555555-5555-4555-8555-555555555555"
        let lockURL = presenceDir.appendingPathComponent("\(sessionID).lock")
        try Data().write(to: lockURL)

        let fd = Darwin.open(lockURL.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var closed = false
        defer {
            if !closed && fd >= 0 { _ = Darwin.close(fd) }
        }

        XCTAssertEqual(
            AgentSessionTitle.lookupActiveSessionID(agent: "antigravity", pids: [getpid()],
                                                    homeDirectory: tempHome),
            sessionID
        )
        XCTAssertNil(
            AgentSessionTitle.lookupActiveSessionID(agent: "codex", pids: [getpid()],
                                                    homeDirectory: tempHome)
        )

        _ = Darwin.close(fd)
        closed = true
        XCTAssertNil(
            AgentSessionTitle.lookupActiveSessionID(agent: "antigravity", pids: [getpid()],
                                                    homeDirectory: tempHome)
        )
    }

    func testProcessScanArgumentsDecodesProcArgs2Buffer() {
        var data = Data()
        var argc = Int32(3)
        withUnsafeBytes(of: &argc) { data.append(contentsOf: $0) }
        data.append(contentsOf: "/Users/Danny/.local/bin/agy".utf8)
        data.append(contentsOf: [0, 0, 0]) // NUL padding
        data.append(contentsOf: "agy".utf8)
        data.append(0)
        data.append(contentsOf: "--conversation=ec278d00-d2fb-49a8-89b0-30e26ef3ae8e".utf8)
        data.append(0)
        data.append(contentsOf: "--mode=auto".utf8)
        data.append(0)
        data.append(contentsOf: "HOME=/Users/Danny".utf8)
        data.append(0)

        XCTAssertEqual(
            ProcessScan.arguments(in: data),
            ["agy", "--conversation=ec278d00-d2fb-49a8-89b0-30e26ef3ae8e", "--mode=auto"]
        )
    }

    func testParseLaunchSessionIDHandlesAntigravityResumeFlags() {
        let id = "ec278d00-d2fb-49a8-89b0-30e26ef3ae8e"

        XCTAssertEqual(
            AgentSessionTitle.parseLaunchSessionID(
                arguments: ["agy", "--conversation=\(id)"], agent: "antigravity"),
            id
        )
        XCTAssertEqual(
            AgentSessionTitle.parseLaunchSessionID(
                arguments: ["agy", "--conversation", id], agent: "antigravity"),
            id
        )
        XCTAssertEqual(
            AgentSessionTitle.parseLaunchSessionID(
                arguments: ["agy", "--resume=\(id)"], agent: "antigravity"),
            id
        )
        XCTAssertEqual(
            AgentSessionTitle.parseLaunchSessionID(
                arguments: ["agy", "-r", id], agent: "antigravity"),
            id
        )
        XCTAssertNil(
            AgentSessionTitle.parseLaunchSessionID(
                arguments: ["agy", "--conversation=../bad"], agent: "antigravity")
        )
        XCTAssertNil(
            AgentSessionTitle.parseLaunchSessionID(
                arguments: ["codex", "--conversation=\(id)"], agent: "codex")
        )

        XCTAssertEqual(
            AgentSessionTitle.parseLaunchSessionID(
                terminalCommand: "agy --conversation=\(id)",
                agent: "antigravity",
                processNames: ["agy", "antigravity"]),
            id
        )
        XCTAssertNil(
            AgentSessionTitle.parseLaunchSessionID(
                terminalCommand: "notes --conversation=\(id)",
                agent: "antigravity",
                processNames: ["agy", "antigravity"])
        )

        // Claude Code launch resume flags.
        XCTAssertEqual(
            AgentSessionTitle.parseLaunchSessionID(
                arguments: ["claude", "--resume", id], agent: "claude-code"),
            id
        )
        XCTAssertEqual(
            AgentSessionTitle.parseLaunchSessionID(
                arguments: ["claude", "-r", id], agent: "claude-code"),
            id
        )
        XCTAssertEqual(
            AgentSessionTitle.parseLaunchSessionID(
                arguments: ["claude", "--session-id=\(id)"], agent: "claude-code"),
            id
        )
    }

    func testClaudeCodeSessionMetadataLookupAndDerivedNameFiltering() throws {
        let sessionsDir = tempHome.appendingPathComponent(".claude/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let renamedID = "df597f79-493a-49a9-a497-0e20653406a1"
        let derivedID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let autoID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"

        // Stale older entry vs newer entry for the same session ID, plus an unrelated .key file.
        try """
        {"pid":99991,"sessionId":"\(renamedID)","name":"Old Name","nameSource":"user","updatedAt":1000}
        """.write(to: sessionsDir.appendingPathComponent("99991.json"), atomically: true, encoding: .utf8)
        try """
        {"pid":10898,"sessionId":"\(renamedID)","name":"2026-12-01 Performance Tuning","nameSource":"user","updatedAt":2000}
        """.write(to: sessionsDir.appendingPathComponent("10898.json"), atomically: true, encoding: .utf8)
        try """
        {"peerToken":"ignored"}
        """.write(to: sessionsDir.appendingPathComponent("10898.deadbeef.key"), atomically: true, encoding: .utf8)

        // Derived placeholder name must be filtered out; auto-generated name is kept.
        try """
        {"pid":10899,"sessionId":"\(derivedID)","name":"quickterm-a3","nameSource":"derived","updatedAt":3000}
        """.write(to: sessionsDir.appendingPathComponent("10899.json"), atomically: true, encoding: .utf8)
        try """
        {"pid":10900,"sessionId":"\(autoID)","name":"Octane CPU Optimization","nameSource":"auto","updatedAt":4000}
        """.write(to: sessionsDir.appendingPathComponent("10900.json"), atomically: true, encoding: .utf8)

        XCTAssertEqual(
            AgentSessionTitle.lookupActiveSessionID(agent: "claude-code", pids: [10898],
                                                    homeDirectory: tempHome),
            renamedID
        )
        XCTAssertEqual(
            AgentSessionTitle.lookupLocalTitle(agent: "claude-code", sessionID: renamedID,
                                               homeDirectory: tempHome),
            "2026-12-01 Performance Tuning"
        )
        XCTAssertNil(
            AgentSessionTitle.lookupLocalTitle(agent: "claude-code", sessionID: derivedID,
                                               homeDirectory: tempHome)
        )
        XCTAssertEqual(
            AgentSessionTitle.lookupLocalTitle(agent: "claude-code", sessionID: autoID,
                                               homeDirectory: tempHome),
            "Octane CPU Optimization"
        )

        // Persistent sessionTitle takes precedence over Claude Code's per-turn OSC 0/2 title.
        let status = AgentStatus(
            agent: "claude-code",
            name: "Claude Code",
            state: .idle,
            message: "Claude is waiting for your input",
            since: Date(timeIntervalSince1970: 1_700_000_000),
            evidence: .notification,
            sessionID: renamedID,
            sessionTitle: "2026-12-01 Performance Tuning"
        )
        XCTAssertEqual(
            AgentSessionTitle.resolve(
                terminalTitle: "\u{2733} Rerun Unit suite with JUnit log on changes",
                status: status,
                processNames: ["claude"]
            ),
            "2026-12-01 Performance Tuning"
        )
    }
}
