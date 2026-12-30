import XCTest
@testable import QuickTerm

/// **Precedence** (plan §2.4), against a fixed clock.
///
/// Every case here is a claim about which source is allowed to contradict which: a hook beats
/// everything, an OSC text may only speak when no hook has been heard recently, and the process
/// scan is presence and never a state. Get one of these backwards and the failure mode is not a
/// crash — it is an approval prompt quietly overwritten by a "task complete" banner.
final class AgentStateReducerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private static let text = """
    id = "demo"
    name = "Demo"
    process = ["demo"]

    [fields]
    session = "$.session_id"
    message = "$.message"
    tool    = "$.tool_name"
    summary = ["$.tool_input.command", "$.message"]

    [hooks]
    SessionStart      = "idle"
    UserPromptSubmit  = "working:thinking"
    PreToolUse        = "working:tool"
    PermissionRequest = "blocked:approval"
    Stop              = "done"
    SessionEnd        = "released"

    [hooks.Notification]
    field = "$.notification_type"

    [hooks.Notification.values]
    permission_prompt = "blocked:approval"

    [notifications]
    "Demo needs your permission" = "blocked:approval"
    "Demo finished"              = "done"
    """

    private var rules: AgentRules!

    override func setUpWithError() throws {
        try super.setUpWithError()
        rules = try AgentRules.parse(Self.text)
    }

    private func hook(_ event: String, tool: String? = nil, command: String? = nil,
                      session: String? = nil, notification: String? = nil) -> PaneSignal {
        .hook(agent: "demo", payload: AgentEventPayload(
            hookEventName: event, notificationType: notification, sessionID: session,
            toolName: tool, toolInput: command.map { ["command": $0] }))
    }

    private func reduce(_ signal: PaneSignal, current: AgentStatus? = nil,
                        at offset: TimeInterval = 0) -> AgentReduction {
        AgentStateReducer.reduce(signal, rules: rules, current: current,
                                 now: now.addingTimeInterval(offset))
    }

    // MARK: 1. Hooks

    func testHookSetsTheStateAndTakesItsTextFromTheRuleFile() {
        let result = reduce(hook("PreToolUse", tool: "Bash", command: "npm test", session: "s1"))
        XCTAssertEqual(result.kind, .changed)
        let status = result.status
        XCTAssertEqual(status?.state, .working)
        XCTAssertEqual(status?.detail, .tool)
        XCTAssertEqual(status?.tool, "Bash")
        XCTAssertEqual(status?.message, "npm test", "summary wins over message")
        XCTAssertEqual(status?.sessionID, "s1")
        XCTAssertEqual(status?.evidence, .hook)
        XCTAssertEqual(status?.lastHookAt, now)
        XCTAssertEqual(status?.since, now)
    }

    func testKeyedEventReadsItsFieldAndAnUnmappedValueChangesNothing() {
        let mapped = reduce(hook("Notification", notification: "permission_prompt"))
        XCTAssertEqual(mapped.status?.detail, .approval)
        let unmapped = reduce(hook("Notification", notification: "something_new"),
                              current: mapped.status)
        XCTAssertEqual(unmapped.kind, .none)
        XCTAssertEqual(unmapped.status?.detail, .approval, "the state it had is left alone")
    }

    /// An event no rule maps is still news that the agent is alive: `lastHookAt` moves, which is
    /// what keeps the OSC fallback quiet for an agent whose hooks are installed.
    func testAnUnmappedHookStillBumpsLastHookAt() {
        let first = reduce(hook("PreToolUse", tool: "Bash"))
        let later = reduce(hook("PostToolUse"), current: first.status, at: 3)
        XCTAssertEqual(later.kind, .none)
        XCTAssertEqual(later.status?.lastHookAt, now.addingTimeInterval(3))
        XCTAssertEqual(later.status?.state, .working)
    }

    /// `since` is "how long has it been like this", so a repeated hook for the same state must
    /// not reset it — the strip's elapsed time is read off it.
    func testSinceOnlyMovesWhenTheStateDoes() {
        let first = reduce(hook("PreToolUse", tool: "Bash"))
        let same = reduce(hook("PreToolUse", tool: "Bash"), current: first.status, at: 30)
        XCTAssertEqual(same.kind, .none)
        XCTAssertEqual(same.status?.since, now)
        let other = reduce(hook("PreToolUse", tool: "Write"), current: first.status, at: 40)
        XCTAssertEqual(other.kind, .changed, "a different tool is a change worth reporting")
        XCTAssertEqual(other.status?.since, now, "…but the state did not move, so since does not")
    }

    func testReleasedTagRemovesTheAgent() {
        let live = reduce(hook("SessionStart")).status
        let gone = reduce(hook("SessionEnd"), current: live)
        XCTAssertEqual(gone.kind, .released)
        XCTAssertNil(gone.status)
    }

    // MARK: 2. The OSC fallback

    func testNotificationIsIgnoredInsideTheRecencyWindow() {
        let hooked = reduce(hook("PermissionRequest", tool: "Bash")).status
        let osc = reduce(.notification(title: "Demo finished", body: ""), current: hooked, at: 2)
        XCTAssertEqual(osc.kind, .none)
        XCTAssertEqual(osc.status?.state, .blocked,
                       "a fresh hook may not be contradicted by an OSC text")
    }

    func testNotificationSpeaksOutsideTheRecencyWindow() {
        let hooked = reduce(hook("PermissionRequest", tool: "Bash")).status
        let osc = reduce(.notification(title: "Demo finished", body: "all done"),
                         current: hooked, at: AgentStateReducer.hookRecency + 1)
        XCTAssertEqual(osc.kind, .changed)
        XCTAssertEqual(osc.status?.state, .done)
        XCTAssertEqual(osc.status?.evidence, .notification)
        XCTAssertEqual(osc.status?.message, "all done")
        XCTAssertNil(osc.status?.tool, "an OSC text names no tool")
    }

    func testAnUnmatchedNotificationChangesNothing() {
        let result = reduce(.notification(title: "Some other program", body: "hi"))
        XCTAssertEqual(result.kind, .none)
        XCTAssertNil(result.status)
    }

    /// The OSC text arriving **before** the hook that describes the same prompt: the second
    /// signal is an evidence upgrade, not a second alarm.
    func testOSCBeforeHookIsAnEvidenceUpgrade() {
        let osc = reduce(.notification(title: "Demo needs your permission", body: "run npm test"))
        XCTAssertEqual(osc.kind, .changed)
        XCTAssertEqual(osc.status?.evidence, .notification)

        let hooked = reduce(hook("PermissionRequest"), current: osc.status, at: 0.2)
        XCTAssertEqual(hooked.kind, .evidenceUpgrade)
        XCTAssertEqual(hooked.status?.evidence, .hook)
        XCTAssertEqual(hooked.status?.since, osc.status?.since, "the same prompt, still waiting")
    }

    // MARK: 3. Presence

    func testPresenceCreatesUnknownOnlyWhenNothingIsKnown() {
        let fresh = reduce(.processes([42]))
        XCTAssertEqual(fresh.kind, .changed)
        XCTAssertEqual(fresh.status?.state, .unknown)
        XCTAssertEqual(fresh.status?.evidence, .process)
        XCTAssertEqual(fresh.status?.seenByScan, true)

        let hooked = reduce(hook("PermissionRequest"), current: fresh.status).status
        let again = reduce(.processes([42]), current: hooked)
        XCTAssertEqual(again.kind, .none)
        XCTAssertEqual(again.status?.state, .blocked, "presence never overwrites a state")
    }

    func testPresenceLossReleasesOnlyWhatTheScanHadSeen() {
        let seen = reduce(.processes([42])).status
        XCTAssertEqual(reduce(.processes([]), current: seen).kind, .released)

        // An agent the scan never saw (the interpreter case) is released by its own SessionEnd,
        // never by an empty scan result.
        let hookOnly = reduce(hook("SessionStart")).status
        let empty = reduce(.processes([]), current: hookOnly)
        XCTAssertEqual(empty.kind, .none)
        XCTAssertEqual(empty.status?.state, .idle)
    }

    /// Presence is read **per rule**: a pass that found somebody else's process found nothing of
    /// ours, and a pane that already belongs to another rule is not this one's to claim.
    func testPresenceIsReadPerRuleAndNeverClaimsAnotherRulesPane() {
        XCTAssertEqual(reduce(.processes(["somebody-else": [42]])).kind, .none,
                       "another rule's process is not our presence")
        XCTAssertEqual(reduce(.processes(["demo": [42]])).kind, .changed)

        let foreign = AgentStatus(agent: "somebody-else", name: "Else", state: .blocked,
                                  detail: .approval, since: now, evidence: .hook)
        let claimed = reduce(.processes(["demo": [42]]), current: foreign)
        XCTAssertEqual(claimed.kind, .none, "presence may only create a status where none exists")
        XCTAssertEqual(claimed.status?.agent, "somebody-else")
    }

    func testChildExitedReleases() {
        let live = reduce(hook("PermissionRequest")).status
        XCTAssertEqual(reduce(.childExited, current: live).kind, .released)
        XCTAssertEqual(reduce(.childExited, current: nil).kind, .none)
    }

    // MARK: Reports

    func testAReportIsAsAuthoritativeAsAHook() {
        let hooked = reduce(hook("PermissionRequest", tool: "Bash")).status
        let report = reduce(.report(source: "herdr", agent: "demo", state: .idle, message: "done"),
                            current: hooked, at: 1)
        XCTAssertEqual(report.kind, .changed)
        XCTAssertEqual(report.status?.state, .idle)
        XCTAssertEqual(report.status?.evidence, .report)
        XCTAssertNil(report.status?.detail, "an approval detail may not survive into idle")
    }

    /// A status belonging to another agent is not this signal's history.
    func testASignalFromAnotherAgentStartsFresh() {
        var other = reduce(hook("PermissionRequest", tool: "Bash")).status
        other?.evidence = .hook
        let foreign = AgentStatus(agent: "somebody-else", name: "Else", state: .blocked,
                                  detail: .approval, since: now, evidence: .hook)
        let result = reduce(hook("SessionStart"), current: foreign)
        XCTAssertEqual(result.kind, .changed)
        XCTAssertEqual(result.status?.agent, "demo")
    }

    /// Spec decision 8 (`hook > program status > notification > process presence`): when the scan
    /// guessed one agent from an executable basename (`gemini`) and the process itself then emits
    /// OSC 7501 under another enabled agent's name (`app=antigravity`), program status takes over
    /// the `.process` placeholder — and never takes over a status backed by a real signal.
    func testProgramStatusTakesOverProcessPresenceOfAnotherAgentOnly() {
        let foreignProcess = AgentStatus(agent: "somebody-else", name: "Else", state: .unknown,
                                         since: now, evidence: .process, seenByScan: true)
        let working = ProgramStatusStore.Record(
            report: ProgramStatusReport(state: .working, kind: nil, progress: 25, id: [],
                                        app: "demo", title: nil, message: "thinking"),
            foregroundGroup: 100, updatedAt: now.addingTimeInterval(5))
        let cleared = ProgramStatusStore.Record(
            report: ProgramStatusReport(state: .clear, kind: nil, progress: nil, id: [],
                                        app: "demo", title: nil, message: nil),
            foregroundGroup: 100, updatedAt: now.addingTimeInterval(5))

        let emptyClear = reduce(.programStatus(cleared), current: foreignProcess, at: 5)
        XCTAssertEqual(emptyClear.kind, .none, "a clear for an absent agent leaves presence alone")
        XCTAssertEqual(emptyClear.status, foreignProcess)

        let taken = reduce(.programStatus(working), current: foreignProcess, at: 5)
        XCTAssertEqual(taken.kind, .changed)
        XCTAssertEqual(taken.status?.agent, "demo")
        XCTAssertEqual(taken.status?.name, "Demo")
        XCTAssertEqual(taken.status?.state, .working)
        XCTAssertEqual(taken.status?.evidence, .programStatus)
        XCTAssertEqual(taken.status?.seenByScan, false,
                       "the scan saw somebody-else's binary name, not demo's")
        XCTAssertEqual(taken.status?.progress, 25)
        XCTAssertEqual(taken.status?.message, "thinking")

        for evidence in [NoticeEvidence.hook, .report, .notification, .programStatus] {
            let held = AgentStatus(agent: "somebody-else", name: "Else", state: .idle,
                                   since: now, evidence: evidence)
            let refused = reduce(.programStatus(working), current: held, at: 5)
            XCTAssertEqual(refused.kind, .none, "\(evidence) outranks or holds against another agent's report")
            XCTAssertEqual(refused.status?.agent, "somebody-else")
        }
    }

    // MARK: 5. A session that ended stays ended

    /// The trace of 2026-09-26: Claude Code's `Stop` reached the socket 50 ms after its
    /// `SessionEnd`, and built the status back with nothing left to take it down. A release
    /// leaves a tombstone, and the reducer says which later signals are that session's stragglers.
    func testAReleaseLeavesATombstoneAndNamesItsStragglers() throws {
        let live = reduce(hook("Stop", session: "s1")).status
        let end = reduce(hook("SessionEnd", session: "s1"), current: live)
        XCTAssertEqual(end.kind, .released)
        let tomb = try XCTUnwrap(end.released)
        XCTAssertEqual(tomb, AgentStateReducer.ReleasedSession(agent: "demo", session: "s1", at: now))

        func straggler(_ signal: PaneSignal, after offset: TimeInterval,
                       rules: AgentRules? = nil) -> Bool {
            AgentStateReducer.isStraggler(signal, rules: rules ?? self.rules, released: tomb,
                                          now: now.addingTimeInterval(offset))
        }
        XCTAssertTrue(straggler(hook("Stop", session: "s1"), after: 0.05), "the Stop that lost the race")
        XCTAssertTrue(straggler(hook("Stop", session: "s1"),
                                after: AgentStateReducer.releasedSessionGrace - 0.001),
                      "the last instant inside the grace")
        XCTAssertTrue(straggler(.notification(title: "Demo finished", body: ""), after: 1),
                      "the text printed on the way out races the exit the same way")
        XCTAssertFalse(straggler(.notification(title: "Tests passed", body: ""), after: 1),
                       "a text this agent's rules do not map belongs to whatever printed it")
        XCTAssertFalse(straggler(.notification(title: "Demo needs your permission", body: ""), after: 1),
                       "an agent asking for the user is alive, by text as by hook")
        XCTAssertFalse(straggler(hook("SessionEnd", session: "s1"), after: 1),
                       "another end of the same session passes and re-anchors the tombstone")
        XCTAssertFalse(straggler(hook("SessionStart", session: "s2"), after: 0.05), "a new session")
        XCTAssertFalse(straggler(hook("PermissionRequest", tool: "Bash", session: "s1"), after: 0.05),
                       "an agent asking for the user is alive: a resumed session's prompt is never dropped")
        XCTAssertFalse(straggler(hook("Stop", session: "s1"),
                                 after: AgentStateReducer.releasedSessionGrace), "the grace has passed")
        XCTAssertFalse(straggler(.childExited, after: 0.05), "a child exiting is about the present")
        let other = try AgentRules.parse(Self.text.replacingOccurrences(of: "id = \"demo\"",
                                                                        with: "id = \"other\""))
        XCTAssertFalse(straggler(hook("Stop", session: "s1"), after: 0.05, rules: other),
                       "another agent's hook")

        // A SessionEnd nobody had a status for still leaves a tombstone; so does the child exiting.
        XCTAssertEqual(reduce(hook("SessionEnd", session: "s3")).released?.session, "s3")
        // Another session's end is not this status's end (`/clear`: SessionEnd(old) and
        // SessionStart(new) arrive in either order): the old session gets its tombstone, the new
        // session keeps its status.
        let fresh = reduce(hook("SessionStart", session: "s2")).status
        let stale = reduce(hook("SessionEnd", session: "s1"), current: fresh)
        XCTAssertEqual(stale.kind, .none)
        XCTAssertEqual(stale.status, fresh)
        XCTAssertEqual(stale.released?.session, "s1")
        XCTAssertEqual(reduce(.childExited, current: live).released?.session, "s1")
        // A tombstone that knows no session id has nothing to compare a hook against: it shadows
        // the agent's text, not its hooks — a SessionStart of a new session must get through.
        let blind = AgentStateReducer.ReleasedSession(agent: "demo", session: nil, at: now)
        XCTAssertFalse(AgentStateReducer.isStraggler(hook("SessionStart", session: "s9"), rules: rules,
                                                     released: blind, now: now))
        XCTAssertTrue(AgentStateReducer.isStraggler(.notification(title: "Demo finished", body: ""),
                                                    rules: rules, released: blind, now: now))
    }

    // MARK: 6. Session-only hooks alongside native OSC 7501

    private static let antigravityText = """
    id = "antigravity"
    name = "Antigravity"
    process = ["agy", "antigravity"]

    [fields]
    session = "$.session_id"

    [hooks]
    SessionStart  = "session"
    PreInvocation = "session"
    """

    private func programRecord(_ state: ProgramStatusReport.State,
                               kind: ProgramStatusReport.Kind? = nil,
                               app: String = "antigravity",
                               title: String? = nil,
                               message: String? = nil,
                               at offset: TimeInterval) -> PaneSignal {
        .programStatus(ProgramStatusStore.Record(
            report: ProgramStatusReport(state: state, kind: kind, progress: nil, id: [],
                                        app: app, title: title, message: message),
            foregroundGroup: 100, updatedAt: now.addingTimeInterval(offset)))
    }

    func testSessionHookBeforeProgramStatusPreservesSessionIDAndLeavesOSCAuthoritative() throws {
        let agyRules = try AgentRules.parse(Self.antigravityText)
        let sessionID = "11111111-1111-4111-8111-111111111111"

        let started = AgentStateReducer.reduce(
            .hook(agent: "antigravity",
                  payload: AgentEventPayload(hookEventName: "SessionStart", sessionID: sessionID)),
            rules: agyRules, current: nil, now: now)
        XCTAssertEqual(started.kind, .none)
        XCTAssertEqual(started.status?.agent, "antigravity")
        XCTAssertEqual(started.status?.state, .unknown)
        XCTAssertEqual(started.status?.evidence, .process)
        XCTAssertEqual(started.status?.sessionID, sessionID)
        XCTAssertNil(started.status?.lastHookAt)
        XCTAssertEqual(started.status?.seenByScan, true)

        let working = AgentStateReducer.reduce(
            programRecord(.working, message: "thinking", at: 1),
            rules: agyRules, current: started.status, now: now.addingTimeInterval(1))
        XCTAssertEqual(working.kind, .changed)
        XCTAssertEqual(working.status?.state, .working)
        XCTAssertEqual(working.status?.evidence, .programStatus)
        XCTAssertEqual(working.status?.sessionID, sessionID)
        XCTAssertNil(working.status?.lastHookAt)

        let blocked = AgentStateReducer.reduce(
            programRecord(.blocked, kind: .permission, message: "Run command", at: 2),
            rules: agyRules, current: working.status, now: now.addingTimeInterval(2))
        XCTAssertEqual(blocked.kind, .changed)
        XCTAssertEqual(blocked.status?.state, .blocked)
        XCTAssertEqual(blocked.status?.detail, .approval)
        XCTAssertEqual(blocked.status?.evidence, .programStatus)
        XCTAssertEqual(blocked.status?.sessionID, sessionID)
        XCTAssertNil(blocked.status?.lastHookAt)

        let done = AgentStateReducer.reduce(
            programRecord(.done, at: 3),
            rules: agyRules, current: blocked.status, now: now.addingTimeInterval(3))
        XCTAssertEqual(done.kind, .changed)
        XCTAssertEqual(done.status?.state, .done)
        XCTAssertEqual(done.status?.evidence, .programStatus)
        XCTAssertEqual(done.status?.sessionID, sessionID)
        XCTAssertNil(done.status?.lastHookAt)

        let cleared = AgentStateReducer.reduce(
            programRecord(.clear, at: 4),
            rules: agyRules, current: done.status, now: now.addingTimeInterval(4))
        XCTAssertEqual(cleared.kind, .released)
        XCTAssertNil(cleared.status)
        XCTAssertEqual(cleared.released,
                       AgentStateReducer.ReleasedSession(agent: "antigravity", session: sessionID,
                                                         at: now.addingTimeInterval(4)))
    }

    func testSessionHookAfterProgramStatusUpdatesSessionIDInPlace() throws {
        let agyRules = try AgentRules.parse(Self.antigravityText)
        let firstID = "11111111-1111-4111-8111-111111111111"
        let secondID = "22222222-2222-4222-8222-222222222222"

        let idle = AgentStateReducer.reduce(
            programRecord(.idle, at: 0),
            rules: agyRules, current: nil, now: now)
        XCTAssertEqual(idle.kind, .changed)
        XCTAssertEqual(idle.status?.state, .idle)
        XCTAssertEqual(idle.status?.evidence, .programStatus)
        XCTAssertNil(idle.status?.sessionID)
        XCTAssertNil(idle.status?.lastHookAt)

        let first = AgentStateReducer.reduce(
            .hook(agent: "antigravity",
                  payload: AgentEventPayload(hookEventName: "PreInvocation", sessionID: firstID)),
            rules: agyRules, current: idle.status, now: now.addingTimeInterval(1))
        XCTAssertEqual(first.kind, .none)
        XCTAssertEqual(first.status?.state, .idle)
        XCTAssertEqual(first.status?.evidence, .programStatus)
        XCTAssertEqual(first.status?.sessionID, firstID)
        XCTAssertNil(first.status?.lastHookAt)

        let second = AgentStateReducer.reduce(
            .hook(agent: "antigravity",
                  payload: AgentEventPayload(hookEventName: "PreInvocation", sessionID: secondID)),
            rules: agyRules, current: first.status, now: now.addingTimeInterval(2))
        XCTAssertEqual(second.kind, .none)
        XCTAssertEqual(second.status?.state, .idle)
        XCTAssertEqual(second.status?.evidence, .programStatus)
        XCTAssertEqual(second.status?.sessionID, secondID)
        XCTAssertNil(second.status?.lastHookAt)
    }

    func testAntigravityRetainsSessionTitleAcrossStatesWithoutPromotingMessages() throws {
        let agyRules = try AgentRules.parse(Self.antigravityText)
        let firstID = "11111111-1111-4111-8111-111111111111"
        let secondID = "22222222-2222-4222-8222-222222222222"

        let started = AgentStateReducer.reduce(
            .hook(agent: "antigravity",
                  payload: AgentEventPayload(hookEventName: "SessionStart", sessionID: firstID)),
            rules: agyRules, current: nil, now: now)

        // A done/working reply message without a title stays in `message` and must not be
        // promoted into `sessionTitle`.
        let doneReplyOnly = AgentStateReducer.reduce(
            programRecord(.done, message: "All tasks completed. How can I help?", at: 1),
            rules: agyRules, current: started.status, now: now.addingTimeInterval(1))
        XCTAssertEqual(doneReplyOnly.status?.message, "All tasks completed. How can I help?")
        XCTAssertNil(doneReplyOnly.status?.sessionTitle)

        // An explicit report title populates `sessionTitle` and survives subsequent `idle` and
        // `done` messages without being overwritten by reply text.
        let working = AgentStateReducer.reduce(
            programRecord(.working, title: "Quickterm Theme Switcher Redesign",
                          message: "Running build", at: 2),
            rules: agyRules, current: doneReplyOnly.status, now: now.addingTimeInterval(2))
        XCTAssertEqual(working.status?.sessionTitle, "Quickterm Theme Switcher Redesign")
        XCTAssertEqual(working.status?.message, "Running build")

        let doneWithReply = AgentStateReducer.reduce(
            programRecord(.done, message: "Ready whenever you are.", at: 3),
            rules: agyRules, current: working.status, now: now.addingTimeInterval(3))
        XCTAssertEqual(doneWithReply.status?.sessionTitle, "Quickterm Theme Switcher Redesign")
        XCTAssertEqual(doneWithReply.status?.message, "Ready whenever you are.")

        let idle = AgentStateReducer.reduce(
            programRecord(.idle, message: nil, at: 4),
            rules: agyRules, current: doneWithReply.status, now: now.addingTimeInterval(4))
        XCTAssertEqual(idle.status?.state, .idle)
        XCTAssertNil(idle.status?.message)
        XCTAssertEqual(idle.status?.sessionTitle, "Quickterm Theme Switcher Redesign")

        let switched = AgentStateReducer.reduce(
            .hook(agent: "antigravity",
                  payload: AgentEventPayload(hookEventName: "PreInvocation", sessionID: secondID)),
            rules: agyRules, current: idle.status, now: now.addingTimeInterval(5))
        XCTAssertEqual(switched.status?.sessionID, secondID)
        XCTAssertNil(switched.status?.sessionTitle)
    }

    func testProgramStatusReportTitlePopulatesSessionTitle() throws {
        let agyRules = try AgentRules.parse(Self.antigravityText)
        let withTitle = PaneSignal.programStatus(ProgramStatusStore.Record(
            report: ProgramStatusReport(state: .idle, kind: nil, progress: nil, id: [],
                                        app: "antigravity", title: "Named Thread", message: nil),
            foregroundGroup: 100, updatedAt: now))
        let result = AgentStateReducer.reduce(withTitle, rules: agyRules, current: nil, now: now)
        XCTAssertEqual(result.status?.sessionTitle, "Named Thread")
    }

    func testPiSessionHookKeepsSeenByScanFalseAndClearsUnpersistedNewSession() throws {
        let loaded = AgentRulesLoader.load(userDirectory: nil)
        let piRules = try XCTUnwrap(loaded.rules.first { $0.id == "pi" })
        let sessionID = "01a06f9b-45d7-7410-a96c-06e0326810a7"

        // Even if `session_start` arrives before the first OSC 7501 frame, node-hosted `pi` must
        // keep `seenByScan == false` so an empty process scan does not drop its live status.
        let started = AgentStateReducer.reduce(
            .hook(agent: "pi",
                  payload: AgentEventPayload(hookEventName: "session_start", sessionID: sessionID)),
            rules: piRules, current: nil, now: now)
        XCTAssertEqual(started.status?.sessionID, sessionID)
        XCTAssertEqual(started.status?.seenByScan, false)

        let idle = AgentStateReducer.reduce(
            programRecord(.idle, app: "pi", at: 1),
            rules: piRules, current: started.status, now: now.addingTimeInterval(1))
        XCTAssertEqual(idle.status?.state, .idle)
        XCTAssertEqual(idle.status?.sessionID, sessionID)
        XCTAssertEqual(idle.status?.seenByScan, false)

        let afterEmptyScan = AgentStateReducer.reduce(
            .processes(AgentPresence(byRule: [:])),
            rules: piRules, current: idle.status, now: now.addingTimeInterval(2))
        XCTAssertEqual(afterEmptyScan.kind, .none)
        XCTAssertEqual(afterEmptyScan.status?.state, .idle)
        XCTAssertEqual(afterEmptyScan.status?.sessionID, sessionID)

        // Switching to `/new` (no persisted `.jsonl` yet) clears the stale session id without
        // disturbing the live OSC 7501 state.
        let cleared = AgentStateReducer.reduce(
            .hook(agent: "pi",
                  payload: AgentEventPayload(hookEventName: "session_start", status: "clear")),
            rules: piRules, current: afterEmptyScan.status, now: now.addingTimeInterval(3))
        XCTAssertEqual(cleared.kind, .none)
        XCTAssertEqual(cleared.status?.state, .idle)
        XCTAssertNil(cleared.status?.sessionID)
        XCTAssertNil(cleared.status?.sessionTitle)
    }

    func testUnmappedHookDoesNotMuteProgramStatusTransitions() throws {
        let loaded = AgentRulesLoader.load(userDirectory: nil)
        let kiroRules = try XCTUnwrap(loaded.rules.first { $0.id == "kiro-cli" })
        let sessionID = "sess_2395de1f-8fad-4726-a0bd-99b76767d3bf"

        let working = AgentStateReducer.reduce(
            programRecord(.working, app: "kiro-cli", at: 0),
            rules: kiroRules, current: nil, now: now)
        XCTAssertEqual(working.status?.state, .working)
        XCTAssertEqual(working.status?.evidence, .programStatus)
        XCTAssertNil(working.status?.lastHookAt)

        // A legacy unmapped hook (such as `Stop` from an already-running kiro-cli session) records
        // `sessionID` without setting `lastHookAt` so native OSC 7501 remains authoritative.
        let afterUnmapped = AgentStateReducer.reduce(
            .hook(agent: "kiro-cli",
                  payload: AgentEventPayload(hookEventName: "Stop", sessionID: sessionID)),
            rules: kiroRules, current: working.status, now: now.addingTimeInterval(1))
        XCTAssertEqual(afterUnmapped.kind, .none)
        XCTAssertEqual(afterUnmapped.status?.sessionID, sessionID)
        XCTAssertNil(afterUnmapped.status?.lastHookAt)

        let approval = AgentStateReducer.reduce(
            programRecord(.blocked, kind: .permission, app: "kiro-cli", at: 2),
            rules: kiroRules, current: afterUnmapped.status, now: now.addingTimeInterval(2))
        XCTAssertEqual(approval.kind, .changed)
        XCTAssertEqual(approval.status?.state, .blocked)
        XCTAssertEqual(approval.status?.detail, .approval)
        XCTAssertEqual(approval.status?.sessionID, sessionID)
    }

    func testForeignAgentSessionUnmappedAndReleasedHooksPreserveCurrentOwner() throws {
        let codexRules = try AgentRules.parse("""
        id = "codex"
        name = "Codex"
        process = ["codex"]

        [fields]
        session = "$.session_id"

        [hooks]
        SessionStart     = "session"
        UserPromptSubmit = "session"
        """)
        let otherRules = try AgentRules.parse("""
        id = "other"
        name = "Other"
        process = ["other"]

        [fields]
        session = "$.session_id"

        [hooks]
        SessionEnd = "released"
        """)

        let blocked = try XCTUnwrap(reduce(
            hook("PermissionRequest", tool: "AskUserQuestion", session: "s1")
        ).status)
        XCTAssertEqual(blocked.agent, "demo")
        XCTAssertEqual(blocked.state, .blocked)
        XCTAssertEqual(blocked.detail, .approval)
        XCTAssertTrue(blocked.needsUser)

        // A nested session-only hook from another agent (e.g. `codex` spawned inside `claude-code`)
        // must never overwrite the current owner with an `unknown`/`.process` placeholder.
        let afterSession = AgentStateReducer.reduce(
            .hook(agent: "codex",
                  payload: AgentEventPayload(hookEventName: "UserPromptSubmit", sessionID: "c1")),
            rules: codexRules, current: blocked, now: now.addingTimeInterval(1))
        XCTAssertEqual(afterSession.kind, .none)
        XCTAssertEqual(afterSession.status, blocked)

        // An unmapped hook from another agent preserves the current owner verbatim.
        let afterUnmapped = AgentStateReducer.reduce(
            .hook(agent: "codex",
                  payload: AgentEventPayload(hookEventName: "UnmappedEvent", sessionID: "c1")),
            rules: codexRules, current: blocked, now: now.addingTimeInterval(2))
        XCTAssertEqual(afterUnmapped.kind, .none)
        XCTAssertEqual(afterUnmapped.status, blocked)

        // A SessionEnd from another agent records that agent's tombstone without clearing the owner.
        let t3 = now.addingTimeInterval(3)
        let afterReleased = AgentStateReducer.reduce(
            .hook(agent: "other",
                  payload: AgentEventPayload(hookEventName: "SessionEnd", sessionID: "o1")),
            rules: otherRules, current: blocked, now: t3)
        XCTAssertEqual(afterReleased.kind, .none)
        XCTAssertEqual(afterReleased.status, blocked)
        XCTAssertEqual(afterReleased.released,
                       AgentStateReducer.ReleasedSession(agent: "other", session: "o1", at: t3))

        // Even when the current owner is only a `.process` placeholder, a foreign `.session` hook
        // must not steal ownership of the pane.
        let scanned = try XCTUnwrap(reduce(.processes(["demo": [42]])).status)
        XCTAssertEqual(scanned.evidence, .process)
        let afterSessionOnProcess = AgentStateReducer.reduce(
            .hook(agent: "codex",
                  payload: AgentEventPayload(hookEventName: "SessionStart", sessionID: "c2")),
            rules: codexRules, current: scanned, now: now.addingTimeInterval(4))
        XCTAssertEqual(afterSessionOnProcess.kind, .none)
        XCTAssertEqual(afterSessionOnProcess.status, scanned)
    }
}
