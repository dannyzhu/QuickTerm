import AppKit
import SwiftUI
import XCTest
@testable import QuickTerm

@MainActor
final class AgentListModelTests: XCTestCase {
    private let since = Date(timeIntervalSince1970: 1_700_000_000)
    private var previousLanguage: AppLanguage!

    override func setUpWithError() throws {
        try super.setUpWithError()
        previousLanguage = Localization.shared.language
        Localization.shared.setLanguage(.en)
    }

    override func tearDown() {
        Localization.shared.setLanguage(previousLanguage)
        super.tearDown()
    }

    private func makeStatus(
        name: String = "Claude Code",
        state: AgentState = .working,
        detail: AgentDetail? = nil,
        tool: String? = nil,
        message: String? = nil,
        progress: Int? = nil
    ) -> AgentStatus {
        AgentStatus(
            agent: "claude-code",
            name: name,
            state: state,
            detail: detail,
            tool: tool,
            message: message,
            since: since,
            evidence: .hook,
            progress: progress
        )
    }

    private func makeItem(
        paneID: UUID = UUID(),
        screenNumber: Int = 1,
        showScreenPrefix: Bool = false,
        workspaceNumber: Int = 1,
        paneNumber: Int = 1,
        customTitle: String? = nil,
        status: AgentStatus? = nil
    ) -> AgentPickerItem {
        AgentPickerItem(
            paneID: paneID,
            screenNumber: screenNumber,
            showScreenPrefix: showScreenPrefix,
            workspaceNumber: workspaceNumber,
            paneNumber: paneNumber,
            customTitle: customTitle,
            status: status ?? makeStatus()
        )
    }

    // MARK: Location badge

    func testLocationBadgeSingleVsMultiScreen() {
        let single = makeItem(screenNumber: 1, showScreenPrefix: false,
                              workspaceNumber: 1, paneNumber: 2)
        XCTAssertEqual(single.locationBadge, "W1·P2")
        XCTAssertEqual(single.formatted(now: since, language: .en).location, "W1·P2")

        let multi = makeItem(screenNumber: 2, showScreenPrefix: true,
                             workspaceNumber: 1, paneNumber: 2)
        XCTAssertEqual(multi.locationBadge, "S2·W1·P2")
        XCTAssertEqual(multi.formatted(now: since, language: .en).location, "S2·W1·P2")
    }

    // MARK: Session name & description formatting

    func testDescriptionDeduplicatesAndCombinesFields() {
        let now = since.addingTimeInterval(15)

        // Custom title goes to sessionNameText; tool, progress, and message go to descriptionText.
        let full = makeItem(
            customTitle: "api-server",
            status: makeStatus(tool: "Bash", message: "running unit tests", progress: 42)
        ).formatted(now: now, language: .en)
        XCTAssertEqual(full.sessionNameText, "api-server")
        XCTAssertEqual(full.descriptionText, "Bash · 42%: running unit tests")
        XCTAssertEqual(full.agentName, "Claude Code")
        XCTAssertEqual(full.elapsedText, "15s")

        // Task head parts only (no message).
        let headOnly = makeItem(
            customTitle: "frontend",
            status: makeStatus(tool: "Edit", progress: 80)
        ).formatted(now: now, language: .en)
        XCTAssertEqual(headOnly.sessionNameText, "frontend")
        XCTAssertEqual(headOnly.descriptionText, "Edit · 80%")

        // Message only (no customTitle, sessionTitle, tool, or progress).
        let messageOnly = makeItem(
            customTitle: nil,
            status: makeStatus(message: "waiting for approval")
        ).formatted(now: now, language: .en)
        XCTAssertEqual(messageOnly.sessionNameText, "—")
        XCTAssertEqual(messageOnly.descriptionText, "waiting for approval")

        // Custom title equal to agent name is omitted to avoid duplication.
        let sameAsName = makeItem(
            customTitle: "Claude Code",
            status: makeStatus(name: "Claude Code", tool: "Read", message: "config.toml")
        ).formatted(now: now, language: .en)
        XCTAssertEqual(sameAsName.sessionNameText, "—")
        XCTAssertEqual(sameAsName.descriptionText, "Read: config.toml")

        // Custom title equal to agent name with no other fields falls back to em dash.
        let onlySameAsName = makeItem(
            customTitle: "Claude Code",
            status: makeStatus(name: "Claude Code")
        ).formatted(now: now, language: .en)
        XCTAssertEqual(onlySameAsName.sessionNameText, "—")
        XCTAssertEqual(onlySameAsName.descriptionText, "—")

        // Empty / nil fields fall back to em dash.
        let empty = makeItem(
            customTitle: "",
            status: makeStatus(tool: "", message: "")
        ).formatted(now: now, language: .en)
        XCTAssertEqual(empty.sessionNameText, "—")
        XCTAssertEqual(empty.descriptionText, "—")

        // Control characters are stripped through TitleRules.fromTypedInput on both lines.
        let dirty = makeItem(
            customTitle: "build\u{1B}[31m",
            status: makeStatus(message: "line1\nline2")
        ).formatted(now: now, language: .en)
        XCTAssertFalse(dirty.sessionNameText.contains("\u{1B}"))
        XCTAssertFalse(dirty.descriptionText.contains("\n"))
        XCTAssertEqual(dirty.sessionNameText, "build[31m")
        XCTAssertEqual(dirty.descriptionText, "line1line2")
    }

