import AppKit
import Foundation
import UniformTypeIdentifiers

/// Observable snapshot rendered by `ZModemOverlayView` inside a terminal pane.
struct ZModemTransferState: Equatable {
    enum Direction: Equatable {
        case upload
        case download
    }

    enum Phase: Equatable {
        case selectingPath
        case connecting
        case transferring
        case completed
        case failed(String)
    }

    var direction: Direction
    var phase: Phase
    var filename: String
    var fullPath: String
    var revealURL: URL?
    var transferredBytes: Int64
    var totalBytes: Int64
    var bytesPerSecond: Double
    var currentFileIndex: Int
    var totalFileCount: Int

    /// True while this pane must reject terminal input, mouse events, paste, and drag-and-drop.
    /// Once `.completed`, the pane unlocks immediately so the user can keep typing while the
    /// completion card fades out.
    var locksPaneInteraction: Bool {
        switch phase {
        case .selectingPath, .connecting, .transferring, .failed:
            return true
        case .completed:
            return false
        }
    }

    var isActiveTransfer: Bool {
        switch phase {
        case .selectingPath, .connecting, .transferring:
            return true
        case .completed, .failed:
            return false
        }
    }

    var isError: Bool {
        if case .failed = phase { return true }
        return false
    }

    var displayPath: String {
        guard !fullPath.isEmpty else { return "" }
        return (fullPath as NSString).abbreviatingWithTildeInPath
    }

    /// Completed fraction in 0...1, or nil when indeterminate (selecting/connecting/unknown size).
    var fractionCompleted: Double? {
        switch phase {
        case .completed:
            return 1.0
        case .selectingPath, .connecting:
            return nil
        case .transferring, .failed:
            guard totalBytes > 0 else { return nil }
            return min(max(Double(transferredBytes) / Double(totalBytes), 0), 1)
        }
    }

    var fileIcon: NSImage {
        let ext = (filename as NSString).pathExtension
        let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
        return NSWorkspace.shared.icon(for: type ?? .data)
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        return formatter
    }()

    static func formatBytes(_ bytes: Int64) -> String {
        byteFormatter.string(fromByteCount: max(bytes, 0))
    }

    static func formatSpeed(_ bytesPerSecond: Double) -> String {
        let clamped = Int64(max(bytesPerSecond, 0).rounded())
        return "\(formatBytes(clamped))/s"
    }

    static func formatPercentage(_ fraction: Double) -> String {
        let pct = min(max(fraction * 100.0, 0), 100)
        if pct >= 99.95 || pct <= 0.0 {
            return String(format: "%.0f%%", pct)
        }
        return String(format: "%.1f%%", pct)
    }
}
