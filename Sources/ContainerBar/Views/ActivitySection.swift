import SwiftUI

/// Collapsible feed of recent container lifecycle events (started /
/// stopped / disappeared) from the last hour. Makes CI churn and crash
/// loops visible at a glance; pairs with the flap badges on the rows.
struct ActivitySection: View {
    @EnvironmentObject private var service: ContainerService

    @State private var expanded = false
    @State private var contentHeight: CGFloat = 0

    private struct HeightKey: PreferenceKey {
        static var defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            value = max(value, nextValue())
        }
    }

    private var recentEvents: [ContainerEvent] {
        let cutoff = Date().addingTimeInterval(-3600)
        return service.events.filter { $0.date >= cutoff }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(.secondary)
                    Text("Activity")
                        .font(.callout.weight(.medium))
                    Text("• \(recentEvents.count) last hour")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .help("Recent container starts, stops, and removals")

            if expanded {
                ScrollView {
                    VStack(spacing: 0) {
                        if recentEvents.isEmpty {
                            Text("No lifecycle events in the last hour")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 10)
                        }
                        ForEach(Array(recentEvents.prefix(30))) { event in
                            row(event)
                            Divider()
                        }
                    }
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: HeightKey.self, value: proxy.size.height)
                        }
                    )
                }
                .onPreferenceChange(HeightKey.self) { contentHeight = $0 }
                .frame(height: listHeight)

                Divider()
            }
        }
    }

    /// Measured content height once available; before that, a per-row
    /// estimate so the first expansion lands at the final (clamped) size in
    /// one animation step, the way the images list does.
    private var listHeight: CGFloat {
        let estimate = CGFloat(min(recentEvents.count, 30)) * 24 + 8
        let height = contentHeight > 1 ? contentHeight : estimate
        return min(max(height, 36), 160)
    }

    private func row(_ event: ContainerEvent) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon(event))
                .font(.caption)
                .foregroundStyle(color(event))
                .frame(width: 14)
            Text(event.containerID)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(event.date, format: .relative(presentation: .named))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .help("\(description(event)): \(event.containerID)")
    }

    private func description(_ event: ContainerEvent) -> String {
        switch event.kind {
        case .started:
            return "Started"
        case .stopped:
            return "Stopped"
        case .disappeared:
            return "Removed"
        }
    }

    private func icon(_ event: ContainerEvent) -> String {
        switch event.kind {
        case .started: return "arrow.up.circle"
        case .stopped: return "arrow.down.circle"
        case .disappeared: return "xmark.circle"
        }
    }

    private func color(_ event: ContainerEvent) -> Color {
        switch event.kind {
        case .started: return .green
        case .stopped: return .orange
        case .disappeared: return .red
        }
    }
}
