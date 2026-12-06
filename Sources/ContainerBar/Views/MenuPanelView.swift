import SwiftUI
import AppKit

// MARK: - Row actions

enum ContainerRowAction {
    case start
    case stop
    case shell
    case copyLogs
    case copyShellCommand
    case deleteRequest
    case deleteConfirm
    case deleteCancel
}

// MARK: - Status dot

/// Reports the natural height of a scrollable pane's content so the
/// enclosing frame can size itself exactly to the content (with a cap).
/// A ScrollView alone has no usable ideal height in an auto-sizing
/// menu-bar window, so we measure the content and feed it back.
private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The menu-bar panel's window grows when the content gets taller but
/// does NOT shrink back when it gets shorter (SwiftUI MenuBarExtra
/// quirk) — leaving a dead band of empty panel below the footer. This
/// view finds the hosting NSWindow and pins its content height to the
/// measured root height, so both hover-expand and hover-collapse resize
/// the window. The top edge stays anchored: menu-bar panels grow down.
private struct WindowSizer: NSViewRepresentable {
    var targetHeight: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            context.coordinator.pin(window: view.window, target: targetHeight)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.pin(window: nsView.window, target: targetHeight)
    }

    final class Coordinator {
        func pin(window: NSWindow?, target: CGFloat) {
            // The measured root height is authoritative; the hosting
            // view's fittingSize covers the first layout pass before the
            // GeometryReader has reported anything.
            let ideal = window?.contentView?.fittingSize.height ?? 0
            let use = target > 50 ? target : ideal
            guard let window, use > 50 else { return }
            let current = window.contentView?.frame.height ?? window.frame.height
            let delta = use - current
            if abs(delta) > 1 {
                DebugLog.line("WindowSizer: pinning \(current) -> \(use) (target=\(target), ideal=\(ideal))")
            }
            guard abs(delta) > 1 else { return }
            // Keep the top edge fixed (origin is bottom-left in screen
            // coords): moving the height by `delta` shifts the origin by
            // the same amount.
            var frame = window.frame
            frame.size.height += delta
            frame.origin.y -= delta
            window.setFrame(frame, display: true)
            let actual = window.frame.height
            if abs(actual - (frame.size.height)) > 1 {
                DebugLog.line("WindowSizer: setFrame rejected (wanted \(frame.size.height), actual \(actual))")
            }
        }
    }
}

// MARK: - Status dot

struct StatusDot: View {
    let state: ContainerState

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .help(state.label)
            .accessibilityLabel("Status: \(state.label)")
    }

    private var color: Color {
        switch state {
        case .running: return .green
        case .starting, .stopping, .paused: return .orange
        case .created: return .blue
        case .stopped, .exited: return .gray
        case .unknown: return .gray.opacity(0.5)
        }
    }
}

// MARK: - Main panel

struct MenuPanelView: View {
    @EnvironmentObject private var service: ContainerService

    enum Pane { case containers, settings }

