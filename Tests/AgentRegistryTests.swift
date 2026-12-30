import AppKit
import Combine
import XCTest
@testable import QuickTerm

/// **The transitions** (plan §2.5), plus the two redraw bounds of §1.5.
///
/// The registry is the one place that turns a reduced state into things the user and an agent can
/// see: the pane's own status, one `agent.state.changed`, and — only when a pane starts or stops
/// needing a human — a notice. Everything here is a claim about *when* those fire, because the
/// cost of firing them too often is not wrong output, it is a redraw of every mounted frame on
/// every tool call.
@MainActor
final class AgentRegistryTests: XCTestCase {
    private var app: AppDelegate {
        get throws { try XCTUnwrap(NSApp.delegate as? AppDelegate) }
    }

    private var locator = NoticeLocatorStub()
    private var center: NoticeCenter!
    private var sink: NoticeRecordingSink!
    private var registry: AgentRegistry!
    private var now = Date(timeIntervalSince1970: 1_700_000_000)
    private var bag: Set<AnyCancellable> = []

    private static let text = """
    id = "demo"
    name = "Demo"
    process = ["demo"]

    [fields]
    session = "$.session_id"
    message = "$.message"
    tool    = "$.tool_name"
    error   = "$.error_type"
    summary = ["$.tool_input.command", "$.message"]

    [hooks]
    SessionStart      = "idle"
    PreToolUse        = "working:tool"
    PostToolUse       = "working:thinking"
    PermissionRequest = "blocked:approval"
    StopFailure       = "error"
    Stop              = "done"
    SessionEnd        = "released"

    [notifications]
    "Demo needs your permission" = "blocked:approval"
    "Demo finished"              = "done"
    """

    /// A second agent, for the pane that runs two. Same shape, different id and process name —
    /// what matters here is only that the scan can tell one from the other.
    private static let otherText = """
    id = "other"
    name = "Other"
    process = ["other"]

    [hooks]
    SessionStart = "idle"
    SessionEnd   = "released"

    [notifications]
    "Other needs your permission" = "blocked:approval"
    """

    override func setUp() async throws {
        try await super.setUp()
        locator = NoticeLocatorStub()
        center = NoticeCenter(locator: locator, clock: { [self] in now })
        sink = NoticeRecordingSink(sinkID: NoticeSinkID.dockBadge)
        center.addSink(sink)
        registry = AgentRegistry(rules: [try AgentRules.parse(Self.text)], center: center,
                                 locator: locator, clock: { [self] in now })
        registry.settings.enabled = ["demo"]
        bag.removeAll()
    }

    @discardableResult
    private func addPane() throws -> (id: UUID, view: PaneView) {
        let host = try XCTUnwrap(app.screens.primary)
        let pane = PaneView(frame: .zero)
        locator.entries[pane.id] = .init(pane: pane, controller: host, workspace: 0,
                                         activity: PaneActivity(appActive: false, screenKey: false,
                                                                workspaceVisible: false, focused: false))
        return (pane.id, pane)
    }

    private func hook(_ event: String, tool: String? = nil, command: String? = nil,
                      session: String? = nil, error: String? = nil) -> PaneSignal {
        .hook(agent: "demo", payload: AgentEventPayload(
            hookEventName: event, sessionID: session, toolName: tool, errorType: error,
            toolInput: command.map { ["command": $0] }))
    }

    /// Both rules loaded and enabled, in that order: `demo` is the pane's agent, `other` is the
    /// one that turns up in the same pane and must keep its hands off.
    private func loadTwoRules() throws {
        registry.reloadRulesForTesting([try AgentRules.parse(Self.text),
                                        try AgentRules.parse(Self.otherText)])
        registry.settings.enabled = ["demo", "other"]
    }

    /// The `agent.state.changed` events emitted since `mark`.
    private func agentEvents(since mark: Int) -> [ControlEvent] {
        ControlEventBus.shared.flush()
        return ControlEventBus.shared
            .batch(since: mark, limit: ControlEventLimits.maxBatch, types: nil, exposesBrowser: true)
            .events.filter { $0.type == ControlEventType.agentStateChanged.rawValue }
    }

    // MARK: Notices

    /// Entering `blocked` posts exactly one alarm, with the lineage that reported it, and the
    /// title carries the tool **name** and no payload.
    func testEnteringBlockedPostsOneAlarmWithItsOrigin() throws {
        let pane = try addPane()
        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: "s1")
        let outcome = registry.apply(hook("PermissionRequest", tool: "Bash", command: "rm -rf /tmp/x",
                                          session: "s1"),
                                     pane: pane.id, origin: origin)

