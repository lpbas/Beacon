import Foundation
import ServiceManagement

/// Decides whether the login item must be registered again because the app moved.
///
/// After a move, `SMAppService.mainApp.status` still reports `.enabled` while the
/// login item can point at the old path, so the status alone can't detect it.
enum LoginItemRepair {
    /// - Parameter registeredPath: the app path at the last registration, or nil
    ///   if it was never recorded (registered by Beacon 1.0.0).
    static func isNeeded(wantsLaunchAtLogin: Bool,
                         location: InstallLocation,
                         status: SMAppService.Status,
                         registeredPath: String?,
                         currentPath: String) -> Bool {
        guard wantsLaunchAtLogin, location == .applicationsVolume, registeredPath != currentPath else { return false }
        switch status {
        case .enabled:
            return true
        case .requiresApproval:
            // The user turned the item off in System Settings. Respect that.
            return false
        case .notRegistered, .notFound:
            // Without a recorded path this can't be told apart from an item the
            // user removed.
            return registeredPath != nil
        @unknown default:
            return false
        }
    }
}
