import AppKit
import XCTest
@testable import QuickTerm

/// Agent resume data (session restore, spec decisions 13–18): which agent each terminal pane
/// offers to resume after a relaunch, and the command line that offer would type.
///
/// The session id comes from a program running in the pane and ends up in a line typed into the
/// user's shell, so most of these cases are about what is **refused**.
@MainActor
final class AgentResumeTests: XCTestCase {
    private static let claude = """
    id = "claude-code"
    name = "Claude Code"
    process = ["claude"]

    [resume]
    session = ["claude", "--resume", "{session}"]
    latest  = ["claude", "--continue"]
    """

    private func status(_ agent: String = "claude-code", session: String? = nil,
                        since: Date = Date(timeIntervalSince1970: 1_000)) -> AgentStatus {
        AgentStatus(agent: agent, name: agent, state: .idle, since: since, evidence: .hook,
                    sessionID: session)
    }

    private func running(_ agent: String = "claude-code", pid: pid_t = 100) -> AgentPresence {
        AgentPresence(byRule: [agent: [pid]])
    }

    // MARK: Validation and quoting

    func testSessionIDValidation() {
        XCTAssertTrue(AgentResume.isValidSessionID("a1b2c3d4"))
        XCTAssertTrue(AgentResume.isValidSessionID("sess_0f9e8d7c-6b5a-4321-abcd-ef0123456789"))
        XCTAssertTrue(AgentResume.isValidSessionID(String(repeating: "a", count: 128)), "128 is the upper bound")
        XCTAssertFalse(AgentResume.isValidSessionID("short"))
        XCTAssertFalse(AgentResume.isValidSessionID("a1b2c3d"), "seven characters is one too few")
        XCTAssertFalse(AgentResume.isValidSessionID(String(repeating: "a", count: 129)))
        XCTAssertFalse(AgentResume.isValidSessionID("abc'; rm -rf ~"))
        XCTAssertFalse(AgentResume.isValidSessionID("a b c d e f g h"))
        XCTAssertFalse(AgentResume.isValidSessionID("ａｂｃｄｅｆｇｈ"), "letters means ASCII letters")
        XCTAssertFalse(AgentResume.isValidSessionID("a1b2c3d4\n"))
    }

    /// Final review I1: an id that starts with `-` would reach the agent as an option, quoted or not.
    func testSessionIDMustStartWithALetterOrDigit() {
        XCTAssertFalse(AgentResume.isValidSessionID("--dangerously-skip-permissions"))
        XCTAssertFalse(AgentResume.isValidSessionID("--dangerously-bypass-approvals-and-sandbox"))
        XCTAssertFalse(AgentResume.isValidSessionID("-abcdefgh"))
        XCTAssertFalse(AgentResume.isValidSessionID("_abcdefgh"))
        XCTAssertTrue(AgentResume.isValidSessionID("6f1c2a3b-4d5e-4f60-8a71-92b3c4d5e6f7"), "a Claude Code uuid")
        XCTAssertTrue(AgentResume.isValidSessionID("0199a3f2-7c4e-7b21-9d5a-3e8f1c2b4a6d"), "a Codex uuid")
        XCTAssertTrue(AgentResume.isValidSessionID("cli_0f9e8d7c-6b5a-4321-abcd-ef0123456789_a1b2c3d4"),
                      "a kiro cli_<uuid>_<8> id")
    }

    /// The whole path refuses it: no resume line is built from it, and the quit-time record keeps
    /// no session id (the pane falls back to "no session", decision 16).
    func testLeadingDashIDNeverReachesTheResumeLine() throws {
        let rules = try AgentRules.parse(Self.claude)
        XCTAssertNil(AgentResume.command(rules: rules, session: "--dangerously-skip-permissions"))
        let pane = UUID()
        let records = AgentResume.records(statuses: [pane: status(session: "--dangerously-skip-permissions")],
                                          running: [pane: running()],
                                          directories: [pane: "/tmp/a"])
        XCTAssertEqual(records, [pane: AgentResumeRecord(agent: "claude-code", session: nil)])
    }

