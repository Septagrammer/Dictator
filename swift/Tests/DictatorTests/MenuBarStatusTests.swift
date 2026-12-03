import Cocoa
import XCTest
@testable import Dictator

@MainActor
final class MenuBarStatusTests: XCTestCase {
    func testModelCompletionCannotHideUnavailableHotkey() {
        _ = NSApplication.shared
        let menu = MenuBar()
        menu.statusText = "Loading model"
        menu.setHotkeyBlocked(true)
        menu.statusText = "Ready"
        XCTAssertTrue(menu.statusText.contains("Hotkey unavailable"))
        menu.setHotkeyBlocked(false)
        XCTAssertEqual(menu.statusText, "Ready")
    }

    func testPermissionAndTapRecoveryRestoreLatestCaptureError() {
        _ = NSApplication.shared
        let menu = MenuBar()
        menu.setHotkeyBlocked(true)
        menu.setPermissionIssue(.microphone)
        menu.statusText = "Cannot record: input device unavailable"
        XCTAssertEqual(menu.statusText, PermissionIssue.microphone.statusText)
        menu.setPermissionIssue(nil)
        XCTAssertTrue(menu.statusText.contains("Hotkey unavailable"))
        menu.setHotkeyBlocked(false)
        XCTAssertEqual(menu.statusText, "Cannot record: input device unavailable")
    }
}