    // MARK: Default selection

    func testDefaultSelectionPrioritizesAlertThenFocusedThenFirst() {
        let paneA = UUID()
        let paneB = UUID()
        let paneC = UUID()
        let paneD = UUID()

        // Blocked takes priority over focused pane.
        let withBlocked = [
            makeItem(paneID: paneA, status: makeStatus(state: .working)),
            makeItem(paneID: paneB, status: makeStatus(state: .idle)),
            makeItem(paneID: paneC, status: makeStatus(state: .blocked, detail: .approval))
        ]
        XCTAssertEqual(AgentListModel.defaultSelection(for: withBlocked, focusedPaneID: paneB), 2)

        // Error also takes priority over focused pane; first alert wins when multiple exist.
        let withErrorAndBlocked = [
            makeItem(paneID: paneA, status: makeStatus(state: .working)),
            makeItem(paneID: paneB, status: makeStatus(state: .error)),
            makeItem(paneID: paneC, status: makeStatus(state: .blocked, detail: .input))
        ]
        XCTAssertEqual(AgentListModel.defaultSelection(for: withErrorAndBlocked, focusedPaneID: paneA), 1)

        // No alerts: falls back to focused pane.
        let noAlerts = [
            makeItem(paneID: paneA, status: makeStatus(state: .working)),
            makeItem(paneID: paneB, status: makeStatus(state: .done)),
            makeItem(paneID: paneC, status: makeStatus(state: .idle))
        ]
        XCTAssertEqual(AgentListModel.defaultSelection(for: noAlerts, focusedPaneID: paneB), 1)

        // No alerts and focused pane not in list (or nil): falls back to 0.
        XCTAssertEqual(AgentListModel.defaultSelection(for: noAlerts, focusedPaneID: paneD), 0)
        XCTAssertEqual(AgentListModel.defaultSelection(for: noAlerts, focusedPaneID: nil), 0)

        // Empty list returns 0.
        XCTAssertEqual(AgentListModel.defaultSelection(for: [], focusedPaneID: paneA), 0)
    }

    // MARK: Role mapping

    func testRoleMappingCoversEveryAgentState() {
        let cases: [(AgentState, AgentPickerItem.Role)] = [
            (.blocked, .alert),
            (.error, .alert),
            (.working, .working),
            (.done, .done),
            (.idle, .neutral),
            (.unknown, .neutral)
        ]

        for (state, expectedRole) in cases {
            let item = makeItem(status: makeStatus(state: state))
            let row = item.formatted(now: since, language: .en)
            XCTAssertEqual(row.role, expectedRole, "state \(state) should map to role \(expectedRole)")
            XCTAssertEqual(row.stateText, item.status.localizedStateText)
            let strip = PaneAgentStrip.Model.make(status: item.status, now: since, language: .en)
            XCTAssertEqual(row.glyph, strip.glyph)
        }
    }

    // MARK: Session title & task deduplication

