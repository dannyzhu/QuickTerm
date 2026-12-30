import Foundation

/// What one signal did to a pane's agent status.
struct AgentReduction: Equatable {
    /// The status after the signal; nil means the agent is gone from this pane.
    var status: AgentStatus?
    var kind: Kind
    /// Set by every reduction that ends a session (a hook or text mapped to `released`, the
    /// child exiting, presence lost): what the registry keeps as the pane's tombstone for
    /// `AgentStateReducer.releasedSessionGrace`, so that the session's stragglers cannot build
    /// the status back. Set even when there was no status to release (`kind == .none`): a
    /// `SessionEnd` for a session nobody had heard of still says its late `Stop` is not news.
    var released: AgentStateReducer.ReleasedSession? = nil
    /// The signal was a straggler of a session that ended and was dropped: nothing changed, but
    /// it was this agent's and it was consumed (an OSC text answered this way is not the
    /// terminal's to post).
    var straggler: Bool = false

    enum Kind: Equatable {
        /// Nothing worth telling anyone about. `status` may still carry bookkeeping the registry
        /// keeps (a `lastHookAt` bumped by an event no rule maps, a `seenByScan` the scan just
        /// confirmed) — it is stored, it is not published.
        case none
        /// The same (state, detail) as before, now known from a better source: the hook caught up
        /// with the OSC text that described the same prompt. The strip is updated; **no notice is
        /// reposted**, because the alarm already on screen is about this very prompt.
        case evidenceUpgrade
        /// An OSC 7501 report added a progress or a message to a status without moving its state
        /// (spec decision 12): the strip redraws, no event goes out and no notice is touched.
        case annotated
        case changed
        case released
    }
}

/// **The one place precedence lives** (plan §2.4).
///
/// A rule file says what is agent-specific — which event means which state, where the text is.
/// Everything cross-agent is here, once: a hook beats everything, an OSC text may only speak when
/// no hook has been heard recently, the process scan is presence and never a state, and a child
/// exiting ends the story. Four sources, one function, and a fixed clock in the tests.
enum AgentStateReducer {
    /// How long a hook keeps the OSC fallback quiet. An agent whose hooks are installed emits
    /// both for the same prompt, milliseconds apart and in either order; without this window the
    /// text would overwrite the precise state with a guessed one.
    static let hookRecency: TimeInterval = 5

    /// How long a session stays ended after it was released. An agent's hooks run asynchronously
    /// and race each other at exit — on 2026-09-26 Claude Code's `Stop` reached the socket 50 ms
    /// after its `SessionEnd` — and a state event of a session that has ended must not build the
    /// status back, because nothing would ever take it down again. Five seconds is the hooks'
    /// own timeout, so a straggler that took its whole allowance is still caught. A session
    /// resumed straight away (`claude --continue` keeps the session id; up-arrow and Enter start
    /// it inside the window) loses its non-approval events for the rest of the window and
    /// catches up on its next hook; its approval prompts are exempt whatever the clock says.
    static let releasedSessionGrace: TimeInterval = 5

    /// What a release leaves behind: whose session ended, which one (nil when no hook ever said),
    /// and when.
    struct ReleasedSession: Equatable {
        var agent: String
        var session: String?
        var at: Date
    }

