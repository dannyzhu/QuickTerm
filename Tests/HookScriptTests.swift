import XCTest
@testable import QuickTerm

/// **The script that runs on every prompt of every agent** (plan §2.6).
///
/// Half of these cases actually run it with `/bin/sh`, because the script's whole contract is
/// behavioural and not textual: *whatever happens, the agent is not held up and is not failed*.
/// Reading the source and agreeing that it looks right is exactly the kind of check that misses a
/// missing `exit 0`.
///
/// Nothing here touches the real `~`: every path is under the case's own temporary directory.
@MainActor
final class HookScriptTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("quickterm-hook-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private var scriptPath: String { root.appendingPathComponent(HookScript.fileName).path }

    // MARK: The text

    func testScriptCarriesTheVersionMarkerAndASingleQuotedBinary() throws {
        let text = try HookScript.text(binary: "/Applications/QuickTerm.app/Contents/SharedSupport/quickterm")
        XCTAssertTrue(text.hasPrefix("#!/bin/sh\n"))
        XCTAssertTrue(text.contains(HookScript.versionMarker))
        XCTAssertTrue(text.contains("QT_BIN='/Applications/QuickTerm.app/Contents/SharedSupport/quickterm'"))
        // The path is never *taken* from the environment — that is the whole reason it is baked
        // in. (The name appears once, in the comment that says never to read it.)
        XCTAssertFalse(text.contains("$QUICKTERM_BIN"))
        XCTAssertFalse(text.contains("${QUICKTERM_BIN"))
        XCTAssertTrue(text.hasSuffix("exit 0\n"))
    }

    func testBakedBinaryIsReadBackAndOnlyFromOurOwnScript() throws {
        let text = try HookScript.text(binary: "/opt/qt/quickterm")
        XCTAssertEqual(HookScript.bakedBinary(in: text), "/opt/qt/quickterm")
        // Somebody else's script that happens to set QT_BIN is not ours and is never rewritten.
        XCTAssertNil(HookScript.bakedBinary(in: "#!/bin/sh\nQT_BIN='/opt/qt/quickterm'\n"))
    }

    func testAPathWithAQuoteIsRefusedRatherThanEscaped() {
        XCTAssertNil(HookScript.quoted("/Users/dan's mac/QuickTerm.app/Contents/SharedSupport/quickterm"))
        XCTAssertNil(HookScript.command(scriptPath: "/Users/dan's/hook.sh", agent: "claude-code"))
        XCTAssertThrowsError(try HookScript.text(binary: "/Users/dan's/quickterm")) { error in
            XCTAssertEqual((error as? ControlErrorBody)?.code, ControlErrorCode.badRequest.rawValue)
        }
    }

    func testTheCommandStringIsTheMarkerAndIsSingleQuoted() {
        let command = HookScript.command(scriptPath: "/Users/dan/with space/quickterm-agent-state.sh",
                                         agent: "claude-code")
        XCTAssertEqual(command, "'/Users/dan/with space/quickterm-agent-state.sh' claude-code")
        XCTAssertTrue(HookScript.isOurs(command: try XCTUnwrap(command)))
        XCTAssertFalse(HookScript.isOurs(command: "/usr/local/bin/my-own-hook.sh"))
    }

    // MARK: On disk

    func testWritingCreatesA0755ScriptInA0700Directory() throws {
        let nested = root.appendingPathComponent(".config/quickterm/hooks")
            .appendingPathComponent(HookScript.fileName).path
        XCTAssertTrue(try HookScript.write(to: nested, binary: "/opt/qt/quickterm"))
        let manager = FileManager.default
        XCTAssertEqual(try manager.attributesOfItem(atPath: nested)[.posixPermissions] as? Int, 0o755)
        XCTAssertEqual(try manager.attributesOfItem(atPath: (nested as NSString).deletingLastPathComponent)[.posixPermissions] as? Int,
                       0o700)
        // Idempotent: the same binary writes nothing the second time.
        XCTAssertFalse(try HookScript.write(to: nested, binary: "/opt/qt/quickterm"))
        XCTAssertTrue(try HookScript.write(to: nested, binary: "/opt/other/quickterm"))
    }

    func testASymlinkedScriptPathIsRefused() throws {
        let real = root.appendingPathComponent("elsewhere.sh")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(atPath: scriptPath, withDestinationPath: real.path)
        XCTAssertThrowsError(try HookScript.write(to: scriptPath, binary: "/opt/qt/quickterm")) { error in
            XCTAssertEqual((error as? ControlErrorBody)?.code, ControlErrorCode.badRequest.rawValue)
        }
        // Not one byte written through the link.
        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "#!/bin/sh\nexit 0\n")
        XCTAssertTrue(HookScript.status(path: scriptPath).isSymlink)
        XCTAssertFalse(HookScript.status(path: scriptPath).ok)
    }

    func testStatusReportsTheBakedBinaryAndWhetherItIsStillThere() throws {
        let binary = try stub(exit: 0)
        try HookScript.write(to: scriptPath, binary: binary)
        var status = HookScript.status(path: scriptPath)
        XCTAssertTrue(status.exists)
        XCTAssertEqual(status.bakedBinary, binary)
        XCTAssertTrue(status.bakedBinaryExists)
        XCTAssertTrue(status.ok)

        try FileManager.default.removeItem(atPath: binary)
        status = HookScript.status(path: scriptPath)
        XCTAssertFalse(status.bakedBinaryExists)
        XCTAssertFalse(status.ok)
    }

    // MARK: The launch self-heal

    func testSelfHealRewritesOnlyWhenTheBakedBinaryIsGone() throws {
        let gone = root.appendingPathComponent("gone/quickterm").path
        let present = try stub(exit: 0)
        try HookScript.write(to: scriptPath, binary: present)

        // A different build is running: the baked path is still there, so nothing is touched — a
        // Debug build must not repoint the hooks the user's installed copy is serving.
        XCTAssertFalse(HookScript.healIfStale(path: scriptPath, binary: "/Applications/QuickTerm.app/Contents/SharedSupport/quickterm"))
        XCTAssertEqual(HookScript.status(path: scriptPath).bakedBinary, present)

        // The baked path has gone: now it is repointed, once.
        try HookScript.write(to: scriptPath, binary: gone)
        XCTAssertTrue(HookScript.healIfStale(path: scriptPath, binary: present))
        XCTAssertEqual(HookScript.status(path: scriptPath).bakedBinary, present)
        XCTAssertFalse(HookScript.healIfStale(path: scriptPath, binary: present))
    }

    func testSelfHealLeavesAScriptThatIsNotOursAlone() throws {
        try Data("#!/bin/sh\n# somebody else\nexit 0\n".utf8)
            .write(to: URL(fileURLWithPath: scriptPath))
        XCTAssertFalse(HookScript.healIfStale(path: scriptPath, binary: "/opt/qt/quickterm"))
        XCTAssertEqual(try String(contentsOfFile: scriptPath, encoding: .utf8),
                       "#!/bin/sh\n# somebody else\nexit 0\n")
    }

    func testV1ScriptIsRecognizedMarkedNotOKAndHealedInPlaceOnlyForSameBinary() throws {
        let present = try stub(exit: 0)
        let v1 = """
        #!/bin/sh
        # quickterm-hook-script v1
        QT_BIN='\(present)'
        [ -n "${QUICKTERM_SOCKET:-}" ] && [ -n "${QUICKTERM_PANE:-}" ] && [ -n "${QUICKTERM_PANE_TOKEN:-}" ] || exit 0
        [ -x "$QT_BIN" ] || exit 0
        "$QT_BIN" agent-event --agent "$1" </dev/stdin >/dev/null 2>&1
        exit 0

        """
        try Data(v1.utf8).write(to: URL(fileURLWithPath: scriptPath))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)

        XCTAssertEqual(HookScript.bakedBinary(in: v1), present)
        XCTAssertFalse(HookScript.isCurrentVersion(in: v1))

        let status = HookScript.status(path: scriptPath)
        XCTAssertTrue(status.exists)
        XCTAssertEqual(status.bakedBinary, present)
        XCTAssertTrue(status.bakedBinaryExists)
        XCTAssertFalse(status.ok, "a v1 script must report ok == false so launch self-heal and install upgrade it")

        // A different build must not repoint a v1 script whose baked binary still exists.
        XCTAssertFalse(HookScript.healIfStale(path: scriptPath,
                                              binary: "/Applications/QuickTerm.app/Contents/SharedSupport/quickterm"))
        XCTAssertEqual(try String(contentsOfFile: scriptPath, encoding: .utf8), v1)

        // The matching copy upgrades v1 -> v3 in place, once.
        XCTAssertTrue(HookScript.healIfStale(path: scriptPath, binary: present))
        let upgraded = try String(contentsOfFile: scriptPath, encoding: .utf8)
        XCTAssertTrue(HookScript.isCurrentVersion(in: upgraded))
        XCTAssertEqual(HookScript.bakedBinary(in: upgraded), present)
        XCTAssertTrue(HookScript.status(path: scriptPath).ok)
        XCTAssertFalse(HookScript.healIfStale(path: scriptPath, binary: present))
    }

    func testV2ScriptIsRecognizedMarkedNotOKAndHealedInPlaceToV3() throws {
        let present = try stub(exit: 0)
        let v2 = """
        #!/bin/sh
        # quickterm-hook-script v2
        QT_BIN='\(present)'
        [ "${1:-}" = "antigravity" ] && printf '{}\\n'
        [ -n "${QUICKTERM_SOCKET:-}" ] && [ -n "${QUICKTERM_PANE:-}" ] && [ -n "${QUICKTERM_PANE_TOKEN:-}" ] || exit 0
        [ -x "$QT_BIN" ] || exit 0
        "$QT_BIN" agent-event --agent "$1" </dev/stdin >/dev/null 2>&1
        exit 0

        """
        try Data(v2.utf8).write(to: URL(fileURLWithPath: scriptPath))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)

        XCTAssertEqual(HookScript.bakedBinary(in: v2), present)
        XCTAssertFalse(HookScript.isCurrentVersion(in: v2))

        let status = HookScript.status(path: scriptPath)
        XCTAssertTrue(status.exists)
        XCTAssertEqual(status.bakedBinary, present)
        XCTAssertTrue(status.bakedBinaryExists)
        XCTAssertFalse(status.ok, "a v2 script must report ok == false so launch self-heal upgrades it to v3")

        // A different build must not repoint a v2 script whose baked binary still exists.
        XCTAssertFalse(HookScript.healIfStale(path: scriptPath,
                                              binary: "/Applications/QuickTerm.app/Contents/SharedSupport/quickterm"))
        XCTAssertEqual(try String(contentsOfFile: scriptPath, encoding: .utf8), v2)

        // The matching copy upgrades v2 -> v3 in place, once.
        XCTAssertTrue(HookScript.healIfStale(path: scriptPath, binary: present))
        let upgraded = try String(contentsOfFile: scriptPath, encoding: .utf8)
        XCTAssertTrue(upgraded.contains("# quickterm-hook-script v3"))
        XCTAssertTrue(HookScript.isCurrentVersion(in: upgraded))
        XCTAssertEqual(HookScript.bakedBinary(in: upgraded), present)
        XCTAssertTrue(HookScript.status(path: scriptPath).ok)
        XCTAssertFalse(HookScript.healIfStale(path: scriptPath, binary: present))
    }

    // MARK: Running it (the contract that matters)

    /// No QuickTerm in the environment: the hook is a no-op, immediately. This is what makes the
    /// same entry in `~/.claude/settings.json` harmless in Terminal.app, tmux or CI.
    func testWithoutTheEnvironmentItExitsZeroAtOnceAndSaysNothing() throws {
        try HookScript.write(to: scriptPath, binary: try stub(exit: 2))
        let started = Date()
        let run = try run(environment: [:])
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(run.stdout, "")
        XCTAssertEqual(run.stderr, "")
        // "Immediately" is the claim, not a benchmark: a spawn plus three `[ -n ]` tests. The
        // bound is loose enough for a loaded machine and still fails if the script ever starts
        // waiting for a socket.
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubLog.path),
                       "the CLI must not be spawned at all outside QuickTerm")
    }

    func testAMissingBinaryStillExitsZero() throws {
        try HookScript.write(to: scriptPath, binary: root.appendingPathComponent("not-there").path)
        XCTAssertEqual(try run(environment: paneEnvironment).status, 0)
    }

    func testABinaryThatFailsStillExitsZero() throws {
        try HookScript.write(to: scriptPath, binary: try stub(exit: 2))
        let run = try run(environment: paneEnvironment)
        XCTAssertEqual(run.status, 0, "exit 2 is 'QuickTerm is not running' — never the agent's problem")
        XCTAssertEqual(run.stdout, "")
        XCTAssertEqual(run.stderr, "")
    }

    func testStdinAndTheAgentIdReachTheBinary() throws {
        try HookScript.write(to: scriptPath, binary: try stub(exit: 0))
        let payload = String(repeating: "x", count: 4096)
        let run = try run(environment: paneEnvironment, stdin: payload)
        XCTAssertEqual(run.status, 0)
        let log = try String(contentsOf: stubLog, encoding: .utf8)
        // The stub writes down its arguments and the number of bytes it read from stdin.
        XCTAssertTrue(log.contains("agent-event --agent claude-code"), log)
        XCTAssertTrue(log.contains("bytes=4096"), log)
    }

    func testAntigravityEmitsEmptyJSONWithAndWithoutQuickTermWhileOthersEmitNothing() throws {
        try HookScript.write(to: scriptPath, binary: try stub(exit: 0))

        // Outside QuickTerm (no QUICKTERM_SOCKET): antigravity still receives `{}\n` and exits 0,
        // without spawning the CLI; claude-code emits 0 bytes.
        let agyOutside = try run(environment: [:], agent: "antigravity")
        XCTAssertEqual(agyOutside.status, 0)
        XCTAssertEqual(agyOutside.stdout, "{}\n")
        XCTAssertEqual(agyOutside.stderr, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubLog.path),
                       "the CLI must not be spawned outside QuickTerm")

        let claudeOutside = try run(environment: [:], agent: "claude-code")
        XCTAssertEqual(claudeOutside.status, 0)
        XCTAssertEqual(claudeOutside.stdout, "")
        XCTAssertEqual(claudeOutside.stderr, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubLog.path))

        // Inside QuickTerm (with QUICKTERM_SOCKET): antigravity still outputs exact `{}\n` while
        // forwarding stdin to the CLI; claude-code outputs 0 bytes.
        let agyInside = try run(environment: paneEnvironment, agent: "antigravity", stdin: #"{"hookEventName":"SessionStart"}"#)
        XCTAssertEqual(agyInside.status, 0)
        XCTAssertEqual(agyInside.stdout, "{}\n")
        XCTAssertEqual(agyInside.stderr, "")

        let claudeInside = try run(environment: paneEnvironment, agent: "claude-code", stdin: "{}")
        XCTAssertEqual(claudeInside.status, 0)
        XCTAssertEqual(claudeInside.stdout, "")
        XCTAssertEqual(claudeInside.stderr, "")

        let log = try String(contentsOf: stubLog, encoding: .utf8)
        XCTAssertTrue(log.contains("agent-event --agent antigravity"), log)
        XCTAssertTrue(log.contains("agent-event --agent claude-code"), log)
    }

    func testCursorEmitsEmptyJSONWhileGrokEmitsNothingWithAndWithoutQuickTerm() throws {
        try HookScript.write(to: scriptPath, binary: try stub(exit: 0))

        // Outside QuickTerm: cursor still outputs `{}\n` without spawning the CLI; grok outputs nothing.
        let cursorOutside = try run(environment: [:], agent: "cursor")
        XCTAssertEqual(cursorOutside.status, 0)
        XCTAssertEqual(cursorOutside.stdout, "{}\n")
        XCTAssertEqual(cursorOutside.stderr, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubLog.path))

        let grokOutside = try run(environment: [:], agent: "grok")
        XCTAssertEqual(grokOutside.status, 0)
        XCTAssertEqual(grokOutside.stdout, "")
        XCTAssertEqual(grokOutside.stderr, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubLog.path))

        // Inside QuickTerm: cursor outputs `{}\n` and forwards stdin; grok outputs nothing and forwards stdin.
        let cursorInside = try run(environment: paneEnvironment, agent: "cursor", stdin: #"{"hook_event_name":"stop"}"#)
        XCTAssertEqual(cursorInside.status, 0)
        XCTAssertEqual(cursorInside.stdout, "{}\n")
        XCTAssertEqual(cursorInside.stderr, "")

        let grokInside = try run(environment: paneEnvironment, agent: "grok", stdin: #"{"hook_event_name":"SessionStart"}"#)
        XCTAssertEqual(grokInside.status, 0)
        XCTAssertEqual(grokInside.stdout, "")
        XCTAssertEqual(grokInside.stderr, "")

        let log = try String(contentsOf: stubLog, encoding: .utf8)
        XCTAssertTrue(log.contains("agent-event --agent cursor"), log)
        XCTAssertTrue(log.contains("agent-event --agent grok"), log)
    }

    /// Grok loads third-party hook files (`~/.claude/settings.json`, `~/.cursor/hooks.json`) while
    /// setting `GROK_HOOK_EVENT`. The script drops non-grok invocations before calling the CLI,
    /// while still emitting `{}` for `cursor` and forwarding `grok` normally.
    func testGrokHookEventDropsClaudeCodeAndCursorWhileAllowingGrok() throws {
        try HookScript.write(to: scriptPath, binary: try stub(exit: 0))
        var env = paneEnvironment
        env["GROK_HOOK_EVENT"] = "SessionStart"

        let claude = try run(environment: env, agent: "claude-code", stdin: #"{"hook_event_name":"SessionStart"}"#)
        XCTAssertEqual(claude.status, 0)
        XCTAssertEqual(claude.stdout, "")
        XCTAssertEqual(claude.stderr, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubLog.path),
                       "GROK_HOOK_EVENT must drop claude-code hooks before invoking the CLI")

        let cursor = try run(environment: env, agent: "cursor", stdin: #"{"hook_event_name":"sessionStart"}"#)
        XCTAssertEqual(cursor.status, 0)
        XCTAssertEqual(cursor.stdout, "{}\n")
        XCTAssertEqual(cursor.stderr, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubLog.path),
                       "GROK_HOOK_EVENT must drop cursor hooks before invoking the CLI")

        let grok = try run(environment: env, agent: "grok", stdin: #"{"hook_event_name":"SessionStart"}"#)
        XCTAssertEqual(grok.status, 0)
        XCTAssertEqual(grok.stdout, "")
        XCTAssertEqual(grok.stderr, "")
        let log = try String(contentsOf: stubLog, encoding: .utf8)
        XCTAssertTrue(log.contains("agent-event --agent grok"), log)
        XCTAssertFalse(log.contains("claude-code"), log)
        XCTAssertFalse(log.contains("cursor"), log)
    }

    /// Cursor CLI loads `~/.claude/settings.json` with `CURSOR_VERSION` set. The script drops
    /// `claude-code` while allowing `cursor`, and still allows `grok` when `GROK_HOOK_EVENT` is
    /// also set (for example if Grok inherited `CURSOR_VERSION`).
    func testCursorVersionDropsClaudeCodeAllowsCursorAndDoesNotBlockGrok() throws {
        try HookScript.write(to: scriptPath, binary: try stub(exit: 0))
        var env = paneEnvironment
        env["CURSOR_VERSION"] = "2026.04.01"

        let claude = try run(environment: env, agent: "claude-code", stdin: #"{"hook_event_name":"SessionStart"}"#)
        XCTAssertEqual(claude.status, 0)
        XCTAssertEqual(claude.stdout, "")
        XCTAssertEqual(claude.stderr, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubLog.path),
                       "CURSOR_VERSION must drop claude-code hooks before invoking the CLI")

        let cursor = try run(environment: env, agent: "cursor", stdin: #"{"hook_event_name":"sessionStart"}"#)
        XCTAssertEqual(cursor.status, 0)
        XCTAssertEqual(cursor.stdout, "{}\n")
        XCTAssertEqual(cursor.stderr, "")
        var log = try String(contentsOf: stubLog, encoding: .utf8)
        XCTAssertTrue(log.contains("agent-event --agent cursor"), log)
        XCTAssertFalse(log.contains("claude-code"), log)

        // When GROK_HOOK_EVENT is also present alongside CURSOR_VERSION, grok must not be blocked.
        env["GROK_HOOK_EVENT"] = "UserPromptSubmit"
        let grok = try run(environment: env, agent: "grok", stdin: #"{"hook_event_name":"UserPromptSubmit"}"#)
        XCTAssertEqual(grok.status, 0)
        XCTAssertEqual(grok.stdout, "")
        XCTAssertEqual(grok.stderr, "")
        log = try String(contentsOf: stubLog, encoding: .utf8)
        XCTAssertTrue(log.contains("agent-event --agent grok"), log)
    }

    // MARK: Helpers

    private var stubLog: URL { root.appendingPathComponent("stub.log") }

    private var paneEnvironment: [String: String] {
        ["QUICKTERM_SOCKET": root.appendingPathComponent("socket").path,
         "QUICKTERM_PANE": UUID().uuidString,
         "QUICKTERM_PANE_TOKEN": "deadbeef"]
    }

    /// A stand-in for the `quickterm` CLI: writes down what it was called with and how much stdin
    /// it was handed, then exits with the code asked for.
    private func stub(exit code: Int) throws -> String {
        let path = root.appendingPathComponent("quickterm").path
        let text = """
        #!/bin/sh
        BYTES=$(wc -c | tr -d ' ')
        printf '%s bytes=%s\\n' "$*" "$BYTES" >> '\(stubLog.path)'
        exit \(code)
        """
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    private func run(environment: [String: String], agent: String = "claude-code", stdin: String = "{}")
        throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [scriptPath, agent]
        process.environment = environment
        let out = Pipe(), err = Pipe(), input = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input
        try process.run()
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try? input.fileHandleForWriting.close()
        let stdoutData = out.fileHandleForReading.readDataToEndOfFile()
        let stderrData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(decoding: stdoutData, as: UTF8.self),
                String(decoding: stderrData, as: UTF8.self))
    }
}
