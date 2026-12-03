import Cocoa
import XCTest
@testable import Dictator

final class HotkeyTests: XCTestCase {
    func testStartupWithoutPermissionRecoversThroughRefresh() {
        let source = EventSource()
        source.isAuthorized = false
        var transitions: [String] = []
        var installed: [Bool] = []
        let hotkey = Hotkey(onPress: { transitions.append("press") },
                            onRelease: { transitions.append("release") }, source: source)
        hotkey.onInstallStatus = { ok, _ in installed.append(ok) }
        hotkey.start()
        hotkey.refresh()
        XCTAssertFalse(hotkey.isInstalled)
        XCTAssertEqual(source.installCount, 0)
        XCTAssertEqual(installed, [false])

        source.isAuthorized = true
        hotkey.refresh()
        source.emit(flags: HotkeyOption.rightOption.modifierMask)
        source.emit(flags: 0)
        XCTAssertTrue(hotkey.isInstalled)
        XCTAssertEqual(installed, [false, true])
        XCTAssertEqual(transitions, ["press", "release"])
    }

    func testFailedTapInstallationRetriesAndRepeatedStartDoesNotDuplicateTap() {
        let source = EventSource()
        source.installSucceeds = false
        let hotkey = Hotkey(onPress: {}, onRelease: {}, source: source)
        hotkey.start()
        XCTAssertFalse(hotkey.isInstalled)
        source.installSucceeds = true
        hotkey.refresh()
        hotkey.start()
        hotkey.refresh()
        XCTAssertTrue(hotkey.isInstalled)
        XCTAssertEqual(source.installCount, 2)
    }

    func testStopBalancesPressAndOldTapCannotAffectRestart() {
        let source = EventSource()
        var transitions: [String] = []
        let hotkey = Hotkey(onPress: { transitions.append("press") },
                            onRelease: { transitions.append("release") }, source: source)
        hotkey.start()
        source.emit(flags: HotkeyOption.rightOption.modifierMask)
        let staleCallback = source.handler
        hotkey.stop()
        hotkey.stop()
        hotkey.refresh()
        XCTAssertFalse(hotkey.isInstalled)
        XCTAssertEqual(source.installCount, 1)
        XCTAssertEqual(transitions, ["press", "release"])

        source.currentFlags = []
        hotkey.start()
        let oldEvent = CGEvent(source: nil)!
        oldEvent.flags = CGEventFlags(rawValue: UInt64(HotkeyOption.rightOption.modifierMask))
        staleCallback?(.flagsChanged, oldEvent)
        XCTAssertEqual(transitions, ["press", "release"])
        source.emit(flags: HotkeyOption.rightOption.modifierMask)
        source.emit(flags: 0)
        XCTAssertEqual(transitions, ["press", "release", "press", "release"])
    }

    func testPermissionLossReleasesAndRegrantRequiresFreshPress() {
        let source = EventSource()
        var transitions: [String] = []
        let hotkey = Hotkey(onPress: { transitions.append("press") },
                            onRelease: { transitions.append("release") }, source: source)
        hotkey.start()
        source.emit(flags: HotkeyOption.rightOption.modifierMask)
        source.isAuthorized = false
        hotkey.refresh()
        hotkey.refresh()
        XCTAssertEqual(transitions, ["press", "release"])

        source.isAuthorized = true
        hotkey.refresh()
        source.emit(flags: HotkeyOption.rightOption.modifierMask | 0x20000)
        XCTAssertEqual(transitions, ["press", "release"])
        source.emit(flags: 0)
        source.emit(flags: HotkeyOption.rightOption.modifierMask)
        source.emit(flags: 0)
        XCTAssertEqual(transitions, ["press", "release", "press", "release"])
    }