    /// Whether a signal is a straggler of a session that already ended, inside the grace window:
    /// a hook of the released agent carrying that session's id, or a desktop notification that
    /// this agent's own rule file maps to a state — the OSC "task complete" races the exit the
    /// same way. Never: anything mapped to `blocked` (an agent asking for the user is alive,
    /// resumed session or not), a hook mapped to a release (another end of the same session
    /// reduces to nothing and re-anchors the tombstone), a hook when the release never learned a
    /// session id (a scan- or text-created status: nothing to compare, so it shadows the agent's
    /// text, not its hooks), a hook with another session id (a new session), a text no rule of
    /// this agent maps (it belongs to whatever printed it), a report (a deliberate statement), a
    /// scan or a child exiting (the present).
    static func isStraggler(_ signal: PaneSignal, rules: AgentRules, released: ReleasedSession?,
                            now: Date) -> Bool {
        guard let released, released.agent == rules.id,
              now.timeIntervalSince(released.at) < releasedSessionGrace else { return false }
        switch signal {
        case .hook(_, let payload):
            if let tag = rules.tag(for: payload) {
                guard case .state(let state, _) = tag else { return false }
                if state == .blocked { return false }
            }
            guard let session = released.session else { return false }
            return rules.fields.first(rules.fields.session, in: payload) == session
        case .notification(let title, let body):
            guard case .state(let state, _)? = rules.tag(title: title, body: body) else { return false }
            return state != .blocked
        case .programStatus(let record):
            // The same reading as a text: a report printed on the way out (`done`) races the
            // exit, an agent asking for the user is alive, and "its records are gone" is the
            // present, never a straggler.
            guard record.report.state != .clear else { return false }
            return ProgramStatusMapper.state(of: record.report).0 != .blocked
        case .report, .processes, .childExited:
            return false
        }
    }

    static func reduce(_ signal: PaneSignal, rules: AgentRules, current: AgentStatus?,
                       now: Date) -> AgentReduction {
        // A status belonging to a different agent is not this signal's history: two agents in one
        // pane is a thing that happens (`claude` started from inside a `codex` session), and the
        // one that just spoke is the one the pane is showing.
        let mine = current?.agent == rules.id ? current : nil
        switch signal {
        case .hook(_, let payload):
            return reduceHook(payload, rules: rules, current: current, mine: mine, now: now)
        case .report(_, _, let state, let message):
            return reduceReport(state: state, message: message, rules: rules, current: mine, now: now)
        case .notification(let title, let body):
            return reduceNotification(title: title, body: body, rules: rules, current: mine, now: now)
        case .processes(let presence):
            // A pane that already belongs to another rule is not this one's to claim — presence
            // may only create a status where *nothing* is known. The registry routes a scan pass
            // so that this rule is never even asked; the line is here as well because the sentence
            // above ("another agent's status is not this signal's history") is true for a hook and
            // dangerous for a scan, and a direct caller must not be able to get it wrong.
            if mine == nil, current != nil { return AgentReduction(status: current, kind: .none) }
            return reducePresence(presence.pids(for: rules.id), rules: rules, current: mine, now: now)
        case .programStatus(let record):
            return reduceProgramStatus(record, rules: rules, current: current, mine: mine, now: now)
        case .childExited:
            return mine == nil ? AgentReduction(status: nil, kind: .none)
                               : AgentReduction(status: nil, kind: .released,
                                                released: ReleasedSession(agent: rules.id, session: mine?.sessionID, at: now))
        }
    }

    // MARK: 1. Hooks and reports are authoritative

    private static func nonGenericTitle(_ raw: String?, rules: AgentRules) -> String? {
        AgentSessionTitle.nonGeneric(raw, agentName: rules.name, processNames: rules.process)
    }

