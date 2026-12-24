import Darwin
import Foundation
import OSLog

/// Transport abstraction so `ZModemSession` can run over a real duplicated PTY master fd
/// or an in-memory pipe in unit tests.
protocol ZModemTransport: AnyObject {
    /// Write all bytes to the peer, blocking with backpressure until sent or cancelled.
    func writeAll(_ data: Data) throws
    /// Close the transport immediately (waking any blocked write with cancellation).
    func close()
}

enum ZModemTransportError: Error, Equatable {
    case cancelled
    case closed
    case timedOut
    case writeFailed(Int32)
}

/// Non-blocking `poll(POLLOUT)` PTY writer backed by a `F_DUPFD_CLOEXEC` copy of the
/// surface's PTY master fd and a self-pipe for instant 0 ms cancellation wakeup.
final class ZModemFDWriter: ZModemTransport {
    private let lock = NSLock()
    private var ptyFd: Int32
    private var cancelReadFd: Int32 = -1
    private var cancelWriteFd: Int32 = -1
    private var isClosed = false
    private let writeTimeoutMs: Int32

    init(ptyFd: Int32, writeTimeoutMs: Int32 = 15_000) {
        self.ptyFd = ptyFd
        self.writeTimeoutMs = writeTimeoutMs
        var fds: [Int32] = [-1, -1]
        if Darwin.pipe(&fds) == 0 {
            cancelReadFd = fds[0]
            cancelWriteFd = fds[1]
            _ = fcntl(cancelReadFd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(cancelWriteFd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(cancelReadFd, F_SETFL, O_NONBLOCK)
            _ = fcntl(cancelWriteFd, F_SETFL, O_NONBLOCK)
        }
    }

    deinit {
        close()
    }

    func writeAll(_ data: Data) throws {
        guard !data.isEmpty else { return }

        lock.lock()
        let fd = ptyFd
        let cancelFd = cancelReadFd
        let closedNow = isClosed
        lock.unlock()

        guard !closedNow, fd >= 0 else { throw ZModemTransportError.cancelled }

        let total = data.count
        var offset = 0

        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < total {
                lock.lock()
                let cancelled = isClosed
                lock.unlock()
                if cancelled { throw ZModemTransportError.cancelled }

                var pfds = [
                    pollfd(fd: fd, events: Int16(POLLOUT), revents: 0),
                    pollfd(fd: cancelFd, events: Int16(POLLIN), revents: 0),
                ]
                let nfds: nfds_t = cancelFd >= 0 ? 2 : 1
                let ready = Darwin.poll(&pfds, nfds, writeTimeoutMs)
                if ready < 0 {
                    if errno == EINTR { continue }
                    throw ZModemTransportError.writeFailed(errno)
                }
                if ready == 0 {
                    throw ZModemTransportError.timedOut
                }
                if nfds == 2 && (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLNVAL)) != 0 {
                    throw ZModemTransportError.cancelled
                }
                if (pfds[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                    throw ZModemTransportError.closed
                }

                let remaining = total - offset
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written > 0 {
                    offset += written
                    continue
                }
                if written == 0 {
                    throw ZModemTransportError.closed
                }
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                    continue
                }
                throw ZModemTransportError.writeFailed(err)
            }
        }
    }

    func close() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        let cw = cancelWriteFd
        let cr = cancelReadFd
        let pty = ptyFd
        cancelWriteFd = -1
        cancelReadFd = -1
        ptyFd = -1
        lock.unlock()

        if cw >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(cw, &byte, 1)
            Darwin.close(cw)
        }
        if cr >= 0 {
            Darwin.close(cr)
        }
        if pty >= 0 {
            Darwin.close(pty)
        }
    }
}