    func testDescriptionFallsBackToSessionTitleWhenEmpty() {
        let fromItem = AgentPickerItem(
            paneID: UUID(),
            screenNumber: 1,
            showScreenPrefix: false,
            workspaceNumber: 4,
            paneNumber: 4,
            customTitle: nil,
            sessionTitle: "Review plan | Voxen-MyGo",
            status: makeStatus(name: "Codex", state: .idle)
        ).formatted(now: since, language: .en)
        XCTAssertEqual(fromItem.sessionNameText, "Review plan | Voxen-MyGo")
        XCTAssertEqual(fromItem.descriptionText, "—")

        var statusWithTitle = makeStatus(name: "Antigravity", state: .idle)
        statusWithTitle.sessionTitle = "Quickterm Theme Switcher Redesign"
        let fromStatus = makeItem(status: statusWithTitle).formatted(now: since, language: .en)
        XCTAssertEqual(fromStatus.sessionNameText, "Quickterm Theme Switcher Redesign")
        XCTAssertEqual(fromStatus.descriptionText, "—")

        // Distinct customTitle and sessionTitle are joined on the name line.
        let withCustomTitle = AgentPickerItem(
            paneID: UUID(), screenNumber: 1, showScreenPrefix: false,
            workspaceNumber: 1, paneNumber: 1,
            customTitle: "api-server",
            sessionTitle: "Fix auth timeout",
            status: makeStatus(state: .idle)
        ).formatted(now: since, language: .en)
        XCTAssertEqual(withCustomTitle.sessionNameText, "api-server · Fix auth timeout")
        XCTAssertEqual(withCustomTitle.descriptionText, "—")

        // Identical customTitle and sessionTitle are deduplicated on the name line.
        let duplicateTitles = AgentPickerItem(
            paneID: UUID(), screenNumber: 1, showScreenPrefix: false,
            workspaceNumber: 1, paneNumber: 1,
            customTitle: "Fix auth timeout",
            sessionTitle: "Fix auth timeout",
            status: makeStatus(state: .idle)
        ).formatted(now: since, language: .en)
        XCTAssertEqual(duplicateTitles.sessionNameText, "Fix auth timeout")
        XCTAssertEqual(duplicateTitles.descriptionText, "—")

        // Active tool sits on the description line while sessionTitle stays on the name line.
        let withTool = AgentPickerItem(
            paneID: UUID(), screenNumber: 1, showScreenPrefix: false,
            workspaceNumber: 1, paneNumber: 1,
            customTitle: nil,
            sessionTitle: "Fix auth timeout",
            status: makeStatus(state: .working, detail: .tool, tool: "Bash")
        ).formatted(now: since, language: .en)
        XCTAssertEqual(withTool.sessionNameText, "Fix auth timeout")
        XCTAssertEqual(withTool.descriptionText, "Bash")

        // Status message repeating the session title is suppressed on the description line.
        let duplicateMessage = AgentPickerItem(
            paneID: UUID(), screenNumber: 1, showScreenPrefix: false,
            workspaceNumber: 1, paneNumber: 1,
            customTitle: nil,
            sessionTitle: "Quickterm Theme Switcher Redesign",
            status: makeStatus(
                name: "Antigravity",
                state: .working,
                message: "Quickterm Theme Switcher Redesign"
            )
        ).formatted(now: since, language: .en)
        XCTAssertEqual(duplicateMessage.sessionNameText, "Quickterm Theme Switcher Redesign")
        XCTAssertEqual(duplicateMessage.descriptionText, "—")

        // When a tool is also present, only the duplicated message is dropped.
        let duplicateMessageWithTool = AgentPickerItem(
            paneID: UUID(), screenNumber: 1, showScreenPrefix: false,
            workspaceNumber: 1, paneNumber: 1,
            customTitle: nil,
            sessionTitle: "Quickterm Theme Switcher Redesign",
            status: makeStatus(
                name: "Antigravity",
                state: .working,
                tool: "Bash",
                message: "Quickterm Theme Switcher Redesign"
            )
        ).formatted(now: since, language: .en)
        XCTAssertEqual(duplicateMessageWithTool.sessionNameText, "Quickterm Theme Switcher Redesign")
        XCTAssertEqual(duplicateMessageWithTool.descriptionText, "Bash")

        // Session title matching agent name falls back to em dash.
        let sameAsAgent = AgentPickerItem(
            paneID: UUID(), screenNumber: 1, showScreenPrefix: false,
            workspaceNumber: 1, paneNumber: 1,
            customTitle: nil,
            sessionTitle: "Claude Code",
            status: makeStatus(name: "Claude Code", state: .idle)
        ).formatted(now: since, language: .en)
        XCTAssertEqual(sameAsAgent.sessionNameText, "—")
        XCTAssertEqual(sameAsAgent.descriptionText, "—")
    }

    // MARK: Hover selection

