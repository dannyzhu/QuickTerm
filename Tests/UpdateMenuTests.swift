import AppKit
import CoreServices
import XCTest
@testable import QuickTerm

/// The menu item, its validation without an updater, and the quit confirmation standing aside for
/// a relaunch.
@MainActor
final class UpdateMenuTests: XCTestCase {
    func testShouldConfirmQuitStandsAsideForARelaunch() {
        XCTAssertTrue(AppDelegate.shouldConfirmQuit(openPaneCount: 3, relaunchRequested: false))
        XCTAssertFalse(AppDelegate.shouldConfirmQuit(openPaneCount: 3, relaunchRequested: true))
        XCTAssertFalse(AppDelegate.shouldConfirmQuit(openPaneCount: 0, relaunchRequested: false))
        XCTAssertTrue(AppDelegate.shouldConfirmQuit(openPaneCount: 5, relaunchRequested: false,
                                                    systemTermination: true),
                      "system shutdown/restart confirms by default (`confirm-system-quit = true`)")
        XCTAssertFalse(AppDelegate.shouldConfirmQuit(openPaneCount: 5, relaunchRequested: false,
                                                     systemTermination: true, confirmSystemQuit: false))
        XCTAssertTrue(AppDelegate.shouldConfirmQuit(openPaneCount: 5, relaunchRequested: false,
                                                    systemTermination: false, confirmSystemQuit: false),
                      "manual Cmd+Q still confirms even when `confirm-system-quit = false`")
    }

    func testSystemTerminationRespectsConfirmSystemQuitSetting() {
        let systemReasons: [OSType] = [
            OSType(kAEShutDown),
            OSType(kAERestart),
            OSType(kAELogOut),
            OSType(kAEReallyLogOut),
            OSType(kAEQuitAll),
        ]
        for reason in systemReasons {
            for descriptor in [NSAppleEventDescriptor(enumCode: reason),
                               NSAppleEventDescriptor(typeCode: reason)] {
                let event = NSAppleEventDescriptor.appleEvent(
                    withEventClass: AEEventClass(kCoreEventClass),
                    eventID: AEEventID(kAEQuitApplication),
                    targetDescriptor: nil,
                    returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID))
                event.setParam(descriptor, forKeyword: AEKeyword(kAEQuitReason))
                let isSystem = AppDelegate.isSystemTerminationEvent(event)
                XCTAssertTrue(isSystem, "system quit reason \(reason) must be detected")
                XCTAssertTrue(AppDelegate.shouldConfirmQuit(
                    openPaneCount: 5, relaunchRequested: false,
                    systemTermination: isSystem, confirmSystemQuit: true),
                    "default `confirm-system-quit = true` still confirms on system termination")
                XCTAssertFalse(AppDelegate.shouldConfirmQuit(
                    openPaneCount: 5, relaunchRequested: false,
                    systemTermination: isSystem, confirmSystemQuit: false),
                    "`confirm-system-quit = false` skips the modal alert on system termination")
            }
        }

        // Interactive quits (nil event, bare kAEQuitApplication with no reason, non-quit event,
        // or an unknown reason) still confirm when panes are open even with confirmSystemQuit off.
        XCTAssertFalse(AppDelegate.isSystemTerminationEvent(nil))
        let bareQuit = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEQuitApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        XCTAssertFalse(AppDelegate.isSystemTerminationEvent(bareQuit))
        XCTAssertTrue(AppDelegate.shouldConfirmQuit(
            openPaneCount: 3, relaunchRequested: false,
            systemTermination: AppDelegate.isSystemTerminationEvent(bareQuit),
            confirmSystemQuit: false))

        let reopen = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEReopenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        reopen.setParam(NSAppleEventDescriptor(enumCode: OSType(kAERestart)),
                        forKeyword: AEKeyword(kAEQuitReason))
        XCTAssertFalse(AppDelegate.isSystemTerminationEvent(reopen))

        let unknownReason = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEQuitApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        unknownReason.setParam(NSAppleEventDescriptor(enumCode: OSType(0x756E6B6E)),
                               forKeyword: AEKeyword(kAEQuitReason))
        XCTAssertFalse(AppDelegate.isSystemTerminationEvent(unknownReason))
    }

    func testTheAppMenuCarriesCheckForUpdatesAfterAbout() throws {
        let appMenu = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu)
        let titles = appMenu.items.map(\.title)
        let about = try XCTUnwrap(titles.firstIndex(of: L("menu.app.about")))
        XCTAssertEqual(titles[about + 1], L("menu.app.check-updates"))
        let item = appMenu.items[about + 1]
        XCTAssertEqual(item.action, #selector(AppDelegate.checkForUpdates(_:)))
        XCTAssertTrue(item.target === NSApp.delegate)
    }

    func testTheItemIsDisabledWithoutAnUpdater() throws {
        let delegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let item = NSMenuItem(title: "x", action: #selector(AppDelegate.checkForUpdates(_:)), keyEquivalent: "")
        XCTAssertFalse(delegate.validateMenuItem(item), "the test host has no Sparkle updater")
        // Calling it anyway is harmless.
        delegate.checkForUpdates(nil)
        XCTAssertTrue(delegate.session.updates.viewModel.state.isIdle)
    }
}
