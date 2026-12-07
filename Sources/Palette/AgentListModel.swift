import AppKit
import Foundation
import SwiftUI

/// One running agent entry shown in the floating agent picker panel.
struct AgentPickerItem: Identifiable, Equatable {
    let paneID: UUID
    let screenNumber: Int
    let showScreenPrefix: Bool
    let workspaceNumber: Int      // 1-based
    let paneNumber: Int           // 1-based within its workspace
    let customTitle: String?
    let sessionTitle: String?
    let status: AgentStatus

    init(paneID: UUID,
         screenNumber: Int,
         showScreenPrefix: Bool,
         workspaceNumber: Int,
         paneNumber: Int,
         customTitle: String?,
         sessionTitle: String? = nil,
         status: AgentStatus) {
        self.paneID = paneID
        self.screenNumber = screenNumber
        self.showScreenPrefix = showScreenPrefix
        self.workspaceNumber = workspaceNumber
        self.paneNumber = paneNumber
        self.customTitle = customTitle
        self.sessionTitle = sessionTitle
        self.status = status
    }

    var id: UUID { paneID }

    enum Role: Equatable {
        case alert
        case working
        case done
        case neutral
    }

    struct FormattedRow: Equatable {
        var location: String
        var agentName: String
        var glyph: String
        var stateText: String
        var sessionNameText: String
        var descriptionText: String
        var elapsedText: String
        var role: Role
    }

    var locationBadge: String {
        showScreenPrefix
            ? "S\(screenNumber)·W\(workspaceNumber)·P\(paneNumber)"
            : "W\(workspaceNumber)·P\(paneNumber)"
    }

    func formatted(now: Date, language: AppLanguage = Localization.shared.language) -> FormattedRow {
        let stripModel = PaneAgentStrip.Model.make(status: status, now: now, language: language)

        let cleanCustom = customTitle
            .map(TitleRules.fromTypedInput)
            .flatMap { ($0.isEmpty || $0.caseInsensitiveCompare(status.name) == .orderedSame) ? nil : $0 }
        let cleanSession = AgentSessionTitle.nonGeneric(sessionTitle ?? status.sessionTitle,
                                                        agentName: status.name)

        let rawName: String
        if let cleanCustom, let cleanSession {
            if cleanCustom.caseInsensitiveCompare(cleanSession) == .orderedSame {
                rawName = cleanSession
            } else {
                rawName = TitleRules.fromTypedInput("\(cleanCustom) · \(cleanSession)")
            }
        } else if let cleanCustom {
            rawName = cleanCustom
        } else if let cleanSession {
            rawName = cleanSession
        } else {
            rawName = ""
        }
        let sessionNameText = rawName.isEmpty ? "—" : rawName

        var taskHeadParts: [String] = []
        if let tool = status.tool, !tool.isEmpty {
            taskHeadParts.append(tool)
        }
        if let p = status.progress {
            taskHeadParts.append("\(p)%")
        }
        let head = taskHeadParts.joined(separator: " · ")

        let cleanedMsg = status.message
            .map(TitleRules.fromTypedInput)
            .flatMap { $0.isEmpty ? nil : $0 }
        let isDuplicateOfName: Bool = {
            guard let cleanedMsg else { return false }
            if cleanedMsg.caseInsensitiveCompare(sessionNameText) == .orderedSame { return true }
            if let cleanSession, cleanedMsg.caseInsensitiveCompare(cleanSession) == .orderedSame {
                return true
            }
            return false
        }()
        let msg = isDuplicateOfName ? nil : cleanedMsg

        let rawTask: String
        if !head.isEmpty, let msg {
            rawTask = "\(head): \(msg)"
        } else if !head.isEmpty {
            rawTask = head
        } else if let msg {
            rawTask = msg
        } else {
            rawTask = ""
        }
        let cleanedTask = TitleRules.fromTypedInput(rawTask)
        let descriptionText = cleanedTask.isEmpty ? "—" : cleanedTask

        let role: Role = switch status.state {
        case .blocked, .error: .alert
        case .working: .working
        case .done: .done
        case .idle, .unknown: .neutral
        }

        return FormattedRow(
            location: locationBadge,
            agentName: status.name,
            glyph: stripModel.glyph,
            stateText: status.localizedStateText,
            sessionNameText: sessionNameText,
            descriptionText: descriptionText,
            elapsedText: stripModel.elapsed,
            role: role
        )
    }
}

