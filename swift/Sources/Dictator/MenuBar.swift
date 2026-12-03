import Cocoa

/// macOS permission whose absence Dictator needs to surface in the status line.
/// Each case carries its own status text and the System Settings URL to open
/// when the user clicks the line.
enum PermissionIssue {
    case microphone
    case accessibility

    var statusText: String {
        switch self {
        case .microphone:    return "No microphone access — click to open settings"
        case .accessibility: return "No accessibility access — click to open settings"
        }
    }

    var settingsURL: URL {
        switch self {
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        }
    }
}

@MainActor
final class MenuBar: NSObject {
    private let statusItem: NSStatusItem
    private let statusMenuItem: NSMenuItem
    private let hotkeyMenu: NSMenu
    private var hotkeyMenuItems: [HotkeyOption: NSMenuItem] = [:]
    private let launchAtLoginItem = NSMenuItem(
        title: "Launch at Login",
        action: nil,
        keyEquivalent: ""
    )
    private let builtInMicItem = NSMenuItem(
        title: "Always use built-in mic",
        action: nil,
        keyEquivalent: ""
    )
    private let normalIcon: NSImage?
    private let alertIcon: NSImage?
    private var currentIssue: PermissionIssue?
    private var hotkeyBlocked = false
    // Remember the last app-driven status text ("Ready" / "Recording…" / etc.)
    // so we can restore it when a permission issue clears. Without this, the
    // status line would stay stuck on the issue's text after the user grants
    // permission, since AppDelegate already pushed "Ready" earlier (while the
    // issue was active, so the setter was a no-op).
    private var lastAppStatusText: String = "Loading…"

    /// Set by AppDelegate to receive hotkey selection events.
    var onHotkeySelected: ((HotkeyOption) -> Void)?
    /// Set by AppDelegate to receive the built-in-mic toggle. Passes the new
    /// desired state; AppDelegate persists it and updates the Recorder.
    var onBuiltInMicToggled: ((Bool) -> Void)?

    var iconText: String {
        get { statusItem.button?.title ?? "" }
        set { statusItem.button?.title = newValue }
    }

    var statusText: String {
        get { statusMenuItem.title }
        set {
            // Always remember the latest app-driven status so we can restore it
            // when an issue clears, but only show it when no issue is active.
            lastAppStatusText = newValue
            updateDisplayedStatus()
        }
    }

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Always wire the click action; `validateMenuItem` (below) enables the
        // line only when there's a real issue to act on, so clicking "Ready"
        // does nothing while clicking "No accessibility access…" opens Settings.
        statusMenuItem = NSMenuItem(title: "Loading…", action: nil, keyEquivalent: "")
        hotkeyMenu = NSMenu()
        // Bundled menubar images. The template auto-tints to the menubar fg
        // colour; the alert variant (gray silhouette + red badge) stays
        // full-colour so the red dot survives macOS tinting.
        normalIcon = NSImage(named: "MenuBarIcon")
        normalIcon?.isTemplate = true
        alertIcon = NSImage(named: "MenuBarIcon-NoMic")
        alertIcon?.isTemplate = false
        super.init()

        // Set action+target *after* super.init so `self` is fully formed.
        statusMenuItem.action = #selector(openIssueSettings)
        statusMenuItem.target = self

        if let icon = normalIcon {
            statusItem.button?.image = icon
        } else {
            statusItem.button?.title = "🎙"
        }

