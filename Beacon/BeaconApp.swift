import SwiftUI
import OSLog

/// Stable identifiers for the app's windows, used with `openWindow(id:)`.
enum WindowID {
    static let main = "main"
}

@main
struct BeaconApp: App {
    @NSApplicationDelegateAdaptor(BeaconAppDelegate.self) private var appDelegate

    @State private var store: Store
    @State private var engine: BroadcastEngine
    @State private var router = AppRouter()

    /// Hidden easter-egg setting: when on (and the asset exists), the menu bar
    /// shows the crispy/bacon icon instead of the default SF Symbol.
    @AppStorage(CrispyDefaults.usesCrispy) private var usesCrispyIcon = false

    init() {
        BeaconLog.app.notice("Beacon launching")
        let store = Store()
        LegacyCleanup.removePrivilegedBroadcasterLeftovers(stateDirectory: store.stateDirectory)
        let engine = BroadcastEngine(store: store)
        _store = State(initialValue: store)
        _engine = State(initialValue: engine)
        BeaconAppDelegate.onDidFinishLaunching = { launchedAsLoginItem in
            engine.scheduleStartOnLaunch(launchedAsLoginItem: launchedAsLoginItem)
            if InstallLocation.current == .otherVolume {
                BeaconLog.app.notice("Beacon is running from a different volume than /Applications")
            }
            LoginItem.repairIfMoved(wantsLaunchAtLogin: store.settings.launchAtLogin)
        }
    }

    var body: some Scene {
        // The menu bar dropdown is the main "Status" screen.
        MenuBarExtra {
            StatusPanel()
                .environment(store)
                .environment(engine)
                .environment(router)
        } label: {
            StatusBarLabel(
                isBroadcasting: engine.broadcastingCount > 0,
                hasError: engine.hasErrors,
                usesCrispyIcon: usesCrispyIcon
            )
        }
        .menuBarExtraStyle(.window)

        // The configuration window hosts Discovery / Whitelist / Settings / About.
        Window("Beacon", id: WindowID.main) {
            MainWindow()
                .environment(store)
                .environment(engine)
                .environment(router)
        }
        .windowResizability(.contentSize)
    }
}