/// Snapshot builder and selection rules for the floating agent picker.
@MainActor
enum AgentListModel {
    static func items(in screens: ScreenRegistry,
                      registry: AgentRegistry = .shared) -> [AgentPickerItem] {
        let multiScreen = screens.controllers.count > 1
        var result: [AgentPickerItem] = []

        for controller in screens.controllers {
            let model = controller.model
            let titlesOn = controller.themeManager.paneTitleEnabled

            for w in model.layouts.indices {
                let tiled = model.layouts[w].paneList.filter { !model.closingPanes.contains($0.id) }
                let floats = model.floating(forWorkspace: w)
                    .map(\.pane)
                    .filter { !model.closingPanes.contains($0.id) }
                let panesInWorkspace = tiled + floats

                for (offset, pane) in panesInWorkspace.enumerated() {
                    guard let status = registry.statusRefreshingSessionTitle(pane: pane.id) else { continue }
                    let title = titlesOn
                        ? TitleRules.clamp(pane.customTitle ?? "", to: PaneTitleBadge.maxCharacters)
                        : nil
                    let processNames = registry.rules[status.agent]?.process ?? []
                    let sessionTitle = AgentSessionTitle.resolve(
                        terminalTitle: pane.terminalReportedTitle,
                        status: status,
                        processNames: processNames,
                        cwd: pane.workingDirectory
                    )
                    result.append(AgentPickerItem(
                        paneID: pane.id,
                        screenNumber: controller.screenIndex + 1,
                        showScreenPrefix: multiScreen,
                        workspaceNumber: w + 1,
                        paneNumber: offset + 1,
                        customTitle: title,
                        sessionTitle: sessionTitle,
                        status: status
                    ))
                }
            }
        }

        return result
    }

    static func defaultSelection(for items: [AgentPickerItem], focusedPaneID: UUID?) -> Int {
        if let alertIndex = items.firstIndex(where: {
            $0.status.state == .blocked || $0.status.state == .error
        }) {
            return alertIndex
        }
        if let focusedPaneID,
           let focusedIndex = items.firstIndex(where: { $0.paneID == focusedPaneID }) {
            return focusedIndex
        }
        return 0
    }

    /// Resolves whether a hover event on `hoveredIndex` should move `panelSelection`.
    /// Only genuine pointer movement (`>= 0.5pt` in screen coordinates) changes selection, so
    /// opening the panel under a stationary cursor or scrolling the list with ↑/↓ never steals
    /// keyboard selection.
    static let rowHeight: CGFloat = 54
    static let rowDividerHeight: CGFloat = 1
    static let minVisibleRows: Int = 8
    static let normalMaxHeightRatio: CGFloat = 0.70
    static let compactMaxHeightRatio: CGFloat = 0.90

    /// Exact height of `rowCount` agent rows including 1pt dividers between adjacent rows.
    static func rowsContentHeight(rowCount: Int) -> CGFloat {
        guard rowCount > 0 else { return 0 }
        return CGFloat(rowCount) * rowHeight + CGFloat(rowCount - 1) * rowDividerHeight
    }

    /// Computes the vertical viewport height for a non-empty running-agents list:
    /// - At least 8 rows (`439pt`) when `availableHeight` permits.
    /// - Grows with `itemCount` up to 70% of `availableHeight` on normal/tall screens, scrolling
    ///   beyond that.
    /// - When 70% of `availableHeight` cannot fit 8 rows, expands the ceiling up to 8 rows capped
    ///   by 90% of `availableHeight`, scrolling when exceeded.
    static func listViewportHeight(itemCount: Int, availableHeight: CGFloat?) -> CGFloat {
        let minEightHeight = rowsContentHeight(rowCount: minVisibleRows)
        let contentHeight = rowsContentHeight(rowCount: max(itemCount, 1))
        let desiredHeight = max(contentHeight, minEightHeight)
        guard let availableHeight, availableHeight > 0 else {
            return minEightHeight
        }
        let maxAllowedHeight = min(
            max(availableHeight * normalMaxHeightRatio, minEightHeight),
            availableHeight * compactMaxHeightRatio
        )
        return min(desiredHeight, maxAllowedHeight)
    }

    static func hoverSelection(
        currentSelection: Int,
        hoveredIndex: Int,
        itemCount: Int,
        mouseLocation: CGPoint,
        lastMouseLocation: inout CGPoint?
    ) -> Int? {
        guard let last = lastMouseLocation else {
            lastMouseLocation = mouseLocation
            return nil
        }
        guard hypot(mouseLocation.x - last.x, mouseLocation.y - last.y) >= 0.5 else {
            return nil
        }
        lastMouseLocation = mouseLocation
        guard (0..<itemCount).contains(hoveredIndex), hoveredIndex != currentSelection else {
            return nil
        }
        return hoveredIndex
    }
}

