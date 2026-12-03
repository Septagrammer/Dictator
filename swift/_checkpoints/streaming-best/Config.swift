import Foundation

/// User-selectable hold-to-talk hotkey. We don't restart the NSEvent monitor
/// when the user picks a different one — only the bitmask used in
/// `Hotkey.handle()` changes, so a key that was held during the switch will
/// just be considered released until pressed again.
enum HotkeyOption: String, CaseIterable {
    case rightOption = "right_option"
    case rightCmd = "right_cmd"
    case fn = "fn"

    var label: String {
        switch self {
        case .rightOption: return "Right Option"
        case .rightCmd:    return "Right Cmd"
        case .fn:          return "Fn / Globe"
        }
    }

    /// Device-dependent modifier bits in NSEvent.ModifierFlags.rawValue.
    /// Right Option/Cmd are distinct from Left Option/Cmd, which is what we want.
    var modifierMask: UInt {
        switch self {
        case .rightOption: return 0x40        // NX_DEVICERALTKEYMASK
        case .rightCmd:    return 0x10        // NX_DEVICERCMDKEYMASK
        case .fn:          return 0x800000    // NSEvent.ModifierFlags.function
        }
    }
}

/// Persisted user settings via UserDefaults.
@MainActor
enum Config {
    private static let hotkeyKey = "hotkey"

    static var hotkey: HotkeyOption {
        get {
            if let raw = UserDefaults.standard.string(forKey: hotkeyKey),
               let opt = HotkeyOption(rawValue: raw) {
                return opt
            }
            return .rightOption
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: hotkeyKey)
        }
    }
}
