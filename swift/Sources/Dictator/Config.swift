import Foundation

/// User-selectable hold-to-talk hotkey. The CGEventTap stays installed when
/// the selected mask changes. Hotkey balances the old release and waits for
/// an already-held replacement modifier to be released before accepting it.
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
    private static let builtInMicKey = "forceBuiltInMic"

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

    /// Capture from the MacBook's built-in mic even when another device is the
    /// system default. Bluetooth headsets (AirPods) used as input force macOS
    /// onto the HFP/SCO profile — 8-16 kHz telephone audio — which wrecks
    /// Whisper accuracy and triggers far more tail hallucinations. Defaults
    /// on; the user can opt back to the system default device.
    static var forceBuiltInMic: Bool {
        get {
            if UserDefaults.standard.object(forKey: builtInMicKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: builtInMicKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: builtInMicKey)
        }
    }
}