    private static func reduceHook(_ payload: AgentEventPayload, rules: AgentRules,
                                   current: AgentStatus?, mine: AgentStatus?,
                                   now: Date) -> AgentReduction {
        guard let tag = rules.tag(for: payload) else {
            // An event this rule file does not map is still **news that the agent is alive**, and
            // the recency window is measured from "a hook was heard", not from "a hook changed
            // something": an unmapped `PostToolUse` must still keep the OSC fallback quiet.
            // When native OSC 7501 owns the pane (`evidence == .programStatus`), `reduceNotification`
            // already yields to `.programStatus`, whereas setting `lastHookAt` would mute future
            // OSC 7501 transitions on a legacy unmapped hook.
            guard var status = mine else { return AgentReduction(status: current, kind: .none) }
            if status.evidence != .programStatus {
                status.lastHookAt = now
            }
            if let session = rules.fields.first(rules.fields.session, in: payload) {
                if status.sessionID != nil && status.sessionID != session {
                    status.sessionTitle = nil
                }
                status.sessionID = session
            }
            return AgentReduction(status: status, kind: .none)
        }
        switch tag {
        case .session:
            // Record the session id without setting `lastHookAt` or overwriting the live state,
            // so native OSC 7501 program-status reports remain authoritative.
            let session = rules.fields.first(rules.fields.session, in: payload)
            if var status = mine {
                if let session {
                    if status.sessionID != nil && status.sessionID != session {
                        status.sessionTitle = nil
                    }
                    status.sessionID = session
                } else if payload.status == "clear" {
                    status.sessionID = nil
                    status.sessionTitle = nil
                }
                return AgentReduction(status: status, kind: .none)
            }
            // Another agent already owns this pane (e.g. a nested `codex` invocation inside a
            // `claude-code` Bash tool): a session-only hook only creates a `.process`/`unknown`
            // placeholder and must never clobber the current owner.
            if let current { return AgentReduction(status: current, kind: .none) }
            guard let session else { return AgentReduction(status: nil, kind: .none) }
            let hasProcessRule = (!rules.process.isEmpty || !rules.processPath.isEmpty)
                && rules.install?.shape != .pi
            return AgentReduction(
                status: AgentStatus(agent: rules.id, name: rules.name, state: .unknown,
                                    since: now, evidence: .process, sessionID: session,
                                    lastHookAt: nil, seenByScan: hasProcessRule),
                kind: .none)
        case .released:
            let ended = rules.fields.first(rules.fields.session, in: payload)
            // Another agent's SessionEnd in a shared pane records that agent's tombstone without
            // disturbing the agent that currently owns the pane.
            guard let mine else {
                return AgentReduction(status: current, kind: .none,
                                      released: ReleasedSession(agent: rules.id, session: ended, at: now))
            }
            // Another session's end is not this status's end: `/clear` fires SessionEnd(old) and
            // SessionStart(new) back to back, and the async hooks arrive in either order. The old
            // session gets its tombstone; the new one keeps its status.
            if let currentSession = mine.sessionID, let ended, currentSession != ended {
                return AgentReduction(status: mine, kind: .none,
                                      released: ReleasedSession(agent: rules.id, session: ended, at: now))
            }
            let session = ended ?? mine.sessionID
            return AgentReduction(status: nil, kind: .released,
                                  released: ReleasedSession(agent: rules.id, session: session, at: now))
        case .state(let state, let detail):
            let hookSession = rules.fields.first(rules.fields.session, in: payload)
            let inheritedTitle = (hookSession != nil && mine?.sessionID != nil
                                  && hookSession != mine?.sessionID)
                ? nil : mine?.sessionTitle
            var status = AgentStatus(
                agent: rules.id, name: rules.name, state: state, detail: detail,
                tool: rules.fields.first(rules.fields.tool, in: payload),
                message: rules.fields.first(rules.fields.summary, in: payload)
                    ?? rules.fields.first(rules.fields.message, in: payload),
                since: now, evidence: .hook,
                sessionID: hookSession ?? mine?.sessionID,
                lastHookAt: now, seenByScan: mine?.seenByScan ?? false,
                progress: mine?.progress,
                sessionTitle: inheritedTitle)
            return settle(&status, current: mine, now: now)
        }
    }

    private static func reduceReport(state: AgentState, message: String?, rules: AgentRules,
                                     current: AgentStatus?, now: Date) -> AgentReduction {
        var status = AgentStatus(
            agent: rules.id, name: rules.name, state: state, detail: current?.detail.flatMap {
                // A detail only survives a report that stays in the same coarse state: carrying
                // `approval` into `working` would describe a prompt that has been answered.
                $0.coarse == state ? $0 : nil
            },
            tool: nil, message: message, since: now, evidence: .report,
            sessionID: current?.sessionID, lastHookAt: now,
            seenByScan: current?.seenByScan ?? false, progress: current?.progress,
            sessionTitle: current?.sessionTitle)
        return settle(&status, current: current, now: now)
    }

