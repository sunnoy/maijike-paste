import Foundation
import ServiceManagement

/// Mirrors Paste 6.5.2: Helper is registered via `SMAppService.mainApp` (i.e. relaunch
/// `Paste Helper.app` at login) — there is **no** privileged helper. We only register
/// the main app to run at login. Accessibility is requested at runtime in the main app.
@MainActor
enum LoginItem {
    static func setEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            try service.register()
        } else {
            try service.unregister()
        }
    }

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }
}
