import SwiftUI

/// Pane-scoped floating overlay rendered above a terminal surface during ZMODEM (`sz` / `rz`)
/// transfers. Locks pointer events over the surface while active or showing an error, and
/// unlocks immediately once completed so the user can keep typing while the completion card fades.
struct ZModemOverlayView: View {
    let state: ZModemTransferState
    let onCancel: () -> Void
    let onDismiss: () -> Void
    let onRevealInFinder: () -> Void
    let onHoverCard: (Bool) -> Void

    @EnvironmentObject var theme: ThemeManager
    @EnvironmentObject private var i18n: Localization

    var body: some View {
        ZStack {
            if state.locksPaneInteraction {
                Color.black.opacity(0.45)
                    .contentShape(Rectangle())
            }

            transferCard
                .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }

    private var borderColor: Color {
        state.isError ? theme.alert : theme.accent
    }

    private var transferCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow

            Rectangle()
                .fill(theme.foreground.opacity(0.14))
                .frame(height: 1)

            if !state.filename.isEmpty || !state.displayPath.isEmpty {
                fileInfoSection
            }

            if case .failed(let message) = state.phase {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.alert)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                progressSection
            }
        }
        .padding(16)
        .frame(maxWidth: 420)
        .background(OverlayPanelBackground(baseOpacity: 0.96))
        .clipped()
        .overlay(Rectangle().stroke(borderColor, lineWidth: 2))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
        .foregroundStyle(theme.foreground)
        .onHover(perform: onHoverCard)
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Image(systemName: headerSymbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(borderColor)

            Text(headerTitle)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)

            Spacer(minLength: 8)

            actionButtons
        }
    }

    private var headerSymbol: String {
        switch state.phase {
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        case .selectingPath, .connecting, .transferring:
            return state.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill"
        }
    }

    private var headerTitle: String {
        switch state.phase {
        case .selectingPath:
            return state.direction == .upload
                ? i18n("zmodem.status.selecting-upload")
                : i18n("zmodem.status.selecting-download")
        case .connecting:
            return state.direction == .upload
                ? i18n("zmodem.status.connecting-upload")
                : i18n("zmodem.status.connecting-download")
        case .transferring:
            if state.totalFileCount > 1 && state.currentFileIndex > 0 {
                let idx = String(state.currentFileIndex)
                let total = String(state.totalFileCount)
                return state.direction == .upload
                    ? i18n("zmodem.status.uploading-multi", idx, total)
                    : i18n("zmodem.status.downloading-multi", idx, total)
            }
            return state.direction == .upload
                ? i18n("zmodem.status.uploading")
                : i18n("zmodem.status.downloading")
        case .completed:
            return state.direction == .upload
                ? i18n("zmodem.status.upload-completed")
                : i18n("zmodem.status.download-completed")
        case .failed:
            return state.direction == .upload
                ? i18n("zmodem.status.upload-failed")
                : i18n("zmodem.status.download-failed")
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch state.phase {
        case .selectingPath, .connecting, .transferring:
            Button(action: onCancel) {
                Text(i18n("zmodem.action.cancel"))
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(theme.foreground.opacity(0.12))
                    .overlay(Rectangle().stroke(theme.foreground.opacity(0.25), lineWidth: 1))
            }
            .buttonStyle(.plain)

        case .completed:
            HStack(spacing: 6) {
                if state.direction == .download, state.revealURL != nil {
                    Button(action: onRevealInFinder) {
                        Text(i18n("zmodem.action.reveal"))
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(theme.accent.opacity(0.18))
                            .overlay(Rectangle().stroke(theme.accent.opacity(0.5), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .background(theme.foreground.opacity(0.10))
                }
                .buttonStyle(.plain)
                .help(i18n("zmodem.action.close"))
            }

        case .failed:
            Button(action: onDismiss) {
                Text(i18n("zmodem.action.close"))
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(theme.foreground.opacity(0.12))
                    .overlay(Rectangle().stroke(theme.foreground.opacity(0.25), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
    }

    private var fileInfoSection: some View {
        HStack(alignment: .center, spacing: 10) {
            if !state.filename.isEmpty {
                Image(nsImage: state.fileIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
            }

            VStack(alignment: .leading, spacing: 3) {
                if !state.filename.isEmpty {
                    Text(verbatim: state.filename)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(state.filename)
                }
                if !state.displayPath.isEmpty {
                    Text(i18n("zmodem.field.path", state.displayPath))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.foreground.opacity(0.72))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(state.fullPath)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var progressSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ZModemProgressBar(fraction: state.fractionCompleted, tint: borderColor)
                    .frame(height: 6)

                if let fraction = state.fractionCompleted {
                    Text(verbatim: ZModemTransferState.formatPercentage(fraction))
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .frame(minWidth: 44, alignment: .trailing)
                }
            }

            HStack(spacing: 8) {
                Text(sizeSummaryText)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.foreground.opacity(0.78))
                    .monospacedDigit()
                    .lineLimit(1)

                Spacer(minLength: 8)

                if state.phase == .transferring, state.bytesPerSecond > 0 {
                    Text(verbatim: ZModemTransferState.formatSpeed(state.bytesPerSecond))
                        .font(.system(size: 11))
                        .foregroundStyle(theme.foreground.opacity(0.72))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
    }

    private var sizeSummaryText: String {
        switch state.phase {
        case .selectingPath:
            return state.direction == .upload
                ? i18n("zmodem.hint.selecting-upload")
                : i18n("zmodem.hint.selecting-download")
        case .connecting:
            return i18n("zmodem.hint.connecting")
        case .transferring, .completed, .failed:
            let transferred = ZModemTransferState.formatBytes(state.transferredBytes)
            if state.totalBytes > 0 {
                let total = ZModemTransferState.formatBytes(state.totalBytes)
                return i18n("zmodem.field.size-of-total", transferred, total)
            }
            return i18n("zmodem.field.size-only", transferred)
        }
    }
}

/// Horizontal progress bar supporting both determinate fill and smooth indeterminate pulse.
private struct ZModemProgressBar: View {
    let fraction: Double?
    let tint: Color

    @State private var phase: CGFloat = -0.35

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(tint.opacity(0.18))

                if let fraction {
                    Rectangle()
                        .fill(tint)
                        .frame(width: width * CGFloat(min(max(fraction, 0), 1)))
                        .animation(.linear(duration: 0.08), value: fraction)
                } else {
                    Rectangle()
                        .fill(tint.opacity(0.85))
                        .frame(width: width * 0.35)
                        .offset(x: phase * width)
                        .onAppear {
                            phase = -0.35
                            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                                phase = 0.65
                            }
                        }
                }
            }
            .clipped()
        }
    }
}
