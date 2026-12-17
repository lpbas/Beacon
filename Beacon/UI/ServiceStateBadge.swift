import SwiftUI

/// A small colored status indicator for a service's run state, shared by the
/// Status panel and Whitelist screen.
struct ServiceStateBadge: View {
    let state: ServiceRunState
    var showsText = true
    var font: Font = .caption

    var body: some View {
        // Ticks once a second only while a retry countdown is shown.
        TimelineView(.periodic(from: .now, by: isCountingDown ? 1 : 3600)) { context in
            let text = text(at: context.date)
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
    }

    private var isCountingDown: Bool {
        if case .waiting(_, let next?) = state, showsText { return next > .now }
        return false
    }

    private func text(at now: Date) -> String {
        switch state {
        case .stopped: "Stopped"
        case .delaying(let seconds): "Delaying for \(seconds) second\(seconds == 1 ? "" : "s")"
        case .resolving: "Resolving…"
        case .waiting(.network, _): "Waiting for network…"
        case .waiting(.localNetworkDenied, _): "Local Network access is off for Beacon"
        case .waiting(.service, let next):
            if let next, next > now {
                "Waiting for service… retrying in \(Int(next.timeIntervalSince(now).rounded(.up))) s"
            } else {
                "Waiting for service…"
            }
        case .broadcasting: "Broadcasting"
        case .failed(let message): message
        }
    }

    private var color: Color {
        switch state {
        case .stopped: .secondary
        case .delaying, .resolving, .waiting: .orange
        case .broadcasting: .green
        case .failed: .red
        }
    }
}
