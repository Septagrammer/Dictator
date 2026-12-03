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
    private let normalIcon: NSImage?
    private let alertIcon: NSImage?
    private var currentIssue: PermissionIssue?
    // Remember the last app-driven status text ("Ready" / "Recording…" / etc.)
    // so we can restore it when a permission issue clears. Without this, the
    // status line would stay stuck on the issue's text after the user grants
    // permission, since AppDelegate already pushed "Ready" earlier (while the
    // issue was active, so the setter was a no-op).
    private var lastAppStatusText: String = "Loading…"

    /// Set by AppDelegate to receive hotkey selection events.
    var onHotkeySelected: ((HotkeyOption) -> Void)?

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
            if currentIssue == nil {
                statusMenuItem.title = newValue
            }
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
        if let issue = issue {
            if let icon = alertIcon {
                statusItem.button?.image = icon
                statusItem.button?.title = ""
            }
            statusMenuItem.title = issue.statusText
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
            return currentIssue != nil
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
        guard let issue = currentIssue else { return }
        NSWorkspace.shared.open(issue.settingsURL)
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