        XCTAssertTrue(outcome.changed)
        let id = try XCTUnwrap(outcome.noticePosted)
        let notice = try XCTUnwrap(center.notice(id: id))
        XCTAssertEqual(notice.urgency, .needsUser)
        XCTAssertEqual(notice.source.id, "agent:demo")
        XCTAssertEqual(notice.evidence, .hook)
        XCTAssertEqual(notice.origin, origin)
        XCTAssertTrue(notice.title.contains("Bash"))
        XCTAssertFalse(notice.title.contains("rm -rf"), "a command line may never be in a title")
        XCTAssertEqual(notice.body, "rm -rf /tmp/x")
        XCTAssertTrue(notice.bodySensitive)
        XCTAssertEqual(center.counts.total, 1)
    }

    /// The OSC text arrives first, the hook a moment later: the strip learns the tool name and
    /// the better evidence, and **the alarm already on screen is left exactly as it is**.
    func testEvidenceUpgradeDoesNotRepost() throws {
        let pane = try addPane()
        registry.apply(.notification(title: "Demo needs your permission", body: "may I?"),
                       pane: pane.id)
        XCTAssertEqual(sink.posted.count, 1)
        let first = try XCTUnwrap(sink.posted.first)

        now += 0.2
        let outcome = registry.apply(hook("PermissionRequest"), pane: pane.id,
                                     origin: NoticeOrigin(lineageRoot: 9))
        XCTAssertFalse(outcome.changed, "an evidence upgrade is not a state change")
        XCTAssertNil(outcome.noticePosted)
        XCTAssertEqual(sink.posted.count, 1, "the same prompt must not become two alarms")
        XCTAssertEqual(center.live.first?.id, first.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.evidence, .hook)
    }

    /// Leaving `blocked` resolves the alarm — but only for the lineage that posted it.
    func testLeavingBlockedResolvesForItsOwnLineageOnly() throws {
        let pane = try addPane()
        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: "s1")
        registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"), pane: pane.id,
                       origin: origin)

        now += 1
        let foreign = registry.apply(hook("PostToolUse", session: "s1"), pane: pane.id,
                                     origin: NoticeOrigin(lineageRoot: 77, sessionID: "s1"))
        XCTAssertEqual(foreign.resolved, 0)
        XCTAssertEqual(foreign.refused.count, 1, "a foreign lineage is refused, and says so")
        XCTAssertEqual(center.live.count, 1, "the alarm stays: a forger may never remove a notice")

        now += 1
        registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"), pane: pane.id,
                       origin: origin)
        let owner = registry.apply(hook("PostToolUse", session: "s1"), pane: pane.id, origin: origin)
        XCTAssertEqual(owner.resolved, 1)
        XCTAssertTrue(owner.refused.isEmpty)
        XCTAssertEqual(center.history.last?.resolution, .stateChanged)
    }

    /// **A refusal is total.** The forged `Stop` is answered `origin_mismatch` *and* leaves the
    /// pane exactly as it found it — because if it moved the status to `done`, the agent's own
    /// next `Stop` would be the same state from the same rule, would reduce to nothing, and would
    /// never reach the resolution path: the alarm we promise to keep live would be one nobody
    /// could ever take down.
    func testARefusedResolveLeavesTheStatusAloneSoTheOwnerCanStillResolve() throws {
        let pane = try addPane()
        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: "s1")
        registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"), pane: pane.id,
                       origin: origin)
        let posted = try XCTUnwrap(registry.status(pane: pane.id))

        now += 1
        let foreign = registry.apply(hook("Stop", session: "s1"), pane: pane.id,
                                     origin: NoticeOrigin(lineageRoot: 77, sessionID: "s1"))
        XCTAssertEqual(foreign.resolved, 0)
        XCTAssertEqual(foreign.refused.count, 1)
        XCTAssertFalse(foreign.changed, "a refused report is not a state change")
        XCTAssertEqual(center.live.count, 1, "the alarm stays: a forger may never remove a notice")
        XCTAssertEqual(registry.status(pane: pane.id), posted,
                       "nor may it move the status out from under the agent that posted it")
        XCTAssertEqual(sink.posted.count, 1, "and nothing was reposted")

        now += 1
        let owner = registry.apply(hook("Stop", session: "s1"), pane: pane.id, origin: origin)
        XCTAssertEqual(owner.resolved, 1, "the lineage that posted it can still take it down")
        XCTAssertTrue(owner.refused.isEmpty)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .done)
        XCTAssertEqual(center.history.last?.resolution, .stateChanged)
    }

    /// The agent's process went away while its prompt was live: the alarm resolves as
    /// `agent-gone`, which on the wire says why the prompt disappeared.
    func testPresenceLossResolvesAsAgentGone() throws {
        let pane = try addPane()
        registry.apply(.processes([42]), pane: pane.id)
        registry.apply(hook("PermissionRequest", tool: "Bash"), pane: pane.id,
                       origin: NoticeOrigin(lineageRoot: 1))
        XCTAssertEqual(center.counts.total, 1)

        now += 5
        let outcome = registry.apply(.processes([]), pane: pane.id)
        XCTAssertEqual(outcome.resolved, 1)
        XCTAssertEqual(center.history.last?.resolution, .agentGone)
        XCTAssertNil(registry.status(pane: pane.id))
        XCTAssertEqual(center.counts.total, 0)
    }

    /// **The defect, exactly as the integrator hit it.** A `demo` hook posts an approval alarm;
    /// the next scan pass finds `other`'s process in that same pane — a nested agent, or simply a
    /// second rule whose process is running there. The pane belongs to the agent that is speaking:
    /// the status stays `demo`'s and the alarm stays up.
    ///
    /// Before a scan was routed per rule, `other` was tried as a candidate, found the pane's
    /// status to be somebody else's, and created a fresh `unknown`/`process` of its own — which
    /// left `demo`'s `blocked` behind and resolved its alarm as `agent-gone`.
    func testAnotherRulesProcessNeverTakesAPaneFromALiveAlarm() throws {
        try loadTwoRules()
        let pane = try addPane()
        let posted = registry.apply(hook("PermissionRequest", tool: "Bash"), pane: pane.id,
                                    origin: NoticeOrigin(lineageRoot: 1))
        let alarm = try XCTUnwrap(posted.noticePosted)

        now += 1
        let scan = registry.apply(.processes(["other": [4242]]), pane: pane.id)
        XCTAssertFalse(scan.changed)
        XCTAssertEqual(scan.resolved, 0)
        let status = try XCTUnwrap(registry.status(pane: pane.id))
        XCTAssertEqual(status.agent, "demo")
        XCTAssertEqual(status.state, .blocked)
        XCTAssertEqual(status.evidence, .hook)
        XCTAssertFalse(status.seenByScan, "the pass found somebody else's process, not demo's")
        XCTAssertEqual(center.live.map(\.id), [alarm], "the alarm is untouched")
        XCTAssertEqual(center.counts.total, 1)
    }

    /// A pass that does not find the pane's own agent says **nothing** about a status the scan had
    /// never confirmed: a hook-evidenced pane whose agent runs as an interpreter (`node …`) is
    /// invisible to the scan, and silence must not be read as "it left".
    func testPresenceLossLeavesAHookEvidencedPaneAlone() throws {
        try loadTwoRules()
        let pane = try addPane()
        registry.apply(hook("PermissionRequest", tool: "Bash"), pane: pane.id,
                       origin: NoticeOrigin(lineageRoot: 1))
        XCTAssertEqual(center.counts.total, 1)

        now += 1
        let outcome = registry.apply(.processes([]), pane: pane.id)
        XCTAssertFalse(outcome.changed)
        XCTAssertEqual(outcome.resolved, 0)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .blocked)
        XCTAssertEqual(center.counts.total, 1, "the alarm is the scan's to resolve only if it saw it")
    }

    /// One pane, two agents — a `claude` started from inside a `codex` session. The two presences
    /// stay apart, so one leaving is not the other leaving.
    func testTwoRulesInOnePaneKeepSeparatePresences() throws {
        try loadTwoRules()
        let pane = try addPane()
        let both: AgentPresence = ["demo": [10], "other": [20]]
        XCTAssertEqual(both.pids(for: "demo"), [10])
        XCTAssertEqual(both.pids(for: "other"), [20])

        // Nothing is known about the pane, so the first enabled rule the pass found there says so.
        registry.apply(.processes(both), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.agent, "demo")
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .unknown)

        // `other` leaving is not `demo` leaving.
        now += 1
        registry.apply(.processes(["demo": [10]]), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.agent, "demo")
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .unknown)

        // `demo` leaving is, even though `other` is still running: the pane's own agent is gone,
        // and `other` becomes the pane's agent on the next pass rather than in this transition.
        now += 1
        registry.apply(.processes(["other": [20]]), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id))
        now += 1
        registry.apply(.processes(["other": [20]]), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.agent, "other")
    }

    /// A finished turn is information, and only when `[notifications] done` says so.
    func testDoneInfoPostIsGatedByTheSetting() throws {
        let pane = try addPane()
        registry.apply(hook("PreToolUse", tool: "Bash"), pane: pane.id)
        now += 1
        registry.apply(hook("Stop"), pane: pane.id)
        XCTAssertEqual(sink.posted.filter { $0.urgency == .info }.count, 1)
        XCTAssertEqual(center.counts.total, 0, "an info notice never counts toward the badge")

        var settings = center.settings
        settings.done = false
        center.settings = settings
        now += 1
        registry.apply(hook("PreToolUse", tool: "Bash"), pane: pane.id)
        now += 1
        registry.apply(hook("Stop"), pane: pane.id)
        XCTAssertEqual(sink.posted.filter { $0.urgency == .info }.count, 1, "switched off, so nothing more")
    }

    /// An error is an alarm too, and its title carries the error **type**, never its text.
    func testErrorPostsAnAlarmNamingTheType() throws {
        let pane = try addPane()
        let outcome = registry.apply(hook("StopFailure", error: "api_error"), pane: pane.id,
                                     origin: NoticeOrigin(lineageRoot: 3))
        let id = try XCTUnwrap(outcome.noticePosted)
        XCTAssertTrue(try XCTUnwrap(center.notice(id: id)).title.contains("api_error"))
        XCTAssertEqual(center.counts.total, 1)
    }

    // MARK: Events

    func testOneEventPerChangeAndNoneForAMessageOnlyChange() throws {
        let pane = try addPane()
        let mark = ControlEventBus.shared.seq
        registry.apply(hook("PreToolUse", tool: "Bash", command: "npm test"), pane: pane.id)
        var events = agentEvents(since: mark)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.agent, "demo")
        XCTAssertEqual(events.first?.state, "working")
        XCTAssertEqual(events.first?.detail, "tool")
        XCTAssertEqual(events.first?.tool, "Bash")
        XCTAssertEqual(events.first?.evidence, "hook")
        XCTAssertEqual(events.first?.message, "npm test")
        XCTAssertEqual(events.first?.paneID, pane.id.uuidString)

        // The same state and tool, a different command line: nothing to wake anybody for.
        now += 1
        registry.apply(hook("PreToolUse", tool: "Bash", command: "npm run build"), pane: pane.id)
        events = agentEvents(since: mark)
        XCTAssertEqual(events.count, 1, "a message-only change emits nothing")

        // A released agent is reported as released, not as its last state.
        now += 1
        registry.apply(hook("SessionEnd"), pane: pane.id)
        events = agentEvents(since: mark)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.last?.state, "released")
        XCTAssertNil(events.last?.message)
    }

    /// The agent's own words follow the browser-URL rule, exactly like a notice body.
    func testTheMessageIsRedactedForATokenlessCaller() throws {
        let pane = try addPane()
        let mark = ControlEventBus.shared.seq
        registry.apply(hook("PreToolUse", tool: "Bash", command: "npm test"), pane: pane.id)
        ControlEventBus.shared.flush()
        let redacted = ControlEventBus.shared
            .batch(since: mark, limit: ControlEventLimits.maxBatch, types: nil, exposesBrowser: false)
            .events.filter { $0.type == ControlEventType.agentStateChanged.rawValue }
        XCTAssertEqual(redacted.first?.message, ControlEvent.redactedPlaceholder)
        XCTAssertEqual(redacted.first?.tool, "Bash", "a tool name is payload-free and stays readable")
        XCTAssertEqual(redacted.first?.state, "working")
    }

    // MARK: The redraw bounds (plan §1.5)

    /// 200 tool hooks, and the notification centre is never touched. This is the bound that makes
    /// `hook-detail = "tools"` affordable: `live` mutating would re-evaluate every mounted pane's
    /// body, because `PaneChrome` and `StatusBarView` both observe the centre.
    func testToolHooksNeverTouchTheCentre() throws {
        let pane = try addPane()
        var published = 0
        center.objectWillChange.sink { _ in published += 1 }.store(in: &bag)
        let liveBefore = center.live
        let mark = ControlEventBus.shared.seq

        for index in 0..<200 {
            now += 0.1
            registry.apply(hook(index.isMultiple(of: 2) ? "PreToolUse" : "PostToolUse", tool: "Bash"),
                           pane: pane.id)
        }
        XCTAssertEqual(published, 0, "a tool-tier hook must never publish from the centre")
        XCTAssertEqual(center.live, liveBefore)
        XCTAssertTrue(sink.changes.isEmpty)
        // The events are still emitted — the bound is about the centre, not about the wire.
        XCTAssertEqual(agentEvents(since: mark).count, 200)
    }

    /// One pane's agent churning redraws one pane.
    func testStatusRedrawsOnlyItsPane() throws {
        let first = try addPane()
        let second = try addPane()
        var others = 0
        var centreChanges = 0
        second.view.objectWillChange.sink { _ in others += 1 }.store(in: &bag)
        center.objectWillChange.sink { _ in centreChanges += 1 }.store(in: &bag)

        for index in 0..<50 {
            now += 0.1
            registry.apply(hook("PreToolUse", tool: "tool\(index)"), pane: first.id)
        }
        XCTAssertEqual(others, 0, "the neighbouring pane must not redraw")
        XCTAssertEqual(centreChanges, 0)
        XCTAssertEqual(registry.status(pane: first.id)?.tool, "tool49")
        XCTAssertNil(registry.status(pane: second.id))
    }

    /// The pane is where the status lives, so the strip can observe its own pane.
    func testTheStatusIsWrittenOntoThePane() throws {
        let pane = try addPane()
        registry.apply(hook("PreToolUse", tool: "Bash"), pane: pane.id)
        XCTAssertEqual(pane.view.agentStatus?.tool, "Bash")
        now += 1
        registry.apply(hook("SessionEnd"), pane: pane.id)
        XCTAssertNil(pane.view.agentStatus)
    }

    // MARK: Switches and the engine seam

    func testDetectOffIgnoresEverything() throws {
        let pane = try addPane()
        registry.settings.detect = false
        let outcome = registry.apply(hook("PermissionRequest", tool: "Bash"), pane: pane.id)
        XCTAssertFalse(outcome.changed)
        XCTAssertNil(registry.status(pane: pane.id))
        XCTAssertTrue(center.live.isEmpty)
    }

    func testARuleThatIsNotEnabledIsInert() throws {
        let pane = try addPane()
        registry.settings.enabled = ["something-else"]
        XCTAssertFalse(registry.apply(hook("PermissionRequest"), pane: pane.id).changed)
        XCTAssertNil(registry.status(pane: pane.id))
    }

    /// The engine's ear: a notification a rule consumes belongs to the registry, and while a
    /// pane's status rests on a hook the engine posts nothing of its own.
    func testObserveEngineAndMuting() throws {
        let pane = try addPane()
        XCTAssertEqual(registry.observeEngine(pane: pane.id, .notification(title: "Something else",
                                                                          body: "hi")),
                       .ignored)
        XCTAssertFalse(registry.mutesEngineNotices(pane: pane.id))

        XCTAssertEqual(registry.observeEngine(pane: pane.id,
                                              .notification(title: "Demo needs your permission",
                                                            body: "may I?")),
                       .consumed)
        XCTAssertFalse(registry.mutesEngineNotices(pane: pane.id),
                       "a notification-evidenced status does not mute the engine")

        now += 1
        registry.apply(hook("PreToolUse", tool: "Bash"), pane: pane.id)
        XCTAssertTrue(registry.mutesEngineNotices(pane: pane.id))
    }

    /// A hook asks for a scan; `commandFinished` asks for one and nothing else.
    func testScanTriggerSeam() throws {
        let pane = try addPane()
        var scans = 0
        registry.scanTrigger = { scans += 1 }
        registry.apply(hook("PreToolUse", tool: "Bash"), pane: pane.id)
        XCTAssertEqual(scans, 1)
        XCTAssertEqual(registry.observeEngine(pane: pane.id, .commandFinished), .ignored)
        XCTAssertEqual(scans, 2)
    }

    /// A pane that closed takes its status with it — through the centre, as an ordinary sink.
    func testPaneClosedDropsTheStatus() throws {
        let pane = try addPane()
        center.addSink(registry)
        registry.apply(hook("PermissionRequest", tool: "Bash"), pane: pane.id,
                       origin: NoticeOrigin(lineageRoot: 1))
        locator.entries[pane.id] = nil
        center.flushActivityPass()
        XCTAssertNil(registry.status(pane: pane.id))
        XCTAssertEqual(center.history.last?.resolution, .paneClosed)
    }

    // MARK: Stragglers of a session that ended

    /// The trace of 2026-09-26: Claude Code's `Stop` and `SessionEnd` hooks run asynchronously
    /// and raced each other at exit, the `Stop` reaching the socket 50 ms after the `SessionEnd`.
    /// It built the status back, and nothing ever took it down again.
    func testAStopArrivingAfterSessionEndDoesNotResurrectTheAgent() throws {
        let pane = try addPane()
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .done)
        XCTAssertTrue(registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id).changed)
        XCTAssertNil(registry.status(pane: pane.id))

        now = now.addingTimeInterval(0.05)
        let straggler = registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertFalse(straggler.changed)
        XCTAssertNil(registry.status(pane: pane.id), "a session that ended stays ended")

        // A new session in the same pane is not a straggler, grace or no grace.
        now = now.addingTimeInterval(1)
        registry.apply(hook("SessionStart", session: "s2"), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .idle)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionID, "s2")
    }

    func testAStragglerAfterTheGraceIsAnOrdinaryEvent() throws {
        let pane = try addPane()
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id)
        now = now.addingTimeInterval(AgentStateReducer.releasedSessionGrace)
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .done,
                       "past the grace a hook is a hook: the agent evidently is still there")
    }

    /// The same race after the process itself has gone: the child exiting released the status,
    /// and its last async hook arrives afterwards.
    func testAHookAfterTheChildExitedDoesNotResurrectTheAgentEither() throws {
        let pane = try addPane()
        registry.apply(hook("PreToolUse", tool: "Bash", session: "s1"), pane: pane.id)
        registry.apply(.childExited, pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id))
        now = now.addingTimeInterval(0.05)
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id))
    }

    /// A `SessionEnd` for a session nobody had heard of still says its late `Stop` is not news.
    func testASessionEndForAnUnknownSessionStillShadowsItsStragglers() throws {
        let pane = try addPane()
        registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id))
        now = now.addingTimeInterval(0.05)
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id))
    }

    /// The agent's own "task complete" text races the exit the same way as its `Stop`. Dropped,
    /// and answered as consumed: the terminal has no banner to post for it.
    func testAStragglerTextIsConsumedNotHandedToTheTerminal() throws {
        let pane = try addPane()
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id)
        now = now.addingTimeInterval(0.2)
        let answer = registry.observeEngine(pane: pane.id, .notification(title: "Demo finished", body: ""))
        XCTAssertEqual(answer, .consumed)
        XCTAssertNil(registry.status(pane: pane.id))
        XCTAssertEqual(sink.posted.count, 1, "the done notice the Stop posted, and nothing more")
    }

    /// Two agents in one pane (`claude` from inside a `codex` shell tool): the other agent's live
    /// status must not clear the released one's tombstone, or the released one's straggler
    /// comes back — and outlives the other.
    func testAnotherAgentsStatusDoesNotClearTheReleasedAgentsTombstone() throws {
        try loadTwoRules()
        let pane = try addPane()
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id))

        now = now.addingTimeInterval(0.02)
        registry.apply(.hook(agent: "other", payload: AgentEventPayload(
            hookEventName: "SessionStart", sessionID: "o1")), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.agent, "other")

        now = now.addingTimeInterval(0.03)
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.agent, "other",
                       "demo's straggler is still demo's straggler")
    }

    /// **A refusal is total, the tombstone included.** A forged `SessionEnd` is refused by the
    /// origin gate; if it still left a tombstone, the owner's own next hooks would be dropped as
    /// stragglers and its alarm could never be taken down.
    func testARefusedSessionEndLeavesNoTombstone() throws {
        let pane = try addPane()
        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: "s1")
        registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"), pane: pane.id,
                       origin: origin)
        XCTAssertEqual(center.live.count, 1)

        now += 1
        let forged = registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id,
                                    origin: NoticeOrigin(lineageRoot: 77, sessionID: "s1"))
        XCTAssertEqual(forged.refused.count, 1)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .blocked)

        now += 1
        let owner = registry.apply(hook("Stop", session: "s1"), pane: pane.id, origin: origin)
        XCTAssertEqual(owner.resolved, 1, "the owner's Stop is not a straggler of a forged end")
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .done)
    }

    /// An agent asking for the user is alive: a resumed session's approval prompt inside the grace
    /// raises its alarm, ends the tombstone, and the `Stop` that follows resolves it.
    func testAnApprovalPromptOfTheEndedSessionIsNeverAStraggler() throws {
        let pane = try addPane()
        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: "s1")
        registry.apply(hook("Stop", session: "s1"), pane: pane.id, origin: origin)
        registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id, origin: origin)

        now = now.addingTimeInterval(0.5)
        let prompt = registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"),
                                    pane: pane.id, origin: origin)
        XCTAssertTrue(prompt.changed)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .blocked)
        XCTAssertNotNil(prompt.noticePosted, "the alarm is raised")

        now = now.addingTimeInterval(0.5)
        let stop = registry.apply(hook("Stop", session: "s1"), pane: pane.id, origin: origin)
        XCTAssertEqual(stop.resolved, 1, "the prompt ended the tombstone: its Stop is a Stop again")
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .done)
    }

    /// The `SessionEnd` that leaves the tombstone also triggers a scan pass, and that pass can
    /// still find the process tearing down. The `unknown` it writes must not end the tombstone,
    /// or the `Stop` landing 50 ms later builds `done` back after all.
    func testAScanCreatedStatusDoesNotEndTheTombstone() throws {
        let pane = try addPane()
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id)
        registry.apply(.processes([42]), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.evidence, .process)

        now = now.addingTimeInterval(0.05)
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .unknown,
                       "the straggler is still a straggler behind a presence-only status")
        registry.apply(.processes([]), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id), "and the process going away releases the presence")
    }

    /// Only this agent's own text is a straggler: a text no rule maps stays the terminal's to
    /// post, and a text mapped to an approval prompt is the live agent it says it is.
    func testOnlyTheAgentsOwnTextIsAStraggler() throws {
        let pane = try addPane()
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id)

        now = now.addingTimeInterval(0.5)
        XCTAssertEqual(registry.observeEngine(pane: pane.id, .notification(title: "Tests passed", body: "")),
                       .ignored, "somebody else's notice is not consumed")
        XCTAssertEqual(registry.observeEngine(pane: pane.id,
                                              .notification(title: "Demo needs your permission", body: "")),
                       .consumed)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .blocked, "a prompt is a live agent")
    }

    /// A `SessionEnd` that arrives after presence loss already released the session passes, and
    /// re-anchors the tombstone: the `Stop` that races *it* is still inside the grace.
    func testASessionEndAfterPresenceLossReanchorsTheTombstone() throws {
        let pane = try addPane()
        registry.apply(.processes([42]), pane: pane.id)
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        registry.apply(.processes([]), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id))

        now = now.addingTimeInterval(AgentStateReducer.releasedSessionGrace - 1)
        XCTAssertFalse(registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id).changed)
        now = now.addingTimeInterval(2)
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id),
                     "past the first grace, inside the one the SessionEnd re-anchored")
    }

    /// The order the app really produces: the `SessionEnd` leaves the tombstone, the pass it
    /// triggered still finds the process and writes `unknown`, the next pass finds it gone and
    /// releases *that* — a release that knows no session — and only then the slow `Stop` lands.
    /// The blind release must not have replaced the session's tombstone.
    func testABlindReleaseDoesNotReplaceTheSessionsTombstone() throws {
        let pane = try addPane()
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id)
        registry.apply(.processes([42]), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.evidence, .process)
        registry.apply(.processes([]), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id))

        now = now.addingTimeInterval(0.05)
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id), "the session's own tombstone still stands")
    }

    /// `/clear` fires SessionEnd(old) and SessionStart(new) back to back; when the new session's
    /// start wins the race, the old session's end must not take the new session down.
    func testTheOldSessionsEndDoesNotReleaseTheNewSession() throws {
        let pane = try addPane()
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        registry.apply(hook("SessionStart", session: "s2"), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionID, "s2")

        now = now.addingTimeInterval(0.05)
        XCTAssertFalse(registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id).changed)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .idle, "the new session keeps its status")
        // And the old session's straggler is still a straggler.
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .idle)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionID, "s2")
    }

    /// A pane that closes takes its tombstone with it: the id is never reused, but the map must
    /// not grow with every pane that closed just after a release.
    func testAClosedPaneDropsItsTombstone() throws {
        let pane = try addPane()
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        registry.apply(hook("SessionEnd", session: "s1"), pane: pane.id)
        locator.entries[pane.id] = nil
        registry.dropPanesThatAreGone()

        now = now.addingTimeInterval(0.05)
        registry.apply(hook("Stop", session: "s1"), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .done,
                       "without the tombstone the hook is an ordinary hook again")
    }

    // MARK: The program-status heartbeat (spec decision 5)

    /// `checkProgramStatus` works on the shared store; these cases use fresh pane ids and forget
    /// them on teardown, so nothing they leave can reach another case.
    private func programRecord(_ state: ProgramStatusReport.State, _ id: String, pane: UUID,
                               group: Int32 = 100) {
        let store = ProgramStatusStore.shared
        addTeardownBlock { @MainActor in store.paneClosed(pane) }
        store.receive(ProgramStatusReport(state: state, kind: nil, progress: nil, id: [id],
                                          app: nil, title: nil, message: nil),
                      pane: pane, foregroundGroup: group)
    }

    private func programIDs(_ pane: UUID) -> [String] {
        ProgramStatusStore.shared.records(pane: pane).map { $0.report.id.joined(separator: "/") }
    }

    func testProgramStatusHeartbeatForgetsAPaneThatIsGone() throws {
        let kept = try addPane()
        let gone = UUID()
        programRecord(.done, "a", pane: kept.id)
        programRecord(.done, "a", pane: gone)
        registry.terminalProbe = { _ in (100, false) }

        registry.checkProgramStatus()
        XCTAssertEqual(programIDs(kept.id), ["a"])
        XCTAssertFalse(ProgramStatusStore.shared.panes.contains(gone),
                       "a pane the locator cannot find has no records left")
    }

    func testProgramStatusHeartbeatDropsLiveRecordsOfAnExitedProcess() throws {
        let exited = try addPane()
        let running = try addPane()
        for pane in [exited.id, running.id] {
            programRecord(.working, "w", pane: pane)
            programRecord(.blocked, "b", pane: pane)
            programRecord(.done, "d", pane: pane)
        }
        // The exited pane's pty is gone, so its group reads nil and the foreground check alone
        // would keep everything; the exit backstop is what drops it.
        registry.terminalProbe = { pane in
            pane === exited.view ? (nil, true) : (100, false)
        }

        registry.checkProgramStatus()
        XCTAssertEqual(programIDs(exited.id), ["d"])
        XCTAssertEqual(programIDs(running.id), ["w", "b", "d"])
    }

    func testProgramStatusHeartbeatChecksTheForegroundGroup() throws {
        let pane = try addPane()
        programRecord(.working, "w", pane: pane.id)
        programRecord(.error, "e", pane: pane.id)
        registry.terminalProbe = { _ in (200, false) }

        registry.checkProgramStatus()
        XCTAssertEqual(programIDs(pane.id), ["e"])
    }

    func testTheDefaultTerminalProbeIsNotFooledByAMissingSurface() {
        // A pane that is not a terminal: no group, and not an exit.
        let probe = registry.terminalProbe(PaneView(frame: .zero))
        XCTAssertNil(probe.foregroundGroup)
        XCTAssertFalse(probe.exited)
    }

    // MARK: Program status: mapping, precedence and alarms (spec decisions 8–18)

    /// A registry of its own on a store of its own: nothing here reaches the shared store, the
    /// shared registry or the shared centre.
    private var programs: ProgramStatusStore!

    private func useProgramStore() {
        programs = ProgramStatusStore(clock: { [unowned self] in now })
        registry = AgentRegistry(rules: [try! AgentRules.parse(Self.text)], center: center,
                                 locator: locator, programStatus: programs,
                                 clock: { [unowned self] in now })
        registry.settings.enabled = ["demo"]
        registry.listenToProgramStatus()
    }

    private func report(_ state: ProgramStatusReport.State, kind: ProgramStatusReport.Kind? = nil,
                        id: String = "", app: String? = "demo", progress: Int? = nil,
                        title: String? = nil, message: String? = nil) -> ProgramStatusReport {
        ProgramStatusReport(state: state, kind: kind, progress: progress,
                            id: id.split(separator: "/").map(String.init),
                            app: app, title: title, message: message)
    }

    private func send(_ report: ProgramStatusReport, _ pane: UUID, group: Int32 = 100) {
        now += 1
        programs.receive(report, pane: pane, foregroundGroup: group)
    }

    private func live(_ pane: UUID, source: String) -> [Notice] {
        center.live(pane: pane).filter { $0.source.id == source }
    }

    /// Spec 12: while the hook speaks for the agent, its own reports never change the state; they
    /// may only add a progress and a message.
    func testHookFirstKeepsTheHookState() throws {
        useProgramStore()
        let pane = try addPane()
        registry.apply(hook("PreToolUse", tool: "Bash"), pane: pane.id)
        sink.reset()

        send(report(.done, progress: 40, message: "halfway"), pane.id)

        let status = try XCTUnwrap(registry.status(pane: pane.id))
        XCTAssertEqual(status.state, .working)
        XCTAssertEqual(status.detail, .tool)
        XCTAssertEqual(status.evidence, .hook)
        XCTAssertEqual(status.progress, 40)
        XCTAssertEqual(status.message, "halfway")
        XCTAssertTrue(sink.posted.isEmpty, "a report about a hook-tracked agent raises nothing")
    }

    /// Spec 13 and ruling 2: a report can neither resolve a hook's alarm nor take its key. The
    /// approval stays live, under its own id and with its own origin, whatever the agent prints.
    func testReportNeverResolvesAHookAlarm() throws {
        useProgramStore()
        let pane = try addPane()
        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: "s1")
        let posted = try XCTUnwrap(registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"),
                                                  pane: pane.id, origin: origin).noticePosted)

        for state in [ProgramStatusReport.State.blocked, .done, .error, .idle, .working] {
            send(report(state, kind: state == .blocked ? .question : nil), pane.id)
            let alarm = try XCTUnwrap(center.notice(id: posted), "\(state)")
            XCTAssertTrue(alarm.isLive, "\(state) must not resolve the hook's alarm")
            XCTAssertEqual(alarm.origin, origin, "\(state)")
            XCTAssertEqual(alarm.evidence, .hook, "\(state)")
            XCTAssertEqual(center.live(pane: pane.id).map(\.id), [posted], "\(state) posted nothing")
            XCTAssertEqual(registry.status(pane: pane.id)?.state, .blocked)
        }
        // A generic program clearing in the same pane does not reach it either.
        send(report(.blocked, app: "cargo"), pane.id)
        send(report(.working, app: "cargo"), pane.id)
        XCTAssertEqual(center.notice(id: posted)?.isLive, true)
    }

    /// A report takes down the alarm a report raised — and only that one (ruling 1): an OSC 9
    /// alarm and another program's alarm in the same pane stay live.
    func testReportResolvesItsOwnAlarm() throws {
        useProgramStore()
        let pane = try addPane()
        center.post(NoticeRequest(source: .terminal, pane: pane.id, urgency: .needsUser,
                                  evidence: .notification, title: "OSC 9 says hi"))

        send(report(.blocked, kind: .permission, message: "may I?"), pane.id)
        send(report(.blocked, id: "build", app: "cargo"), pane.id)
        let mine = try XCTUnwrap(live(pane.id, source: "agent:demo").first)
        XCTAssertEqual(mine.urgency, .needsUser)
        XCTAssertEqual(mine.evidence, .programStatus)
        XCTAssertNil(mine.origin)
        XCTAssertEqual(mine.body, "may I?")
        XCTAssertTrue(mine.bodySensitive)
        XCTAssertEqual(mine.title, L("notice.agent.approval.no-tool", "Demo"))
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .blocked)
        XCTAssertEqual(registry.status(pane: pane.id)?.detail, .approval)
        XCTAssertEqual(registry.status(pane: pane.id)?.evidence, .programStatus)
        XCTAssertEqual(live(pane.id, source: "program:cargo").count, 1)
        XCTAssertEqual(center.counts.total, 1, "one pane")

        send(report(.working), pane.id)
        XCTAssertTrue(live(pane.id, source: "agent:demo").isEmpty)
        XCTAssertEqual(center.history.last?.resolution, .stateChanged)
        XCTAssertEqual(live(pane.id, source: "terminal").count, 1, "the OSC 9 alarm is not the report's")
        XCTAssertEqual(live(pane.id, source: "program:cargo").count, 1, "nor is cargo's")

        send(report(.working, id: "build", app: "cargo"), pane.id)
        XCTAssertTrue(live(pane.id, source: "program:cargo").isEmpty)
        XCTAssertEqual(live(pane.id, source: "terminal").count, 1)
    }

    /// Two records of one program share its alarm: one leaving `blocked` hands the alarm to the
    /// other instead of taking it down.
    func testAnotherBlockedRecordOfTheSameProgramKeepsTheAlarm() throws {
        useProgramStore()
        let pane = try addPane()
        send(report(.blocked, kind: .question, id: "a", app: "cargo"), pane.id)
        send(report(.blocked, kind: .permission, id: "b", app: "cargo"), pane.id)
        send(report(.working, id: "b", app: "cargo"), pane.id)
        let alarm = try XCTUnwrap(live(pane.id, source: "program:cargo").first)
        XCTAssertEqual(alarm.title, L("notice.agent.input", "cargo"), "the remaining record speaks")

        programs.childExited(pane: pane.id)
        XCTAssertTrue(live(pane.id, source: "program:cargo").isEmpty, "a dropped record resolves")
    }

    /// Spec 16 / ruling 6: done and error are information, even for an agent's own record.
    func testDoneAndErrorAreInfo() throws {
        useProgramStore()
        let pane = try addPane()
        send(report(.working), pane.id)
        send(report(.done), pane.id)
        let done = try XCTUnwrap(live(pane.id, source: "agent:demo").first)
        XCTAssertEqual(done.urgency, .info)
        XCTAssertEqual(done.evidence, .programStatus)
        XCTAssertEqual(done.title, L("notice.agent.done", "Demo"))
        XCTAssertEqual(center.counts.total, 0, "no Dock badge")

        send(report(.error), pane.id)
        let failed = try XCTUnwrap(live(pane.id, source: "agent:demo").first)
        XCTAssertEqual(failed.urgency, .info)
        XCTAssertEqual(failed.title, L("notice.agent.error.no-type", "Demo"))
        XCTAssertEqual(center.counts.total, 0)
        let status = try XCTUnwrap(registry.status(pane: pane.id))
        XCTAssertEqual(status.state, .error)
        XCTAssertFalse(status.needsUser, "a reported error never needs the user")

        send(report(.error, id: "x", app: "cargo"), pane.id)
        XCTAssertEqual(live(pane.id, source: "program:cargo").first?.urgency, .info)
        XCTAssertEqual(center.counts.total, 0)

        // Looking at the pane is enough.
        locator.entries[pane.id]?.activity = PaneActivity(appActive: true, screenKey: true,
                                                          workspaceVisible: true, focused: true)
        center.flushActivityPass()
        XCTAssertTrue(center.live(pane: pane.id).isEmpty)
    }

    /// Spec 17: the same state, kind and id raise nothing again — not even when the foreground
    /// group or the message moved (the store reports both as changes).
    func testRepeatDoesNotReRaise() throws {
        useProgramStore()
        let pane = try addPane()
        send(report(.blocked, kind: .question, app: "cargo", message: "one"), pane.id)
        XCTAssertEqual(sink.posted.count, 1)
        sink.reset()

        send(report(.blocked, kind: .question, app: "cargo", message: "two"), pane.id)
        send(report(.blocked, kind: .question, app: "cargo", message: "two"), pane.id, group: 200)
        XCTAssertTrue(sink.changes.isEmpty, "a repeat posts and resolves nothing")
        XCTAssertEqual(live(pane.id, source: "program:cargo").first?.body, "one")

        send(report(.done, app: "cargo"), pane.id)
        sink.reset()
        send(report(.done, app: "cargo"), pane.id, group: 300)
        XCTAssertTrue(sink.changes.isEmpty, "a repeated done is not a second banner")
    }

    /// Spec 17: a different `blocked` kind supersedes the alarm, as a second hook approval does.
    func testDifferentKindSupersedes() throws {
        useProgramStore()
        let pane = try addPane()
        send(report(.blocked, kind: .question, app: "cargo"), pane.id)
        send(report(.blocked, kind: .auth, app: "cargo"), pane.id)
        XCTAssertEqual(sink.supersededOld.count, 1)
        let alarm = try XCTUnwrap(live(pane.id, source: "program:cargo").first)
        XCTAssertEqual(alarm.title, L("program-status.notice.auth", "cargo"))
        XCTAssertEqual(center.live(pane: pane.id).count, 1)
    }

    /// A progress step is not news: it moves the agent's progress and posts nothing.
    func testProgressStepsPostNoNotice() throws {
        useProgramStore()
        let pane = try addPane()
        send(report(.working, progress: 10), pane.id)
        let mark = ControlEventBus.shared.seq
        for step in [20, 30, 40] {
            send(report(.working, progress: step), pane.id)
            send(report(.working, id: "build", app: "cargo", progress: step), pane.id)
        }
        XCTAssertTrue(sink.changes.isEmpty)
        XCTAssertEqual(registry.status(pane: pane.id)?.progress, 40)
        XCTAssertTrue(agentEvents(since: mark).isEmpty, "a progress step is not a state change")
    }

    /// Spec 10: a generic program speaks as `program:<app>`, or `program` with no app, and its
    /// titles use the app name or "Program".
    func testGenericSourceSpelling() throws {
        XCTAssertEqual(NoticeSource.program("cargo").id, "program:cargo")
        XCTAssertEqual(NoticeSource.program(nil).id, "program")
        useProgramStore()
        let pane = try addPane()
        send(report(.blocked, app: nil), pane.id)
        let alarm = try XCTUnwrap(live(pane.id, source: "program").first)
        XCTAssertEqual(alarm.title, L("notice.agent.input", L("program-status.generic")))
        XCTAssertNil(registry.status(pane: pane.id), "a generic program is not an agent")
    }

    /// An agent's record never takes a pane another agent's status holds: it stays a separate
    /// status, and its alarm has its own key.
    func testARecordDoesNotTakeAnotherAgentsPane() throws {
        useProgramStore()
        try loadTwoRules()
        let pane = try addPane()
        registry.apply(.hook(agent: "other", payload: AgentEventPayload(hookEventName: "SessionStart")),
                       pane: pane.id)

        send(report(.blocked, kind: .permission), pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.agent, "other")
        XCTAssertEqual(live(pane.id, source: "agent:demo").first?.evidence, .programStatus,
                       "demo has no hook here, so its report raises its own alarm")
    }

    /// When a binary named after `other` (`gemini`) actually speaks OSC 7501 as `demo`
    /// (`app=antigravity`), `demo` takes over `other`'s process-only `unknown` placeholder, holds
    /// the pane across later scans that still see `other`'s executable name, and releases when its
    /// records clear.
    func testARecordTakesOverProcessPresenceOfAnotherAgent() throws {
        useProgramStore()
        try loadTwoRules()
        let pane = try addPane()
        registry.apply(.processes(["other": [42]]), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.agent, "other")
        XCTAssertEqual(registry.status(pane: pane.id)?.evidence, .process)

        let mark = ControlEventBus.shared.seq
        send(report(.blocked, kind: .permission, app: "demo", message: "Approve plan"), pane.id)

        let status = try XCTUnwrap(registry.status(pane: pane.id))
        XCTAssertEqual(status.agent, "demo")
        XCTAssertEqual(status.state, .blocked)
        XCTAssertEqual(status.detail, .approval)
        XCTAssertEqual(status.evidence, .programStatus)
        XCTAssertFalse(status.seenByScan)
        XCTAssertEqual(live(pane.id, source: "agent:demo").count, 1)
        XCTAssertTrue(live(pane.id, source: "program:demo").isEmpty)
        ControlEventBus.shared.flush()
        let emitted = ControlEventBus.shared
            .batch(since: mark, limit: ControlEventLimits.maxBatch, types: nil, exposesBrowser: true)
            .events
        XCTAssertEqual(emitted.filter { $0.type == ControlEventType.agentStateChanged.rawValue }.map(\.agent),
                       ["demo"])
        XCTAssertTrue(emitted.filter { $0.type == ControlEventType.programStatusChanged.rawValue }.isEmpty,
                      "the holding agent speaks through agent.state.changed, not program.status.changed")

        // The 5 s scan still sees `other`'s binary name and none of `demo`'s: neither reclaims nor releases.
        registry.apply(.processes(["other": [42]]), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.agent, "demo")
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .blocked)

        send(report(.clear, app: "demo"), pane.id)
        XCTAssertNil(registry.status(pane: pane.id))
        XCTAssertTrue(live(pane.id, source: "agent:demo").isEmpty)
        XCTAssertEqual(agentEvents(since: mark).last?.state, "released")
    }

    /// An agent tracked by reports alone goes when its last record does.
    func testAnAgentTrackedByReportsAloneIsReleasedWithItsRecords() throws {
        useProgramStore()
        let pane = try addPane()
        send(report(.blocked, kind: .question), pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.evidence, .programStatus)
        let mark = ControlEventBus.shared.seq

        programs.childExited(pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id))
        XCTAssertTrue(live(pane.id, source: "agent:demo").isEmpty)
        XCTAssertEqual(agentEvents(since: mark).last?.state, "released")
    }

    /// A hook asking for approval while a report already had the agent blocked takes the alarm
    /// over: same key, the hook's evidence and origin.
    func testAHookApprovalTakesTheReportsAlarmOver() throws {
        useProgramStore()
        let pane = try addPane()
        send(report(.blocked, kind: .permission), pane.id)
        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: "s1")
        registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"), pane: pane.id,
                       origin: origin)

        let alarm = try XCTUnwrap(live(pane.id, source: "agent:demo").first)
        XCTAssertEqual(live(pane.id, source: "agent:demo").count, 1)
        XCTAssertEqual(alarm.evidence, .hook)
        XCTAssertEqual(alarm.origin, origin)
        send(report(.working), pane.id)
        XCTAssertEqual(center.notice(id: alarm.id)?.isLive, true, "and a report cannot take it down")
    }

    /// A hook arriving for an agent tracked by reports takes over and may resolve the report's
    /// alarm (it stored no origin); from then on reports only add progress and message.
    func testAHookTakesOverFromReports() throws {
        useProgramStore()
        let pane = try addPane()
        send(report(.blocked, kind: .permission), pane.id)
        XCTAssertEqual(live(pane.id, source: "agent:demo").count, 1)

        registry.apply(hook("PostToolUse"), pane: pane.id, origin: NoticeOrigin(lineageRoot: 9))
        XCTAssertEqual(registry.status(pane: pane.id)?.evidence, .hook)
        XCTAssertTrue(live(pane.id, source: "agent:demo").isEmpty)

        send(report(.blocked, kind: .question), pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .working)
        XCTAssertTrue(live(pane.id, source: "agent:demo").isEmpty)
    }

    // MARK: Program status fix round 1

    /// Critical 1: the pane's status belongs to another agent while demo's hook alarm is still
    /// live. A printed report under demo's name may neither supersede that alarm nor resolve it.
    func testAReportCannotTakeAHookAlarmOnceAnotherAgentHoldsThePane() throws {
        useProgramStore()
        try loadTwoRules()
        let pane = try addPane()
        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: "s1")
        let posted = try XCTUnwrap(registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"),
                                                  pane: pane.id, origin: origin).noticePosted)

        // (1) A printed OSC 9 text hands the pane's status to the other agent.
        registry.observeEngine(pane: pane.id,
                               .notification(title: "Other needs your permission", body: ""))
        XCTAssertEqual(registry.status(pane: pane.id)?.agent, "other")
        // (2) A printed report in demo's name asks a question...
        send(report(.blocked, kind: .question), pane.id)
        // (3) ...and then says it is working again.
        send(report(.working), pane.id)

        let alarm = try XCTUnwrap(center.notice(id: posted))
        XCTAssertTrue(alarm.isLive, "the hook's alarm is still live")
        XCTAssertEqual(live(pane.id, source: "agent:demo").map(\.id), [posted], "under its own id")
        XCTAssertEqual(alarm.origin, origin)
        XCTAssertEqual(alarm.evidence, .hook)
    }

    /// Important 1: a hook answering its own approval resolves its own alarm, not cargo's, which
    /// is still blocked; the forecast does not count cargo's either, and neither does the agent
    /// going away.
    func testAHookAnsweringItsApprovalLeavesCargosAlarm() throws {
        useProgramStore()
        let pane = try addPane()
        send(report(.blocked, kind: .question, id: "build", app: "cargo"), pane.id)
        XCTAssertEqual(center.stateChangeForecast(pane: pane.id, origin: nil).resolved, 0,
                       "a program's alarm is not an agent's to resolve")

        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: "s1")
        registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"), pane: pane.id,
                       origin: origin)
        let answered = registry.apply(hook("PostToolUse", session: "s1"), pane: pane.id, origin: origin)
        XCTAssertEqual(answered.resolved, 1)
        XCTAssertTrue(live(pane.id, source: "agent:demo").isEmpty)
        XCTAssertEqual(live(pane.id, source: "program:cargo").count, 1)

        // The agent's process going away is not cargo's either.
        registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"), pane: pane.id,
                       origin: origin)
        registry.apply(.childExited, pane: pane.id)
        XCTAssertTrue(live(pane.id, source: "agent:demo").isEmpty)
        XCTAssertEqual(live(pane.id, source: "program:cargo").count, 1)

        // And a notification-evidenced release leaves it as well.
        registry.apply(.notification(title: "Demo needs your permission", body: ""), pane: pane.id)
        now += AgentStateReducer.hookRecency + 1
        registry.apply(.notification(title: "Demo finished", body: ""), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .done)
        XCTAssertEqual(live(pane.id, source: "program:cargo").count, 1)
    }

    /// Important 2: a hook approval whose title and body match the report's alarm still takes it
    /// over. A same-key post with another origin or evidence supersedes; it is not a duplicate.
    func testAHookApprovalTakesOverAnIdenticalReportAlarm() throws {
        useProgramStore()
        let pane = try addPane()
        let words = "Demo needs your permission to use Bash"
        send(report(.blocked, kind: .permission, message: words), pane.id)
        let first = try XCTUnwrap(live(pane.id, source: "agent:demo").first)
        XCTAssertNil(first.origin)

        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: "s1")
        registry.apply(.hook(agent: "demo", payload: AgentEventPayload(
            hookEventName: "PermissionRequest", sessionID: "s1", message: words)),
                       pane: pane.id, origin: origin)

        let alarm = try XCTUnwrap(live(pane.id, source: "agent:demo").first)
        XCTAssertEqual(live(pane.id, source: "agent:demo").count, 1)
        XCTAssertEqual(alarm.title, first.title, "the same sentence")
        XCTAssertEqual(alarm.origin, origin)
        XCTAssertEqual(alarm.evidence, .hook)
    }

    // MARK: Program status: final review

    /// Minor 1: another program's report in the pane does not re-reduce an agent's unchanged
    /// records. The agent (Codex in the review's case) reported `done`, the scan then saw it go;
    /// a `cargo` report afterwards must not build the released status back.
    func testAnotherProgramsReportDoesNotRebuildAReleasedAgent() throws {
        useProgramStore()
        let pane = try addPane()
        registry.apply(.processes(["demo": [42]]), pane: pane.id)
        send(report(.done), pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .done)
        XCTAssertEqual(registry.status(pane: pane.id)?.evidence, .programStatus)

        registry.apply(.processes([]), pane: pane.id)
        XCTAssertNil(registry.status(pane: pane.id), "the scan released the agent")
        XCTAssertEqual(programs.records(pane: pane.id).count, 1, "its done record stays")

        // Past the straggler grace, so only the fix keeps the record from speaking again.
        now += AgentStateReducer.releasedSessionGrace + 1
        send(report(.working, id: "build", app: "cargo"), pane.id)
        XCTAssertNil(registry.status(pane: pane.id), "the agent status stays released")
        XCTAssertFalse(registry.mutesEngineNotices(pane: pane.id), "and OSC 9 is not muted")
    }

    // MARK: Program status: the blocked-banner flood (spec decision 18, final review)

    private var recorder: RecordingNotificationCenter!
    /// The control-plane sink's window-end callbacks, run by hand.
    private var scheduled: [@MainActor () -> Void] = []

    /// The real banner and control-plane sinks on this case's centre, both on its clock.
    private func installFloodSinks() {
        recorder = RecordingNotificationCenter()
        scheduled = []
        center.addSink(SystemNotificationSink(center: recorder, locator: locator, route: { _ in },
                                              settings: { NoticeSettings() },
                                              clock: { [unowned self] in now },
                                              schedule: { [unowned self] _, run in scheduled.append(run) }))
        center.addSink(ControlPlaneSink(clock: { [unowned self] in now },
                                        schedule: { [unowned self] _, run in scheduled.append(run) }))
    }

    /// One report, `step` seconds after the previous one.
    private func send(_ report: ProgramStatusReport, _ pane: UUID, after step: TimeInterval) {
        now += step
        programs.receive(report, pane: pane, foregroundGroup: 100)
    }

    /// `notice.posted` / `notice.resolved` for `pane` since `mark`.
    private func noticeEvents(_ pane: UUID, since mark: Int) -> [ControlEvent] {
        ControlEventBus.shared.flush()
        return ControlEventBus.shared
            .batch(since: mark, limit: ControlEventLimits.maxBatch, types: nil, exposesBrowser: true)
            .events.filter { ControlEventType.isNotice($0.type) && $0.paneID == pane.uuidString }
    }

    /// A program toggling blocked/working twenty times in one second rings the Mac once. The
    /// re-raises are still posted (marked, counted, listed), silently; the event stream carries
    /// one post/resolve pair for the burst plus the alarm still live when the window ends.
    func testABlockedFloodBannersOnce() throws {
        useProgramStore()
        installFloodSinks()
        let pane = try addPane()
        let mark = ControlEventBus.shared.seq

        for _ in 0..<20 {
            send(report(.blocked, kind: .question, app: "cargo"), pane.id, after: 0.02)
            send(report(.working, app: "cargo"), pane.id, after: 0.02)
        }
        send(report(.blocked, kind: .question, app: "cargo"), pane.id, after: 0.02)

        XCTAssertEqual(recorder.added.count, 1, "one banner for the whole burst")
        XCTAssertNotNil(recorder.added.first?.content.sound)
        let alarm = try XCTUnwrap(live(pane.id, source: "program:cargo").first)
        XCTAssertTrue(alarm.silent)
        XCTAssertEqual(center.urgency(pane: pane.id), .needsUser, "the pane is marked")
        XCTAssertEqual(center.counts.total, 1, "the Dock badge counts it")
        XCTAssertEqual(center.history.filter { $0.pane == pane.id }.count, 20,
                       "every re-raise was posted (and resolved by the working that followed it)")

        XCTAssertEqual(noticeEvents(pane.id, since: mark).map(\.type),
                       ["notice.posted", "notice.resolved"], "the burst is coalesced")
        scheduled.forEach { $0() }
        let events = noticeEvents(pane.id, since: mark)
        XCTAssertEqual(events.map(\.type), ["notice.posted", "notice.resolved", "notice.posted"],
                       "the alarm live at the end of the window is announced on the stream")
        XCTAssertEqual(events.last?.noticeID, alarm.id.uuidString)

        // Its resolution follows like any other's.
        send(report(.working, app: "cargo"), pane.id, after: 0.02)
        XCTAssertEqual(noticeEvents(pane.id, since: mark).last?.type, "notice.resolved")
        XCTAssertEqual(noticeEvents(pane.id, since: mark).count, 4)
    }

    /// A burst that ends `blocked` loses its one audible banner to the first resolve. When the
    /// window ends, the alarm still live goes back on screen, without a sound; a burst that ends
    /// `working` puts nothing up.
    func testABurstEndingBlockedIsOnScreenWhenTheWindowEnds() throws {
        useProgramStore()
        installFloodSinks()
        let pane = try addPane()
        let id = SystemNotificationSink.identifier(pane: pane.id)
        send(report(.blocked, kind: .question, app: "cargo"), pane.id, after: 0.02)
        send(report(.working, app: "cargo"), pane.id, after: 0.02)
        XCTAssertTrue(recorder.removedDelivered.contains(id), "the first banner came down")
        send(report(.blocked, kind: .question, app: "cargo"), pane.id, after: 0.02)
        XCTAssertEqual(recorder.added.count, 1)

        now += 1
        scheduled.forEach { $0() }
        XCTAssertEqual(recorder.added.count, 2, "the live alarm is on screen again")
        XCTAssertEqual(recorder.added.last?.identifier, id)
        XCTAssertNil(recorder.added.last?.content.sound, "the burst already made its one sound")

        // A burst that ends working leaves nothing to show.
        scheduled = []
        send(report(.working, app: "cargo"), pane.id, after: 0.02)
        send(report(.blocked, kind: .question, app: "cargo"), pane.id, after: 0.02)
        send(report(.working, app: "cargo"), pane.id, after: 0.02)
        let shown = recorder.added.count
        now += 1
        scheduled.forEach { $0() }
        XCTAssertEqual(recorder.added.count, shown)
    }

    /// After 1.1 s of quiet a new blocked is a fresh alarm again: banner and sound.
    func testABlockedAfterQuietBannersAgain() throws {
        useProgramStore()
        installFloodSinks()
        let pane = try addPane()
        for _ in 0..<5 {
            send(report(.blocked, kind: .question, app: "cargo"), pane.id, after: 0.02)
            send(report(.working, app: "cargo"), pane.id, after: 0.02)
        }
        XCTAssertEqual(recorder.added.count, 1)
        let mark = ControlEventBus.shared.seq

        send(report(.blocked, kind: .question, app: "cargo"), pane.id, after: 1.1)
        XCTAssertEqual(recorder.added.count, 2)
        XCTAssertNotNil(recorder.added.last?.content.sound)
        XCTAssertEqual(live(pane.id, source: "program:cargo").first?.silent, false)
        XCTAssertEqual(noticeEvents(pane.id, since: mark).map(\.type), ["notice.posted"])
    }

    /// A hook's approval in the middle of a program's flood is never silenced: it banners with a
    /// sound, even on top of the program's live silent alarm.
    func testAHookApprovalDuringAFloodStillBanners() throws {
        useProgramStore()
        installFloodSinks()
        let pane = try addPane()
        send(report(.blocked, kind: .question, app: "cargo"), pane.id, after: 0.02)
        send(report(.working, app: "cargo"), pane.id, after: 0.02)
        send(report(.blocked, kind: .question, app: "cargo"), pane.id, after: 0.02)
        XCTAssertEqual(live(pane.id, source: "program:cargo").first?.silent, true)
        XCTAssertEqual(recorder.added.count, 1)
        let mark = ControlEventBus.shared.seq

        now += 0.02
        let posted = try XCTUnwrap(registry.apply(hook("PermissionRequest", tool: "Bash"),
                                                  pane: pane.id).noticePosted)
        XCTAssertEqual(center.notice(id: posted)?.silent, false)
        XCTAssertEqual(recorder.added.count, 2, "the hook's approval banners")
        XCTAssertNotNil(recorder.added.last?.content.sound)
        XCTAssertEqual(noticeEvents(pane.id, since: mark).map(\.noticeID), [posted.uuidString])
    }

    /// Minor: a hook-tracked agent waiting to sign in is titled as such.
    func testAnAuthAlarmIsTitledAsSignIn() throws {
        let auth = """
        id = "auth"
        name = "Auth"
        process = ["auth"]

        [hooks]
        Login = "blocked:auth"
        """
        registry.reloadRulesForTesting([try AgentRules.parse(auth)])
        registry.settings.enabled = ["auth"]
        let pane = try addPane()
        let id = try XCTUnwrap(registry.apply(.hook(agent: "auth", payload: AgentEventPayload(
            hookEventName: "Login")), pane: pane.id).noticePosted)
        XCTAssertEqual(center.notice(id: id)?.title, L("program-status.notice.auth", "Auth"))
    }

    func testSessionHookPopulatesLocalSessionTitleAndPublishesToPaneWithoutStateEvent() throws {
        let agyRule = """
        id = "antigravity"
        name = "Antigravity"
        process = ["agy", "antigravity"]

        [fields]
        session = "$.session_id"

        [hooks]
        SessionStart  = "session"
        PreInvocation = "session"
        """
        useProgramStore()
        registry.reloadRulesForTesting([try AgentRules.parse(agyRule)])
        registry.settings.enabled = ["antigravity"]
        let sessionID = "11111111-1111-4111-8111-111111111111"
        var currentTitle = "Initial Session Title"
        registry.sessionTitleLookup = { agent, sid in
            agent == "antigravity" && sid == sessionID ? currentTitle : nil
        }

        let pane = try addPane()
        send(report(.idle, app: "antigravity"), pane.id)
        XCTAssertNil(pane.view.agentStatus?.sessionTitle)

        let seqBefore = ControlEventBus.shared.seq
        let outcome = registry.apply(
            .hook(agent: "antigravity",
                  payload: AgentEventPayload(hookEventName: "PreInvocation", sessionID: sessionID)),
            pane: pane.id
        )
        XCTAssertFalse(outcome.changed, "session hook must not emit a state transition event")
        XCTAssertEqual(ControlEventBus.shared.seq, seqBefore)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionTitle, "Initial Session Title")
        XCTAssertEqual(pane.view.agentStatus?.sessionTitle, "Initial Session Title")

        // Simulate /rename updating local metadata while idle; explicit refresh updates both
        // registry and pane status.
        currentTitle = "Renamed While Idle"
        let refreshed = registry.statusRefreshingSessionTitle(pane: pane.id)
        XCTAssertEqual(refreshed?.sessionTitle, "Renamed While Idle")
        XCTAssertEqual(pane.view.agentStatus?.sessionTitle, "Renamed While Idle")
    }

    func testAntigravityDiscoversSessionIDAndTitleFromPresenceLockWithoutHooks() throws {
        let agyRule = """
        id = "antigravity"
        name = "Antigravity"
        process = ["agy", "antigravity"]

        [fields]
        session = "$.session_id"

        [hooks]
        SessionStart  = "session"
        PreInvocation = "session"
        """
        useProgramStore()
        registry.reloadRulesForTesting([try AgentRules.parse(agyRule)])
        registry.settings.enabled = ["antigravity"]

        let firstSession = "46eb04ed-562c-4e9d-abf2-18b448862788"
        let secondSession = "77777777-7777-4777-8777-777777777777"
        var activeSession: String? = nil
        var titles: [String: String] = [
            firstSession: "test name",
            secondSession: "second thread"
        ]
        registry.activeSessionLookup = { agent, pids in
            guard agent == "antigravity", pids == [7777] else { return nil }
            return activeSession
        }
        registry.sessionTitleLookup = { agent, sid in
            agent == "antigravity" ? titles[sid] : nil
        }

        let pane = try addPane()
        // Fresh agy starts idle with no session id and no hooks fired yet.
        send(report(.idle, app: "antigravity"), pane.id)
        var presence = AgentPresence.empty
        presence.add(pid: 7777, rules: ["antigravity"])
        registry.apply(.processes(presence), pane: pane.id)
        XCTAssertNil(pane.view.agentStatus?.sessionID)
        XCTAssertNil(pane.view.agentStatus?.sessionTitle)

        // User runs `/rename` -> `test name` before any prompt: presence lock appears, no hook fires.
        activeSession = firstSession
        let refreshed = registry.statusRefreshingSessionTitle(pane: pane.id)
        XCTAssertEqual(refreshed?.sessionID, firstSession)
        XCTAssertEqual(refreshed?.sessionTitle, "test name")
        XCTAssertEqual(pane.view.agentStatus?.sessionID, firstSession)
        XCTAssertEqual(pane.view.agentStatus?.sessionTitle, "test name")

        // Switching conversations via `/resume` is picked up on the next process scan pass too.
        activeSession = secondSession
        registry.apply(.processes(presence), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionID, secondSession)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionTitle, "second thread")
        XCTAssertEqual(pane.view.agentStatus?.sessionTitle, "second thread")
    }

    func testAgentNoticesCarrySessionTitleAndDeduplicateMessage() throws {
        // 1. Hook-based agent with a known session title (from local lookup):
        //    - PermissionRequest combines `sessionTitle: command`
        //    - Stop (`done`) carries `sessionTitle` in body
        let sessionID = "s-session-notice"
        registry.sessionTitleLookup = { agent, sid in
            agent == "demo" && sid == sessionID ? "Fix Auth Timeout" : nil
        }
        let pane = try addPane()
        let origin = NoticeOrigin(lineageRoot: 4242, sessionID: sessionID)
        registry.apply(hook("PermissionRequest", tool: "Bash", command: "rm -rf build",
                            session: sessionID),
                       pane: pane.id, origin: origin)
        let approval = try XCTUnwrap(center.live(pane: pane.id).first)
        XCTAssertEqual(approval.body, "Fix Auth Timeout: rm -rf build")
        XCTAssertTrue(approval.bodySensitive)

        now += 1
        registry.apply(hook("Stop", session: sessionID), pane: pane.id, origin: origin)
        let done = try XCTUnwrap(center.live(pane: pane.id).first)
        XCTAssertEqual(done.urgency, .info)
        XCTAssertEqual(done.title, L("notice.agent.done", "Demo"))
        XCTAssertEqual(done.body, "Fix Auth Timeout")
        XCTAssertTrue(done.bodySensitive)

        // 2. OSC 7501 Antigravity: `working` remembers session name; `done` without message
        //    falls back to it, and `done` repeating the same message does not duplicate it.
        let agyRule = """
        id = "antigravity"
        name = "Antigravity"
        process = ["agy", "antigravity"]

        [fields]
        session = "$.session_id"

        [hooks]
        SessionStart  = "session"
        PreInvocation = "session"
        """
        useProgramStore()
        registry.reloadRulesForTesting([try AgentRules.parse(agyRule)])
        registry.settings.enabled = ["antigravity"]

        let agyPane = try addPane()
        send(report(.working, app: "antigravity", title: "Quickterm Theme Switcher Redesign",
                    message: "Running build"),
             agyPane.id)
        send(report(.done, app: "antigravity", message: nil), agyPane.id)
        let agyDone = try XCTUnwrap(live(agyPane.id, source: "agent:antigravity").first)
        XCTAssertEqual(agyDone.title, L("notice.agent.done", "Antigravity"))
        XCTAssertEqual(agyDone.body, "Quickterm Theme Switcher Redesign")

        let agyPane2 = try addPane()
        send(report(.working, app: "antigravity", title: "Quickterm Theme Switcher Redesign",
                    message: "Quickterm Theme Switcher Redesign"),
             agyPane2.id)
        send(report(.done, app: "antigravity", message: "Quickterm Theme Switcher Redesign"),
             agyPane2.id)
        let agyDone2 = try XCTUnwrap(live(agyPane2.id, source: "agent:antigravity").first)
        XCTAssertEqual(agyDone2.body, "Quickterm Theme Switcher Redesign")
    }

    func testAntigravityConversationFlagPopulatesTitleOnStartupWithoutInput() throws {
        let agyRule = """
        id = "antigravity"
        name = "Antigravity"
        process = ["agy", "antigravity"]

        [fields]
        session = "$.session_id"

        [hooks]
        SessionStart  = "session"
        PreInvocation = "session"
        """
        useProgramStore()
        registry.reloadRulesForTesting([try AgentRules.parse(agyRule)])
        registry.settings.enabled = ["antigravity"]

        let resumedSession = "ec278d00-d2fb-49a8-89b0-30e26ef3ae8e"
        let switchedSession = "88888888-8888-4888-8888-888888888888"
        var activeLockSession: String? = nil
        let titles: [String: String] = [
            resumedSession: "Enable Full Auto Approval",
            switchedSession: "Second Thread"
        ]
        registry.activeSessionLookup = { agent, pids in
            guard agent == "antigravity", pids == [8888] else { return nil }
            return activeLockSession
        }
        registry.launchSessionLookup = { agent, pids in
            guard agent == "antigravity", pids == [8888] else { return nil }
            return resumedSession
        }
        registry.sessionTitleLookup = { agent, sid in
            agent == "antigravity" ? titles[sid] : nil
        }

        let pane = try addPane()
        var presence = AgentPresence.empty
        presence.add(pid: 8888, rules: ["antigravity"])
        registry.apply(.processes(presence), pane: pane.id)
        // Initial OSC 7501 idle report before any user input or presence lock file.
        send(report(.idle, app: "antigravity"), pane.id)

        XCTAssertEqual(registry.status(pane: pane.id)?.sessionID, resumedSession)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionTitle, "Enable Full Auto Approval")
        XCTAssertEqual(pane.view.agentStatus?.sessionTitle, "Enable Full Auto Approval")

        // Once the user starts a turn in a different thread, the live lock FD overrides the launch flag.
        activeLockSession = switchedSession
        registry.apply(.processes(presence), pane: pane.id)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionID, switchedSession)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionTitle, "Second Thread")
    }

    func testClaudeCodeLocalSessionMetadataPopulatesSessionTitleWithoutHooks() throws {
        let claudeRule = """
        id = "claude-code"
        name = "Claude Code"
        process = ["claude"]
        process-path = ["/.local/share/claude/versions/"]

        [fields]
        session = "$.session_id"
        message = "$.message"

        [hooks]
        SessionStart = "idle"
        Stop         = "done"

        [notifications]
        "Claude is waiting for your input" = "idle"
        """
        registry.reloadRulesForTesting([try AgentRules.parse(claudeRule)])
        registry.settings.enabled = ["claude-code"]

        let sessionID = "df597f79-493a-49a9-a497-0e20653406a1"
        var currentTitle = "2026-12-01 Performance Tuning"
        registry.activeSessionLookup = { agent, pids in
            guard agent == "claude-code", pids == [10898] else { return nil }
            return sessionID
        }
        registry.sessionTitleLookup = { agent, sid in
            agent == "claude-code" && sid == sessionID ? currentTitle : nil
        }

        let pane = try addPane()
        var presence = AgentPresence.empty
        presence.add(pid: 10898, rules: ["claude-code"])
        registry.apply(.processes(presence), pane: pane.id)
        registry.apply(.notification(title: "Claude is waiting for your input",
                                     body: "Claude is waiting for your input"),
                       pane: pane.id)

        XCTAssertEqual(registry.status(pane: pane.id)?.sessionID, sessionID)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionTitle, "2026-12-01 Performance Tuning")
        XCTAssertEqual(pane.view.agentStatus?.sessionTitle, "2026-12-01 Performance Tuning")

        // A live `/rename` updates the stored session title on refresh.
        currentTitle = "2026-12-02 Octane Tuning"
        let refreshed = registry.statusRefreshingSessionTitle(pane: pane.id)
        XCTAssertEqual(refreshed?.sessionTitle, "2026-12-02 Octane Tuning")
        XCTAssertEqual(pane.view.agentStatus?.sessionTitle, "2026-12-02 Octane Tuning")
    }

    func testProcessDiscoveryReconcilesExistingProgramStatusRecords() throws {
        let agyRule = """
        id = "antigravity"
        name = "Antigravity"
        process = ["agy", "antigravity"]

        [fields]
        session = "$.session_id"

        [hooks]
        SessionStart  = "session"
        PreInvocation = "session"
        """
        useProgramStore()
        registry.reloadRulesForTesting([try AgentRules.parse(agyRule)])
        registry.settings.enabled = ["antigravity"]

        let sessionID = "69226663-bb5c-4774-8c42-9f33b94a4eca"
        registry.activeSessionLookup = { agent, pids in
            guard agent == "antigravity", pids == [58326] else { return nil }
            return sessionID
        }
        registry.sessionTitleLookup = { agent, sid in
            agent == "antigravity" && sid == sessionID ? "Quickterm Theme Switcher Redesign" : nil
        }

        let pane = try addPane()
        // Record exists in ProgramStatusStore while registry has no status yet (e.g. after a drop).
        programs.onChange = nil
        programs.receive(report(.idle, app: "antigravity"), pane: pane.id, foregroundGroup: 58326)
        registry.listenToProgramStatus()
        XCTAssertNil(registry.status(pane: pane.id))

        var presence = AgentPresence.empty
        presence.add(pid: 58326, rules: ["antigravity"])
        let outcome = registry.apply(.processes(presence), pane: pane.id)

        XCTAssertEqual(outcome.status?.agent, "antigravity")
        XCTAssertEqual(outcome.status?.state, .idle)
        XCTAssertEqual(outcome.status?.evidence, .programStatus)
        XCTAssertEqual(outcome.status?.sessionTitle, "Quickterm Theme Switcher Redesign")
        XCTAssertEqual(pane.view.agentStatus?.state, .idle)
        XCTAssertEqual(pane.view.agentStatus?.sessionTitle, "Quickterm Theme Switcher Redesign")
    }

    func testSessionIDNormalizerRewritesCodexSubagentHookToParentSession() throws {
        let codexRule = """
        id = "codex"
        name = "Codex"
        process = ["codex"]

        [fields]
        session = "$.session_id"

        [hooks]
        SessionStart     = "session"
        UserPromptSubmit = "session"
        """
        registry.reloadRulesForTesting([try AgentRules.parse(codexRule)])
        registry.settings.enabled = ["codex"]

        let parentID = "01a23a53-e04a-7753-9499-fdc1481ca107"
        let subagentID = "01a23ad3-e925-7de2-a143-cd68ead0817b"

        registry.sessionIDNormalizer = { agent, sessionID in
            if agent == "codex", sessionID == subagentID { return parentID }
            return sessionID
        }
        registry.sessionTitleLookup = { agent, sessionID in
            agent == "codex" && sessionID == parentID ? "Parent Codex Session" : nil
        }

        let pane = try addPane()
        let payload = AgentEventPayload(hookEventName: "SessionStart", sessionID: subagentID)
        registry.apply(.hook(agent: "codex", payload: payload), pane: pane.id)

        XCTAssertEqual(registry.status(pane: pane.id)?.sessionID, parentID)
        XCTAssertEqual(registry.status(pane: pane.id)?.sessionTitle, "Parent Codex Session")

        // A parentless sub-agent normalizes to nil and clears the stale session ID & title.
        let orphanSubagentID = "01a17b49-650c-7103-baa2-4343164a5d2a"
        registry.sessionIDNormalizer = { agent, sessionID in
            if agent == "codex", sessionID == orphanSubagentID { return nil }
            return sessionID
        }
        let orphanPayload = AgentEventPayload(hookEventName: "UserPromptSubmit",
                                              sessionID: orphanSubagentID)
        registry.apply(.hook(agent: "codex", payload: orphanPayload), pane: pane.id)

        XCTAssertNil(registry.status(pane: pane.id)?.sessionID)
        XCTAssertNil(registry.status(pane: pane.id)?.sessionTitle)
    }

    func testHookDoneBannerFiresOnSecondTurnAfterActiveFirstTurn() throws {
        installFloodSinks()
        let pane = try addPane()
        let active = PaneActivity(appActive: true, screenKey: true,
                                  workspaceVisible: true, focused: true)
        let inactive = PaneActivity(appActive: false, screenKey: false,
                                    workspaceVisible: false, focused: false)
        locator.entries[pane.id]?.activity = active

        // Turn 1 finishes while the user is looking at the pane: notice is recorded, banner skipped.
        registry.apply(hook("PreToolUse", tool: "Bash"), pane: pane.id)
        now += 1
        registry.apply(hook("Stop"), pane: pane.id)
        XCTAssertEqual(center.live(pane: pane.id).count, 1)
        XCTAssertTrue(recorder.added.isEmpty, "pane is active so turn 1 skips the banner")

        // User switches away, then Turn 2 starts and finishes while the pane is inactive.
        locator.entries[pane.id]?.activity = inactive
        center.flushActivityPass()
        now += 1
        registry.apply(hook("PreToolUse", tool: "Bash"), pane: pane.id)
        XCTAssertTrue(center.live(pane: pane.id).isEmpty,
                      "leaving done for a new turn must resolve the previous turn's info notice")

        now += 1
        registry.apply(hook("Stop"), pane: pane.id)
        XCTAssertEqual(recorder.added.count, 1,
                       "turn 2 finishing while inactive must present a banner")
        XCTAssertEqual(recorder.added.last?.content.title, L("notice.agent.done", "Demo"))
    }

    func testProgramStatusDoneBannerFiresOnSecondTurnAfterActiveFirstTurn() throws {
        useProgramStore()
        installFloodSinks()
        let pane = try addPane()
        let active = PaneActivity(appActive: true, screenKey: true,
                                  workspaceVisible: true, focused: true)
        let inactive = PaneActivity(appActive: false, screenKey: false,
                                    workspaceVisible: false, focused: false)
        locator.entries[pane.id]?.activity = active

        // Turn 1 finishes while active: banner skipped, info notice stored.
        send(report(.working), pane.id, after: 1)
        send(report(.done, message: "first summary"), pane.id, after: 1)
        XCTAssertEqual(center.live(pane: pane.id).count, 1)
        XCTAssertTrue(recorder.added.isEmpty)

        // Pane goes inactive; Turn 2 starts and finishes with a different summary.
        locator.entries[pane.id]?.activity = inactive
        center.flushActivityPass()
        send(report(.working), pane.id, after: 1)
        XCTAssertTrue(center.live(pane: pane.id).isEmpty,
                      "leaving done for working must resolve the previous turn's info notice")

        send(report(.done, message: "second summary"), pane.id, after: 1)
        XCTAssertEqual(recorder.added.count, 1,
                       "turn 2 with a new summary must present a banner")

        // Turn 3 after an active done -> working -> inactive done with the SAME summary.
        locator.entries[pane.id]?.activity = active
        center.flushActivityPass()
        send(report(.working), pane.id, after: 15)
        send(report(.done, message: "second summary"), pane.id, after: 1)
        XCTAssertEqual(recorder.added.count, 1, "active done skips banner")

        locator.entries[pane.id]?.activity = inactive
        center.flushActivityPass()
        send(report(.working), pane.id, after: 15)
        send(report(.done, message: "second summary"), pane.id, after: 1)
        XCTAssertEqual(recorder.added.count, 2,
                       "turn 3 with an identical summary must also present a banner")
    }

    func testSecondDistinctHookApprovalSupersedesAndDoesNotDowngradeTool() throws {
        let ruleWithNotification = """
        id = "demo"
        name = "Demo"
        process = ["demo"]

        [fields]
        session = "$.session_id"
        message = "$.message"
        tool    = "$.tool_name"
        error   = "$.error_type"
        summary = ["$.tool_input.command", "$.message"]

        [hooks]
        SessionStart      = "idle"
        UserPromptSubmit  = "working:thinking"
        PermissionRequest = "blocked:approval"
        StopFailure       = "error"
        Stop              = "done"
        SessionEnd        = "released"

        [hooks.Notification]
        field = "$.notification_type"

        [hooks.Notification.values]
        permission_prompt = "blocked:approval"
        """
        registry.reloadRulesForTesting([try AgentRules.parse(ruleWithNotification)])
        registry.settings.enabled = ["demo"]
        installFloodSinks()
        let pane = try addPane()
        let origin = NoticeOrigin(lineageRoot: 42, sessionID: "s1")

        // First approval prompt arrives while pane is inactive.
        registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"),
                       pane: pane.id, origin: origin)
        XCTAssertEqual(recorder.added.count, 1)
        XCTAssertEqual(center.live(pane: pane.id).first?.title,
                       L("notice.agent.approval", "Demo", "Bash"))

        // User types into the pane (quieting the banner while staying in blocked under lifecycle hooks).
        center.userDidType(in: pane.id)
        recorder.reset()

        // Delayed tool-less Notification(permission_prompt) for the same prompt must not downgrade or re-banner.
        now += 6
        let reminder = PaneSignal.hook(
            agent: "demo",
            payload: AgentEventPayload(hookEventName: "Notification",
                                       notificationType: "permission_prompt",
                                       sessionID: "s1"))
        registry.apply(reminder, pane: pane.id, origin: origin)
        XCTAssertEqual(center.live(pane: pane.id).first?.title,
                       L("notice.agent.approval", "Demo", "Bash"),
                       "tool-less permission_prompt reminder must keep the live tool name")
        XCTAssertTrue(recorder.added.isEmpty, "reminder must not re-present a quieted banner")

        // Second distinct tool asking while still in blocked supersedes and re-presents the banner.
        now += 1
        registry.apply(hook("PermissionRequest", tool: "Edit", session: "s1"),
                       pane: pane.id, origin: origin)
        XCTAssertEqual(center.live(pane: pane.id).first?.title,
                       L("notice.agent.approval", "Demo", "Edit"))
        XCTAssertEqual(recorder.added.count, 1,
                       "a second distinct tool approval must supersede and re-present the banner")
    }

    /// Replays the 2026-12-30 `diagnostics.log` trace: `demo` posts a `PermissionRequest` alarm,
    /// a nested `codex` invocation inside the same pane fires a `UserPromptSubmit = "session"`
    /// hook and exits, and `demo` finishes the turn with `Stop`. The `.session` hook must not
    /// clobber `demo`'s `blocked` status, so `demo`'s `Stop` still resolves the alarm.
    func testNestedSessionHookAgentDoesNotOrphanParentApprovalAlarm() throws {
        let codexRule = """
        id = "codex"
        name = "Codex"
        process = ["codex"]

        [fields]
        session = "$.session_id"

        [hooks]
        SessionStart     = "session"
        UserPromptSubmit = "session"
        """
        registry.reloadRulesForTesting([try AgentRules.parse(Self.text),
                                        try AgentRules.parse(codexRule)])
        registry.settings.enabled = ["demo", "codex"]

        let pane = try addPane()
        let demoOrigin = NoticeOrigin(lineageRoot: 1020, sessionID: "s1")
        let codexOrigin = NoticeOrigin(lineageRoot: 1020, sessionID: "c1")

        registry.apply(hook("PermissionRequest", tool: "AskUserQuestion", session: "s1"),
                       pane: pane.id, origin: demoOrigin)
        XCTAssertEqual(center.counts.total, 1)
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .blocked)

        now += 1
        let nested = registry.apply(
            .hook(agent: "codex",
                  payload: AgentEventPayload(hookEventName: "UserPromptSubmit", sessionID: "c1")),
            pane: pane.id, origin: codexOrigin)
        XCTAssertFalse(nested.changed)
        XCTAssertEqual(registry.status(pane: pane.id)?.agent, "demo")
        XCTAssertEqual(registry.status(pane: pane.id)?.state, .blocked)

        now += 1
        let finished = registry.apply(hook("Stop", session: "s1"),
                                      pane: pane.id, origin: demoOrigin)
        XCTAssertEqual(finished.resolved, 1)
        XCTAssertTrue(finished.refused.isEmpty)
        XCTAssertEqual(center.counts.total, 0)
        XCTAssertTrue(center.live(pane: pane.id).filter { $0.urgency == .needsUser }.isEmpty)
    }

    /// Two hook-based agents interleaving `PermissionRequest` in one pane: when the second agent
    /// resolves its own alarm and moves `statuses[pane]` to `done` (`needsUser == false`), the
    /// first agent's still-live alarm remains protected against forgery and is still resolved by
    /// the first agent's genuine `Stop` or by the pane's process exiting.
    func testInterleavedSecondAgentDoesNotOrphanFirstAgentsLiveAlarm() throws {
        let secondRule = """
        id = "second"
        name = "Second"
        process = ["second"]

        [fields]
        session = "$.session_id"
        tool    = "$.tool_name"

        [hooks]
        PermissionRequest = "blocked:approval"
        Stop              = "done"
        SessionEnd        = "released"
        """
        registry.reloadRulesForTesting([try AgentRules.parse(Self.text),
                                        try AgentRules.parse(secondRule)])
        registry.settings.enabled = ["demo", "second"]

        let originA = NoticeOrigin(lineageRoot: 1020, sessionID: "s1")
        let originB = NoticeOrigin(lineageRoot: 1020, sessionID: "s2")
        let forgedA = NoticeOrigin(lineageRoot: 9999, sessionID: "s1")

        // Pane 1: first agent resolves via its own `Stop` after second agent finishes.
        let pane1 = try addPane()
        registry.apply(.processes(["demo": [101]]), pane: pane1.id)
        registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"),
                       pane: pane1.id, origin: originA)
        XCTAssertEqual(center.counts.total, 1)

        now += 1
        registry.apply(
            .hook(agent: "second",
                  payload: AgentEventPayload(hookEventName: "PermissionRequest", sessionID: "s2",
                                             toolName: "Edit")),
            pane: pane1.id, origin: originB)
        XCTAssertEqual(center.live(pane: pane1.id).filter { $0.urgency == .needsUser }.count, 2)

        now += 1
        let secondDone = registry.apply(
            .hook(agent: "second",
                  payload: AgentEventPayload(hookEventName: "Stop", sessionID: "s2")),
            pane: pane1.id, origin: originB)
        XCTAssertEqual(secondDone.resolved, 1)
        XCTAssertEqual(registry.status(pane: pane1.id)?.agent, "second")
        XCTAssertEqual(registry.status(pane: pane1.id)?.state, .done)
        XCTAssertEqual(center.live(pane: pane1.id).filter { $0.urgency == .needsUser }.count, 1)

        // A forged cross-lineage Stop for `demo` must still be refused while `demo`'s alarm is live.
        now += 1
        let forged = registry.apply(hook("Stop", session: "s1"), pane: pane1.id, origin: forgedA)
        XCTAssertEqual(forged.resolved, 0)
        XCTAssertEqual(forged.refused.count, 1)
        XCTAssertEqual(center.live(pane: pane1.id).filter { $0.urgency == .needsUser }.count, 1)

        // `demo`'s genuine Stop resolves its still-live alarm even though `before.needsUser` was false.
        now += 1
        let genuine = registry.apply(hook("Stop", session: "s1"), pane: pane1.id, origin: originA)
        XCTAssertEqual(genuine.resolved, 1)
        XCTAssertTrue(genuine.refused.isEmpty)
        XCTAssertEqual(center.live(pane: pane1.id).filter { $0.urgency == .needsUser }.count, 0)

        // Pane 2: if the pane's process exits while `demo`'s alarm is still live under another
        // agent's non-needsUser status, `.childExited` resolves it as `.agentGone`.
        let pane2 = try addPane()
        registry.apply(hook("PermissionRequest", tool: "Bash", session: "s1"),
                       pane: pane2.id, origin: originA)
        now += 1
        registry.apply(
            .hook(agent: "second",
                  payload: AgentEventPayload(hookEventName: "PermissionRequest", sessionID: "s2",
                                             toolName: "Edit")),
            pane: pane2.id, origin: originB)
        now += 1
        registry.apply(
            .hook(agent: "second",
                  payload: AgentEventPayload(hookEventName: "Stop", sessionID: "s2")),
            pane: pane2.id, origin: originB)
        XCTAssertEqual(center.live(pane: pane2.id).filter { $0.urgency == .needsUser }.count, 1)

        now += 1
        let exited = registry.apply(.childExited, pane: pane2.id)
        XCTAssertEqual(exited.resolved, 1)
        XCTAssertEqual(center.live(pane: pane2.id).filter { $0.urgency == .needsUser }.count, 0)
        XCTAssertEqual(center.history.last?.resolution, .agentGone)
    }
}

