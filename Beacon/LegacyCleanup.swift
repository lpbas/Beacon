import Foundation
import ServiceManagement
import OSLog

/// Removes leftovers of the privileged-broadcaster experiment, a root
/// LaunchDaemon that some pre-release builds could register. Runs on every
/// launch; each step does nothing once its leftover is gone.
enum LegacyCleanup {
    private static let daemonPlistName = "com.lplaboratories.beacon.daemon.plist"
    private static let fingerprintKey = "PrivilegedBroadcasterRegisteredFingerprint"
    private static let statusFileName = "privileged-broadcaster-status.json"

    static func removePrivilegedBroadcasterLeftovers(stateDirectory: URL) {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: fingerprintKey) != nil {
            defaults.removeObject(forKey: fingerprintKey)
            BeaconLog.app.notice("Removed legacy privileged broadcaster fingerprint default")
        }

        let statusURL = stateDirectory.appendingPathComponent(statusFileName)
        if FileManager.default.fileExists(atPath: statusURL.path) {
            do {
                try FileManager.default.removeItem(at: statusURL)
                BeaconLog.app.notice("Removed legacy privileged broadcaster status file")
            } catch {
                BeaconLog.app.error("Couldn't remove legacy privileged broadcaster status file: \(error.localizedDescription, privacy: .public)")
            }
        }

        // This build no longer bundles the daemon's plist, so macOS may report
        // notFound even for an old registration. Then the user removes it in
        // System Settings > General > Login Items.
        let daemon = SMAppService.daemon(plistName: daemonPlistName)
        switch daemon.status {
        case .enabled, .requiresApproval:
            daemon.unregister { error in
                if let error {
                    BeaconLog.app.error("Couldn't unregister legacy privileged broadcaster: \(error.localizedDescription, privacy: .public). Remove it in System Settings > General > Login Items.")
                } else {
                    BeaconLog.app.notice("Unregistered legacy privileged broadcaster")
                }
            }
        default:
            break
        }
    }
}