    func testResumeLineQuotesEveryArgument() {
        XCTAssertEqual(AgentResume.shellLine(["claude", "--resume", "a1b2c3d4"]),
                       "'claude' '--resume' 'a1b2c3d4'")
        XCTAssertEqual(AgentResume.shellLine(["echo", "it's"]), #"'echo' 'it'\''s'"#,
                       "a quote inside an argument closes, escapes and reopens")
    }

    func testCommandUsesLatestWithoutSession() throws {
        let rules = try AgentRules.parse(Self.claude)
        XCTAssertEqual(AgentResume.command(rules: rules, session: "a1b2c3d4"),
                       ["claude", "--resume", "a1b2c3d4"])
        XCTAssertEqual(AgentResume.command(rules: rules, session: nil), ["claude", "--continue"])
        XCTAssertNil(AgentResume.command(rules: rules, session: "abc'; rm -rf ~"),
                     "an id that fails the check is never typed, and never quietly becomes `latest`")

        let noResume = try AgentRules.parse(Self.claude.replacingOccurrences(
            of: "[resume]\nsession = [\"claude\", \"--resume\", \"{session}\"]\nlatest  = [\"claude\", \"--continue\"]",
            with: ""))
        XCTAssertNil(AgentResume.command(rules: noResume, session: "a1b2c3d4"))
        XCTAssertNil(AgentResume.command(rules: noResume, session: nil))

        let latestOnly = try AgentRules.parse(Self.claude.replacingOccurrences(
            of: "session = [\"claude\", \"--resume\", \"{session}\"]\n", with: ""))
        XCTAssertEqual(AgentResume.command(rules: latestOnly, session: nil), ["claude", "--continue"])
        XCTAssertNil(AgentResume.command(rules: latestOnly, session: "a1b2c3d4"),
                     "a known session is not swapped for whatever session is most recent")
    }

    // MARK: Which panes keep a record

    func testOnlyARunningAgentIsKept() {
        let alive = UUID(), exited = UUID(), otherAgent = UUID()
        let records = AgentResume.records(
            statuses: [alive: status(session: "a1b2c3d4"),
                       exited: status(session: "e5f6a7b8"),
                       otherAgent: status(session: "c9d0e1f2")],
            running: [alive: running(), otherAgent: running("codex")],
            directories: [alive: "/tmp/a", exited: "/tmp/b", otherAgent: "/tmp/c"])
        XCTAssertEqual(records, [alive: AgentResumeRecord(agent: "claude-code", session: "a1b2c3d4")],
                       "a status alone is not enough: the scan has to find that agent's own process")
    }

    func testAnInvalidSessionIsTreatedAsNoSession() {
        let pane = UUID()
        let records = AgentResume.records(statuses: [pane: status(session: "abc'; rm -rf ~")],
                                          running: [pane: running()],
                                          directories: [pane: "/tmp/a"])
        XCTAssertEqual(records, [pane: AgentResumeRecord(agent: "claude-code", session: nil)])
    }

    func testDuplicateSessionKeepsTheLatestPane() {
        let older = UUID(), newer = UUID()
        let records = AgentResume.records(
            statuses: [older: status(session: "a1b2c3d4", since: Date(timeIntervalSince1970: 1_000)),
                       newer: status(session: "a1b2c3d4", since: Date(timeIntervalSince1970: 2_000))],
            running: [older: running(pid: 1), newer: running(pid: 2)],
            directories: [older: "/tmp/a", newer: "/tmp/b"])
        XCTAssertEqual(records, [newer: AgentResumeRecord(agent: "claude-code", session: "a1b2c3d4")],
                       "the pane that reported the session last is the only one to offer it")

        let tie = AgentResume.records(
            statuses: [older: status(session: "a1b2c3d4"), newer: status(session: "a1b2c3d4")],
            running: [older: running(pid: 1), newer: running(pid: 2)],
            directories: [older: "/tmp/a", newer: "/tmp/b"])
        XCTAssertEqual(tie, [:], "with no pane later than the other, neither offers the session")
    }

