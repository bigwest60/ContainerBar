import SwiftUI
import AppKit

struct ContainerRowView: View {
    @EnvironmentObject var service: ContainerService
    let container: ContainerInfo
    let stats: ContainerStats?
    let samples: [ResourceSample]
    let flapCount: Int
    let lastRun: TimeInterval?
    let crashLooping: Bool
    let isBusy: Bool
    let confirmDelete: Bool
    let onAction: (ContainerRowAction) -> Void
    let onCopy: (String, String) -> Void

    @State private var showDetails = false
    @State private var hovering = false
    @State private var monitorRange: MonitorRange = .recent

    private enum MonitorRange { case recent, day }
    @State private var hoverPending: Task<Void, Never>?
    @State private var showLogs = false
    @State private var logText: String?
    @State private var loadingLogs = false
    @State private var logBoot = false

    /// Whether the hover monitor should be visible.
    private var monitorVisible: Bool {
        hovering && samples.count >= 2 && container.isRunning
    }

    private var badgeHelp: String {
        var help = "Restarted \(flapCount) times in the last hour"
        if let lastRun {
            help += " • last run \(Fmt.duration(lastRun))"
        }
        if crashLooping {
            help += " — looks like a crash loop (check its logs)"
        }
        return help
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            summaryRow

            if !hourFractions.isEmpty {
                utilizationStrip
            }

            if monitorVisible {
                monitor
                    .padding(.leading, 16)
                    .transition(.opacity)
            }

            if showDetails {
                details
                    .padding(.leading, 16)
                    .transition(.opacity)
            }

            if showLogs {
                logPane
                    .padding(.leading, 16)
                    .transition(.opacity)
            }

            if isBusy {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Working…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 16)
            } else if confirmDelete {
                confirmationBar
                    .padding(.leading, 16)
            } else {
                actionBar
                    .padding(.leading, 16)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case .active:
                setHover(true)
            case .ended:
                setHover(false)
            }
        }
        .contextMenu {
            Button("Copy ID") { onCopy(container.id, "ID") }
            if let image = container.imageReference {
                Button("Copy image reference") { onCopy(image, "image reference") }
            }
            Button("Copy shell command") { onAction(.copyShellCommand) }
        }
    }

    // MARK: Summary

    /// Enter/leave with a short dwell time.
    ///
    /// onContinuousHover can re-emit ended/active pairs when the row
    /// re-renders (each poll refreshes the sparkline) or resizes under
    /// the cursor. The dwell time makes those transient toggles a no-op:
    /// an active right after an ended simply cancels the pending collapse,
    /// so the monitor only expands/collapses for deliberate hover changes.
    private func setHover(_ inside: Bool) {
        hoverPending?.cancel()
        hoverPending = Task { @MainActor in
            let delay: Double = inside ? 0.15 : 0.1
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if Task.isCancelled { return }
            guard hovering != inside else { return }
            withAnimation(.easeOut(duration: 0.12)) { hovering = inside }
        }
    }

    private var summaryRow: some View {
        HStack(spacing: 8) {
            StatusDot(state: container.state)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(container.id)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(container.id)
                    if flapCount >= 2 {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text("\(flapCount)")
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(crashLooping ? .red : .orange)
                        .help(badgeHelp)
                    }
                    if container.isRunning, let idle = service.idleMinutes(for: container.id) {
                        HStack(spacing: 2) {
                            Image(systemName: "moon.zzz")
                            Text("idle \(Fmt.duration(Double(idle) * 60))")
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("No CPU or network activity for \(idle) minutes — it may be waiting for work, or hung.")
                    }
                }
                HStack(spacing: 4) {
                    Text(container.state.label)
                        .foregroundStyle(.secondary)
                    if container.isRunning, let started = container.startedDate {
                        Text("•")
                        Text("up \(Fmt.uptime(started))")
                    }
                    if let ip = container.ipv4Address {
                        Text("•")
                        Text(ip)
                    }
                    if container.isRunning, serviceNetworkActive {
                        ActivityPulse()
                    }
                }
                .font(.caption)
            }
            Spacer(minLength: 4)
            if container.isRunning {
                Sparkline(values: recentCPU, color: .secondary)
                    .frame(width: 56, height: 16)
                    .help("CPU, recent")
                if let stats {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(Fmt.cpu(stats.cpuUtilization))
                            .help("CPU usage")
                        Text("\(Fmt.bytes(stats.memoryUsageBytes)) / \(Fmt.bytes(stats.memoryLimitBytes))")
                            .help("Memory usage / limit")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
            Button {
                withAnimation(.easeOut(duration: 0.12)) { showDetails.toggle() }
            } label: {
                Image(systemName: "chevron.down")
                    .rotationEffect(.degrees(showDetails ? 0 : -90))
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Details")
        }
    }

    // MARK: 24-hour utilization strip

    /// One cell per hour for the last 24 hours, oldest first.
    private var hourFractions: [Double?] {
        service.hourlyActivity(for: container.id)
    }

    private var utilizationStrip: some View {
        HStack(spacing: 6) {
            HStack(spacing: 1.5) {
                ForEach(Array(hourFractions.enumerated()), id: \.offset) { index, fraction in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(cellColor(fraction))
                        .frame(height: 5)
                        .help(stripHelp(index: index, fraction: fraction))
                }
            }
            Spacer(minLength: 4)
            if let summary = service.activitySummary24h(for: container.id) {
                Text("\(Self.windowLabel(summary.observedMinutes)) • \(Int((summary.fraction * 100).rounded()))% active")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 16)
    }

    private func cellColor(_ fraction: Double?) -> Color {
        guard let fraction else { return Color.primary.opacity(0.06) }
        return Color.accentColor.opacity(0.15 + 0.85 * fraction)
    }

    private func stripHelp(index: Int, fraction: Double?) -> String {
        let hoursAgo = hourFractions.count - 1 - index
        let when = hoursAgo == 0 ? "this hour" : hoursAgo == 1 ? "1 hour ago" : "\(hoursAgo) hours ago"
        guard let fraction else { return "\(when): no data" }
        return "\(when): \(Int((fraction * 100).rounded()))% of observed minutes active"
    }

    static func windowLabel(_ minutes: Int) -> String {
        if minutes >= 1440 { return "24h" }
        let h = minutes / 60
        let m = minutes % 60
        if h > 0 { return m > 0 ? "\(h)h \(m)m" : "\(h)h" }
        return "\(m)m"
    }

    // MARK: Live monitor (on hover)

    private var windowSamples: [ResourceSample] {
        let cutoff = Date().addingTimeInterval(-600)
        return samples.filter { $0.date >= cutoff }
    }

    private var recentCPU: [Double] {
        Array(samples.suffix(40).compactMap { $0.cpu })
    }

    private var windowCPU: [Double] {
        windowSamples.compactMap(\.cpu)
    }

    private var windowMemory: [Double] {
        windowSamples.compactMap { Double($0.memoryBytes ?? 0) }
    }

    private var windowRates: (rx: Double, tx: Double)? {
        guard windowSamples.count >= 2 else { return nil }
        let previous = windowSamples[windowSamples.count - 2]
        let current = windowSamples[windowSamples.count - 1]
        let dt = current.date.timeIntervalSince(previous.date)
        guard dt > 0 else { return nil }
        let rx = Double((current.netRxBytes ?? 0) - (previous.netRxBytes ?? 0)) / dt
        let tx = Double((current.netTxBytes ?? 0) - (previous.netTxBytes ?? 0)) / dt
        return (max(0, rx), max(0, tx))
    }

    private var serviceNetworkActive: Bool {
        guard let rates = windowRates else { return false }
        return rates.rx + rates.tx > 1024
    }

    private var monitor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Spacer()
                rangeButton("Recent", selected: monitorRange == .recent) { monitorRange = .recent }
                rangeButton("24h", selected: monitorRange == .day) { monitorRange = .day }
            }
            if monitorRange == .recent {
                recentMonitorLines
            } else {
                dayMonitorLines
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
    }

    private var recentMonitorLines: some View {
        VStack(alignment: .leading, spacing: 6) {
            monitorLine(
                label: "CPU",
                values: windowCPU,
                color: .accentColor,
                current: Fmt.cpu(windowSamples.last?.cpu),
                extra: peakCPU
            )
            monitorLine(
                label: "MEM",
                values: windowMemory,
                color: .teal,
                current: Fmt.bytes(windowSamples.last?.memoryBytes),
                extra: memoryExtra
            )
            HStack(spacing: 6) {
                Text("NET")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .leading)
                if let rates = windowRates {
                    Text("↓ \(Fmt.rate(rates.rx))   ↑ \(Fmt.rate(rates.tx))")
                        .font(.caption.monospacedDigit())
                } else {
                    Text("collecting…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if let last = windowSamples.last {
                    Text("disk ↓\(Fmt.bytes(last.blockReadBytes)) ↑\(Fmt.bytes(last.blockWriteBytes))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    /// Per-minute aggregates from the persisted bucket store: CPU as the
    /// minute mean, memory as the minute peak.
    private var dayMonitorLines: some View {
        let buckets = service.buckets(for: container.id)
        let cpuSeries = buckets.map { $0.samples > 0 ? $0.cpuSum / Double($0.samples) : 0 }
        let memSeries = buckets.map { Double($0.maxMem) }
        let lastCpuAvg = buckets.last.flatMap { $0.samples > 0 ? $0.cpuSum / Double($0.samples) : nil }
        return VStack(alignment: .leading, spacing: 6) {
            monitorLine(
                label: "CPU",
                values: cpuSeries,
                color: .accentColor,
                current: Fmt.cpu(lastCpuAvg),
                extra: cpuSeries.max().map { "peak \(Fmt.cpu($0))" }
            )
            monitorLine(
                label: "MEM",
                values: memSeries,
                color: .teal,
                current: Fmt.bytes(buckets.last?.maxMem),
                extra: memSeries.max().map { "peak \(Fmt.bytes(Int64($0)))" }
            )
            HStack(spacing: 6) {
                Text("ACT")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .leading)
                if let summary = service.activitySummary24h(for: container.id) {
                    Text("\(Int((summary.fraction * 100).rounded()))% of \(Self.windowLabel(summary.observedMinutes)) observed active")
                        .font(.caption.monospacedDigit())
                } else {
                    Text("collecting…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text("per-minute means")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func rangeButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? .primary : .secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(selected ? Color.primary.opacity(0.12) : Color.clear))
        }
        .buttonStyle(.borderless)
    }

    private func monitorLine(
        label: String,
        values: [Double],
        color: Color,
        current: String,
        extra: String?
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .leading)
            Sparkline(values: values, color: color, areaOpacity: 0.15)
                .frame(width: 180, height: 30)
            Text(current)
                .font(.caption.monospacedDigit())
            if let extra {
                Text(extra)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
    }

    private var peakCPU: String? {
        guard let peak = windowCPU.max() else { return nil }
        return "peak \(Fmt.cpu(peak))"
    }

    private var memoryExtra: String? {
        var pieces: [String] = []
        if let limit = windowSamples.last?.memoryLimitBytes, limit > 0 {
            pieces.append("of \(Fmt.bytes(limit))")
        }
        if let peak = windowMemory.max(), !windowMemory.isEmpty {
            pieces.append("peak \(Fmt.bytes(Int64(peak)))")
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: " • ")
    }

    // MARK: Actions

    private var actionBar: some View {
        HStack(spacing: 12) {
            if container.isRunning {
                actionButton("stop.fill", "Stop container") { onAction(.stop) }
                actionButton("terminal", "Open shell in Terminal") { onAction(.shell) }
            } else {
                actionButton("play.fill", "Start container") { onAction(.start) }
            }
            actionButton("doc.on.doc", "Copy recent logs") { onAction(.copyLogs) }
            Button(action: {
                withAnimation(.easeOut(duration: 0.12)) { toggleLogs() }
            }) {
                Image(systemName: "doc.text")
                    .font(.caption)
                    .frame(width: 14, height: 14)
                    .foregroundStyle(showLogs ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.borderless)
            .help(showLogs ? "Hide logs" : "View recent logs")
            actionButton(
                "trash",
                container.isRunning ? "Delete (force, it is running)" : "Delete"
            ) {
                onAction(.deleteRequest)
            }
            Spacer()
        }
    }

    private func actionButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.caption)
                .frame(width: 14, height: 14)
        }
        .buttonStyle(.borderless)
        .help(help)
    }

    // MARK: Log viewer

    private var logPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(loadingLogs && logText == nil ? "Loading…" : (logBoot ? "Boot logs" : "Recent logs"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Boot", isOn: $logBoot)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption2)
                    .onChange(of: logBoot) { _, _ in
                        if showLogs { loadLogs() }
                    }
                Spacer()
                Button("Refresh") { loadLogs() }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                    .disabled(loadingLogs)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(logText ?? "", forType: .string)
                }
                .font(.caption2)
                .buttonStyle(.borderless)
                .disabled(logText == nil)
            }
            ScrollView {
                Text(logText ?? "Loading…")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.88))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            .frame(height: 130)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.85)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.1)))
        }
    }

    private func toggleLogs() {
        if showLogs {
            showLogs = false
            return
        }
        showLogs = true
        if logText == nil { loadLogs() }
    }

    private func loadLogs() {
        loadingLogs = true
        let id = container.id
        let boot = logBoot
        Task { @MainActor in
            let text = await service.fetchLogs(containerID: id, lines: 120, boot: boot)
            logText = text
            loadingLogs = false
        }
    }

    private var confirmationBar: some View {
        HStack(spacing: 8) {
            Text("Delete \(container.id)?")
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button("Cancel") { onAction(.deleteCancel) }
                .font(.caption)
            Button("Delete") { onAction(.deleteConfirm) }
                .font(.caption)
                .buttonStyle(.borderedProminent)
                .tint(.red)
        }
    }

    // MARK: Details

    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let image = container.imageReference {
                detailRow("Image", image)
            }
            if let command = container.commandLine {
                detailRow("Command", command)
            }
            detailRow("Created", Fmt.date(container.creationDate))
            if let started = container.startedDate {
                detailRow("Started", Fmt.date(started))
            }
            if flapCount >= 1 {
                detailRow("Restarts (1h)", "\(flapCount)")
            }
            if let lastRun {
                detailRow(
                    "Last run",
                    Fmt.duration(lastRun) + (crashLooping ? "  ⚠️ ended quickly" : "")
                )
            }
            if let ports = container.portsDescription {
                detailRow("Ports", ports)
            }
            if let stats {
                detailRow("Processes", "\(stats.numProcesses ?? 0)")
                detailRow(
                    "Network",
                    "↓ \(Fmt.bytes(stats.networkRxBytes))  ↑ \(Fmt.bytes(stats.networkTxBytes))"
                )
                detailRow(
                    "Disk I/O",
                    "↓ \(Fmt.bytes(stats.blockReadBytes))  ↑ \(Fmt.bytes(stats.blockWriteBytes))"
                )
            }
            HStack(spacing: 6) {
                Text("ID")
                    .foregroundStyle(.secondary)
                Text(container.id)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Copy") { onCopy(container.id, "ID") }
                    .font(.caption2)
                    .buttonStyle(.borderless)
            }
        }
        .font(.caption)
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(value)
        }
    }
}
