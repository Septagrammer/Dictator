import Foundation
import ServiceManagement

/// Login-item registration via `SMAppService.mainApp` (macOS 13+).
///
/// `register()` adds the .app bundle to the user's Login Items - the system
/// then auto-launches it on every login. `unregister()` removes it. State
/// survives reinstalls because macOS keys on the bundle identifier.
///
/// Gotchas:
/// - The running binary must live in a bundled .app (not a bare CLI exec).
///   `build.sh` already wraps Dictator as `dist/Dictator.app`, so this is
///   fine for installed builds. Calling from a non-bundle build will
///   throw `notFound`.
/// - The bundle has to be code-signed (even ad-hoc) and not quarantined.
///   First registration may pop a System Settings prompt; user grants once.
/// - The bundle path must not change after registration. Move-then-toggle.
enum LaunchAtLogin {
    /// True if the .app is currently registered as a login item.
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Toggle the login-item registration. Throws if the system refuses
    /// (most common: unsigned bundle, quarantined bundle, or running from
    /// a non-bundle exec during development).
    static func setEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            if service.status != .enabled {
                try service.register()
            }
        } else {
            if service.status == .enabled {
                try service.unregister()
            }
        }
    }
}