    // MARK: 2. A notification may only speak when no hook has been heard recently

    private static func reduceNotification(title: String, body: String, rules: AgentRules,
                                           current: AgentStatus?, now: Date) -> AgentReduction {
        if let heard = current?.lastHookAt, now.timeIntervalSince(heard) <= hookRecency {
            return AgentReduction(status: current, kind: .none)
        }
        // Program status ranks above notification text (spec decision 8): while the agent's own
        // OSC 7501 report speaks for it, a guessed state from a text does not overwrite it.
        if current?.evidence == .programStatus {
            return AgentReduction(status: current, kind: .none)
        }
        guard let tag = rules.tag(title: title, body: body) else {
            return AgentReduction(status: current, kind: .none)
        }
        switch tag {
        case .session:
            return AgentReduction(status: current, kind: .none)
        case .released:
            return AgentReduction(status: nil, kind: current == nil ? .none : .released,
                                  released: ReleasedSession(agent: rules.id, session: current?.sessionID, at: now))
        case .state(let state, let detail):
            var status = AgentStatus(
                agent: rules.id, name: rules.name, state: state, detail: detail,
                tool: nil, message: body.isEmpty ? nil : body, since: now, evidence: .notification,
                sessionID: current?.sessionID, lastHookAt: current?.lastHookAt,
                seenByScan: current?.seenByScan ?? false,
                sessionTitle: current?.sessionTitle)
            return settle(&status, current: current, now: now)
        }
    }

    // MARK: 2b. Program status (OSC 7501) ranks below a hook, above a text

    /// A program-status record for this rule's agent (spec decisions 9 and 12).
    ///
    /// The registry hands in the most urgent of the agent's records, or a record whose state is
    /// `clear` when the agent has none left: the store never keeps a `clear` record, so that
    /// spelling cannot be mistaken for a real one.
    ///
    /// - **Hook first.** From the agent's first hook (or report) until it is released —
    ///   `lastHookAt != nil`, which a text reduction carries along and nothing here sets — a record
    ///   never changes the state. It only adds its progress and message (`.annotated`).
    /// - **Another agent's pane** is not this record's to take once that agent has actually spoken
    ///   (hook, report, notification or its own program status): the registry keeps one agent
    ///   status per pane, and the record stays in the store, raising its own alarms. A bare
    ///   `.process` placeholder (`unknown`) yields to a live report (spec decision 8: program
    ///   status ranks above process presence), so a binary whose file name matched another rule
    ///   (`gemini`) is attributed to the agent its own OSC 7501 reports name (`app=antigravity`).
    /// - Otherwise the record **is** the agent's status, with `.programStatus` evidence; when the
    ///   last record goes, a status that rested on records alone is released.
    private static func reduceProgramStatus(_ record: ProgramStatusStore.Record, rules: AgentRules,
                                            current: AgentStatus?, mine: AgentStatus?,
                                            now: Date) -> AgentReduction {
        let report = record.report
        let gone = report.state == .clear
        let message = report.message.map(ProgramStatusReport.displayText).flatMap { $0.isEmpty ? nil : $0 }
        let (state, detail) = ProgramStatusMapper.state(of: report)
        let inferredSessionTitle: String? = {
            if !gone, let reportTitle = nonGenericTitle(report.title, rules: rules) {
                return reportTitle
            }
            return mine?.sessionTitle
        }()
        if var status = mine, status.lastHookAt != nil {
            status.progress = gone ? nil : report.progress
            if !gone, let message { status.message = message }
            if let inferredSessionTitle { status.sessionTitle = inferredSessionTitle }
            return AgentReduction(status: status, kind: status == mine ? .none : .annotated)
        }
        if mine == nil, let current, current.evidence != .process || gone {
            return AgentReduction(status: current, kind: .none)
        }
        if gone {
            guard let mine else { return AgentReduction(status: nil, kind: .none) }
            guard mine.evidence == .programStatus else {
                // A scan- or text-evidenced status outlives the records that described it.
                return AgentReduction(status: mine, kind: .none)
            }
            return AgentReduction(status: nil, kind: .released,
                                  released: ReleasedSession(agent: rules.id, session: mine.sessionID, at: now))
        }
        var status = AgentStatus(
            agent: rules.id, name: rules.name, state: state, detail: detail,
            tool: nil, message: message, since: now, evidence: .programStatus,
            sessionID: mine?.sessionID, lastHookAt: nil,
            seenByScan: mine?.seenByScan ?? false, progress: report.progress,
            sessionTitle: inferredSessionTitle)
        let settled = settle(&status, current: mine, now: now)
        // A progress step, a new message, or a new session title is worth a redraw, never a notice.
        if settled.kind == .none, let mine,
           mine.progress != status.progress || mine.message != status.message
            || mine.sessionTitle != status.sessionTitle {
            return AgentReduction(status: settled.status, kind: .annotated)
        }
        return settled
    }

