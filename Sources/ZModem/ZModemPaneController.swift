import AppKit
import Foundation
import GhosttyKit

/// Thread-safe bridge retained via `Unmanaged` by Ghostty's C ZMODEM callback on `io-reader`.
/// Never calls back into Ghostty synchronously; copies incoming bytes and hops to `@MainActor`
/// for session start/end or forwards straight to the active `ZModemSession`.
final class ZModemCallbackBridge: @unchecked Sendable {
    private let lock = NSLock()
    private weak var controller: ZModemPaneController?
    private var activeSession: ZModemSession?

    init(controller: ZModemPaneController) {
        self.controller = controller
    }

    func setActiveSession(_ session: ZModemSession?) {
        lock.lock()
        activeSession = session
        lock.unlock()
    }

    func handleEvent(_ event: ghostty_zmodem_event_e, ptr: UnsafePointer<UInt8>?, len: Int) {
        let data: Data
        if let ptr, len > 0 {
            data = Data(bytes: ptr, count: len)
        } else {
            data = Data()
        }

        switch event {
        case GHOSTTY_ZMODEM_START:
            // Buffer bytes that arrive before `@MainActor` finishes creating the session.
            lock.lock()
            let ctrl = controller
            pendingBeforeStart.append(data)
            lock.unlock()
            DispatchQueue.main.async {
                ctrl?.handleEngineStart()
            }

        case GHOSTTY_ZMODEM_DATA:
            lock.lock()
            if let session = activeSession {
                lock.unlock()
                session.receive(data)
            } else {
                pendingBeforeStart.append(data)
                lock.unlock()
            }

        case GHOSTTY_ZMODEM_EOF:
            lock.lock()
            let session = activeSession
            let ctrl = controller
            pendingBeforeStart.removeAll()
            lock.unlock()
            if let session {
                session.handleEOF()
            } else {
                DispatchQueue.main.async {
                    ctrl?.handleEngineEOFBeforeStart()
                }
            }

        default:
            break
        }
    }

    private var pendingBeforeStart: [Data] = []

    func drainPendingStartData() -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard !pendingBeforeStart.isEmpty else { return Data() }
        var combined = Data()
        for chunk in pendingBeforeStart {
            combined.append(chunk)
        }
        pendingBeforeStart.removeAll()
        return combined
    }
}

private func zmodemCBridgeCallback(
    userdata: UnsafeMutableRawPointer?,
    event: ghostty_zmodem_event_e,
    ptr: UnsafePointer<UInt8>?,
    len: Int
) {
    guard let userdata else { return }
    let bridge = Unmanaged<ZModemCallbackBridge>.fromOpaque(userdata).takeUnretainedValue()
    bridge.handleEvent(event, ptr: ptr, len: len)
}

/// Main-actor coordinator connecting one `Ghostty.SurfaceView` to its Ghostty ZMODEM tap,
/// `ZModemSession`, `NSOpenPanel`, and completion auto-dismiss timer.
@MainActor
final class ZModemPaneController {
    /// Global `[terminal] zmodem` toggle pushed from `AppSession.applyGlobalConfig`.
    static var isEnabled: Bool = true

    static func setEnabled(_ enabled: Bool, panes: [PaneView]) {
        isEnabled = enabled
        for case let surface as Ghostty.SurfaceView in panes {
            surface.setZModemEnabled(enabled)
        }
    }

    private weak var surfaceView: Ghostty.SurfaceView?
    private var bridge: ZModemCallbackBridge?
    private var session: ZModemSession?
    private weak var activePanel: NSOpenPanel?
    private var autoDismissTimer: Timer?
    private var isCardHovered = false

    init(surfaceView: Ghostty.SurfaceView) {
        self.surfaceView = surfaceView
    }

    /// Install the C tap callback on `surface`. Must be paired with `uninstall(from:)` before
    /// `ghostty_surface_free(surface)`.
    func install(on surface: ghostty_surface_t) {
        let bridge = ZModemCallbackBridge(controller: self)
        self.bridge = bridge
        let opaque = Unmanaged.passRetained(bridge).toOpaque()
        ghostty_surface_set_zmodem_enabled(surface, Self.isEnabled)
        ghostty_surface_set_zmodem_callback(surface, zmodemCBridgeCallback, opaque)
    }

    func setEnabled(_ enabled: Bool, on surface: ghostty_surface_t) {
        ghostty_surface_set_zmodem_enabled(surface, enabled)
    }

    /// Detach the C callback and cancel any active session/panel during `SurfaceView.deinit`.
    func uninstall(from surface: ghostty_surface_t?) {
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        dismissActivePanel()
        session?.cancel(sendAbortSequence: false)
        session = nil
        bridge?.setActiveSession(nil)
        bridge = nil

        if let surface, let opaque = ghostty_surface_clear_zmodem_callback(surface) {
            Unmanaged<ZModemCallbackBridge>.fromOpaque(opaque).release()
        }
    }

    func cancelTransfer() {
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        dismissActivePanel()
        if let session {
            session.cancel(sendAbortSequence: true)
        } else {
            endEngine(trailingBytes: Data())
            surfaceView?.updateZModemState(nil)
        }
    }