    func testLatestNeedsASinglePaneInTheDirectory() {
        let alone = UUID(), shared1 = UUID(), shared2 = UUID(), withSession = UUID(), codex = UUID()
        let homeless = UUID()
        let records = AgentResume.records(
            statuses: [alone: status(), shared1: status(), shared2: status(),
                       withSession: status(session: "a1b2c3d4"), codex: status("codex"),
                       homeless: status()],
            running: [alone: running(), shared1: running(), shared2: running(),
                      withSession: running(), codex: running("codex"), homeless: running()],
            directories: [alone: "/tmp/alone", shared1: "/tmp/shared",
                          shared2: "/tmp/./shared/", withSession: "/tmp/codex",
                          codex: "/tmp/codex"])
        XCTAssertEqual(records[alone], AgentResumeRecord(agent: "claude-code", session: nil))
        XCTAssertNil(records[shared1], "two Claude Code panes in one directory: `latest` cannot tell them apart")
        XCTAssertNil(records[shared2], "paths are compared standardized")
        XCTAssertEqual(records[codex], AgentResumeRecord(agent: "codex", session: nil),
                       "another agent in the same directory does not count")
        XCTAssertEqual(records[withSession], AgentResumeRecord(agent: "claude-code", session: "a1b2c3d4"))
        XCTAssertNil(records[homeless], "with no saved directory there is no directory to resume in")

        // A pane with the agent running but no registry status still makes `latest` ambiguous.
        let lone = UUID(), unseen = UUID()
        let crowded = AgentResume.records(statuses: [lone: status()],
                                          running: [lone: running(pid: 1), unseen: running(pid: 2)],
                                          directories: [lone: "/tmp/x", unseen: "/tmp/x"])
        XCTAssertEqual(crowded, [:])
    }

    // MARK: Quit-time capture

    private func pane() throws -> Ghostty.SurfaceView {
        let appDelegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        return Ghostty.SurfaceView(try XCTUnwrap(appDelegate.ghostty.app),
                                   baseConfig: Ghostty.SurfaceConfiguration())
    }

    func testCaptureFillsEveryPaneAndClearsTheRest() throws {
        let found = try pane(), gone = try pane()
        found.pwd = "/tmp/found"
        gone.agentResumeRecord = AgentResumeRecord(agent: "codex", session: "stale-session-id")
        AgentResume.capture(into: [found, gone], enabled: true,
                            statuses: [found.id: status(session: "a1b2c3d4"),
                                       gone.id: status("codex", session: "stale-session-id")]) {
            ProcessScan.Result(byPane: [found.id: self.running()])
        }
        XCTAssertEqual(found.agentResumeRecord, AgentResumeRecord(agent: "claude-code", session: "a1b2c3d4"))
        XCTAssertNil(gone.agentResumeRecord, "a record from an earlier launch never outlives this quit")
    }

    func testCaptureOffClearsWithoutScanning() throws {
        let only = try pane()
        only.agentResumeRecord = AgentResumeRecord(agent: "claude-code", session: "a1b2c3d4")
        var scanned = false
        AgentResume.capture(into: [only], enabled: false,
                            statuses: [only.id: status(session: "a1b2c3d4")]) {
            scanned = true
            return ProcessScan.Result(byPane: [only.id: self.running()])
        }
        XCTAssertFalse(scanned, "`[restore] agent-resume = false` does not walk the process table")
        XCTAssertNil(only.agentResumeRecord)
    }

    func testCaptureWithoutAScanKeepsNothing() throws {
        let only = try pane()
        AgentResume.capture(into: [only], enabled: true,
                            statuses: [only.id: status(session: "a1b2c3d4")]) { nil }
        XCTAssertNil(only.agentResumeRecord, "no scan, no proof the agent was still running")
    }

    // MARK: Antigravity resume and idle carry-forward

    private static let antigravity = """
    id = "antigravity"
    name = "Antigravity"
    process = ["agy", "antigravity"]

    [fields]
    session = "$.session_id"

    [hooks]
    SessionStart  = "session"
    PreInvocation = "session"

    [resume]
    session = ["agy", "--resume", "{session}"]
    latest  = ["agy", "--continue"]
    """

    func testAntigravityResumeCommandGeneration() throws {
        let rules = try AgentRules.parse(Self.antigravity)
        let uuid = "11111111-1111-4111-8111-111111111111"
        XCTAssertEqual(AgentResume.command(rules: rules, session: uuid), ["agy", "--resume", uuid])
        XCTAssertEqual(AgentResume.command(rules: rules, session: nil), ["agy", "--continue"])
        XCTAssertNil(AgentResume.command(rules: rules, session: "--resume-bad"),
                     "a leading-dash session id must never reach the resume command")
    }

