import SwiftUI

struct StorageFolderList: View {
    let folders: [String]
    let activeRoot: String?
    let refresh: Int
    @State private var inventory: [StorageInventory] = []

    private struct Request: Equatable {
        let folders: [String]
        let activeRoot: String?
        let refresh: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !inventory.isEmpty {
                Divider()
                Text("Stored containers · read-only")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                ScrollView { folderRows }
                    .frame(height: min(180, CGFloat(inventory.reduce(0) { count, folder in
                        count + 1 + max(1, folder.containers.count + (folder.notice == nil ? 0 : 1))
                    }) * 23 + 12))
            }
        }
        .task(id: Request(folders: folders, activeRoot: activeRoot, refresh: refresh)) {
            while !Task.isCancelled {
                let result = await Task.detached(priority: .utility) { [folders, activeRoot] in
                    StorageInventory.read(folders: folders, activeRoot: activeRoot)
                }.value
                guard !Task.isCancelled else { return }
                inventory = result
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    private var folderRows: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(inventory) { folder in
                Text(verbatim: folder.id)
                    .font(.caption.weight(.medium))
                    .textSelection(.enabled)
                ForEach(folder.containers) { container in
                    HStack {
                        Text(verbatim: container.id)
                        Spacer()
                        if let image = container.image?.reference {
                            Text(verbatim: image).foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                }
                if let notice = folder.notice {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                } else if folder.containers.isEmpty {
                    Text("No stored containers").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
