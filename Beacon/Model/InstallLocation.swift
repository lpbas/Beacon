import Foundation

/// Where Beacon is installed, compared with the volume that holds
/// `/Applications`.
///
/// macOS can drop an app's Local Network permission at boot when the app's
/// volume mounts after the permission rules are loaded, so running from another
/// volume can bring the permission alert back after every restart.
enum InstallLocation: Equatable {
    case applicationsVolume
    case otherVolume
    /// The volumes couldn't be compared. Never warn in this case.
    case unknown

    /// The running app's location, read once from file system metadata.
    static let current = locate(app: Bundle.main.bundleURL)

    static func locate(app: URL,
                       applications: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
                       volumeIdentifier: (URL) -> (any NSObjectProtocol)? = volumeIdentifier(of:)) -> InstallLocation {
        // Gatekeeper runs some quarantined apps from a temporary read-only mount,
        // which says nothing about where the app really is.
        guard !app.pathComponents.contains("AppTranslocation") else { return .unknown }
        guard let appVolume = volumeIdentifier(app),
              let applicationsVolume = volumeIdentifier(applications) else { return .unknown }
        return appVolume.isEqual(applicationsVolume) ? .applicationsVolume : .otherVolume
    }

    private static func volumeIdentifier(of url: URL) -> (any NSObjectProtocol)? {
        try? url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
    }
}

/// UserDefaults keys for the install location warning.
enum InstallLocationDefaults {
    static let warningDismissed = "beacon.installLocationWarningDismissed"
}