    func testAntigravityMultiPaneSameDirectoryKeepsDistinctSessions() {
        let paneA = UUID(), paneB = UUID()
        let sessionA = "11111111-1111-4111-8111-111111111111"
        let sessionB = "22222222-2222-4222-8222-222222222222"
        let since = Date(timeIntervalSince1970: 1_000)
        let statusA = AgentStatus(agent: "antigravity", name: "Antigravity", state: .idle,
                                  since: since, evidence: .programStatus, sessionID: sessionA)
        let statusB = AgentStatus(agent: "antigravity", name: "Antigravity", state: .idle,
                                  since: since, evidence: .programStatus, sessionID: sessionB)
        let records = AgentResume.records(
            statuses: [paneA: statusA, paneB: statusB],
            running: [paneA: running("antigravity", pid: 101),
                      paneB: running("antigravity", pid: 102)],
            directories: [paneA: "/tmp/shared-workspace", paneB: "/tmp/shared-workspace"])
        XCTAssertEqual(records, [
            paneA: AgentResumeRecord(agent: "antigravity", session: sessionA),
            paneB: AgentResumeRecord(agent: "antigravity", session: sessionB),
        ])
    }

    func testNoteAcceptedResumeSeedsSessionIDAcrossIdleRestart() throws {
        let appDelegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let host = try XCTUnwrap(appDelegate.screens.primary)
        let surface = try pane()
        surface.pwd = "/tmp/shared-workspace"

        let locator = NoticeLocatorStub()
        locator.entries[surface.id] = .init(
            pane: surface, controller: host, workspace: 0,
            activity: PaneActivity(appActive: false, screenKey: false,
                                   workspaceVisible: false, focused: false))

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let center = NoticeCenter(locator: locator, clock: { now })
        let programs = ProgramStatusStore(clock: { now })
        let registry = AgentRegistry(
            rules: [try AgentRules.parse(Self.antigravity)],
            center: center, locator: locator, programStatus: programs, clock: { now })
        registry.settings.enabled = ["antigravity"]
        registry.listenToProgramStatus()

        let sessionID = "11111111-1111-4111-8111-111111111111"
        registry.noteAcceptedResume(
            pane: surface.id,
            record: AgentResumeRecord(agent: "antigravity", session: sessionID))

        programs.receive(
            ProgramStatusReport(state: .idle, kind: nil, progress: nil, id: [],
                                app: "antigravity", title: nil, message: nil),
            pane: surface.id, foregroundGroup: 100)

        let seeded = try XCTUnwrap(registry.status(pane: surface.id))
        XCTAssertEqual(seeded.agent, "antigravity")
        XCTAssertEqual(seeded.state, .idle)
        XCTAssertEqual(seeded.evidence, .programStatus)
        XCTAssertEqual(seeded.sessionID, sessionID)

        AgentResume.capture(into: [surface], enabled: true, statuses: registry.allStatuses) {
            ProcessScan.Result(byPane: [surface.id: self.running("antigravity")])
        }
        XCTAssertEqual(surface.agentResumeRecord,
                       AgentResumeRecord(agent: "antigravity", session: sessionID),
                       "a second quit before any new prompt still captures the exact resumed session")
    }

    // MARK: OSC 7501 foreground-matched programRunning

