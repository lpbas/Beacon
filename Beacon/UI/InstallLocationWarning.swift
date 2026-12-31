import SwiftUI
import AppKit

/// Warns that Beacon runs from another volume than `/Applications`. Shown in the
/// Status panel and Settings until dismissed.
struct InstallLocationWarning: View {
    @AppStorage(InstallLocationDefaults.warningDismissed) private var isDismissed = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 8) {
                Text("Beacon is running from an external drive. macOS may ask for Local Network access again after every restart, and broadcasting stops until you allow it. To avoid this, quit Beacon, move it to the internal Applications folder and open it again.")
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }
                    Button("Don’t Show Again") { isDismissed = true }
                }
                .controlSize(.small)
            }
        }
    }
}