/// Walker-style running agents list rendered inside `OverlayPanelView`.
struct AgentPickerListView: View {
    @EnvironmentObject var theme: ThemeManager
    @EnvironmentObject private var i18n: Localization
    @ObservedObject var model: WorkspaceModel
    var availableHeight: CGFloat? = nil
    let onChoose: (Int) -> Void

    @State private var lastMouseLocation: CGPoint?
    @State private var suppressNextAutoScroll = false

    init(model: WorkspaceModel, availableHeight: CGFloat? = nil,
         onChoose: @escaping (Int) -> Void) {
        self.model = model
        self.availableHeight = availableHeight
        self.onChoose = onChoose
    }

    var body: some View {
        let language = i18n.language
        if model.agentItems.isEmpty {
            Text(i18n("palette.agents.empty"))
                .font(.custom("Monaco", size: 14))
                .foregroundStyle(theme.foreground.opacity(0.65))
                .padding(.vertical, 18)
                .padding(.horizontal, 24)
        } else {
            let viewportHeight = AgentListModel.listViewportHeight(
                itemCount: model.agentItems.count,
                availableHeight: availableHeight
            )
            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                ScrollViewReader { proxy in
                    ScrollView {
                        rowsStack(now: context.date, language: language)
                    }
                    .frame(height: viewportHeight, alignment: .top)
                    .onAppear {
                        lastMouseLocation = NSEvent.mouseLocation
                        proxy.scrollTo(model.panelSelection)
                    }
                    .onChange(of: model.panelSelection) { _, sel in
                        if suppressNextAutoScroll {
                            suppressNextAutoScroll = false
                            return
                        }
                        proxy.scrollTo(sel)
                    }
                }
            }
        }
    }

    private func rowsStack(now: Date, language: AppLanguage) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(model.agentItems.enumerated()), id: \.offset) { index, item in
                if index > 0 {
                    Rectangle()
                        .fill(theme.foreground.opacity(0.06))
                        .frame(height: 1)
                }
                let row = item.formatted(now: now, language: language)
                rowView(index: index, item: item, row: row, language: language)
                    .id(index)
            }
        }
    }

    private func rowView(index: Int, item: AgentPickerItem,
                         row: AgentPickerItem.FormattedRow,
                         language: AppLanguage) -> some View {
        let isSelected = model.panelSelection == index
        let statusWidth: CGFloat = language == .zh ? 108 : 168
        let metaWidth: CGFloat = item.showScreenPrefix ? 96 : 88

        return HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(row.glyph) \(row.stateText)")
                    .font(.custom("Monaco", size: 13))
                    .lineLimit(1)
                    .foregroundStyle(stateColor(for: row.role))

                Text(row.agentName)
                    .font(.custom("Monaco", size: 12))
                    .lineLimit(1)
                    .foregroundStyle(theme.foreground.opacity(0.55))
            }
            .frame(width: statusWidth, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                Text(row.sessionNameText)
                    .font(.custom("Monaco", size: 13))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(theme.foreground.opacity(row.sessionNameText == "—" ? 0.35 : 0.95))

                Text(row.descriptionText)
                    .font(.custom("Monaco", size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(theme.foreground.opacity(row.descriptionText == "—" ? 0.32 : 0.70))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                Text(row.elapsedText)
                    .font(.custom("Monaco", size: 12))
                    .lineLimit(1)
                    .foregroundStyle(theme.foreground.opacity(0.55))

                Text(row.location)
                    .font(.custom("Monaco", size: 11))
                    .lineLimit(1)
                    .foregroundStyle(theme.foreground.opacity(0.35))
            }
            .frame(width: metaWidth, alignment: .leading)
        }
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .frame(height: AgentListModel.rowHeight)
        .background(isSelected ? theme.foreground.opacity(0.11) : .clear)
        .overlay(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 1.75)
                    .fill(row.role == .alert ? theme.alert : theme.accent)
                    .frame(width: 3.5)
                    .padding(.vertical, 7)
                    .padding(.leading, 6)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard case .active = phase else { return }
            if let next = AgentListModel.hoverSelection(
                currentSelection: model.panelSelection,
                hoveredIndex: index,
                itemCount: model.agentItems.count,
                mouseLocation: NSEvent.mouseLocation,
                lastMouseLocation: &lastMouseLocation
            ) {
                suppressNextAutoScroll = true
                model.panelSelection = next
            }
        }
        .onTapGesture { onChoose(index) }
    }

    private func stateColor(for role: AgentPickerItem.Role) -> Color {
        switch role {
        case .alert: theme.alert
        case .working: theme.accent
        case .done: theme.current.color("green") ?? .green
        case .neutral: theme.foreground.opacity(0.65)
        }
    }
}
