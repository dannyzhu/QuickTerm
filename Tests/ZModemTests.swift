import Darwin
import Foundation
import XCTest
@testable import QuickTerm

/// In-memory loopback transport for deterministic `ZModemSession` unit tests.
private final class LoopbackZModemTransport: ZModemTransport {
    private let lock = NSLock()
    private(set) var written = Data()
    private(set) var closed = false
    var onWrite: ((Data) -> Void)?

    func writeAll(_ data: Data) throws {
        lock.lock()
        let isClosed = closed
        if !isClosed { written.append(data) }
        let handler = onWrite
        lock.unlock()
        if isClosed { throw ZModemTransportError.cancelled }
        handler?(data)
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }
}

final class ZModemTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var defaultSuites: [String] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        for suite in defaultSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        defaultSuites.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickterm-zmodem-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "dev.danny.quickterm.tests.zmodem.\(UUID().uuidString)"
        defaultSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    // MARK: - Protocol codec & parser

    func testCRC16AndCRC32MatchRealLrzszVectors() {
        // Real lrzsz ZRINIT ZHEX header payload: 01 00 00 00 27 -> CRC16 = 0xfed4
        let zrinitPayload = Data([0x01, 0x00, 0x00, 0x00, 0x27])
        XCTAssertEqual(ZModemCRC.crc16XModem(zrinitPayload), 0xFED4)

        // Real lsz ZFILE header & subpacket vectors captured from /opt/homebrew/bin/sz /etc/hosts
        let zfileHeader = Data([0x04, 0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(ZModemCRC.crc16XModem(zfileHeader), 0x8906)
        XCTAssertEqual(ZModemCRC.crc32IEEE(zfileHeader), 0x33A251DD) // LE bytes: dd 51 a2 33

        let sub = Data("hosts\0317 15252214077 100644 0 1 317\0".utf8)
        XCTAssertEqual(ZModemCRC.crc16XModem(sub, appending: ZFrameEnd.zcrcw.rawValue), 0xC64F)
        XCTAssertEqual(ZModemCRC.crc32IEEE(sub, appending: ZFrameEnd.zcrcw.rawValue), 0xC21C54AF)
    }

    func testZDLERoundTripAll256BytesAndEscapesCRForOpenSSH() {
        var allBytes = Data(capacity: 256 + 16)
        for b in 0...255 { allBytes.append(UInt8(b)) }
        allBytes.append(contentsOf: "\r~.\r\n".utf8)

        for escapeControl in [false, true] {
            let encoded = ZModemZDLE.encode(allBytes, escapeControl: escapeControl)
            // Must never emit a raw unescaped CR (0x0D) or high-bit CR (0x8D) so OpenSSH `~.` cannot trigger.
            XCTAssertFalse(encoded.contains(0x0D), "raw 0x0D must be ZDLE-escaped (escapeControl=\(escapeControl))")
            XCTAssertFalse(encoded.contains(0x8D), "raw 0x8D must be ZDLE-escaped (escapeControl=\(escapeControl))")

            for useCRC32 in [false, true] {
                let parser = ZModemStreamParser()
                var stream = ZModemHeader(type: .zdata, position: 0)
                    .encodeBin(useCRC32: useCRC32, escapeControl: escapeControl)
                stream.append(ZModemZDLE.encodeSubpacket(
                    allBytes,
                    frameEnd: .zcrce,
                    useCRC32: useCRC32,
                    escapeControl: escapeControl
                ))
                // Inject bare XON / XOFF flow-control noise inside stream.
                var noisy = Data()
                for (idx, byte) in stream.enumerated() {
                    if idx % 37 == 5 { noisy.append(0x11) }
                    if idx % 53 == 7 { noisy.append(0x13) }
                    noisy.append(byte)
                }

                let events = parser.feed(noisy)
                XCTAssertEqual(events.count, 2)
                if case .header(let hdr, let is32) = events[0] {
                    XCTAssertEqual(hdr.type, .zdata)
                    XCTAssertEqual(is32, useCRC32)
                } else {
                    XCTFail("expected ZDATA header")
                }
                if case .subpacket(let decoded, let end) = events[1] {
                    XCTAssertEqual(end, .zcrce)
                    XCTAssertEqual(decoded, allBytes)
                } else {
                    XCTFail("expected decoded subpacket")
                }
            }
        }
    }

    func testParserDetectsFiveCanAbortAndOverAndOutTrailingBytes() {
        let parser = ZModemStreamParser()
        let abortEvents = parser.feed(Data([0x2A, 0x18, 0x18, 0x18, 0x18, 0x18]))
        XCTAssertEqual(abortEvents, [.aborted])

        parser.expectOverAndOut()
        let ooEvents = parser.feed(Data("\u{11}OO\r\nuser@host:~$ ".utf8))
        XCTAssertEqual(ooEvents, [.ooFinished(trailingBytes: Data("\r\nuser@host:~$ ".utf8))])
    }

    func testFileMetadataSanitizesPathTraversal() {
        XCTAssertEqual(ZModemFileMetadata.sanitizedFilename(from: "../../.ssh/authorized_keys"), "authorized_keys")
        XCTAssertEqual(ZModemFileMetadata.sanitizedFilename(from: "..\\..\\evil.sh"), "evil.sh")
        XCTAssertEqual(ZModemFileMetadata.sanitizedFilename(from: "/etc/passwd"), "passwd")
        XCTAssertEqual(ZModemFileMetadata.sanitizedFilename(from: ".."), "download")
        XCTAssertEqual(ZModemFileMetadata.sanitizedFilename(from: "\u{07}bad\u{1B}name.txt"), "badname.txt")

        let raw = Data("../dir/report.tar.gz\012345 15252214077 100644 0 3 99999\0".utf8)
        let meta = ZModemFileMetadata.parse(raw)
        XCTAssertEqual(meta.filename, "report.tar.gz")
        XCTAssertEqual(meta.size, 12345)
        XCTAssertEqual(meta.filesRemaining, 3)
        XCTAssertEqual(meta.bytesRemaining, 99999)
    }

    // MARK: - Preferences & collision resolution

    func testDownloadDirectoryMemoryAndFallbackWhenRemoved() throws {
        let defaults = makeIsolatedDefaults()
        let fallback = try makeTempDir()
        let chosen1 = try makeTempDir()
        let chosen2 = try makeTempDir()

        let prefs = ZModemPreferences(defaults: defaults, fallbackDownloadsURL: fallback)
        XCTAssertEqual(prefs.resolvedDownloadDirectory().standardizedFileURL, fallback.standardizedFileURL)

        prefs.rememberDownloadDirectory(chosen1)
        XCTAssertEqual(prefs.resolvedDownloadDirectory().standardizedFileURL, chosen1.standardizedFileURL)

        prefs.rememberDownloadDirectory(chosen2)
        XCTAssertEqual(prefs.resolvedDownloadDirectory().standardizedFileURL, chosen2.standardizedFileURL)

        // If the remembered folder is deleted/unmounted, fall back cleanly to Downloads.
        try FileManager.default.removeItem(at: chosen2)
        XCTAssertEqual(prefs.resolvedDownloadDirectory().standardizedFileURL, fallback.standardizedFileURL)
    }

    func testIsolatedFileURLPersistsAcrossInstancesWithoutTouchingDefaults() throws {
        let defaults = makeIsolatedDefaults()
        let root = try makeTempDir()
        let fallback = try makeTempDir()
        let chosen = try makeTempDir()
        let prefsFile = root.appendingPathComponent("zmodem-preferences.json")

        let first = ZModemPreferences(defaults: defaults, fallbackDownloadsURL: fallback, fileURL: prefsFile)
        first.rememberDownloadDirectory(chosen)
        XCTAssertNil(defaults.string(forKey: ZModemPreferences.lastDownloadDirectoryKey))

        let reloaded = ZModemPreferences(defaults: defaults, fallbackDownloadsURL: fallback, fileURL: prefsFile)
        XCTAssertEqual(reloaded.resolvedDownloadDirectory().standardizedFileURL, chosen.standardizedFileURL)
    }

    func testUniqueDestinationURLAutoRenamesAndPreservesCompoundExtensions() throws {
        let dir = try makeTempDir()
        let prefs = ZModemPreferences(defaults: makeIsolatedDefaults(), fallbackDownloadsURL: dir)

        let first = prefs.uniqueDestinationURL(in: dir, filename: "report.pdf")
        XCTAssertEqual(first.lastPathComponent, "report.pdf")
        try Data("a".utf8).write(to: first)

        let second = prefs.uniqueDestinationURL(in: dir, filename: "report.pdf")
        XCTAssertEqual(second.lastPathComponent, "report (1).pdf")
        try Data("b".utf8).write(to: second)

        let third = prefs.uniqueDestinationURL(in: dir, filename: "report.pdf")
        XCTAssertEqual(third.lastPathComponent, "report (2).pdf")

        // Compound tar archive extension
        let tar1 = prefs.uniqueDestinationURL(in: dir, filename: "release.tar.gz")
        try Data("t".utf8).write(to: tar1)
        let tar2 = prefs.uniqueDestinationURL(in: dir, filename: "release.tar.gz")
        XCTAssertEqual(tar2.lastPathComponent, "release (1).tar.gz")

        // Dotfile
        let env1 = prefs.uniqueDestinationURL(in: dir, filename: ".env")
        try Data("e".utf8).write(to: env1)
        let env2 = prefs.uniqueDestinationURL(in: dir, filename: ".env")
        XCTAssertEqual(env2.lastPathComponent, ".env (1)")
    }

    // MARK: - Synthetic session state machine tests

    func testDownloadCancelDuringDirectorySelectionSendsAbortAndDismisses() {
        let transport = LoopbackZModemTransport()
        let exp = expectation(description: "session cancelled")
        var endedTrailing: Data?
        var endedDismiss = false

        let session = ZModemSession(
            direction: .download,
            transport: transport,
            preferences: ZModemPreferences(defaults: makeIsolatedDefaults()),
            hooks: .init(
                requestDownloadDirectory: { reply in reply(nil) },
                requestUploadFiles: { _ in XCTFail("upload picker should not open for download") },
                onStateChange: { _ in },
                onEnd: { trailing, finalState, dismissImmediately in
                    endedTrailing = trailing
                    endedDismiss = dismissImmediately
                    XCTAssertNil(finalState)
                    exp.fulfill()
                }
            )
        )

        session.start(initialData: ZModemHeader(type: .zrqinit).encodeHex())
        wait(for: [exp], timeout: 3)
        XCTAssertTrue(endedDismiss)
        XCTAssertEqual(endedTrailing, Data())
        XCTAssertTrue(transport.written.contains(ZModemZDLE.abortSequence))
    }

    func testSyntheticDownloadCRCRecoveryAndTrailingPromptPreservation() throws {
        let dir = try makeTempDir()
        let transport = LoopbackZModemTransport()
        let exp = expectation(description: "download completed")
        var trailingOut = Data()
        var finalStateOut: ZModemTransferState?

        let payload = Data("Hello QuickTerm ZMODEM binary payload!\r\n".utf8)
        let peerParser = ZModemStreamParser()
        var sentCorruptOnce = false
        var sentFile = false
        var sentZFin = false
        var sessionRef: ZModemSession?

        transport.onWrite = { data in
            for ev in peerParser.feed(data) {
                guard case .header(let hdr, _) = ev else { continue }
                switch hdr.type {
                case .zrinit:
                    if !sentFile {
                        sentFile = true
                        let meta = ZModemFileMetadata(
                            filename: "../nested/hello.txt",
                            size: Int64(payload.count),
                            modificationDate: nil,
                            modeOctal: 0o100644,
                            filesRemaining: 1,
                            bytesRemaining: Int64(payload.count)
                        )
                        var pkt = ZModemHeader(type: .zfile).encodeBin(useCRC32: true, escapeControl: false)
                        pkt.append(ZModemZDLE.encodeSubpacket(meta.encodePayload(), frameEnd: .zcrcw, useCRC32: true, escapeControl: false))
                        sessionRef?.receive(pkt)
                    } else if !sentZFin {
                        sentZFin = true
                        sessionRef?.receive(ZModemHeader(type: .zfin).encodeHex())
                    }

                case .zrpos:
                    if !sentCorruptOnce {
                        sentCorruptOnce = true
                        // Deliberately corrupt one CRC byte to verify ZRPOS recovery.
                        var bad = ZModemHeader(type: .zdata, position: 0).encodeBin(useCRC32: true, escapeControl: false)
                        var sub = ZModemZDLE.encodeSubpacket(payload, frameEnd: .zcrce, useCRC32: true, escapeControl: false)
                        sub[sub.count - 1] ^= 0xFF
                        bad.append(sub)
                        sessionRef?.receive(bad)
                    } else {
                        var good = ZModemHeader(type: .zdata, position: hdr.position).encodeBin(useCRC32: true, escapeControl: false)
                        good.append(ZModemZDLE.encodeSubpacket(payload, frameEnd: .zcrce, useCRC32: true, escapeControl: false))
                        good.append(ZModemHeader(type: .zeof, position: UInt32(payload.count)).encodeHex())
                        sessionRef?.receive(good)
                    }

                case .zfin:
                    // Simulate remote sz sending "OO" immediately followed by shell prompt in one read.
                    sessionRef?.receive(Data("OO\r\nroot@box:~# ".utf8))

                default:
                    break
                }
            }
        }

        let prefs = ZModemPreferences(defaults: makeIsolatedDefaults(), fallbackDownloadsURL: dir)
        let session = ZModemSession(
            direction: .download,
            transport: transport,
            preferences: prefs,
            hooks: .init(
                requestDownloadDirectory: { reply in reply(dir) },
                requestUploadFiles: { _ in },
                onStateChange: { _ in },
                onEnd: { trailing, finalState, dismiss in
                    XCTAssertFalse(dismiss)
                    trailingOut = trailing
                    finalStateOut = finalState
                    exp.fulfill()
                }
            )
        )
        sessionRef = session
        session.start(initialData: ZModemHeader(type: .zrqinit).encodeHex())

        wait(for: [exp], timeout: 5)
        XCTAssertTrue(sentCorruptOnce)
        XCTAssertEqual(finalStateOut?.phase, .completed)
        XCTAssertEqual(trailingOut, Data("\r\nroot@box:~# ".utf8))

        let saved = dir.appendingPathComponent("hello.txt")
        XCTAssertEqual(try Data(contentsOf: saved), payload)
        // No leftover .quickterm-part files
        let items = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(items, ["hello.txt"])
    }

    // MARK: - Real lrzsz (sz / rz) PTY interoperability tests

    func testRealLSZDownloadBinaryAndEmptyFile() throws {
        let szPath = "/opt/homebrew/bin/sz"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: szPath), "lrzsz sz not installed")

        let srcDir = try makeTempDir()
        let dstDir = try makeTempDir()

        // Build a 131 KB binary file containing all byte values 0x00..0xFF, `\r~.`, and CAN runs.
        var binPayload = Data(capacity: 131_072)
        for _ in 0..<500 {
            for b in 0...255 { binPayload.append(UInt8(b)) }
        }
        binPayload.append(contentsOf: "\r~.\u{18}\u{18}\u{18}\u{18}\r\n".utf8)
        let binSrc = srcDir.appendingPathComponent("binary-test.bin")
        try binPayload.write(to: binSrc)

        let emptySrc = srcDir.appendingPathComponent("empty.txt")
        try Data().write(to: emptySrc)

        let (masterFd, childPid) = try spawnPTYProcess(
            executable: szPath,
            arguments: [szPath, binSrc.path, emptySrc.path],
            workingDirectory: srcDir
        )
        defer { cleanupPTYProcess(masterFd: masterFd, pid: childPid) }

        let dupFd = fcntl(masterFd, F_DUPFD_CLOEXEC, 0)
        XCTAssertGreaterThanOrEqual(dupFd, 0)
        let writer = ZModemFDWriter(ptyFd: dupFd)

        let prefs = ZModemPreferences(defaults: makeIsolatedDefaults(), fallbackDownloadsURL: dstDir)
        let exp = expectation(description: "real lsz download finished")
        var finalState: ZModemTransferState?

        let session = ZModemSession(
            direction: .download,
            transport: writer,
            preferences: prefs,
            hooks: .init(
                requestDownloadDirectory: { reply in reply(dstDir) },
                requestUploadFiles: { _ in },
                onStateChange: { _ in },
                onEnd: { _, state, _ in
                    finalState = state
                    exp.fulfill()
                }
            )
        )

        let stopReader = pumpPTYMaster(masterFd, into: session)
        defer { stopReader() }

        wait(for: [exp], timeout: 15)
        XCTAssertEqual(finalState?.phase, .completed)
        XCTAssertEqual(try Data(contentsOf: dstDir.appendingPathComponent("binary-test.bin")), binPayload)
        XCTAssertEqual(try Data(contentsOf: dstDir.appendingPathComponent("empty.txt")), Data())
        XCTAssertEqual(prefs.resolvedDownloadDirectory().standardizedFileURL, dstDir.standardizedFileURL)
    }

    func testRealLRZUploadBinaryNormalEscCtlAndSkip() throws {
        let rzPath = "/opt/homebrew/bin/rz"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: rzPath), "lrzsz rz not installed")

        let srcDir = try makeTempDir()
        var binPayload = Data(capacity: 131_072)
        for _ in 0..<500 {
            for b in 0...255 { binPayload.append(UInt8(b)) }
        }
        binPayload.append(contentsOf: "\r~.\r\n\u{18}\u{18}\u{18}\u{18}end".utf8)
        let binSrc = srcDir.appendingPathComponent("upload-payload.bin")
        try binPayload.write(to: binSrc)

        // 1. Standard `rz -y` and `rz -e -y` (ESCCTL)
        for flags in [["-y"], ["-e", "-y"]] {
            let remoteDir = try makeTempDir()
            let (masterFd, childPid) = try spawnPTYProcess(
                executable: rzPath,
                arguments: [rzPath] + flags,
                workingDirectory: remoteDir
            )
            defer { cleanupPTYProcess(masterFd: masterFd, pid: childPid) }

            let dupFd = fcntl(masterFd, F_DUPFD_CLOEXEC, 0)
            XCTAssertGreaterThanOrEqual(dupFd, 0)
            let writer = ZModemFDWriter(ptyFd: dupFd)
            let exp = expectation(description: "real lrz upload \(flags)")
            var finalState: ZModemTransferState?

            let session = ZModemSession(
                direction: .upload,
                transport: writer,
                preferences: ZModemPreferences(defaults: makeIsolatedDefaults()),
                hooks: .init(
                    requestDownloadDirectory: { _ in },
                    requestUploadFiles: { reply in reply([binSrc]) },
                    onStateChange: { _ in },
                    onEnd: { _, state, _ in
                        finalState = state
                        exp.fulfill()
                    }
                )
            )

            let stopReader = pumpPTYMaster(masterFd, into: session)
            defer { stopReader() }

            wait(for: [exp], timeout: 15)
            XCTAssertEqual(finalState?.phase, .completed, "failed for flags \(flags): \(String(describing: finalState))")
            XCTAssertEqual(try Data(contentsOf: remoteDir.appendingPathComponent("upload-payload.bin")), binPayload)
        }

        // 2. `rz` without `-y` when destination already exists -> remote replies ZSKIP -> clear error
        let remoteExistingDir = try makeTempDir()
        try Data("existing".utf8).write(to: remoteExistingDir.appendingPathComponent("upload-payload.bin"))
        let (masterFd, childPid) = try spawnPTYProcess(
            executable: rzPath,
            arguments: [rzPath],
            workingDirectory: remoteExistingDir
        )
        defer { cleanupPTYProcess(masterFd: masterFd, pid: childPid) }

        let dupFd = fcntl(masterFd, F_DUPFD_CLOEXEC, 0)
        let writer = ZModemFDWriter(ptyFd: dupFd)
        let skipExp = expectation(description: "real lrz ZSKIP")
        var skipState: ZModemTransferState?
        pinUILanguage(.en)

        let skipSession = ZModemSession(
            direction: .upload,
            transport: writer,
            preferences: ZModemPreferences(defaults: makeIsolatedDefaults()),
            hooks: .init(
                requestDownloadDirectory: { _ in },
                requestUploadFiles: { reply in reply([binSrc]) },
                onStateChange: { _ in },
                onEnd: { _, state, _ in
                    skipState = state
                    skipExp.fulfill()
                }
            )
        )

        let stopReader = pumpPTYMaster(masterFd, into: skipSession)
        defer { stopReader() }

        wait(for: [skipExp], timeout: 15)
        if case .failed(let msg) = skipState?.phase {
            XCTAssertTrue(msg.contains("upload-payload.bin"), msg)
            XCTAssertTrue(msg.contains("rz -y"), msg)
        } else {
            XCTFail("expected .failed on ZSKIP, got \(String(describing: skipState?.phase))")
        }
    }

    // MARK: - Config, transfer state, and pane lock

    func testTerminalZModemConfigParsesAndDefaultsOn() {
        XCTAssertTrue(ConfigStore.Settings().zmodem)
        XCTAssertFalse(ConfigStore.parse("[terminal]\nzmodem = false\n").zmodem)
        XCTAssertTrue(ConfigStore.parse("[terminal]\nzmodem = true\n").zmodem)
    }

    func testTransferStateLockSemanticsAndFormatting() {
        var state = ZModemTransferState(
            direction: .download,
            phase: .selectingPath,
            filename: "",
            fullPath: "/tmp",
            revealURL: nil,
            transferredBytes: 0,
            totalBytes: 0,
            bytesPerSecond: 0,
            currentFileIndex: 0,
            totalFileCount: 0
        )
        XCTAssertTrue(state.locksPaneInteraction)
        XCTAssertNil(state.fractionCompleted)

        state.phase = .transferring
        state.transferredBytes = 500
        state.totalBytes = 1000
        XCTAssertTrue(state.locksPaneInteraction)
        XCTAssertEqual(state.fractionCompleted ?? -1, 0.5, accuracy: 0.0001)
        XCTAssertEqual(ZModemTransferState.formatPercentage(0.452), "45.2%")
        XCTAssertEqual(ZModemTransferState.formatPercentage(1.0), "100%")

        state.phase = .completed
        XCTAssertFalse(state.locksPaneInteraction)
        XCTAssertEqual(state.fractionCompleted, 1.0)

        state.phase = .failed("oops")
        XCTAssertTrue(state.locksPaneInteraction)
        XCTAssertTrue(state.isError)
    }

    @MainActor
    func testControlSendTextRefusesLockedZModemPane() throws {
        guard let delegate = NSApp.delegate as? AppDelegate, let app = delegate.ghostty.app else {
            throw XCTSkip("Ghostty app not initialized in test host")
        }
        let surface = Ghostty.SurfaceView(app)
        XCTAssertFalse(surface.isZModemLocked)

        surface.updateZModemState(ZModemTransferState(
            direction: .upload,
            phase: .transferring,
            filename: "archive.tar.gz",
            fullPath: "/tmp/archive.tar.gz",
            revealURL: nil,
            transferredBytes: 1024,
            totalBytes: 4096,
            bytesPerSecond: 512,
            currentFileIndex: 1,
            totalFileCount: 1
        ))
        XCTAssertTrue(surface.isZModemLocked)
        XCTAssertTrue(surface.wantsConfirmClose)

        surface.updateZModemState(ZModemTransferState(
            direction: .upload,
            phase: .completed,
            filename: "archive.tar.gz",
            fullPath: "/tmp/archive.tar.gz",
            revealURL: nil,
            transferredBytes: 4096,
            totalBytes: 4096,
            bytesPerSecond: 0,
            currentFileIndex: 1,
            totalFileCount: 1
        ))
        XCTAssertFalse(surface.isZModemLocked)
        surface.dismissZModemOverlay()
        XCTAssertNil(surface.zmodemState)
    }

    // MARK: - POSIX PTY test helpers

    private func spawnPTYProcess(
        executable: String,
        arguments: [String],
        workingDirectory: URL
    ) throws -> (masterFd: Int32, pid: pid_t) {
        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(slave, F_SETFD, FD_CLOEXEC)

        // Put master side in non-blocking mode like Ghostty's ReadThread.
        let flags = fcntl(master, F_GETFL, 0)
        _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)

        // Spawn a grandchild so `os.setsid()` never hits EPERM (Foundation's Process can make
        // the direct child a process-group leader), then attach slave fd 0 as the controlling TTY
        // (`TIOCSCTTY`) and exec `sz`/`rz` with a clean environment.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [
            "-c",
            """
            import fcntl, os, sys, termios
            pid = os.fork()
            if pid > 0:
                _, st = os.waitpid(pid, 0)
                os._exit(os.waitstatus_to_exitcode(st))
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)
            os.execv(sys.argv[1], sys.argv[1:])
            """,
            executable,
        ] + Array(arguments.dropFirst())
        proc.environment = [
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            "TERM": "xterm-256color",
        ]
        proc.currentDirectoryURL = workingDirectory
        let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        proc.standardInput = slaveHandle
        proc.standardOutput = slaveHandle
        proc.standardError = slaveHandle
        try proc.run()
        Darwin.close(slave)
        return (master, proc.processIdentifier)
    }

    private func cleanupPTYProcess(masterFd: Int32, pid: pid_t) {
        _ = Darwin.kill(pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
        Darwin.close(masterFd)
    }

    /// Reads PTY master bytes on a background thread and forwards them into `session`.
    private func pumpPTYMaster(_ masterFd: Int32, into session: ZModemSession) -> () -> Void {
        let stopLock = NSLock()
        var stopped = false
        var started = false

        let thread = Thread {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                stopLock.lock()
                let shouldStop = stopped
                stopLock.unlock()
                if shouldStop { break }

                var pfd = pollfd(fd: masterFd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&pfd, 1, 50)
                if ready <= 0 { continue }
                if (pfd.revents & Int16(POLLIN)) != 0 {
                    let n = Darwin.read(masterFd, &buf, buf.count)
                    if n > 0 {
                        let chunk = Data(buf[0..<n])
                        if !started {
                            started = true
                            session.start(initialData: chunk)
                        } else {
                            session.receive(chunk)
                        }
                        continue
                    }
                    if n == 0 {
                        session.handleEOF()
                        break
                    }
                }
                if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                    session.handleEOF()
                    break
                }
            }
        }
        thread.start()

        return {
            stopLock.lock()
            stopped = true
            stopLock.unlock()
        }
    }
}
