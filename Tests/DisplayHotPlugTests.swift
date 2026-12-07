import XCTest
import AppKit
@testable import QuickTerm

/// Display hot-plug return: preserving each screen's home display and frame across monitor
/// disconnects and automatically moving screens back when their displays reconnect.
/// Every integration case restores `session.displayTopologyOverride`, closes the screens it
/// opened, and hands key back to the primary screen in `defer`.
@MainActor
final class DisplayHotPlugTests: XCTestCase {
    private var app: AppDelegate {
        get throws { try XCTUnwrap(NSApp.delegate as? AppDelegate) }
    }

    private var tempDirs: [URL] = []
    private var registries: [ScreenRegistry] = []

    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
        registries.removeAll()
        super.tearDown()
    }

    private func spin(_ seconds: TimeInterval = 0.25) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func tempStateURL() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("quickterm-hotplug-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir.appendingPathComponent("state.json")
    }

    // MARK: Pure state-machine and geometry fixtures

    private let mainDisplay = DisplayDescriptor(
        uuid: "UUID-MAIN",
        name: "Built-in Retina Display",
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950))

    private let external1 = DisplayDescriptor(
        uuid: "UUID-EXT-1",
        name: "Studio Display",
        frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1415))

    private let external2 = DisplayDescriptor(
        uuid: "UUID-EXT-2",
        name: "LG UltraFine",
        frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1055))

    // MARK: 1. Single external display unplug and replug

    func testSingleExternalDisplayUnplugAndReplugReturnsScreenToOriginalFrame() {
        let originalFrame = CGRect(x: 1700, y: 100, width: 2000, height: 1200)
        var state = ScreenPlacementState()
        state.pin(to: external1, frame: originalFrame)
        XCTAssertFalse(state.isDisplaced)

        // Unplug external1: AppKit evacuates window onto mainDisplay and shrinks it.
        let unpluggedTopology = DisplayTopology(displays: [mainDisplay], main: mainDisplay)
        let evacuatedFrame = CGRect(x: 0, y: 0, width: 1512, height: 950)
        let unplugAction = state.reflow(
            currentDisplay: mainDisplay,
            windowFrame: evacuatedFrame,
            savedFrame: nil,
            isSimpleFullscreen: false,
            isNativeFullscreen: false,
            in: unpluggedTopology)

        XCTAssertTrue(state.isDisplaced, "missing home display marks the screen displaced")
        XCTAssertEqual(state.preferred?.display, external1.displayRef, "home display is preserved")
        XCTAssertEqual(state.preferred?.frame, originalFrame, "original large frame on external display is preserved")
        XCTAssertEqual(unplugAction, .applyWindowFrame(targetIndex: 0, frame: evacuatedFrame))

        // Archiving while unplugged must keep external1 and its original frame.
        let archived = state.archivedPlacement(
            liveDisplay: mainDisplay.displayRef,
            liveNonFullscreenFrame: evacuatedFrame,
            in: unpluggedTopology,
            isDisplayReconfigurationInFlight: false)
        XCTAssertEqual(archived.display, external1.displayRef)
        XCTAssertEqual(archived.frame, originalFrame)

        // Replug external1: screen automatically moves back to external1 at originalFrame.
        let repluggedTopology = DisplayTopology(displays: [mainDisplay, external1], main: mainDisplay)
        let replugAction = state.reflow(
            currentDisplay: mainDisplay,
            windowFrame: evacuatedFrame,
            savedFrame: nil,
            isSimpleFullscreen: false,
            isNativeFullscreen: false,
            in: repluggedTopology)

        XCTAssertFalse(state.isDisplaced, "returning to home display clears displacement")
        XCTAssertEqual(replugAction, .applyWindowFrame(targetIndex: 1, frame: originalFrame))
        XCTAssertEqual(state.preferred?.display, external1.displayRef)
        XCTAssertEqual(state.preferred?.frame, originalFrame)
    }

    // MARK: 2. Staggered multi-display dock unplug and replug

    func testStaggeredMultiDisplayDockUnplugAndReplug() {
        let frameM = CGRect(x: 50, y: 60, width: 1200, height: 800)
        let frameE1 = CGRect(x: 1650, y: 120, width: 2100, height: 1150)
        let frameE2 = CGRect(x: -1800, y: 80, width: 1600, height: 900)

        var screen1 = ScreenPlacementState()
        var screen2 = ScreenPlacementState()
        var screen3 = ScreenPlacementState()
        screen1.pin(to: mainDisplay, frame: frameM)
        screen2.pin(to: external1, frame: frameE1)
        screen3.pin(to: external2, frame: frameE2)

        // Step A: external1 drops first while external2 is still briefly online; AppKit moves
        // screen2 onto external2.
        let stepA = DisplayTopology(displays: [mainDisplay, external2], main: mainDisplay)
        _ = screen2.reflow(
            currentDisplay: external2, windowFrame: CGRect(x: -1900, y: 0, width: 1900, height: 1000),
            savedFrame: nil, isSimpleFullscreen: false, isNativeFullscreen: false, in: stepA)
        XCTAssertTrue(screen2.isDisplaced)
        XCTAssertEqual(screen2.preferred?.display.uuid, external1.uuid, "temporary landing on external2 must not overwrite external1")

        // Step B: external2 drops next; both screen2 and screen3 evacuate to mainDisplay.
        let stepB = DisplayTopology(displays: [mainDisplay], main: mainDisplay)
        let parked2 = CGRect(x: 0, y: 0, width: 1512, height: 950)
        let parked3 = CGRect(x: 20, y: 20, width: 1400, height: 880)
        _ = screen1.reflow(
            currentDisplay: mainDisplay, windowFrame: frameM, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false, in: stepB)
        _ = screen2.reflow(
            currentDisplay: mainDisplay, windowFrame: parked2, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false, in: stepB)
        _ = screen3.reflow(
            currentDisplay: mainDisplay, windowFrame: parked3, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false, in: stepB)

        XCTAssertFalse(screen1.isDisplaced)
        XCTAssertTrue(screen2.isDisplaced)
        XCTAssertTrue(screen3.isDisplaced)
        XCTAssertEqual(screen2.preferred?.display.uuid, external1.uuid)
        XCTAssertEqual(screen3.preferred?.display.uuid, external2.uuid)

        // Step C: dock reconnected — external2 wakes up first.
        let stepC = DisplayTopology(displays: [mainDisplay, external2], main: mainDisplay)
        let s2OnC = screen2.reflow(
            currentDisplay: mainDisplay, windowFrame: parked2, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false, in: stepC)
        let s3OnC = screen3.reflow(
            currentDisplay: mainDisplay, windowFrame: parked3, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false, in: stepC)

        XCTAssertTrue(screen2.isDisplaced, "screen2 stays displaced while waiting for external1")
        XCTAssertEqual(s2OnC, .applyWindowFrame(targetIndex: 0, frame: parked2))
        XCTAssertFalse(screen3.isDisplaced, "screen3 returns immediately once external2 wakes up")
        XCTAssertEqual(s3OnC, .applyWindowFrame(targetIndex: 1, frame: frameE2))

        // Step D: external1 wakes up next.
        let stepD = DisplayTopology(displays: [mainDisplay, external2, external1], main: mainDisplay)
        let s1OnD = screen1.reflow(
            currentDisplay: mainDisplay, windowFrame: frameM, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false, in: stepD)
        let s2OnD = screen2.reflow(
            currentDisplay: mainDisplay, windowFrame: parked2, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false, in: stepD)

        XCTAssertEqual(s1OnD, .applyWindowFrame(targetIndex: 0, frame: frameM))
        XCTAssertFalse(screen2.isDisplaced)
        XCTAssertEqual(s2OnD, .applyWindowFrame(targetIndex: 2, frame: frameE1))
    }

    // MARK: 3. Identical-model monitors (same localizedName, distinct UUIDs)

    func testIdenticalModelMonitorsDoNotImpersonateEachOtherOnUnplug() {
        let dellLeft = DisplayDescriptor(
            uuid: "UUID-DELL-1", name: "DELL U2723QE",
            frame: CGRect(x: -2560, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: -2560, y: 0, width: 2560, height: 1415))
        let dellRight = DisplayDescriptor(
            uuid: "UUID-DELL-2", name: "DELL U2723QE",
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1415))

        let frameLeft = CGRect(x: -2400, y: 100, width: 2000, height: 1200)
        let frameRight = CGRect(x: 1650, y: 100, width: 2000, height: 1200)

        var onLeft = ScreenPlacementState()
        var onRight = ScreenPlacementState()
        onLeft.pin(to: dellLeft, frame: frameLeft)
        onRight.pin(to: dellRight, frame: frameRight)

        // Unplug dellLeft while dellRight stays continuously connected.
        let afterUnplug = DisplayTopology(displays: [mainDisplay, dellRight], main: mainDisplay)
        let continuing: Set<String> = ["UUID-MAIN", "UUID-DELL-2"]
        let parkedOnMain = CGRect(x: 0, y: 0, width: 1512, height: 950)

        let leftUnplug = onLeft.reflow(
            currentDisplay: mainDisplay, windowFrame: parkedOnMain, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false,
            in: afterUnplug, excludingUUIDs: continuing)
        let rightUnplug = onRight.reflow(
            currentDisplay: dellRight, windowFrame: frameRight, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false,
            in: afterUnplug, excludingUUIDs: continuing)

        XCTAssertTrue(onLeft.isDisplaced, "unplugged DELL must not match its still-connected sibling by name")
        XCTAssertEqual(onLeft.preferred?.display.uuid, "UUID-DELL-1")
        XCTAssertEqual(leftUnplug, .applyWindowFrame(targetIndex: 0, frame: parkedOnMain))
        XCTAssertFalse(onRight.isDisplaced)
        XCTAssertEqual(rightUnplug, .applyWindowFrame(targetIndex: 1, frame: frameRight))

        // Replug dellLeft on the same port (same UUID).
        var copyForSameUUID = onLeft
        let replugSame = DisplayTopology(displays: [mainDisplay, dellRight, dellLeft], main: mainDisplay)
        let backSame = copyForSameUUID.reflow(
            currentDisplay: mainDisplay, windowFrame: parkedOnMain, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false,
            in: replugSame, excludingUUIDs: continuing)
        XCTAssertFalse(copyForSameUUID.isDisplaced)
        XCTAssertEqual(backSame, .applyWindowFrame(targetIndex: 2, frame: frameLeft))

        // Replug dellLeft on a different port that gave it a fresh UUID (UUID-DELL-3):
        // dellRight is excluded as a continuing sibling, so the newly added DELL matches cleanly.
        let dellRepluggedNewPort = DisplayDescriptor(
            uuid: "UUID-DELL-3", name: "DELL U2723QE",
            frame: CGRect(x: -2560, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: -2560, y: 0, width: 2560, height: 1415))
        let replugNewPort = DisplayTopology(displays: [mainDisplay, dellRight, dellRepluggedNewPort], main: mainDisplay)
        let backNewPort = onLeft.reflow(
            currentDisplay: mainDisplay, windowFrame: parkedOnMain, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false,
            in: replugNewPort, excludingUUIDs: continuing)
        XCTAssertFalse(onLeft.isDisplaced)
        XCTAssertEqual(backNewPort, .applyWindowFrame(targetIndex: 2, frame: frameLeft))
        XCTAssertEqual(onLeft.preferred?.display.uuid, "UUID-DELL-3")
    }

    // MARK: 4. Two screens sharing one external display

    func testMultipleScreensOnSameExternalDisplayBothReturnToOwnFrames() {
        let leftHalf = CGRect(x: 1520, y: 20, width: 1240, height: 1360)
        let rightHalf = CGRect(x: 2780, y: 20, width: 1240, height: 1360)
        var a = ScreenPlacementState()
        var b = ScreenPlacementState()
        a.pin(to: external1, frame: leftHalf)
        b.pin(to: external1, frame: rightHalf)

        let unplugged = DisplayTopology(displays: [mainDisplay], main: mainDisplay)
        _ = a.reflow(
            currentDisplay: mainDisplay, windowFrame: CGRect(x: 0, y: 0, width: 1240, height: 950),
            savedFrame: nil, isSimpleFullscreen: false, isNativeFullscreen: false, in: unplugged)
        _ = b.reflow(
            currentDisplay: mainDisplay, windowFrame: CGRect(x: 100, y: 0, width: 1240, height: 950),
            savedFrame: nil, isSimpleFullscreen: false, isNativeFullscreen: false, in: unplugged)
        XCTAssertTrue(a.isDisplaced)
        XCTAssertTrue(b.isDisplaced)

        let replugged = DisplayTopology(displays: [mainDisplay, external1], main: mainDisplay)
        let actionA = a.reflow(
            currentDisplay: mainDisplay, windowFrame: CGRect(x: 0, y: 0, width: 1240, height: 950),
            savedFrame: nil, isSimpleFullscreen: false, isNativeFullscreen: false, in: replugged)
        let actionB = b.reflow(
            currentDisplay: mainDisplay, windowFrame: CGRect(x: 100, y: 0, width: 1240, height: 950),
            savedFrame: nil, isSimpleFullscreen: false, isNativeFullscreen: false, in: replugged)

        XCTAssertEqual(actionA, .applyWindowFrame(targetIndex: 1, frame: leftHalf))
        XCTAssertEqual(actionB, .applyWindowFrame(targetIndex: 1, frame: rightHalf))
    }

    // MARK: 5. Display arrangement shift and resolution change

    func testRestoredFrameTranslatesWhenDisplayOriginShiftsAndScalesOnResolutionChange() {
        // Window sits 180pt from external1's left edge and 100pt from bottom.
        let frameOnRight = CGRect(x: 1692, y: 100, width: 2000, height: 1200)
        // Monitor reconnected arranged to the LEFT of mainDisplay (origin moved from +1512 to -2560).
        let shiftedLeft = DisplayDescriptor(
            uuid: external1.uuid, name: external1.name,
            frame: CGRect(x: -2560, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: -2560, y: 0, width: 2560, height: 1415))
        let translated = DisplayPlacement.restoredFrame(frameOnRight, from: external1.frame, into: shiftedLeft)
        XCTAssertEqual(translated, CGRect(x: -2380, y: 100, width: 2000, height: 1200),
                       "offset within the monitor is preserved instead of slamming against the right edge")

        // Monitor reconnected at a smaller scaled resolution (1920x1080).
        let smallerRes = DisplayDescriptor(
            uuid: external1.uuid, name: external1.name,
            frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1055))
        let scaled = DisplayPlacement.restoredFrame(frameOnRight, from: external1.frame, into: smallerRes)
        XCTAssertTrue(smallerRes.visibleFrame.contains(scaled))
        XCTAssertEqual(scaled.width, 1920)
        XCTAssertEqual(scaled.height, 1055)
    }

    // MARK: 6. Non-native fullscreen across unplug and replug

    func testSimpleFullscreenPreservesExternalRestoreFrameAcrossUnplugAndReplug() {
        let externalRestore = CGRect(x: 1700, y: 120, width: 2000, height: 1180)
        var state = ScreenPlacementState()
        state.pin(to: external1, frame: externalRestore)

        let unplugged = DisplayTopology(displays: [mainDisplay], main: mainDisplay)
        let unplugAction = state.reflow(
            currentDisplay: mainDisplay,
            windowFrame: mainDisplay.frame,
            savedFrame: externalRestore,
            isSimpleFullscreen: true,
            isNativeFullscreen: false,
            in: unplugged)
        guard case .applySimpleFullscreen(let fallbackIdx, let fallbackRestore, let fallbackFull) = unplugAction else {
            return XCTFail("expected applySimpleFullscreen on fallback display, got \(unplugAction)")
        }
        XCTAssertEqual(fallbackIdx, 0)
        XCTAssertTrue(mainDisplay.visibleFrame.contains(fallbackRestore),
                      "leaving fullscreen while unplugged must land inside the fallback display")
        XCTAssertEqual(fallbackFull, mainDisplay.frame)
        XCTAssertTrue(state.isDisplaced)
        XCTAssertEqual(state.preferred?.frame, externalRestore,
                       "shrinking fallback savedFrame must not erase external1's restore frame")

        // Replug while still fullscreen: fills external1 and restores external1's savedFrame.
        var stillFullscreen = state
        let replugged = DisplayTopology(displays: [mainDisplay, external1], main: mainDisplay)
        let replugFull = stillFullscreen.reflow(
            currentDisplay: mainDisplay,
            windowFrame: mainDisplay.frame,
            savedFrame: fallbackRestore,
            isSimpleFullscreen: true,
            isNativeFullscreen: false,
            in: replugged)
        XCTAssertEqual(replugFull, .applySimpleFullscreen(
            targetIndex: 1, restoreFrame: externalRestore, fullscreenFrame: external1.frame))
        XCTAssertFalse(stillFullscreen.isDisplaced)

        // Alternative: user exited fullscreen while unplugged, then replugged external1.
        var exitedWhileUnplugged = state
        let replugWindowed = exitedWhileUnplugged.reflow(
            currentDisplay: mainDisplay,
            windowFrame: fallbackRestore,
            savedFrame: nil,
            isSimpleFullscreen: false,
            isNativeFullscreen: false,
            in: replugged)
        XCTAssertEqual(replugWindowed, .applyWindowFrame(targetIndex: 1, frame: externalRestore))
        XCTAssertFalse(exitedWhileUnplugged.isDisplaced)
    }

    // MARK: 7. User move vs. evacuation and mid-replug AppKit moves

    func testUserMoveUpdatesPreferredOnlyWhenHomeDisplayIsStillConnected() {
        let externalFrame = CGRect(x: 1700, y: 100, width: 2000, height: 1200)
        let both = DisplayTopology(displays: [mainDisplay, external1], main: mainDisplay)
        let onlyMain = DisplayTopology(displays: [mainDisplay], main: mainDisplay)

        // Case A: Both displays connected, user intentionally drags window from external1 to mainDisplay.
        var intentional = ScreenPlacementState()
        intentional.pin(to: external1, frame: externalFrame)
        let mainFrame = CGRect(x: 100, y: 80, width: 1100, height: 700)
        intentional.recordUserGeometryChange(
            currentDisplay: mainDisplay,
            currentNonFullscreenFrame: mainFrame,
            in: both,
            isDisplayReconfigurationInFlight: false)
        XCTAssertFalse(intentional.isDisplaced)
        XCTAssertEqual(intentional.preferred?.display, mainDisplay.displayRef)
        XCTAssertEqual(intentional.preferred?.frame, mainFrame)

        // Case B: external1 disconnects -> windowDidMove fires with mainDisplay.
        var evacuated = ScreenPlacementState()
        evacuated.pin(to: external1, frame: externalFrame)
        evacuated.recordUserGeometryChange(
            currentDisplay: mainDisplay,
            currentNonFullscreenFrame: mainFrame,
            in: onlyMain,
            isDisplayReconfigurationInFlight: false)
        XCTAssertTrue(evacuated.isDisplaced)
        XCTAssertEqual(evacuated.preferred?.display, external1.displayRef)
        XCTAssertEqual(evacuated.preferred?.frame, externalFrame)

        // Case C: While displaced, user resizes on mainDisplay -> preferred stays external1.
        let resizedOnMain = CGRect(x: 20, y: 20, width: 900, height: 600)
        evacuated.recordUserGeometryChange(
            currentDisplay: mainDisplay,
            currentNonFullscreenFrame: resizedOnMain,
            in: onlyMain,
            isDisplayReconfigurationInFlight: false)
        XCTAssertEqual(evacuated.preferred?.display, external1.displayRef)
        XCTAssertEqual(evacuated.preferred?.frame, externalFrame)

        // Case D: external1 replugs and AppKit posts windowDidMove with a shrunk frame *before*
        // reflowScreens runs -> isDisplaced still guards preferred from being clobbered.
        let shrunkOnExt = CGRect(x: 1600, y: 50, width: 900, height: 600)
        evacuated.recordUserGeometryChange(
            currentDisplay: external1,
            currentNonFullscreenFrame: shrunkOnExt,
            in: both,
            isDisplayReconfigurationInFlight: true)
        XCTAssertTrue(evacuated.isDisplaced)
        XCTAssertEqual(evacuated.preferred?.frame, externalFrame)

        // Then reflowScreens runs and restores the full externalFrame.
        let returnAction = evacuated.reflow(
            currentDisplay: external1,
            windowFrame: shrunkOnExt,
            savedFrame: nil,
            isSimpleFullscreen: false,
            isNativeFullscreen: false,
            in: both)
        XCTAssertEqual(returnAction, .applyWindowFrame(targetIndex: 1, frame: externalFrame))
        XCTAssertFalse(evacuated.isDisplaced)

        // Case E: Explicit pin while displaced reassigns home display and clears isDisplaced.
        var reassigned = ScreenPlacementState()
        reassigned.pin(to: external1, frame: externalFrame)
        _ = reassigned.reflow(
            currentDisplay: mainDisplay, windowFrame: mainFrame, savedFrame: nil,
            isSimpleFullscreen: false, isNativeFullscreen: false, in: onlyMain)
        XCTAssertTrue(reassigned.isDisplaced)
        reassigned.pin(to: mainDisplay, frame: mainFrame)
        XCTAssertFalse(reassigned.isDisplaced)
        XCTAssertEqual(reassigned.preferred?.display, mainDisplay.displayRef)
    }

    // MARK: 8. End-to-end integration tests with real AppSession, MainWindowController, and SessionStore

    /// Split `NSScreen.main.visibleFrame` into two non-overlapping simulated displays so real
    /// `NSWindow.setFrame` calls stay strictly inside the physical display's visible area.
    private func simulatedDisplayPair() throws -> (DisplayDescriptor, DisplayDescriptor) {
        let host = try XCTUnwrap(NSScreen.main?.visibleFrame)
        let halfW = floor(host.width / 2)
        let leftRect = CGRect(x: host.minX, y: host.minY, width: halfW, height: host.height)
        let rightRect = CGRect(x: host.minX + halfW, y: host.minY, width: host.width - halfW, height: host.height)
        let displayA = DisplayDescriptor(
            uuid: "SIM-DISPLAY-A-\(UUID().uuidString)",
            name: "Simulated Main",
            frame: leftRect,
            visibleFrame: leftRect)
        let displayB = DisplayDescriptor(
            uuid: "SIM-DISPLAY-B-\(UUID().uuidString)",
            name: "Simulated External",
            frame: rightRect,
            visibleFrame: rightRect)
        return (displayA, displayB)
    }

    func testLiveSessionUnplugPreservesArchiveAndReplugReturnsWindowToExternalDisplay() throws {
        let app = try self.app
        let session = try XCTUnwrap(app.session)
        let primary = try XCTUnwrap(app.screens.primary)
        let (displayA, displayB) = try simulatedDisplayPair()

        var connected = [displayA, displayB]
        session.displayTopologyOverride = { DisplayTopology(displays: connected, main: displayA) }
        session.syncDisplayBaseline()
        let second = app.newScreen(on: NSScreen.main)
        spin()
        defer {
            session.displayTopologyOverride = nil
            session.syncDisplayBaseline()
            if app.controllers.contains(where: { $0 === second }) { app.closeScreen(second) }
            primary.window?.makeKeyAndOrderFront(nil)
            spin()
        }

        // Start Screen 2 cleanly inside Display A, then move it explicitly onto Display B.
        second.move(to: displayA)
        second.move(to: displayB)
        let frameOnB = try XCTUnwrap(second.window?.frame)
        XCTAssertTrue(displayB.visibleFrame.insetBy(dx: -1, dy: -1).contains(frameOnB),
                      "precondition: Screen 2 sits on Display B (\(frameOnB) / \(displayB.visibleFrame))")
        XCTAssertEqual(second.placementState.preferred?.display.uuid, displayB.uuid)
        XCTAssertFalse(second.placementState.isDisplaced)

        // Unplug Display B -> reflow moves Screen 2 onto Display A while remembering Display B.
        connected = [displayA]
        session.reflowScreens()
        let parkedFrame = try XCTUnwrap(second.window?.frame)
        XCTAssertTrue(displayA.visibleFrame.insetBy(dx: -1, dy: -1).contains(parkedFrame),
                      "while unplugged Screen 2 must fit inside Display A (\(parkedFrame) / \(displayA.visibleFrame))")
        XCTAssertTrue(second.placementState.isDisplaced)
        XCTAssertEqual(second.placementState.preferred?.display.uuid, displayB.uuid)
        XCTAssertEqual(second.placementState.preferred?.frame, frameOnB)

        // Saving to state.json while unplugged must keep Display B and frameOnB intact.
        let snapshot = second.windowState()
        XCTAssertEqual(snapshot.display?.uuid, displayB.uuid)
        XCTAssertEqual(snapshot.frame, frameOnB)

        let url = try tempStateURL()
        let registry = ScreenRegistry()
        registries.append(registry)
        let store = SessionStore(screens: registry, url: url)
        store.snapshotOverride = { PersistedState(windows: [snapshot], keyWindowID: snapshot.id) }
        store.saveNow()
        let reloaded = try XCTUnwrap(store.load())
        XCTAssertEqual(reloaded.windows.first?.display?.uuid, displayB.uuid)
        XCTAssertEqual(reloaded.windows.first?.frame, frameOnB)

        // Replug Display B -> reflow automatically returns Screen 2 to frameOnB.
        connected = [displayA, displayB]
        session.reflowScreens()
        let returnedFrame = try XCTUnwrap(second.window?.frame)
        XCTAssertFalse(second.placementState.isDisplaced)
        XCTAssertEqual(returnedFrame, frameOnB, "reconnecting Display B must return Screen 2 to its exact original frame")
    }

    func testRestoredScreenLaunchedWhileUnpluggedReturnsWhenDisplayConnects() throws {
        let app = try self.app
        let session = try XCTUnwrap(app.session)
        let primary = try XCTUnwrap(app.screens.primary)
        let (displayA, displayB) = try simulatedDisplayPair()

        // Launch with only Display A connected; archive says this screen belongs on Display B.
        var connected = [displayA]
        session.displayTopologyOverride = { DisplayTopology(displays: connected, main: displayA) }
        session.syncDisplayBaseline()

        let archivedFrame = CGRect(
            x: displayB.visibleFrame.minX + 12,
            y: displayB.visibleFrame.minY + 12,
            width: min(360, displayB.visibleFrame.width - 24),
            height: min(260, displayB.visibleFrame.height - 24))
        let surface = primary.newSurface(workingDirectory: nil)
        let archivedWindow = WindowState(
            layouts: [.scrolling(ScrollingStrip(pane: surface, widthFactor: 0.5))],
            floatings: [[]],
            activeIndex: 0,
            display: displayB.displayRef,
            frame: archivedFrame)
        let data = try JSONEncoder().encode(PersistedState(windows: [archivedWindow], keyWindowID: archivedWindow.id))
        let decoded = try XCTUnwrap(SessionStore.decode(data))

        let restored = app.restoreSession(from: decoded)
        spin()
        defer {
            session.displayTopologyOverride = nil
            session.syncDisplayBaseline()
            for controller in restored where app.controllers.contains(where: { $0 === controller }) {
                app.closeScreen(controller)
            }
            primary.window?.makeKeyAndOrderFront(nil)
            spin()
        }

        let controller = try XCTUnwrap(restored.first)
        let initialFrame = try XCTUnwrap(controller.window?.frame)
        XCTAssertTrue(displayA.visibleFrame.insetBy(dx: -1, dy: -1).contains(initialFrame),
                      "missing Display B at launch falls back onto Display A")
        XCTAssertTrue(controller.placementState.isDisplaced)
        XCTAssertEqual(controller.placementState.preferred?.display.uuid, displayB.uuid)

        // Plug Display B in later -> restored screen automatically moves to Display B.
        connected = [displayA, displayB]
        session.reflowScreens()
        let returnedFrame = try XCTUnwrap(controller.window?.frame)
        XCTAssertFalse(controller.placementState.isDisplaced)
        XCTAssertEqual(returnedFrame, archivedFrame)
    }

    func testNewScreenOpenedWhileUnpluggedStaysOnMainWhenExternalReconnects() throws {
        let app = try self.app
        let session = try XCTUnwrap(app.session)
        let primary = try XCTUnwrap(app.screens.primary)
        let (displayA, displayB) = try simulatedDisplayPair()

        var connected = [displayA, displayB]
        session.displayTopologyOverride = { DisplayTopology(displays: connected, main: displayA) }
        session.syncDisplayBaseline()

        let onB = app.newScreen(on: NSScreen.main)
        spin()
        var openedWhileUnplugged: MainWindowController?
        defer {
            session.displayTopologyOverride = nil
            session.syncDisplayBaseline()
            for controller in [onB, openedWhileUnplugged].compactMap({ $0 })
            where app.controllers.contains(where: { $0 === controller }) {
                app.closeScreen(controller)
            }
            primary.window?.makeKeyAndOrderFront(nil)
            spin()
        }

        onB.move(to: displayA)
        onB.move(to: displayB)
        let frameOnB = try XCTUnwrap(onB.window?.frame)

        // Unplug Display B, then open a new screen on Display A.
        connected = [displayA]
        session.reflowScreens()
        let created = app.newScreen(on: NSScreen.main)
        openedWhileUnplugged = created
        spin()
        created.move(to: displayA)
        XCTAssertEqual(created.placementState.preferred?.display.uuid, displayA.uuid)
        XCTAssertFalse(created.placementState.isDisplaced)

        // Replug Display B: only `onB` moves back to Display B; `created` stays on Display A.
        connected = [displayA, displayB]
        session.reflowScreens()
        XCTAssertEqual(onB.window?.frame, frameOnB)
        XCTAssertFalse(onB.placementState.isDisplaced)
        XCTAssertEqual(created.placementState.preferred?.display.uuid, displayA.uuid)
        XCTAssertTrue(displayA.visibleFrame.insetBy(dx: -1, dy: -1).contains(try XCTUnwrap(created.window?.frame)))
    }

    func testExplicitMoveWhileDisplacedReassignsHomeDisplay() throws {
        let app = try self.app
        let session = try XCTUnwrap(app.session)
        let primary = try XCTUnwrap(app.screens.primary)
        let (displayA, displayB) = try simulatedDisplayPair()

        var connected = [displayA, displayB]
        session.displayTopologyOverride = { DisplayTopology(displays: connected, main: displayA) }
        session.syncDisplayBaseline()
        let second = app.newScreen(on: NSScreen.main)
        spin()
        defer {
            session.displayTopologyOverride = nil
            session.syncDisplayBaseline()
            if app.controllers.contains(where: { $0 === second }) { app.closeScreen(second) }
            primary.window?.makeKeyAndOrderFront(nil)
            spin()
        }

        second.move(to: displayA)
        second.move(to: displayB)
        connected = [displayA]
        session.reflowScreens()
        XCTAssertTrue(second.placementState.isDisplaced)

        // Explicitly pin Screen 2 onto Display A while Display B is unplugged.
        second.move(to: displayA)
        XCTAssertFalse(second.placementState.isDisplaced)
        XCTAssertEqual(second.placementState.preferred?.display.uuid, displayA.uuid)
        let pinnedFrameOnA = try XCTUnwrap(second.window?.frame)

        // Replug Display B: Screen 2 must stay on Display A because the user explicitly moved it there.
        connected = [displayA, displayB]
        session.reflowScreens()
        XCTAssertEqual(second.window?.frame, pinnedFrameOnA)
        XCTAssertEqual(second.placementState.preferred?.display.uuid, displayA.uuid)
    }

    // MARK: 9. Per-display remembered visibleColumns

    func testDisplayColumnPreferencesMatchesUUIDFirstThenNameFallback() throws {
        var prefs = DisplayColumnPreferences()
        let laptop = DisplayRef(uuid: "UUID-LAPTOP", name: "Built-in Retina Display")
        let ultrawide = DisplayRef(uuid: "UUID-WIDE-1", name: "LG UltraWide")
        let ultrawideOtherPort = DisplayRef(uuid: "UUID-WIDE-2", name: "LG UltraWide")
        let dellLeft = DisplayRef(uuid: "UUID-DELL-1", name: "DELL U2723QE")
        let dellRight = DisplayRef(uuid: "UUID-DELL-2", name: "DELL U2723QE")

        XCTAssertNil(prefs.columns(for: laptop))
        XCTAssertTrue(prefs.record(columns: 2, for: laptop))
        XCTAssertTrue(prefs.record(columns: 3, for: ultrawide))
        XCTAssertEqual(prefs.columns(for: laptop), 2)
        XCTAssertEqual(prefs.columns(for: ultrawide), 3)

        // Same monitor plugged into a different port (new UUID, same localizedName) falls back to name.
        XCTAssertEqual(prefs.columns(for: ultrawideOtherPort), 3)

        // seedIfUnset must not clobber an existing preference (by UUID or name fallback).
        XCTAssertFalse(prefs.seedIfUnset(columns: 4, for: ultrawide))
        XCTAssertFalse(prefs.seedIfUnset(columns: 2, for: ultrawideOtherPort))
        XCTAssertEqual(prefs.columns(for: ultrawide), 3)

        // Two identical-model displays with distinct UUIDs keep independent column counts.
        XCTAssertTrue(prefs.record(columns: 2, for: dellLeft))
        XCTAssertTrue(prefs.record(columns: 4, for: dellRight))
        XCTAssertEqual(prefs.columns(for: dellLeft), 2)
        XCTAssertEqual(prefs.columns(for: dellRight), 4)

        // Out-of-range values clamp to 1...6.
        XCTAssertTrue(prefs.record(columns: 9, for: ultrawide))
        XCTAssertEqual(prefs.columns(for: ultrawide), 6)
        XCTAssertTrue(prefs.record(columns: 0, for: ultrawide))
        XCTAssertEqual(prefs.columns(for: ultrawide), 1)
        XCTAssertTrue(prefs.record(columns: 3, for: ultrawide))

        // Codable round-trip and mergeArchived.
        let encoded = try JSONEncoder().encode(prefs.entries)
        let decoded = try JSONDecoder().decode([DisplayColumnPreference].self, from: encoded)
        var merged = DisplayColumnPreferences()
        merged.record(columns: 5, for: DisplayRef(uuid: "UUID-LOCAL-ONLY", name: "Local"))
        merged.mergeArchived(decoded)
        XCTAssertEqual(merged.columns(for: laptop), 2)
        XCTAssertEqual(merged.columns(for: ultrawide), 3)
        XCTAssertEqual(merged.columns(for: dellLeft), 2)
        XCTAssertEqual(merged.columns(for: dellRight), 4)
        XCTAssertEqual(merged.columns(for: DisplayRef(uuid: "UUID-LOCAL-ONLY", name: "Local")), 5)
    }

    func testUnplugAndReplugAutomaticallySwitchesVisibleColumnsPerDisplay() throws {
        let app = try self.app
        let session = try XCTUnwrap(app.session)
        let primary = try XCTUnwrap(app.screens.primary)
        let (displayA, displayB) = try simulatedDisplayPair()

        let previousDisplayColumns = session.displayColumns
        let previousDefaultColumns = UserDefaults.standard.object(forKey: "quickterm.visibleColumns")
        var connected = [displayA, displayB]
        session.displayTopologyOverride = { DisplayTopology(displays: connected, main: displayA) }
        session.displayColumns = DisplayColumnPreferences()
        session.syncDisplayBaseline()

        let second = app.newScreen(on: NSScreen.main)
        spin()
        defer {
            session.displayTopologyOverride = nil
            session.displayColumns = previousDisplayColumns
            if let previousDefaultColumns {
                UserDefaults.standard.set(previousDefaultColumns, forKey: "quickterm.visibleColumns")
            } else {
                UserDefaults.standard.removeObject(forKey: "quickterm.visibleColumns")
            }
            session.syncDisplayBaseline()
            if app.controllers.contains(where: { $0 === second }) { app.closeScreen(second) }
            primary.window?.makeKeyAndOrderFront(nil)
            spin()
        }

        // Start on Display A (laptop) at 2 columns, then move to Display B (ultrawide) and set 3.
        second.move(to: displayA)
        second.setVisibleColumns(2)
        second.move(to: displayB)
        second.setVisibleColumns(3)
        XCTAssertEqual(second.visibleColumns, 3)
        XCTAssertEqual(session.displayVisibleColumns(for: displayA.displayRef), 2)
        XCTAssertEqual(session.displayVisibleColumns(for: displayB.displayRef), 3)

        // Unplug Display B -> Screen evacuates onto Display A and automatically switches to 2 columns.
        connected = [displayA]
        session.reflowScreens()
        XCTAssertTrue(second.placementState.isDisplaced)
        XCTAssertEqual(second.visibleColumns, 2,
                       "evacuating onto laptop display must switch to laptop's remembered 2 columns")
        XCTAssertEqual(second.model.visibleColumnsDisplay, 2)
        if case .scrolling(let strip) = second.model.layout {
            XCTAssertEqual(strip.columns.first?.widthFactor ?? 0,
                           ScrollingStrip.factor(forVisibleColumns: 2), accuracy: 0.001)
        }

        // Changing columns while displaced on Display A updates Display A only, never Display B.
        second.setVisibleColumns(1)
        XCTAssertEqual(session.displayVisibleColumns(for: displayA.displayRef), 1)
        XCTAssertEqual(session.displayVisibleColumns(for: displayB.displayRef), 3)

        // Replug Display B -> Screen returns to Display B and automatically restores 3 columns.
        connected = [displayA, displayB]
        session.reflowScreens()
        XCTAssertFalse(second.placementState.isDisplaced)
        XCTAssertEqual(second.visibleColumns, 3,
                       "returning to ultrawide display must restore its remembered 3 columns")
        XCTAssertEqual(second.model.visibleColumnsDisplay, 3)
        if case .scrolling(let strip) = second.model.layout {
            XCTAssertEqual(strip.columns.first?.widthFactor ?? 0,
                           ScrollingStrip.factor(forVisibleColumns: 3), accuracy: 0.001)
        }

        // Unplug again -> automatically switches to Display A's latest 1-column preference.
        connected = [displayA]
        session.reflowScreens()
        XCTAssertEqual(second.visibleColumns, 1)
    }

    func testMovingScreenAndDisplacedRestoreAdoptTargetDisplayVisibleColumns() throws {
        let app = try self.app
        let session = try XCTUnwrap(app.session)
        let primary = try XCTUnwrap(app.screens.primary)
        let (displayA, displayB) = try simulatedDisplayPair()

        let previousDisplayColumns = session.displayColumns
        let previousDefaultColumns = UserDefaults.standard.object(forKey: "quickterm.visibleColumns")
        var connected = [displayA, displayB]
        session.displayTopologyOverride = { DisplayTopology(displays: connected, main: displayA) }
        session.displayColumns = DisplayColumnPreferences()
        session.syncDisplayBaseline()

        let second = app.newScreen(on: NSScreen.main)
        spin()
        var restoredControllers: [MainWindowController] = []
        defer {
            session.displayTopologyOverride = nil
            session.displayColumns = previousDisplayColumns
            if let previousDefaultColumns {
                UserDefaults.standard.set(previousDefaultColumns, forKey: "quickterm.visibleColumns")
            } else {
                UserDefaults.standard.removeObject(forKey: "quickterm.visibleColumns")
            }
            session.syncDisplayBaseline()
            for controller in [second] + restoredControllers
            where app.controllers.contains(where: { $0 === controller }) {
                app.closeScreen(controller)
            }
            primary.window?.makeKeyAndOrderFront(nil)
            spin()
        }

        // Record Display A = 2 and Display B = 3.
        second.move(to: displayA)
        second.setVisibleColumns(2)
        second.move(to: displayB)
        second.setVisibleColumns(3)

        // Moving explicitly between displays switches visibleColumns automatically in both directions.
        second.move(to: displayA)
        XCTAssertEqual(second.visibleColumns, 2)
        second.move(to: displayB)
        XCTAssertEqual(second.visibleColumns, 3)

        // Unplug Display B -> screen evacuates to Display A (2 cols), yet archiving preserves
        // Display B's home visibleColumns (3) and PersistedState carries both display preferences.
        connected = [displayA]
        session.reflowScreens()
        XCTAssertEqual(second.visibleColumns, 2)

        let snapshot = second.windowState()
        XCTAssertEqual(snapshot.display?.uuid, displayB.uuid)
        XCTAssertEqual(snapshot.visibleColumns, 3)

        let url = try tempStateURL()
        let registry = ScreenRegistry()
        registries.append(registry)
        let store = SessionStore(screens: registry, url: url)
        store.snapshotOverride = {
            PersistedState(
                windows: [snapshot],
                keyWindowID: snapshot.id,
                displayVisibleColumns: session.displayColumns.entries)
        }
        store.saveNow()

        // Simulate a fresh launch while Display B is still unplugged (clear in-memory prefs first).
        let reloaded = try XCTUnwrap(store.load())
        XCTAssertEqual(reloaded.displayVisibleColumns?.count, 2)
        session.displayColumns = DisplayColumnPreferences()

        restoredControllers = app.restoreSession(from: reloaded)
        spin()
        let restored = try XCTUnwrap(restoredControllers.first)
        XCTAssertTrue(restored.placementState.isDisplaced)
        XCTAssertEqual(restored.visibleColumns, 2,
                       "restoring displaced onto Display A must immediately use Display A's 2 columns")

        // Plug Display B in later -> returns to Display B and restores 3 columns automatically.
        connected = [displayA, displayB]
        session.reflowScreens()
        XCTAssertFalse(restored.placementState.isDisplaced)
        XCTAssertEqual(restored.visibleColumns, 3)
    }
}
