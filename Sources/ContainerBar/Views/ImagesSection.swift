import SwiftUI

/// Natural content height of the expanded image list (see MenuPanelView's
/// ContentHeightKey for why ScrollView sizing needs this).
private struct ImageListHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct ImagesSection: View {
    @EnvironmentObject private var service: ContainerService
    @Binding var confirmDelete: ImageInfo?

    @State private var expanded = false
    @State private var pullText = ""
    @State private var imagesContentHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "cylinder.split.1x2")
                        .foregroundStyle(.secondary)
                    Text("Images (\(service.images.count))")
                        .font(.callout.weight(.medium))
                    let unused = service.unusedImageIDs
                    if !unused.isEmpty {
                        Text("• \(unused.count) unused")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("Images not referenced by any container and not pinned\n\(unusedTotalSize)")
                    }
                    let pinned = service.pinnedImageIDs.count
                    if pinned > 0 {
                        Text("• \(pinned) pinned")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("Images excluded from unused/reclaimable accounting")
                    }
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
            .help("Manage container images")

            if expanded {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(service.images) { image in
                            imageRow(image)
                            Divider()
                        }
                        if service.images.isEmpty {
                            Text("No images")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 10)
                        }
                    }
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: ImageListHeightKey.self, value: proxy.size.height)
                        }
                    )
                }
                .onPreferenceChange(ImageListHeightKey.self) { imagesContentHeight = $0 }
                // Explicit height: maxHeight alone collapses to ~0 in an
                // auto-sizing menu-bar window. Track the measured content,
                // capped.
                .frame(height: min(max(imagesContentHeight > 1 ? imagesContentHeight : CGFloat(service.images.count) * 46, 46), 200))

                Divider()
                pullBar
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
        }
    }

    private func imageRow(_ image: ImageInfo) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(image.displayName)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(image.name ?? image.id)
                if service.systemImageIDs.contains(image.id) {
                    Text("system")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Runtime image used to initialize the container VM — deleting it can break new-VM boot")
                } else if service.pinnedImageIDs.contains(image.id) {
                    Text("pinned")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Excluded from unused/reclaimable accounting")
                } else if service.unusedImageIDs.contains(image.id) {
                    Text("unused")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Not referenced by any container")
                }
                Spacer()
                if let size = image.preferredSize {
                    Text(Fmt.bytes(size))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if image.name != nil && !service.systemImageIDs.contains(image.id) {
                    Button {
                        service.togglePin(image)
                    } label: {
                        Image(systemName: service.pinnedImageIDs.contains(image.id) ? "pin.fill" : "pin")
                            .font(.caption)
                            .foregroundStyle(service.pinnedImageIDs.contains(image.id) ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(service.pinnedImageIDs.contains(image.id)
                        ? "Unpin: include in unused/reclaimable accounting again"
                        : "Pin: exclude from unused/reclaimable accounting")
                }
                if confirmDelete == nil {
                    Button {
                        confirmDelete = image
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Delete image")
                }
            }
            Text("\(image.shortID) • \(image.variants?.count ?? 0) platform\((image.variants?.count ?? 0) == 1 ? "" : "s")")
                .font(.caption2)
                .foregroundStyle(.tertiary)

            if confirmDelete == image {
                HStack(spacing: 8) {
                    Text("Delete this image?")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Spacer()
                    Button("Cancel") { confirmDelete = nil }
                        .font(.caption)
                    Button("Delete") {
                        let target = image
                        confirmDelete = nil
                        service.deleteImage(target)
                    }
                    .font(.caption)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var pullBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down.circle")
                .foregroundStyle(.secondary)
            TextField("Pull an image, e.g. nginx:latest", text: $pullText)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .onSubmit(submitPull)
            Button("Pull") { submitPull() }
                .font(.caption)
                .disabled(pullText.trimmingCharacters(in: .whitespaces).isEmpty || service.isBusyGlobal)
            if service.isBusyGlobal {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    private func submitPull() {
        service.pullImage(pullText)
        pullText = ""
    }

    private var unusedTotalSize: String {
        let sizes = service.images
            .filter { service.unusedImageIDs.contains($0.id) }
            .compactMap { $0.preferredSize }
        guard !sizes.isEmpty else { return "" }
        return "Frees up \(Fmt.bytes(Int64(sizes.reduce(0) { $0 + $1 }))) if deleted."
    }
}