    func testProgramRunningKeepsForegroundMatchedPiPanesAndSuppressesDirectoryConflicts() {
        let withSession = UUID()
        let uniqueLatest = UUID()
        let conflictA = UUID()
        let conflictB = UUID()
        let unstatusedRival = UUID()
        let aloneWithRival = UUID()
        let notRunning = UUID()

        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let sessionID = "11111111-1111-4111-8111-111111111111"

        func piStatus(session: String? = nil) -> AgentStatus {
            AgentStatus(agent: "pi", name: "Pi", state: .idle, since: since,
                        evidence: .programStatus, sessionID: session)
        }

        let records = AgentResume.records(
            statuses: [
                withSession: piStatus(session: sessionID),
                uniqueLatest: piStatus(),
                conflictA: piStatus(),
                conflictB: piStatus(),
                aloneWithRival: piStatus(),
                notRunning: piStatus(session: "22222222-2222-4222-8222-222222222222")
            ],
            running: [:],
            programRunning: [
                withSession: ["pi"],
                uniqueLatest: ["pi"],
                conflictA: ["pi"],
                conflictB: ["pi"],
                aloneWithRival: ["pi"],
                unstatusedRival: ["pi"]
            ],
            directories: [
                withSession: "/tmp/shared-dir",
                uniqueLatest: "/tmp/unique-dir",
                conflictA: "/tmp/conflict-dir",
                conflictB: "/tmp/./conflict-dir/",
                aloneWithRival: "/tmp/rival-dir",
                unstatusedRival: "/tmp/rival-dir",
                notRunning: "/tmp/stopped-dir"
            ]
        )

        XCTAssertEqual(records[withSession],
                       AgentResumeRecord(agent: "pi", session: sessionID))
        XCTAssertEqual(records[uniqueLatest],
                       AgentResumeRecord(agent: "pi", session: nil))
        XCTAssertNil(records[conflictA],
                     "two foreground-matched pi panes in the same directory must suppress latest")
        XCTAssertNil(records[conflictB],
                     "paths are compared standardized for programRunning rivals too")
        XCTAssertNil(records[aloneWithRival],
                     "an unstatused programRunning rival in the same directory must suppress latest")
        XCTAssertNil(records[notRunning],
                     "a pi status without process scan or foreground-matched programRunning is dropped")
    }

    func testQuitRefreshResolvesLiveSessionIDBeforeCaptureDisambiguatingSharedDirectory() throws {
        let appDelegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let host = try XCTUnwrap(appDelegate.screens.primary)
        let surfaceA = try pane()
        let surfaceB = try pane()
        surfaceA.pwd = "/tmp/shared-workspace"
        surfaceB.pwd = "/tmp/shared-workspace"

        let locator = NoticeLocatorStub()
        for surface in [surfaceA, surfaceB] {
            locator.entries[surface.id] = .init(
                pane: surface, controller: host, workspace: 0,
                activity: PaneActivity(appActive: false, screenKey: false,
                                       workspaceVisible: false, focused: false))
        }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let center = NoticeCenter(locator: locator, clock: { now })
        let programs = ProgramStatusStore(clock: { now })
        var activeSessionsByPID: [pid_t: String] = [:]
        let registry = AgentRegistry(
            rules: [try AgentRules.parse(Self.antigravity)],
            center: center, locator: locator, programStatus: programs, clock: { now })
        registry.activeSessionLookup = { _, pids in
            for pid in pids {
                if let sid = activeSessionsByPID[pid] { return sid }
            }
            return nil
        }
        registry.settings.enabled = ["antigravity"]
        registry.listenToProgramStatus()

        let sessionA = "11111111-1111-4111-8111-111111111111"
        let sessionB = "22222222-2222-4222-8222-222222222222"

        // Both panes start with OSC 7501 idle and process presence before any session id is known.
        programs.receive(
            ProgramStatusReport(state: .idle, kind: nil, progress: nil, id: [],
                                app: "antigravity", title: nil, message: nil),
            pane: surfaceA.id, foregroundGroup: 101)
        programs.receive(
            ProgramStatusReport(state: .idle, kind: nil, progress: nil, id: [],
                                app: "antigravity", title: nil, message: nil),
            pane: surfaceB.id, foregroundGroup: 102)
        registry.apply(.processes(running("antigravity", pid: 101)), pane: surfaceA.id)
        registry.apply(.processes(running("antigravity", pid: 102)), pane: surfaceB.id)
        XCTAssertNil(registry.status(pane: surfaceA.id)?.sessionID)
        XCTAssertNil(registry.status(pane: surfaceB.id)?.sessionID)

        // Later each agy process opens its own conversation lock on disk without firing a hook.
        activeSessionsByPID = [101: sessionA, 102: sessionB]
        for surface in [surfaceA, surfaceB] {
            _ = registry.statusRefreshingSessionTitle(pane: surface.id)
        }

        AgentResume.capture(into: [surfaceA, surfaceB], enabled: true, statuses: registry.allStatuses) {
            ProcessScan.Result(byPane: [
                surfaceA.id: self.running("antigravity", pid: 101),
                surfaceB.id: self.running("antigravity", pid: 102),
            ])
        }
        XCTAssertEqual(surfaceA.agentResumeRecord,
                       AgentResumeRecord(agent: "antigravity", session: sessionA))
        XCTAssertEqual(surfaceB.agentResumeRecord,
                       AgentResumeRecord(agent: "antigravity", session: sessionB))
    }