    func dismissOverlay() {
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        isCardHovered = false
        guard let state = surfaceView?.zmodemState, !state.isActiveTransfer else { return }
        surfaceView?.updateZModemState(nil)
    }

    func setCardHovered(_ hovered: Bool) {
        isCardHovered = hovered
        guard surfaceView?.zmodemState?.phase == .completed else { return }
        if hovered {
            autoDismissTimer?.invalidate()
            autoDismissTimer = nil
        } else {
            scheduleAutoDismiss(after: 0.8)
        }
    }

    func revealDownloadInFinder() {
        guard let url = surfaceView?.zmodemState?.revealURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Engine start / EOF

    fileprivate func handleEngineStart() {
        guard let surfaceView, let surface = surfaceView.surface, let bridge else { return }
        let initialData = bridge.drainPendingStartData()
        guard !initialData.isEmpty else { return }

        // Determine direction from the validated 20-byte ZHEX header (`**\x18B00...` vs `01...`).
        let direction: ZModemTransferState.Direction
        if initialData.count >= 6, initialData[4] == UInt8(ascii: "0"), initialData[5] == UInt8(ascii: "1") {
            direction = .upload
        } else {
            direction = .download
        }

        let dupFd = ghostty_surface_zmodem_dup_fd(surface)
        guard dupFd >= 0 else {
            endEngine(trailingBytes: Data())
            return
        }

        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        isCardHovered = false

        let writer = ZModemFDWriter(ptyFd: dupFd)
        let hooks = ZModemSession.Hooks(
            requestDownloadDirectory: { [weak self] completion in
                DispatchQueue.main.async {
                    self?.presentDownloadDirectoryPicker(completion: completion)
                }
            },
            requestUploadFiles: { [weak self] completion in
                DispatchQueue.main.async {
                    self?.presentUploadFilePicker(completion: completion)
                }
            },
            onStateChange: { [weak self] newState in
                DispatchQueue.main.async {
                    self?.surfaceView?.updateZModemState(newState)
                }
            },
            onEnd: { [weak self] trailingBytes, finalState, dismissImmediately in
                DispatchQueue.main.async {
                    self?.handleSessionEnded(
                        trailingBytes: trailingBytes,
                        finalState: finalState,
                        dismissImmediately: dismissImmediately
                    )
                }
            }
        )

        let newSession = ZModemSession(direction: direction, transport: writer, hooks: hooks)
        self.session = newSession
        bridge.setActiveSession(newSession)
        newSession.start(initialData: initialData)
    }

    fileprivate func handleEngineEOFBeforeStart() {
        dismissActivePanel()
        surfaceView?.updateZModemState(nil)
    }

    private func handleSessionEnded(
        trailingBytes: Data,
        finalState: ZModemTransferState?,
        dismissImmediately: Bool
    ) {
        dismissActivePanel()
        bridge?.setActiveSession(nil)
        session = nil
        endEngine(trailingBytes: trailingBytes)

        if dismissImmediately || finalState == nil {
            autoDismissTimer?.invalidate()
            autoDismissTimer = nil
            surfaceView?.updateZModemState(nil)
            return
        }

        surfaceView?.updateZModemState(finalState)
        if finalState?.phase == .completed {
            if !isCardHovered {
                scheduleAutoDismiss(after: 1.5)
            }
        }
    }

    private func endEngine(trailingBytes: Data) {
        guard let surface = surfaceView?.surface else { return }
        if trailingBytes.isEmpty {
            ghostty_surface_zmodem_end(surface, nil, 0)
        } else {
            trailingBytes.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self).baseAddress
                ghostty_surface_zmodem_end(surface, ptr, UInt(trailingBytes.count))
            }
        }
    }

    private func scheduleAutoDismiss(after delay: TimeInterval) {
        autoDismissTimer?.invalidate()
        autoDismissTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isCardHovered,
                      self.surfaceView?.zmodemState?.phase == .completed else { return }
                self.surfaceView?.updateZModemState(nil)
            }
        }
    }

    // MARK: - Native NSOpenPanel pickers

    private func presentDownloadDirectoryPicker(completion: @escaping (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = ZModemPreferences.shared.resolvedDownloadDirectory()
        panel.prompt = L("zmodem.panel.download.prompt")
        panel.message = L("zmodem.panel.download.message")
        present(panel: panel) { response in
            completion(response == .OK ? panel.url : nil)
        }
    }

    private func presentUploadFilePicker(completion: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if let lastDir = ZModemPreferences.shared.resolvedUploadDirectory() {
            panel.directoryURL = lastDir
        }
        panel.prompt = L("zmodem.panel.upload.prompt")
        panel.message = L("zmodem.panel.upload.message")
        present(panel: panel) { response in
            completion(response == .OK ? panel.urls : nil)
        }
    }

    private func present(panel: NSOpenPanel, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        dismissActivePanel()
        activePanel = panel
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if self?.activePanel === panel {
                self?.activePanel = nil
            }
            completion(response)
        }

        if let host = surfaceView?.window ?? NSApp.mainWindow, host.isVisible {
            panel.beginSheetModal(for: host, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    private func dismissActivePanel() {
        guard let panel = activePanel else { return }
        activePanel = nil
        if let parent = panel.sheetParent {
            parent.endSheet(panel, returnCode: .cancel)
        } else {
            panel.cancel(nil)
        }
    }
}
