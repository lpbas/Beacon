import AppKit

/// Opens System Settings › Privacy & Security › Local Network.
enum LocalNetworkSettings {
    static func open() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") else { return }
        NSWorkspace.shared.open(url)
    }
}
