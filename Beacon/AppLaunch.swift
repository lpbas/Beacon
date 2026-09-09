import AppKit

@MainActor
final class BeaconAppDelegate: NSObject, NSApplicationDelegate {
    static var onDidFinishLaunching: ((Bool) -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let launchedAsLoginItem =
            event?.eventID == kAEOpenApplication &&
            event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem

        if BeaconLog.isVerboseEnabled {
            BeaconLog.app.info("Application finished launching; login item: \(launchedAsLoginItem, privacy: .public)")
        }
        Self.onDidFinishLaunching?(launchedAsLoginItem)
    }
}