    @State private var pane: Pane = .containers
    @State private var confirmDeleteID: String?
    @State private var confirmDeleteImage: ImageInfo?
    @State private var confirmPrune = false
    @State private var inventoryRefresh = 0
    @State private var listContentHeight: CGFloat = 0
    @State private var rootHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            toastOverlay
            header
            Divider()
            if let notice = service.cliFailureNotice {
                failureBanner(notice)
                Divider()
            }
            if pane == .containers {
                mainPane
            } else {
                SettingsPane(onBack: { pane = .containers })
            }
        }
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        if proxy.size.height > 1 {
                            rootHeight = proxy.size.height
                        }
                    }
                    .onChange(of: proxy.size.height) { _, new in
                        rootHeight = new
                    }
            }
        )
        .frame(width: 460)
        .background(WindowSizer(targetHeight: rootHeight))
        .animation(.easeOut(duration: 0.15), value: service.toast)
        .animation(.easeOut(duration: 0.15), value: pane)
        .onAppear { service.setPanelVisible(true) }
        .onDisappear { service.setPanelVisible(false) }
    }

    // MARK: CLI failure banner

    /// Shown after repeated poll failures while the runtime believes it
    /// should be running: without it the panel silently shows stale data.
    private func failureBanner(_ notice: ContainerService.FailureNotice) -> some View {
        let detail: String
        if let lastGood = notice.lastGood {
            detail = "\(notice.message) • last good \(Fmt.duration(Date().timeIntervalSince(lastGood))) ago"
        } else {
            detail = notice.message
        }
        return HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 1) {
                Text("container CLI unreachable — showing last known state")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.red.opacity(0.12))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(systemDotColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text("Apple Containers")
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if service.isRefreshing {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button {
                    inventoryRefresh += 1
                    Task { await service.refresh(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh now")
            }
            Button {
                pane = .settings
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("Settings")
            Button {
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "power")
            }
            .buttonStyle(.borderless)
            .help("Quit ContainerBar")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var systemDotColor: Color {
        if service.cliPath == nil { return .orange }
        if let system = service.system { return system.isRunning ? .green : .red }
        return .gray
    }

    private var subtitle: String {
        if service.cliPath == nil { return "container CLI not found" }
        if let system = service.system, !system.isRunning { return "container services stopped" }
        let total = service.containers.count
        if total == 0 { return "no containers in active runtime" }
        return "\(service.runningCount) of \(total) running"
    }

    // MARK: Main pane

    @ViewBuilder
    private var mainPane: some View {
        if !service.viewedFolders.isEmpty || !service.storageFolder.isEmpty,
           service.system?.isRunning == true, let root = service.system?.paths?.appRoot {
            Text("Active storage: \(root)")
                .font(.caption)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        }
        if service.cliPath == nil {
            emptyState(
                icon: "exclamationmark.triangle",
                title: "container CLI not found",
                message: "Install it with: brew install container",
                actionTitle: "Search again",
                action: { service.reconfigureCLI() }
            )
        } else if let system = service.system, !system.isRunning {
            emptyState(
                icon: "shippingbox.slash",
                title: "Container services are stopped",
                message: "Containers run on a local container machine managed by the container services.",
                actionTitle: service.isBusyGlobal ? "Starting…" : "Start services",
                action: { service.startContainerSystem() }
            )
        } else if service.containers.isEmpty {
            emptyState(
                icon: "shippingbox",
                title: "No containers in the active runtime",
                message: "Create one from the terminal:\ncontainer run -n hello alpine sleep 3600"
            )
        } else {
            containerList
        }

        if !service.viewedFolders.isEmpty || !service.storageFolder.isEmpty {
            StorageFolderList(folders: service.viewedFolders + [service.storageFolder],
                              activeRoot: service.system?.isRunning == true ? service.system?.paths?.appRoot : nil,
                              refresh: inventoryRefresh)
        }
        Divider()
        ActivitySection()
        Divider()
        ImagesSection(confirmDelete: $confirmDeleteImage)
        Divider()
        footer
    }

    private var sortedContainers: [ContainerInfo] {
        let running = service.containers.filter(\.isRunning).sorted { $0.id < $1.id }
        let others = service.containers.filter { !$0.isRunning }.sorted { $0.id < $1.id }
        return running + others
    }

    private var containerList: some View {
        ScrollView {
            // Non-lazy: we need the true content height for auto-sizing.
            VStack(spacing: 0) {
                ForEach(sortedContainers) { container in
                    ContainerRowView(
                        container: container,
                        stats: service.stats[container.id],
                        samples: service.history[container.id] ?? [],
                        flapCount: service.restartCount(for: container.id),
                        lastRun: service.lastRunDuration(for: container.id),
                        crashLooping: service.isCrashLooping(for: container.id),
                        isBusy: service.busy.contains(container.id),
                        confirmDelete: confirmDeleteID == container.id,
                        onAction: { action in perform(action, on: container) },
                        onCopy: { value, what in service.copyString(value, what: what) }
                    )
                    Divider()
                }
            }
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                }
            )
        }
        .onPreferenceChange(ContentHeightKey.self) { listContentHeight = $0 }
        .frame(height: clampedListHeight)
    }

    /// The list frame tracks the measured content height (so rows never
    /// clip and a hovered row's monitor expands the window), clamped to
    /// a sensible maximum. Before the first measurement we use an estimate
    /// so the panel opens at nearly the right size.
    private var clampedListHeight: CGFloat {
        let estimate = CGFloat(max(sortedContainers.count, 1)) * 70 + 8
        let height = listContentHeight > 1 ? listContentHeight : estimate
        return min(max(height, 80), 460)
    }

    private func perform(_ action: ContainerRowAction, on container: ContainerInfo) {
        switch action {
        case .start:
            service.startContainer(container)
        case .stop:
            service.stopContainer(container)
        case .shell:
            service.openShell(container)
        case .copyLogs:
            service.copyLogs(container)
        case .copyShellCommand:
            service.copyExecCommand(container)
        case .deleteRequest:
            confirmDeleteID = container.id
        case .deleteConfirm:
            confirmDeleteID = nil
            service.deleteContainer(container, force: container.isRunning)
        case .deleteCancel:
            confirmDeleteID = nil
        }
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        if confirmPrune {
            HStack(spacing: 6) {
                Text("Delete all stopped containers?")
                    .font(.caption)
                    .foregroundStyle(.red)
                Spacer()
                Button("Cancel") { confirmPrune = false }
                    .font(.caption)
                Button("Prune") {
                    confirmPrune = false
                    service.pruneStoppedContainers()
                }
                .font(.caption)
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if let version = service.system?.client?.version {
                            Text("CLI \(version)")
                        }
                        if let updated = service.lastUpdated {
                            Text("•")
                            Text(updated, format: .relative(presentation: .named))
                        }
                        Spacer()
                        Button {
                            confirmPrune = true
                        } label: {
                            Text("Prune stopped")
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .disabled(!service.hasStoppedContainers)
                        .help("Delete all stopped containers")
                    }
                    if let disk = service.diskInfo {
                        HStack(spacing: 5) {
                            Image(systemName: "internaldrive")
                            Text("images \(Fmt.bytes(disk.imageBytes))")
                            if disk.reclaimableBytes > 0 {
                                Text("• reclaim \(Fmt.bytes(disk.reclaimableBytes))")
                            }
                            if let free = disk.volumeFreeBytes {
                                Text("• \(Fmt.bytes(free)) free")
                                    .help("Free space on the volume holding the container data root")
                            }
                            Spacer()
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    // MARK: Toast

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = service.toast {
            HStack(spacing: 6) {
                Image(systemName: toastIcon(toast.kind))
                    .foregroundStyle(toastColor(toast.kind))
                Text(toast.message)
                    .font(.caption)
                    .lineLimit(2)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(toastColor(toast.kind).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func toastIcon(_ kind: ContainerService.Toast.Kind) -> String {
        switch kind {
        case .error: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private func toastColor(_ kind: ContainerService.Toast.Kind) -> Color {
        switch kind {
        case .error: return .red
        case .success: return .green
        case .info: return .secondary
        }
    }

    // MARK: Empty state

    private func emptyState(
        icon: String,
        title: String,
        message: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.callout.weight(.medium))
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .controlSize(.small)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 12)
    }
}