    // MARK: 3. The scan is presence, never a state

    /// `pids` is **this rule's** share of the pass, never the pane's whole process set: a rule is
    /// only ever released by its own agent leaving, and only ever creates a status for a process
    /// its own `process` list named.
    private static func reducePresence(_ pids: Set<pid_t>, rules: AgentRules,
                                       current: AgentStatus?, now: Date) -> AgentReduction {
        guard !pids.isEmpty else {
            // An agent the scan never saw — one running as an interpreter, whose executable is
            // `node` — is released only by its own SessionEnd or by the pane closing. Releasing it
            // here would wipe a live status the scan was never able to confirm in the first place.
            guard current?.seenByScan == true else { return AgentReduction(status: current, kind: .none) }
            return AgentReduction(status: nil, kind: .released,
                                  released: ReleasedSession(agent: rules.id, session: current?.sessionID, at: now))
        }
        guard var status = current else {
            return AgentReduction(
                status: AgentStatus(agent: rules.id, name: rules.name, state: .unknown,
                                    since: now, evidence: .process, seenByScan: true),
                kind: .changed)
        }
        guard !status.seenByScan else { return AgentReduction(status: status, kind: .none) }
        status.seenByScan = true
        return AgentReduction(status: status, kind: .none)
    }

    // MARK: Shared tail

    /// `since`, and which kind of change this is.
    ///
    /// `since` moves only when `(state, detail)` moves — it is "how long has it been waiting",
    /// which a repeated `PreToolUse` for the same tool must not reset. The kind is what decides
    /// whether anybody hears about it: a changed `(state, detail, tool)` is news; the same state
    /// arriving from a better source is an upgrade the strip wants and the centre does not; and a
    /// message changing on its own is neither.
    private static func settle(_ status: inout AgentStatus, current: AgentStatus?,
                               now: Date) -> AgentReduction {
        guard let current else { return AgentReduction(status: status, kind: .changed) }
        let sameState = current.state == status.state && current.detail == status.detail
        if sameState { status.since = current.since }
        if !sameState || current.tool != status.tool {
            return AgentReduction(status: status, kind: .changed)
        }
        // A hook (or report) taking over from an OSC 7501 report is a change, not a quiet
        // upgrade: the registry has to re-post the alarm under the hook's origin, or a report-raised
        // alarm with no origin would be all that guards the hook's prompt.
        if current.evidence == .programStatus, status.evidence == .hook || status.evidence == .report {
            return AgentReduction(status: status, kind: .changed)
        }
        if current.evidence != status.evidence,
           current.evidence == .notification || current.evidence == .process {
            return AgentReduction(status: status, kind: .evidenceUpgrade)
        }
        return AgentReduction(status: status, kind: .none)
    }
}