    // MARK: Unconsumed ResumeOffer carry-forward across clean quits

    private func attachPendingOffer(to surface: Ghostty.SurfaceView,
                                    record: AgentResumeRecord,
                                    rules: AgentRules) throws {
        surface.restoredAgentResume = record
        surface.resumeOffer = try XCTUnwrap(ResumeOffer(
            record: record, rules: rules, snapshot: { "" }, send: { _ in }))
    }

    func testCaptureCarriesForwardUnconsumedResumeOfferAcrossCleanQuit() throws {
        let rules = try AgentRules.parse(Self.claude)
        let untouched = try pane()
        untouched.pwd = NSTemporaryDirectory()
        let record = AgentResumeRecord(agent: "claude-code", session: "a1b2c3d4")
        try attachPendingOffer(to: untouched, record: record, rules: rules)

        let dismissed = try pane()
        dismissed.pwd = NSTemporaryDirectory()
        try attachPendingOffer(to: dismissed, record: AgentResumeRecord(agent: "claude-code", session: "e5f6a7b8"),
                               rules: rules)
        dismissed.dismissResumeOffer()

        let accepted = try pane()
        accepted.pwd = NSTemporaryDirectory()
        try attachPendingOffer(to: accepted, record: AgentResumeRecord(agent: "claude-code", session: "c9d0e1f2"),
                               rules: rules)
        accepted.acceptResumeOffer()
        defer { accepted.dismissResumeOffer() }

        AgentResume.capture(into: [untouched, dismissed, accepted], enabled: true, statuses: [:]) {
            ProcessScan.Result(byPane: [:])
        }
        XCTAssertEqual(untouched.agentResumeRecord, record,
                       "an untouched pane with an active ResumeOffer carries its record across a clean quit")
        XCTAssertNil(dismissed.agentResumeRecord, "a dismissed offer is not carried forward")
        XCTAssertNil(accepted.agentResumeRecord, "an accepted offer without a live agent is not carried forward")
    }

    func testCaptureDropsCarriedOfferWhenConflictingWithLiveAgent() throws {
        let rules = try AgentRules.parse(Self.claude)
        let untouchedSession = try pane()
        untouchedSession.pwd = NSTemporaryDirectory()
        try attachPendingOffer(to: untouchedSession,
                               record: AgentResumeRecord(agent: "claude-code", session: "a1b2c3d4"),
                               rules: rules)

        let liveResumed = try pane()
        liveResumed.pwd = NSTemporaryDirectory()

        let untouchedLatest = try pane()
        untouchedLatest.pwd = "/tmp/shared-dir"
        try attachPendingOffer(to: untouchedLatest,
                               record: AgentResumeRecord(agent: "claude-code", session: nil),
                               rules: rules)

        let liveSameDir = try pane()
        liveSameDir.pwd = "/tmp/./shared-dir/"

        AgentResume.capture(
            into: [untouchedSession, liveResumed, untouchedLatest, liveSameDir],
            enabled: true,
            statuses: [
                liveResumed.id: status(session: "a1b2c3d4"),
                liveSameDir.id: status(session: "f0e1d2c3"),
            ]
        ) {
            ProcessScan.Result(byPane: [
                liveResumed.id: self.running("claude-code", pid: 101),
                liveSameDir.id: self.running("claude-code", pid: 102),
            ])
        }

        XCTAssertEqual(liveResumed.agentResumeRecord,
                       AgentResumeRecord(agent: "claude-code", session: "a1b2c3d4"))
        XCTAssertNil(untouchedSession.agentResumeRecord,
                     "a carried session offer yields when another pane is actively running that session")
        XCTAssertEqual(liveSameDir.agentResumeRecord,
                       AgentResumeRecord(agent: "claude-code", session: "f0e1d2c3"))
        XCTAssertNil(untouchedLatest.agentResumeRecord,
                     "a carried latest offer is dropped when the same agent is running in that directory")
    }
}
