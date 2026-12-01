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

        var headParts: [String] = []
        if let t = customTitle, !t.isEmpty, t != status.name {
            headParts.append(t)
        }
        if let tool = status.tool, !tool.isEmpty {
            headParts.append(tool)
        }
        if let p = status.progress {
            headParts.append("\(p)%")
        }
        let head = headParts.joined(separator: " · ")
        let msg = status.message.flatMap { $0.isEmpty ? nil : $0 }

        let raw: String
        if !head.isEmpty, let msg {
            raw = "\(head): \(msg)"
        } else if !head.isEmpty {
            raw = head
        } else if let msg {
            raw = msg
        } else {
            raw = AgentSessionTitle.nonGeneric(sessionTitle ?? status.sessionTitle,
                                               agentName: status.name) ?? ""
        }

        let cleaned = TitleRules.fromTypedInput(raw)
        let descriptionText = cleaned.isEmpty ? "—" : cleaned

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
                let floats = (model.floatings.indices.contains(w) ? model.floatings[w] : [])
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
}

/// Walker-style running agents list rendered inside `OverlayPanelView`.
struct AgentPickerListView: View {
    @EnvironmentObject var theme: ThemeManager
    @EnvironmentObject private var i18n: Localization
    @ObservedObject var model: WorkspaceModel
    let onChoose: (Int) -> Void

    var body: some View {
        let language = i18n.language
        if model.agentItems.isEmpty {
            Text(i18n("palette.agents.empty"))
                .font(.custom("Monaco", size: 14))
                .foregroundStyle(theme.foreground.opacity(0.65))
                .padding(.vertical, 18)
                .padding(.horizontal, 24)
        } else {
            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(model.agentItems.enumerated()), id: \.offset) { index, item in
                                let row = item.formatted(now: context.date, language: language)
                                rowView(index: index, item: item, row: row)
                                    .id(index)
                            }
                        }
                    }
                    .frame(maxHeight: 420)
                    .onAppear { proxy.scrollTo(model.panelSelection) }
                    .onChange(of: model.panelSelection) { _, sel in proxy.scrollTo(sel) }
                }
            }
        }
    }

    private func rowView(index: Int, item: AgentPickerItem,
                         row: AgentPickerItem.FormattedRow) -> some View {
        let isSelected = model.panelSelection == index
        return HStack(spacing: 12) {
            Text(row.location)
                .frame(minWidth: item.showScreenPrefix ? 78 : 50, alignment: .leading)
                .foregroundStyle(theme.accent)

            Text(row.agentName)
                .frame(width: 110, alignment: .leading)
                .lineLimit(1)

            Text("\(row.glyph) \(row.stateText)")
                .frame(width: 100, alignment: .leading)
                .lineLimit(1)
                .foregroundStyle(stateColor(for: row.role))

            Text(row.descriptionText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(theme.foreground.opacity(row.descriptionText == "—" ? 0.35 : 0.82))

            Text(row.elapsedText)
                .font(.custom("Monaco", size: 12))
                .foregroundStyle(theme.foreground.opacity(0.5))
                .fixedSize()
        }
        .font(.custom("Monaco", size: 13))
        .padding(.vertical, 8)
        .padding(.horizontal, 14)
        .background(isSelected ? theme.foreground.opacity(0.08) : .clear)
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle()
                    .fill(row.role == .alert ? theme.alert : theme.accent)
                    .frame(width: 2)
            }
        }
        .contentShape(Rectangle())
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
