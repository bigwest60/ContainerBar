import Foundation

struct StoredContainer: Decodable, Identifiable {
    let id: String
    let image: ContainerInfo.Configuration.ImageRef?
}

struct StorageInventory: Identifiable {
    let id: String
    let containers: [StoredContainer]
    let notice: String?

    static func read(folders: [String], activeRoot: String?) -> [StorageInventory] {
        func canonical(_ path: String) -> URL {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
                .resolvingSymlinksInPath().standardizedFileURL
        }
        var seen = Set<URL>()
        if let activeRoot { seen.insert(canonical(activeRoot)) }
        return folders.filter { !$0.isEmpty }.compactMap { path in
            let root = canonical(path)
            guard seen.insert(root).inserted else { return nil }
            var rows: [StoredContainer] = []
            var unreadable = 0
            do {
                let entries = try FileManager.default.contentsOfDirectory(
                    at: root.appendingPathComponent("containers"),
                    includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
                for entry in entries {
                    guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                    let config = entry.appendingPathComponent("config.json")
                    do {
                        let properties = try config.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                        guard properties.isRegularFile == true, properties.isSymbolicLink != true else {
                            unreadable += 1
                            continue
                        }
                        let row = try JSONDecoder().decode(StoredContainer.self, from: Data(contentsOf: config))
                        guard row.id == entry.lastPathComponent else {
                            unreadable += 1
                            continue
                        }
                        rows.append(row)
                    } catch { unreadable += 1 }
                }
                let notice = unreadable > 0 ? "Unreadable container entries: \(unreadable)" : nil
                return StorageInventory(id: path, containers: rows.sorted { $0.id < $1.id }, notice: notice)
            } catch {
                return StorageInventory(id: path, containers: [], notice: "Container directory unavailable")
            }
        }
    }
}