    func testHoverSelectionRequiresPointerMovementAndPreservesKeyboardScroll() {
        var lastMouse: CGPoint?

        // Initial hover before movement seeds the cursor position without hijacking defaultSelection.
        XCTAssertNil(AgentListModel.hoverSelection(
            currentSelection: 3, hoveredIndex: 0, itemCount: 5,
            mouseLocation: CGPoint(x: 400, y: 300), lastMouseLocation: &lastMouse))
        XCTAssertEqual(lastMouse, CGPoint(x: 400, y: 300))

        // Stationary pointer when rows scroll underneath (keyboard up/down) never steals selection.
        XCTAssertNil(AgentListModel.hoverSelection(
            currentSelection: 3, hoveredIndex: 1, itemCount: 5,
            mouseLocation: CGPoint(x: 400, y: 300), lastMouseLocation: &lastMouse))

        // Genuine pointer movement over another row selects that row.
        XCTAssertEqual(AgentListModel.hoverSelection(
            currentSelection: 3, hoveredIndex: 1, itemCount: 5,
            mouseLocation: CGPoint(x: 402, y: 300), lastMouseLocation: &lastMouse), 1)
        XCTAssertEqual(lastMouse, CGPoint(x: 402, y: 300))

        // Moving inside the already-selected row updates cursor position without re-emitting selection.
        XCTAssertNil(AgentListModel.hoverSelection(
            currentSelection: 1, hoveredIndex: 1, itemCount: 5,
            mouseLocation: CGPoint(x: 420, y: 305), lastMouseLocation: &lastMouse))
        XCTAssertEqual(lastMouse, CGPoint(x: 420, y: 305))

        // Out-of-bounds index is ignored safely.
        XCTAssertNil(AgentListModel.hoverSelection(
            currentSelection: 1, hoveredIndex: 5, itemCount: 5,
            mouseLocation: CGPoint(x: 430, y: 310), lastMouseLocation: &lastMouse))
        XCTAssertNil(AgentListModel.hoverSelection(
            currentSelection: 1, hoveredIndex: -1, itemCount: 5,
            mouseLocation: CGPoint(x: 440, y: 315), lastMouseLocation: &lastMouse))
    }

    // MARK: Adaptive viewport height

    func testListViewportHeightScalesBetweenEightRowMinimumAndScreenRatios() {
        XCTAssertEqual(AgentListModel.rowsContentHeight(rowCount: 0), 0)
        XCTAssertEqual(AgentListModel.rowsContentHeight(rowCount: 1), 54)
        XCTAssertEqual(AgentListModel.rowsContentHeight(rowCount: 8), 439)
        XCTAssertEqual(AgentListModel.rowsContentHeight(rowCount: 12), 659)

        // Tall screen (2000pt -> 70% ceiling = 1400pt): minimum 8 rows, grows with count up to 70%.
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 1, availableHeight: 2000), 439)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 3, availableHeight: 2000), 439)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 8, availableHeight: 2000), 439)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 12, availableHeight: 2000), 659)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 20, availableHeight: 2000), 1099)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 30, availableHeight: 2000), 1400)

        // Standard laptop screen (1000pt -> 70% ceiling = 700pt).
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 5, availableHeight: 1000), 439)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 11, availableHeight: 1000), 604)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 16, availableHeight: 1000), 700)

        // Medium window where 70% (385pt) < 8 rows (439pt) <= 90% (495pt): preserves 8-row minimum.
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 3, availableHeight: 550), 439)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 8, availableHeight: 550), 439)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 15, availableHeight: 550), 439)

        // Compact window where even 90% (360pt) cannot fit 8 rows: caps at 90% and scrolls.
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 3, availableHeight: 400), 360)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 8, availableHeight: 400), 360)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 15, availableHeight: 400), 360)

        // Missing or non-positive available height falls back to the 8-row height.
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 12, availableHeight: nil), 439)
        XCTAssertEqual(AgentListModel.listViewportHeight(itemCount: 12, availableHeight: 0), 439)
    }

    func testAgentPickerListViewHostedHeightMatchesViewportRules() {
        let theme = ThemeManager()

        func measuredHeight(itemCount: Int, availableHeight: CGFloat) -> CGFloat {
            let model = WorkspaceModel()
            model.agentItems = (0..<itemCount).map { idx in
                makeItem(paneNumber: idx + 1, customTitle: "Session \(idx + 1)")
            }
            let view = AgentPickerListView(
                model: model,
                availableHeight: availableHeight,
                onChoose: { _ in }
            )
            .frame(width: 700)
            .environmentObject(theme)
            .environmentObject(Localization.shared)

            return NSHostingView(rootView: view).fittingSize.height
        }

        XCTAssertEqual(measuredHeight(itemCount: 3, availableHeight: 2000), 439, accuracy: 1)
        XCTAssertEqual(measuredHeight(itemCount: 12, availableHeight: 2000), 659, accuracy: 1)
        XCTAssertEqual(measuredHeight(itemCount: 30, availableHeight: 2000), 1400, accuracy: 1)
        XCTAssertEqual(measuredHeight(itemCount: 10, availableHeight: 400), 360, accuracy: 1)
    }
}
