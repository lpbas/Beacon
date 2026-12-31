import Foundation
import ServiceManagement
import OSLog

/// Thin wrapper over `SMAppService` for the "launch at login" feature.
/// Sandbox- and App-Store-safe.
enum LoginItem {
    /// App path at the last registration, used to notice that the app moved.
    private static let registeredPathKey = "beacon.loginItemRegisteredPath"

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
            UserDefaults.standard.set(Bundle.main.bundlePath, forKey: registeredPathKey)
        } else {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
            UserDefaults.standard.removeObject(forKey: registeredPathKey)
        }
    }

    /// Register again if Beacon was moved since the login item was registered, so
    /// it doesn't keep pointing at the old path.
    static func repairIfMoved(wantsLaunchAtLogin: Bool) {
        let defaults = UserDefaults.standard
        let currentPath = Bundle.main.bundlePath
        let registeredPath = defaults.string(forKey: registeredPathKey)
        // Skip the status lookup on every normal launch.
        guard wantsLaunchAtLogin, registeredPath != currentPath else { return }
        let status = SMAppService.mainApp.status
        guard LoginItemRepair.isNeeded(wantsLaunchAtLogin: wantsLaunchAtLogin,
                                       location: .current,
                                       status: status,
                                       registeredPath: registeredPath,
                                       currentPath: currentPath) else { return }
        do {
            // If registering fails below, this makes the next launch try again.
            defaults.set("", forKey: registeredPathKey)
            if status == .enabled { try SMAppService.mainApp.unregister() }
            try SMAppService.mainApp.register()
            defaults.set(currentPath, forKey: registeredPathKey)
            BeaconLog.app.notice("Registered the login item again for the app's current location")
        } catch {
            BeaconLog.app.error("Couldn't register the login item again: \(error.localizedDescription, privacy: .public)")
        }
    }
}