        let menu = NSMenu()
        // Force a wider dropdown — NSMenu auto-sizes to the widest title,
        // which makes our menu look cramped when the status text is short
        // ("Ready"). A zero-height NSView item with fixed width pins the
        // minimum menu width without taking visible vertical space.
        let widthFiller = NSMenuItem()
        widthFiller.view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 0))
        menu.addItem(widthFiller)
        menu.addItem(statusMenuItem)
        menu.addItem(NSMenuItem.separator())

        // Hotkey ▸ submenu
        for opt in HotkeyOption.allCases {
            let item = NSMenuItem(
                title: opt.label,
                action: #selector(hotkeyMenuClicked(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = opt.rawValue
            hotkeyMenu.addItem(item)
            hotkeyMenuItems[opt] = item
        }
        let hotkeyParent = NSMenuItem(title: "Hotkey", action: nil, keyEquivalent: "")
        hotkeyParent.submenu = hotkeyMenu
        menu.addItem(hotkeyParent)

        // Launch at Login toggle. Action+target after super.init for the
        // same reason as statusMenuItem above. State (.on/.off) is synced
        // from SMAppService both here and on every menu open via
        // validateMenuItem - that catches changes made outside the app
        // (e.g. user toggled in System Settings → General → Login Items).
        launchAtLoginItem.action = #selector(toggleLaunchAtLogin)
        launchAtLoginItem.target = self
        launchAtLoginItem.state = LaunchAtLogin.isEnabled ? .on : .off
        menu.addItem(launchAtLoginItem)

        // Built-in mic toggle. State is synced from Config here and on every
        // menu open via validateMenuItem.
        builtInMicItem.action = #selector(toggleBuiltInMic)
        builtInMicItem.target = self
        builtInMicItem.state = Config.forceBuiltInMic ? .on : .off
        menu.addItem(builtInMicItem)

        menu.addItem(NSMenuItem.separator())

        let quit = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    /// Single entry point for permission state. `nil` = all good (normal icon,
    /// status line shows whatever `statusText` was set to and is non-clickable).
    /// Non-nil = swap to the red-badge alert icon, replace the status line with
    /// the issue's text, and wire the click to open the right Settings panel.
    func setPermissionIssue(_ issue: PermissionIssue?) {
        currentIssue = issue
        updateDisplayedStatus()
    }

    func setHotkeyBlocked(_ blocked: Bool) {
        hotkeyBlocked = blocked
        updateDisplayedStatus()
    }

    private func updateDisplayedStatus() {
        if currentIssue != nil || hotkeyBlocked {
            if let icon = alertIcon {
                statusItem.button?.image = icon
                statusItem.button?.title = ""
            }
            statusMenuItem.title = currentIssue?.statusText
                ?? "Hotkey unavailable - retrying; click for Accessibility"
        } else {
            if let icon = normalIcon {
                statusItem.button?.image = icon
                statusItem.button?.title = ""
            }
            // Restore the app-driven status so the line doesn't stay stuck on
            // the previous issue's text.
            statusMenuItem.title = lastAppStatusText
        }
        // Enabled-state is decided by validateMenuItem on next menu open.
    }

    /// NSMenu validation hook: enable the status line only when there's a
    /// real permission issue to act on. Other items keep their default
    /// behaviour (NSMenu uses target+action presence to decide).
    @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem === statusMenuItem {
            return currentIssue != nil || hotkeyBlocked
        }
        if menuItem === launchAtLoginItem {
            // Re-sync the checkmark every time the menu opens so external
            // changes (System Settings) reflect here without an app restart.
            menuItem.state = LaunchAtLogin.isEnabled ? .on : .off
            return true
        }
        if menuItem === builtInMicItem {
            menuItem.state = Config.forceBuiltInMic ? .on : .off
            return true
        }
        return true
    }

    /// Update the checkmark next to the active hotkey.
    func setHotkeyCheck(_ option: HotkeyOption) {
        for (k, item) in hotkeyMenuItems {
            item.state = (k == option) ? .on : .off
        }
    }

    @objc private func hotkeyMenuClicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = HotkeyOption(rawValue: raw) else { return }
        onHotkeySelected?(opt)
    }

    @objc private func openIssueSettings() {
        guard let issue = currentIssue ?? (hotkeyBlocked ? .accessibility : nil) else { return }
        NSWorkspace.shared.open(issue.settingsURL)
    }

    @objc private func toggleBuiltInMic() {
        let next = !Config.forceBuiltInMic
        builtInMicItem.state = next ? .on : .off
        onBuiltInMicToggled?(next)
    }

    @objc private func toggleLaunchAtLogin() {
        let next = !LaunchAtLogin.isEnabled
        do {
            try LaunchAtLogin.setEnabled(next)
            launchAtLoginItem.state = LaunchAtLogin.isEnabled ? .on : .off
        } catch {
            // Most common cause: unsigned bundle, running from `swift run`,
            // or quarantined download. Surface in the status line so the
            // user sees the error inline without digging in Console.
            statusText = "Launch at Login failed - \(error.localizedDescription)"
        }
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
