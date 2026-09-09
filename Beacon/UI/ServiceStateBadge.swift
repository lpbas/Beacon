import SwiftUI

/// A small colored status indicator for a service's run state, shared by the
/// Status panel and Whitelist screen.
struct ServiceStateBadge: View {
    let state: ServiceRunState
    var showsText = true
    var font: Font = .caption

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            if showsText {
                Text(text)
                    .font(font)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .help(text)
    }

    private var text: String {
        switch state {
        case .stopped: "Stopped"
        case .delaying(let seconds): "Delaying for \(seconds) second\(seconds == 1 ? "" : "s")"
        case .resolving: "Resolving…"
        case .broadcasting: "Broadcasting"
        case .failed(let message): message
        }
    }

    private var color: Color {
        switch state {
        case .stopped: .secondary
        case .delaying: .orange
        case .resolving: .orange
        case .broadcasting: .green
        case .failed: .red
        }
    }
}