    func testDisabledTapReconcilesReleaseMissedDuringInterruption() {
        for interruption in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            let source = EventSource()
            var transitions: [String] = []
            let hotkey = Hotkey(onPress: { transitions.append("press") },
                                onRelease: { transitions.append("release") }, source: source)
            hotkey.start()
            source.emit(flags: HotkeyOption.rightOption.modifierMask)
            source.isEnabled = false
            source.currentFlags = [] // Physical release occurred while tap was disabled.
            source.emit(type: interruption, flags: 0)
            XCTAssertTrue(hotkey.isInstalled)
            XCTAssertEqual(source.enableCount, 1)
            XCTAssertEqual(transitions, ["press", "release"])
            source.emit(flags: HotkeyOption.rightOption.modifierMask)
            source.emit(flags: 0)
            XCTAssertEqual(transitions, ["press", "release", "press", "release"])
        }
    }

    func testFailedReenableReleasesAndCanInstallAgain() {
        let source = EventSource()
        var releases = 0
        let hotkey = Hotkey(onPress: {}, onRelease: { releases += 1 }, source: source)
        hotkey.start()
        source.emit(flags: HotkeyOption.rightOption.modifierMask)
        source.isEnabled = false
        source.enableSucceeds = false
        source.emit(type: .tapDisabledByTimeout, flags: HotkeyOption.rightOption.modifierMask)
        XCTAssertFalse(hotkey.isInstalled)
        XCTAssertEqual(releases, 1)
        source.currentFlags = []
        hotkey.refresh()
        XCTAssertTrue(hotkey.isInstalled)
        XCTAssertEqual(source.installCount, 2)
    }

    func testChangingHeldKeyBalancesReleaseAndSuppressesAlreadyHeldReplacement() {
        let source = EventSource()
        var transitions: [String] = []
        let hotkey = Hotkey(onPress: { transitions.append("press") },
                            onRelease: { transitions.append("release") }, source: source)
        hotkey.start()
        source.emit(flags: HotkeyOption.rightOption.modifierMask | HotkeyOption.rightCmd.modifierMask)
        hotkey.setOption(.rightCmd)
        source.emit(flags: HotkeyOption.rightCmd.modifierMask)
        XCTAssertEqual(transitions, ["press", "release"])
        source.emit(flags: 0)
        source.emit(flags: HotkeyOption.rightCmd.modifierMask)
        hotkey.setOption(.rightCmd) // Reselecting the active key must not end its hold.
        source.emit(flags: 0)
        XCTAssertEqual(transitions, ["press", "release", "press", "release"])
    }

    func testDeviceSpecificModifiersAndPollDoNotSwallowQueuedPress() {
        let source = EventSource()
        var transitions: [String] = []
        let hotkey = Hotkey(onPress: { transitions.append("press") },
                            onRelease: { transitions.append("release") }, source: source)
        hotkey.start()
        source.emit(flags: 0x20 | 0x80000) // Left Option and generic Option flags.
        XCTAssertTrue(transitions.isEmpty)
        // Global flags can update just before the event callback runs. A normal
        // health poll must not mistake that queued fresh press for an old hold.
        source.currentFlags = CGEventFlags(rawValue: UInt64(HotkeyOption.rightOption.modifierMask))
        hotkey.refresh()
        source.emit(flags: HotkeyOption.rightOption.modifierMask | 0x80000)
        source.emit(flags: HotkeyOption.rightOption.modifierMask | 0x80000)
        source.currentFlags = [] // Missed release is also repaired by normal polling.
        hotkey.refresh()
        source.emit(flags: 0)
        XCTAssertEqual(transitions, ["press", "release"])
    }
}

/// Only the OS source is substituted: tests install the production callback and
/// send unposted CGEvents through it, including explicit source/tap state changes.
private final class EventSource: HotkeyEventSource {
    var isAuthorized = true
    var isInstalled = false
    var isEnabled = false
    var currentFlags: CGEventFlags = []
    var installSucceeds = true
    var enableSucceeds = true
    var installCount = 0
    var enableCount = 0
    var handler: ((CGEventType, CGEvent) -> Void)?

    func install(_ handler: @escaping (CGEventType, CGEvent) -> Void) -> Bool {
        installCount += 1
        isInstalled = installSucceeds
        isEnabled = installSucceeds
        self.handler = installSucceeds ? handler : nil
        return installSucceeds
    }

    func enable() {
        enableCount += 1
        isEnabled = enableSucceeds
    }

    func uninstall() {
        isInstalled = false
        isEnabled = false
        handler = nil
    }

    func emit(type: CGEventType = .flagsChanged, flags: UInt) {
        let event = CGEvent(source: nil)!
        event.flags = CGEventFlags(rawValue: UInt64(flags))
        currentFlags = event.flags
        handler?(type, event)
    }
}
