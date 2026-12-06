import Foundation

/// `ContainerBar --dump` prints the parsed container state and exits.
/// Useful for debugging without the UI.
func runDumpMode() {
    let semaphore = DispatchSemaphore(value: 0)
    let preferred = UserDefaults.standard.string(forKey: "cliPath")
    Task.detached {
        await performDump(preferred: preferred)
        semaphore.signal()
    }
    semaphore.wait()
    exit(0)
}

private func performDump(preferred: String?) async {
    guard let path = ContainerCLI.detectPath(preferred: preferred),
          let cli = ContainerCLI(path: path) else {
        print("container CLI not found. Install it with: brew install container")
        return
    }
    print("CLI: \(path)")

    do {
        let data = try await cli.runJSON(["system", "status", "--format", "json"])
        if let sys = ContainerJSON.system(from: data) {
            print("Services: \(sys.status ?? "unknown") (client \(sys.client?.version ?? "?"), server \(sys.server?.version ?? "?"))")
        }
    } catch {
        print("Services: not running (\(error.localizedDescription))")
    }

    do {
        let listData = try await cli.runJSON(["list", "--all", "--format", "json"])
        let containers = ContainerJSON.containers(from: listData)

        var stats: [String: ContainerStats] = [:]
        do {
            let statsData = try await cli.runJSON(["stats", "--no-stream", "--format", "json"])
            stats = Dictionary(uniqueKeysWithValues: ContainerJSON.stats(from: statsData).map { ($0.id, $0) })
        } catch {
            // no running containers (or transient failure)
        }

        print("Containers: \(containers.count)")
        for container in containers {
            var bits = ["[\(container.state.label)]"]
            if let image = container.imageReference { bits.append("image \(image)") }
            if let ip = container.ipv4Address { bits.append("ip \(ip)") }
            if let started = container.startedDate { bits.append("up \(Fmt.uptime(started))") }
            if let stats = stats[container.id] {
                bits.append("cpu \(Fmt.cpu(stats.cpuUtilization))")
                bits.append("mem \(Fmt.bytes(stats.memoryUsageBytes))")
            }
            print("  \(container.id) \(bits.joined(separator: " • "))")
        }

        let imagesData = try await cli.runJSON(["image", "list", "--format", "json"], timeout: 30)
        let images = ContainerJSON.images(from: imagesData)
        print("Images: \(images.count)")
        for image in images {
            print("  \(image.displayName) (\(image.shortID)) \(image.preferredSize.map { Fmt.bytes($0) } ?? "?")")
        }
    } catch {
        print("Failed to read container state: \(error.localizedDescription)")
    }
}