/// Core ZMODEM session state machine for both download (`sz`) and upload (`rz`).
///
/// Runs all protocol parsing, file I/O, and PTY writes on a private serial queue so neither
/// the main actor nor Ghostty's `io-reader` thread ever blocks.
final class ZModemSession {
    static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.danny.quickterm",
        category: "ZModem"
    )

    /// Callbacks delivered back to the UI controller (invoked on the session queue; controller
    /// bounces UI mutations to `@MainActor`).
    struct Hooks {
        var requestDownloadDirectory: (@escaping (URL?) -> Void) -> Void
        var requestUploadFiles: (@escaping ([URL]?) -> Void) -> Void
        var onStateChange: (ZModemTransferState) -> Void
        /// Called once when the ZMODEM session exits active mode. `trailingBytes` must be
        /// replayed into Ghostty before normal PTY reads resume. `dismissImmediately` is true
        /// for user-initiated cancellations.
        var onEnd: (_ trailingBytes: Data, _ finalState: ZModemTransferState?, _ dismissImmediately: Bool) -> Void
    }

    /// Tunable protocol parameters (smaller values can be injected in tests).
    struct Configuration {
        var subpacketSize: Int = 4096
        var zcrcqIntervalBytes: Int = 65_536
        var maxInFlightWindowBytes: Int = 262_144
        var watchdogInterval: TimeInterval = 15.0
        var maxTimeouts: Int = 3
        var ooWaitTimeout: TimeInterval = 0.20
        var zfinReplyTimeout: TimeInterval = 0.50
        var progressThrottleInterval: TimeInterval = 1.0 / 12.0
    }

    private enum Role {
        case download // remote ran `sz` (we receive)
        case upload   // remote ran `rz` (we send)
    }

    private enum DownloadStage {
        case waitingForDirectory
        case waitingForFile
        case receivingData
        case waitingForOO
    }

    private enum UploadStage {
        case waitingForFiles
        case waitingForFileResponse
        case sendingData
        case waitingForEOFConfirm
        case waitingForZFin
    }

    private struct UploadFileEntry {
        let url: URL
        let filename: String
        let size: Int64
        let modificationDate: Date?
        let modeOctal: UInt16?
    }

    private let queue = DispatchQueue(label: "dev.danny.quickterm.zmodem.session", qos: .userInitiated)
    private let transport: ZModemTransport
    private let preferences: ZModemPreferences
    private let hooks: Hooks
    private let config: Configuration
    private let fileManager: FileManager

    private let parser = ZModemStreamParser()
    private var finished = false
    private var role: Role?

    // Shared UI / speed tracking
    private var state: ZModemTransferState
    private var lastProgressEmit = Date.distantPast
    private var speedSampleTime = Date()
    private var speedSampleBytes: Int64 = 0
    private var smoothedSpeed: Double = 0

    // Watchdog / short end timers
    private var watchdogWorkItem: DispatchWorkItem?
    private var timeoutRetries = 0
    private var endWaitWorkItem: DispatchWorkItem?

    // Download state (`sz`)
    private var downloadStage: DownloadStage = .waitingForDirectory
    private var downloadDirectory: URL?
    private var currentDownloadTempURL: URL?
    private var currentDownloadFinalURL: URL?
    private var currentDownloadHandle: FileHandle?
    private var currentDownloadMeta: ZModemFileMetadata?
    private var currentDownloadOffset: Int64 = 0
    private var completedDownloadURLs: [URL] = []

    // Upload state (`rz`)
    private var uploadStage: UploadStage = .waitingForFiles
    private var remoteUseCRC32 = true
    private var remoteEscapeControl = false
    private var remoteRxBufLen = 0
    private var uploadQueue: [UploadFileEntry] = []
    private var uploadIndex = 0
    private var currentUploadHandle: FileHandle?
    private var currentUploadOffset: Int64 = 0
    private var lastAckedOffset: Int64 = 0
    private var bytesSinceLastCRCQ = 0
    private var lastZFileSentAt = Date.distantPast
    private var uploadPumpScheduled = false
    private var skippedUploadFilenames: [String] = []
    private var uploadedCount = 0

    init(
        direction: ZModemTransferState.Direction,
        transport: ZModemTransport,
        preferences: ZModemPreferences = .shared,
        config: Configuration = Configuration(),
        fileManager: FileManager = .default,
        hooks: Hooks
    ) {
        self.transport = transport
        self.preferences = preferences
        self.config = config
        self.fileManager = fileManager
        self.hooks = hooks
        self.role = direction == .download ? .download : .upload
        self.state = ZModemTransferState(
            direction: direction,
            phase: .selectingPath,
            filename: "",
            fullPath: "",
            revealURL: nil,
            transferredBytes: 0,
            totalBytes: 0,
            bytesPerSecond: 0,
            currentFileIndex: 0,
            totalFileCount: 0
        )
    }

    /// Start the session with the initial chunk delivered by Ghostty (`GHOSTTY_ZMODEM_START`).
    func start(initialData: Data) {
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            self.emitState(force: true)

            // Parse the initial frame to capture remote capabilities (e.g. ZRINIT flags).
            let events = self.parser.feed(initialData)
            for event in events {
                if case .header(let header, _) = event, header.type == .zrinit {
                    self.captureRemoteCapabilities(from: header)
                }
            }

            switch self.role {
            case .download:
                self.downloadStage = .waitingForDirectory
                self.hooks.requestDownloadDirectory { [weak self] dir in
                    self?.queue.async { [weak self] in
                        self?.handleDirectorySelected(dir)
                    }
                }
            case .upload:
                self.uploadStage = .waitingForFiles
                self.hooks.requestUploadFiles { [weak self] urls in
                    self?.queue.async { [weak self] in
                        self?.handleUploadFilesSelected(urls)
                    }
                }
            case .none:
                break
            }
        }
    }

    /// Feed subsequent raw PTY bytes (`GHOSTTY_ZMODEM_DATA`).
    func receive(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            let events = self.parser.feed(data)
            for event in events {
                if self.finished { break }
                self.handleParserEvent(event)
            }
        }
    }

    /// Notify that the PTY closed / child process exited (`GHOSTTY_ZMODEM_EOF`).
    func handleEOF() {
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            self.fail(message: L("zmodem.error.connection-closed"))
        }
    }

    /// User clicked Cancel (or pane is tearing down).
    func cancel(sendAbortSequence: Bool = true) {
        if !sendAbortSequence {
            transport.close()
        }
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            if sendAbortSequence {
                try? self.transport.writeAll(ZModemZDLE.abortSequence)
            }
            self.finishSession(trailingBytes: Data(), finalState: nil, dismissImmediately: true)
        }
    }

    // MARK: - Picker completions

    private func handleDirectorySelected(_ url: URL?) {
        guard !finished, role == .download, downloadStage == .waitingForDirectory else { return }
        guard let dir = url else {
            try? transport.writeAll(ZModemZDLE.abortSequence)
            finishSession(trailingBytes: Data(), finalState: nil, dismissImmediately: true)
            return
        }

        preferences.rememberDownloadDirectory(dir)
        downloadDirectory = dir
        downloadStage = .waitingForFile
        state.phase = .connecting
        state.fullPath = dir.path
        emitState(force: true)

        sendDownloadZRInit()
        armWatchdog()
    }

    private func handleUploadFilesSelected(_ urls: [URL]?) {
        guard !finished, role == .upload, uploadStage == .waitingForFiles else { return }
        guard let urls, !urls.isEmpty else {
            try? transport.writeAll(ZModemZDLE.abortSequence)
            finishSession(trailingBytes: Data(), finalState: nil, dismissImmediately: true)
            return
        }

        if let firstDir = urls.first?.deletingLastPathComponent() {
            preferences.rememberUploadDirectory(firstDir)
        }

        var entries: [UploadFileEntry] = []
        for url in urls {
            do {
                let attrs = try fileManager.attributesOfItem(atPath: url.path)
                let fileType = attrs[.type] as? FileAttributeType
                guard fileType == .typeRegular || fileType == .typeSymbolicLink else { continue }
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let mtime = attrs[.modificationDate] as? Date
                let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value
                let modeOctal: UInt16 = 0o100000 | ((perms ?? 0o644) & 0o777)
                entries.append(UploadFileEntry(
                    url: url,
                    filename: url.lastPathComponent,
                    size: size,
                    modificationDate: mtime,
                    modeOctal: modeOctal
                ))
            } catch {
                fail(message: L("zmodem.error.cannot-read-file", url.lastPathComponent))
                return
            }
        }

        guard !entries.isEmpty else {
            fail(message: L("zmodem.error.no-regular-files"))
            return
        }

        uploadQueue = entries
        uploadIndex = 0
        state.totalFileCount = entries.count
        sendNextUploadFile()
    }

    // MARK: - Parser event dispatch

    private func handleParserEvent(_ event: ZModemStreamParser.Event) {
        switch event {
        case .aborted:
            fail(message: L("zmodem.error.remote-cancelled"))

        case .ooFinished(let trailing):
            endWaitWorkItem?.cancel()
            endWaitWorkItem = nil
            completeTransfer(trailingBytes: trailing)

        case .header(let header, _):
            timeoutRetries = 0
            switch role {
            case .download:
                handleDownloadHeader(header)
            case .upload:
                handleUploadHeader(header)
            case .none:
                break
            }

        case .subpacket(let data, let frameEnd):
            timeoutRetries = 0
            if role == .download {
                handleDownloadSubpacket(data, frameEnd: frameEnd)
            }

        case .crcError:
            if role == .download {
                handleDownloadCRCError()
            } else if role == .upload {
                // Ignore stray noise during upload; remote will send ZRPOS/ZNAK if needed.
                Self.logger.debug("Ignoring header CRC error during upload")
            }
        }
    }

    // MARK: - Download (remote `sz` -> local)

    private func sendDownloadZRInit() {
        let caps = ZRInitFlags.canfdx | ZRInitFlags.canovio | ZRInitFlags.canfc32
        let hdr = ZModemHeader(type: .zrinit, p0: 0, p1: 0, p2: 0, p3: caps)
        writeOrFail(hdr.encodeHex())
    }

    private func sendDownloadZRPos(_ offset: Int64) {
        let pos = UInt32(truncatingIfNeeded: max(offset, 0))
        let hdr = ZModemHeader(type: .zrpos, position: pos)
        writeOrFail(hdr.encodeHex())
    }

    private func sendDownloadZACK(_ offset: Int64) {
        let pos = UInt32(truncatingIfNeeded: max(offset, 0))
        let hdr = ZModemHeader(type: .zack, position: pos)
        writeOrFail(hdr.encodeHex())
    }

    private func handleDownloadHeader(_ header: ZModemHeader) {
        switch downloadStage {
        case .waitingForDirectory:
            // Absorb repeated ZRQINIT frames while NSOpenPanel is open.
            if header.type == .zabort || header.type == .zcan || header.type == .zferr {
                fail(message: L("zmodem.error.remote-cancelled"))
            }

        case .waitingForFile:
            switch header.type {
            case .zrqinit:
                sendDownloadZRInit()
                armWatchdog()

            case .zsinit:
                // Next single subpacket will arrive in handleDownloadSubpacket; wait for it.
                armWatchdog()

            case .zfile:
                // Next single subpacket carries filename & metadata.
                armWatchdog()

            case .zfin:
                cancelWatchdog()
                downloadStage = .waitingForOO
                parser.expectOverAndOut()
                writeOrFail(ZModemHeader(type: .zfin).encodeHex())
                scheduleOOTimeout()

            case .zabort, .zcan, .zferr:
                fail(message: L("zmodem.error.remote-cancelled"))

            default:
                break
            }

        case .receivingData:
            switch header.type {
            case .zdata:
                let remotePos = Int64(header.position)
                if remotePos != currentDownloadOffset {
                    parser.discardSubpacketsUntilNextHeader()
                    sendDownloadZRPos(currentDownloadOffset)
                }
                armWatchdog()

            case .zeof:
                let remoteEOF = Int64(header.position)
                if remoteEOF != currentDownloadOffset {
                    sendDownloadZRPos(currentDownloadOffset)
                    armWatchdog()
                    return
                }
                finalizeCurrentDownloadFile()

            case .zfile:
                // Sender restarted ZFILE before receiving ZRPOS; re-open cleanly.
                cleanupCurrentDownloadTempFile()
                downloadStage = .waitingForFile
                armWatchdog()

            case .zfin:
                cleanupCurrentDownloadTempFile()
                cancelWatchdog()
                downloadStage = .waitingForOO
                parser.expectOverAndOut()
                writeOrFail(ZModemHeader(type: .zfin).encodeHex())
                scheduleOOTimeout()

            case .zabort, .zcan, .zferr:
                fail(message: L("zmodem.error.remote-cancelled"))

            default:
                break
            }

        case .waitingForOO:
            break
        }
    }

    private func handleDownloadSubpacket(_ data: Data, frameEnd: ZFrameEnd) {
        switch downloadStage {
        case .waitingForDirectory, .waitingForOO:
            break

        case .waitingForFile:
            // Distinguish ZSINIT attention subpacket vs ZFILE metadata subpacket.
            // If `currentDownloadHandle == nil` and we just saw ZFILE, open destination file.
            // Note: ZSINIT is rare in lrzsz; if a NUL-terminated ASCII filename is absent (empty
            // payload or no filename), answer ZACK for ZSINIT and stay in waitingForFile.
            guard let dir = downloadDirectory else { return }
            if data.isEmpty || data.first == 0 {
                sendDownloadZACK(0)
                armWatchdog()
                return
            }

            let meta = ZModemFileMetadata.parse(data)
            let finalURL = preferences.uniqueDestinationURL(in: dir, filename: meta.filename)
            let tempName = ".\(finalURL.lastPathComponent).\(UUID().uuidString.prefix(8)).quickterm-part"
            let tempURL = dir.appendingPathComponent(tempName)

            guard fileManager.createFile(atPath: tempURL.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: tempURL) else {
                fail(message: L("zmodem.error.cannot-write-file", finalURL.lastPathComponent))
                return
            }

            currentDownloadMeta = meta
            currentDownloadFinalURL = finalURL
            currentDownloadTempURL = tempURL
            currentDownloadHandle = handle
            currentDownloadOffset = 0
            downloadStage = .receivingData

            resetSpeedTracking()
            state.phase = .transferring
            state.filename = finalURL.lastPathComponent
            state.fullPath = finalURL.path
            state.revealURL = finalURL
            state.transferredBytes = 0
            state.totalBytes = meta.size
            state.bytesPerSecond = 0
            state.currentFileIndex += 1
            state.totalFileCount = max(state.totalFileCount, state.currentFileIndex - 1 + max(meta.filesRemaining, 1))
            emitState(force: true)

            sendDownloadZRPos(0)
            armWatchdog()

        case .receivingData:
            guard let handle = currentDownloadHandle else { return }
            if !data.isEmpty {
                do {
                    try handle.write(contentsOf: data)
                    currentDownloadOffset += Int64(data.count)
                } catch {
                    fail(message: L("zmodem.error.disk-write-failed", state.filename))
                    return
                }
            }

            updateProgress(bytes: currentDownloadOffset)
            if frameEnd == .zcrcq || frameEnd == .zcrcw {
                sendDownloadZACK(currentDownloadOffset)
            }
            armWatchdog()
        }
    }

    private func handleDownloadCRCError() {
        switch downloadStage {
        case .waitingForFile:
            sendDownloadZRInit()
            armWatchdog()
        case .receivingData:
            parser.discardSubpacketsUntilNextHeader()
            sendDownloadZRPos(currentDownloadOffset)
            armWatchdog()
        case .waitingForDirectory, .waitingForOO:
            break
        }
    }

    private func finalizeCurrentDownloadFile() {
        guard let dir = downloadDirectory,
              let tempURL = currentDownloadTempURL,
              let plannedFinalURL = currentDownloadFinalURL else {
            return
        }

        do {
            try currentDownloadHandle?.synchronize()
            try currentDownloadHandle?.close()
        } catch {
            fail(message: L("zmodem.error.disk-write-failed", plannedFinalURL.lastPathComponent))
            return
        }
        currentDownloadHandle = nil

        // Re-check uniqueness right before moving in case a sibling file was created meanwhile.
        let resolvedURL: URL
        if fileManager.fileExists(atPath: plannedFinalURL.path) {
            resolvedURL = preferences.uniqueDestinationURL(in: dir, filename: plannedFinalURL.lastPathComponent)
        } else {
            resolvedURL = plannedFinalURL
        }

        do {
            try fileManager.moveItem(at: tempURL, to: resolvedURL)
        } catch {
            cleanupCurrentDownloadTempFile()
            fail(message: L("zmodem.error.disk-write-failed", resolvedURL.lastPathComponent))
            return
        }

        if let mtime = currentDownloadMeta?.modificationDate {
            try? fileManager.setAttributes([.modificationDate: mtime], ofItemAtPath: resolvedURL.path)
        }

        currentDownloadTempURL = nil
        currentDownloadFinalURL = nil
        currentDownloadMeta = nil
        completedDownloadURLs.append(resolvedURL)

        state.filename = resolvedURL.lastPathComponent
        state.fullPath = resolvedURL.path
        state.revealURL = completedDownloadURLs.count == 1 ? resolvedURL : dir
        state.transferredBytes = max(currentDownloadOffset, state.totalBytes)
        if state.totalBytes == 0 {
            state.totalBytes = currentDownloadOffset
        }
        emitState(force: true)

        downloadStage = .waitingForFile
        sendDownloadZRInit()
        armWatchdog()
    }

    private func scheduleOOTimeout() {
        endWaitWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.finished, self.downloadStage == .waitingForOO else { return }
            self.completeTransfer(trailingBytes: Data())
        }
        endWaitWorkItem = item
        queue.asyncAfter(deadline: .now() + config.ooWaitTimeout, execute: item)
    }

    // MARK: - Upload (local -> remote `rz`)

    private func captureRemoteCapabilities(from header: ZModemHeader) {
        remoteUseCRC32 = (header.zf0 & ZRInitFlags.canfc32) != 0
        remoteEscapeControl = (header.zf0 & ZRInitFlags.escctl) != 0
        remoteRxBufLen = Int(header.rxBufferLength)
    }

    private func sendNextUploadFile() {
        closeCurrentUploadHandle()
        guard uploadIndex < uploadQueue.count else {
            sendUploadZFin()
            return
        }

        let entry = uploadQueue[uploadIndex]
        guard let handle = try? FileHandle(forReadingFrom: entry.url) else {
            fail(message: L("zmodem.error.cannot-read-file", entry.filename))
            return
        }

        currentUploadHandle = handle
        currentUploadOffset = 0
        lastAckedOffset = 0
        bytesSinceLastCRCQ = 0
        uploadStage = .waitingForFileResponse

        let remainingFiles = uploadQueue.count - uploadIndex
        let remainingBytes = uploadQueue[uploadIndex...].reduce(Int64(0)) { $0 + $1.size }
        let meta = ZModemFileMetadata(
            filename: entry.filename,
            size: entry.size,
            modificationDate: entry.modificationDate,
            modeOctal: entry.modeOctal,
            filesRemaining: remainingFiles,
            bytesRemaining: remainingBytes
        )

        resetSpeedTracking()
        state.phase = .connecting
        state.filename = entry.filename
        state.fullPath = entry.url.path
        state.revealURL = nil
        state.transferredBytes = 0
        state.totalBytes = entry.size
        state.bytesPerSecond = 0
        state.currentFileIndex = uploadIndex + 1
        state.totalFileCount = uploadQueue.count
        emitState(force: true)

        sendZFileFrame(meta: meta)
        armWatchdog()
    }

    private func sendZFileFrame(meta: ZModemFileMetadata) {
        var packet = ZModemHeader(type: .zfile).encodeBin(
            useCRC32: remoteUseCRC32,
            escapeControl: remoteEscapeControl
        )
        packet.append(ZModemZDLE.encodeSubpacket(
            meta.encodePayload(),
            frameEnd: .zcrcw,
            useCRC32: remoteUseCRC32,
            escapeControl: remoteEscapeControl
        ))
        lastZFileSentAt = Date()
        writeOrFail(packet)
    }

    private func handleUploadHeader(_ header: ZModemHeader) {
        switch uploadStage {
        case .waitingForFiles:
            if header.type == .zrinit {
                captureRemoteCapabilities(from: header)
            } else if header.type == .zabort || header.type == .zcan || header.type == .zferr {
                fail(message: L("zmodem.error.remote-cancelled"))
            }

        case .waitingForFileResponse:
            switch header.type {
            case .zrpos:
                let requested = Int64(header.position)
                beginUploadData(at: requested)

            case .zskip:
                if uploadIndex < uploadQueue.count {
                    skippedUploadFilenames.append(uploadQueue[uploadIndex].filename)
                }
                uploadIndex += 1
                sendNextUploadFile()

            case .zcrc:
                sendUploadFileCRC()

            case .zrinit:
                captureRemoteCapabilities(from: header)
                // Ignore a duplicate ZRINIT that was already in flight while the file picker was closing;
                // resend ZFILE if enough time passed that remote missed our ZFILE.
                if Date().timeIntervalSince(lastZFileSentAt) >= 0.8, uploadIndex < uploadQueue.count {
                    let entry = uploadQueue[uploadIndex]
                    let remainingFiles = uploadQueue.count - uploadIndex
                    let remainingBytes = uploadQueue[uploadIndex...].reduce(Int64(0)) { $0 + $1.size }
                    let meta = ZModemFileMetadata(
                        filename: entry.filename,
                        size: entry.size,
                        modificationDate: entry.modificationDate,
                        modeOctal: entry.modeOctal,
                        filesRemaining: remainingFiles,
                        bytesRemaining: remainingBytes
                    )
                    sendZFileFrame(meta: meta)
                }
                armWatchdog()

            case .zabort, .zcan, .zferr:
                fail(message: L("zmodem.error.remote-cancelled"))

            default:
                break
            }

        case .sendingData:
            switch header.type {
            case .zack:
                let acked = Int64(header.position)
                if acked > lastAckedOffset {
                    lastAckedOffset = acked
                }
                armWatchdog()
                scheduleUploadPump()

            case .zrpos:
                // Remote asked to rewind / retransmit from `header.position`.
                let requested = Int64(header.position)
                beginUploadData(at: requested)

            case .zskip:
                if uploadIndex < uploadQueue.count {
                    skippedUploadFilenames.append(uploadQueue[uploadIndex].filename)
                }
                uploadIndex += 1
                sendNextUploadFile()

            case .zabort, .zcan, .zferr:
                fail(message: L("zmodem.error.remote-cancelled"))

            default:
                break
            }

        case .waitingForEOFConfirm:
            switch header.type {
            case .zrinit:
                captureRemoteCapabilities(from: header)
                uploadedCount += 1
                if uploadIndex < uploadQueue.count {
                    state.transferredBytes = uploadQueue[uploadIndex].size
                    emitState(force: true)
                }
                uploadIndex += 1
                sendNextUploadFile()

            case .zrpos:
                let requested = Int64(header.position)
                beginUploadData(at: requested)

            case .zack:
                armWatchdog()

            case .zabort, .zcan, .zferr:
                fail(message: L("zmodem.error.remote-cancelled"))

            default:
                break
            }

        case .waitingForZFin:
            if header.type == .zfin {
                endWaitWorkItem?.cancel()
                endWaitWorkItem = nil
                try? transport.writeAll(Data("OO".utf8))
                finishUploadAfterZFin()
            } else if header.type == .zabort || header.type == .zcan {
                endWaitWorkItem?.cancel()
                endWaitWorkItem = nil
                finishUploadAfterZFin()
            }
        }
    }

    private func sendUploadFileCRC() {
        guard let handle = currentUploadHandle else { return }
        do {
            try handle.seek(toOffset: 0)
            var crc: UInt32 = 0
            while true {
                let chunk = try handle.read(upToCount: 65_536) ?? Data()
                if chunk.isEmpty { break }
                crc = ZModemCRC.crc32IEEE(chunk, seed: crc)
            }
            try handle.seek(toOffset: 0)
            writeOrFail(ZModemHeader(type: .zcrc, position: crc).encodeHex())
            armWatchdog()
        } catch {
            fail(message: L("zmodem.error.cannot-read-file", state.filename))
        }
    }

    private func beginUploadData(at offset: Int64) {
        guard let handle = currentUploadHandle, uploadIndex < uploadQueue.count else { return }
        let entry = uploadQueue[uploadIndex]
        let clamped = min(max(offset, 0), entry.size)
        do {
            try handle.seek(toOffset: UInt64(clamped))
        } catch {
            fail(message: L("zmodem.error.cannot-read-file", entry.filename))
            return
        }

        currentUploadOffset = clamped
        lastAckedOffset = clamped
        bytesSinceLastCRCQ = 0
        uploadStage = .sendingData
        state.phase = .transferring
        state.transferredBytes = clamped
        emitState(force: true)

        if clamped >= entry.size {
            // 0-byte file (or resumed already at EOF): send ZEOF directly.
            sendUploadZEOF(offset: clamped)
            return
        }

        let zdataHdr = ZModemHeader(type: .zdata, position: UInt32(truncatingIfNeeded: clamped))
            .encodeBin(useCRC32: remoteUseCRC32, escapeControl: remoteEscapeControl)
        writeOrFail(zdataHdr)
        armWatchdog()
        scheduleUploadPump()
    }

    private func scheduleUploadPump() {
        guard !finished, role == .upload, uploadStage == .sendingData, !uploadPumpScheduled else {
            return
        }
        uploadPumpScheduled = true
        queue.async { [weak self] in
            guard let self else { return }
            self.uploadPumpScheduled = false
            self.pumpUploadChunk()
        }
    }

    private func pumpUploadChunk() {
        guard !finished, role == .upload, uploadStage == .sendingData,
              let handle = currentUploadHandle, uploadIndex < uploadQueue.count else {
            return
        }

        let entry = uploadQueue[uploadIndex]
        let windowLimit = remoteRxBufLen > 0 ? remoteRxBufLen : config.maxInFlightWindowBytes

        // Send up to 4 subpackets per serial-queue turn so incoming ZRPOS / ZACK / ZCAN
        // headers are serviced promptly between turns.
        let subpacketsPerTurn = 4
        for _ in 0..<subpacketsPerTurn {
            if finished || uploadStage != .sendingData { return }

            let inFlight = Int(currentUploadOffset - lastAckedOffset)
            if inFlight >= windowLimit {
                // Wait for remote ZACK to advance `lastAckedOffset`.
                return
            }

            let remainingWindow = max(windowLimit - inFlight, 1)
            let chunkSize = min(config.subpacketSize, remainingWindow)
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: chunkSize) ?? Data()
            } catch {
                fail(message: L("zmodem.error.cannot-read-file", entry.filename))
                return
            }

            let nextOffset = currentUploadOffset + Int64(chunk.count)
            let isEOF = chunk.isEmpty || nextOffset >= entry.size
            bytesSinceLastCRCQ += chunk.count

            let frameEnd: ZFrameEnd
            if isEOF {
                frameEnd = .zcrce
            } else if remoteRxBufLen > 0 && Int(nextOffset - lastAckedOffset) >= remoteRxBufLen {
                frameEnd = .zcrcw
            } else if bytesSinceLastCRCQ >= config.zcrcqIntervalBytes
                        || Int(nextOffset - lastAckedOffset) >= windowLimit {
                frameEnd = .zcrcq
                bytesSinceLastCRCQ = 0
            } else {
                frameEnd = .zcrcg
            }

            let subpacket = ZModemZDLE.encodeSubpacket(
                chunk,
                frameEnd: frameEnd,
                useCRC32: remoteUseCRC32,
                escapeControl: remoteEscapeControl
            )
            guard writeOrFail(subpacket) else { return }

            currentUploadOffset = nextOffset
            updateProgress(bytes: currentUploadOffset)
            armWatchdog()

            if isEOF {
                sendUploadZEOF(offset: currentUploadOffset)
                return
            }

            if frameEnd == .zcrcw {
                // Sender must wait for ZACK before opening a new ZDATA frame.
                return
            }
        }

        scheduleUploadPump()
    }

    private func sendUploadZEOF(offset: Int64) {
        uploadStage = .waitingForEOFConfirm
        let hdr = ZModemHeader(type: .zeof, position: UInt32(truncatingIfNeeded: max(offset, 0)))
        writeOrFail(hdr.encodeHex())
        armWatchdog()
    }

    private func sendUploadZFin() {
        closeCurrentUploadHandle()
        cancelWatchdog()
        uploadStage = .waitingForZFin
        writeOrFail(ZModemHeader(type: .zfin).encodeHex())

        endWaitWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.finished, self.uploadStage == .waitingForZFin else { return }
            try? self.transport.writeAll(Data("OO".utf8))
            self.finishUploadAfterZFin()
        }
        endWaitWorkItem = item
        queue.asyncAfter(deadline: .now() + config.zfinReplyTimeout, execute: item)
    }

    private func finishUploadAfterZFin() {
        if !skippedUploadFilenames.isEmpty {
            let names = skippedUploadFilenames.joined(separator: ", ")
            fail(message: L("zmodem.error.remote-skipped", names), sendAbort: false)
        } else {
            completeTransfer(trailingBytes: Data())
        }
    }

    // MARK: - Watchdog, progress, and teardown

    private func armWatchdog() {
        watchdogWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.handleWatchdogTimeout()
        }
        watchdogWorkItem = item
        queue.asyncAfter(deadline: .now() + config.watchdogInterval, execute: item)
    }

    private func cancelWatchdog() {
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil
    }

    private func handleWatchdogTimeout() {
        guard !finished else { return }
        timeoutRetries += 1
        if timeoutRetries > config.maxTimeouts {
            fail(message: L("zmodem.error.timeout"))
            return
        }

        switch role {
        case .download:
            switch downloadStage {
            case .waitingForFile:
                sendDownloadZRInit()
                armWatchdog()
            case .receivingData:
                sendDownloadZRPos(currentDownloadOffset)
                armWatchdog()
            case .waitingForDirectory, .waitingForOO:
                break
            }
        case .upload:
            switch uploadStage {
            case .waitingForEOFConfirm:
                sendUploadZEOF(offset: currentUploadOffset)
            case .sendingData:
                // Re-query remote position with a ZCRCQ-style empty subpacket or ZACK wait.
                armWatchdog()
            default:
                armWatchdog()
            }
        case .none:
            break
        }
    }

    private func resetSpeedTracking() {
        speedSampleTime = Date()
        speedSampleBytes = 0
        smoothedSpeed = 0
    }

    private func updateProgress(bytes: Int64) {
        state.transferredBytes = bytes
        let now = Date()
        let dt = now.timeIntervalSince(speedSampleTime)
        if dt >= 0.25 {
            let delta = max(bytes - speedSampleBytes, 0)
            let instant = Double(delta) / dt
            smoothedSpeed = smoothedSpeed == 0 ? instant : (smoothedSpeed * 0.65 + instant * 0.35)
            speedSampleTime = now
            speedSampleBytes = bytes
            state.bytesPerSecond = smoothedSpeed
        }
        emitState(force: false)
    }

    private func emitState(force: Bool) {
        let now = Date()
        if !force && now.timeIntervalSince(lastProgressEmit) < config.progressThrottleInterval {
            return
        }
        lastProgressEmit = now
        hooks.onStateChange(state)
    }

    @discardableResult
    private func writeOrFail(_ data: Data) -> Bool {
        do {
            try transport.writeAll(data)
            return true
        } catch ZModemTransportError.cancelled {
            return false
        } catch ZModemTransportError.timedOut {
            fail(message: L("zmodem.error.timeout"), sendAbort: false)
            return false
        } catch {
            fail(message: L("zmodem.error.connection-closed"), sendAbort: false)
            return false
        }
    }

    private func completeTransfer(trailingBytes: Data) {
        state.phase = .completed
        state.bytesPerSecond = 0
        if state.totalBytes > 0 {
            state.transferredBytes = state.totalBytes
        }
        finishSession(trailingBytes: trailingBytes, finalState: state, dismissImmediately: false)
    }

    private func fail(message: String, sendAbort: Bool = true) {
        if sendAbort {
            try? transport.writeAll(ZModemZDLE.abortSequence)
        }
        state.phase = .failed(message)
        state.bytesPerSecond = 0
        finishSession(trailingBytes: Data(), finalState: state, dismissImmediately: false)
    }

    private func finishSession(
        trailingBytes: Data,
        finalState: ZModemTransferState?,
        dismissImmediately: Bool
    ) {
        guard !finished else { return }
        finished = true
        cancelWatchdog()
        endWaitWorkItem?.cancel()
        endWaitWorkItem = nil
        cleanupCurrentDownloadTempFile()
        closeCurrentUploadHandle()
        transport.close()
        hooks.onEnd(trailingBytes, finalState, dismissImmediately)
    }

    private func cleanupCurrentDownloadTempFile() {
        try? currentDownloadHandle?.close()
        currentDownloadHandle = nil
        if let tempURL = currentDownloadTempURL {
            try? fileManager.removeItem(at: tempURL)
            currentDownloadTempURL = nil
        }
    }

    private func closeCurrentUploadHandle() {
        try? currentUploadHandle?.close()
        currentUploadHandle = nil
    }
}
