import Foundation

// MARK: - Container state

enum ContainerState: String, Hashable {
    case running
    case starting
    case stopping
    case paused
    case created
    case stopped
    case exited
    case unknown

    init(raw: String?) {
        switch raw?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "running": self = .running
        case "starting": self = .starting
        case "stopping": self = .stopping
        case "paused": self = .paused
        case "created": self = .created
        case "stopped": self = .stopped
        case "exited", "dead", "removing": self = .exited
        default: self = .unknown
        }
    }

    var isRunning: Bool { self == .running }

    /// The container was stopped or exited (a terminal, non-running state).
    /// Note: `container` CLI reports a stopped container as "stopped",
    /// while "exited" covers a process that terminated on its own.
    var isStopped: Bool { self == .stopped || self == .exited }

    /// The container was (or was in the process of being) live. Used to
    /// detect stop transitions across the transient "stopping" state.
    var wasLive: Bool { self == .running || self == .stopping || self == .starting }

    var label: String {
        switch self {
        case .running: return "Running"
        case .starting: return "Starting"
        case .stopping: return "Stopping"
        case .paused: return "Paused"
        case .created: return "Created"
        case .stopped: return "Stopped"
        case .exited: return "Exited"
        case .unknown: return "Unknown"
        }
    }
}

// MARK: - Dates

enum ContainerDate {
    private static let withFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        return withFractional.date(from: string) ?? plain.date(from: string)
    }
}

// MARK: - Container

struct ContainerInfo: Identifiable, Hashable, Decodable {
    let id: String
    let configuration: Configuration
    let status: Status

    var state: ContainerState { ContainerState(raw: status.state) }
    var isRunning: Bool { state.isRunning }
    var isStopped: Bool { state.isStopped }
    var wasLive: Bool { state.wasLive }
    var imageReference: String? { configuration.image?.reference }
    var creationDate: Date? { ContainerDate.parse(configuration.creationDate) }
    var startedDate: Date? { ContainerDate.parse(status.startedDate) }
    var hostname: String? { status.networks.first(where: { $0.hostname != nil })?.hostname }
    var ipv4Address: String? { status.networks.compactMap(\.ipv4Address).first }

    var commandLine: String? {
        guard let process = configuration.initProcess else { return nil }
        let parts = ([process.executable].compactMap { $0 } + process.arguments).filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    var portsDescription: String? {
        let ports = configuration.publishedPorts
        guard !ports.isEmpty else { return nil }
        let pieces = ports.compactMap { port -> String? in
            guard let host = port.hostPort, let container = port.containerPort else { return nil }
            let proto = port.protocolName ?? "tcp"
            return "\(host)->\(container)/\(proto)"
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: ", ")
    }

    struct Configuration: Hashable, Decodable {
        var creationDate: String? = nil
        var image: ImageRef? = nil
        var initProcess: InitProcess? = nil
        var publishedPorts: [PublishedPort] = []

        init() {}

        // The CLI emits empty arrays for "no ports"; decode defensively so a
        // shape change cannot blank the whole list via the minimal fallback.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            creationDate = try? container.decodeIfPresent(String.self, forKey: .creationDate)
            image = try? container.decodeIfPresent(ImageRef.self, forKey: .image)
            initProcess = try? container.decodeIfPresent(InitProcess.self, forKey: .initProcess)
            publishedPorts = (try? container.decodeIfPresent([PublishedPort].self, forKey: .publishedPorts)) ?? []
        }

        enum CodingKeys: String, CodingKey {
            case creationDate
            case image
            case initProcess
            case publishedPorts
        }

        struct ImageRef: Hashable, Decodable {
            var reference: String? = nil
        }

        struct InitProcess: Hashable, Decodable {
            var executable: String? = nil
            var arguments: [String] = []
        }

        struct PublishedPort: Hashable, Decodable {
            var hostPort: Int? = nil
            var containerPort: Int? = nil
            var protocolName: String? = nil

            // The CLI emits the protocol key as "protocol" (a Swift keyword),
            // and the exact port entry shape may change between CLI versions,
            // so decode each field defensively.
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                hostPort = try? container.decodeIfPresent(Int.self, forKey: .hostPort)
                containerPort = try? container.decodeIfPresent(Int.self, forKey: .containerPort)
                protocolName = try? container.decodeIfPresent(String.self, forKey: .protocolName)
            }

            private enum CodingKeys: String, CodingKey {
                case hostPort
                case containerPort
                case protocolName = "protocol"
            }
        }
    }

    struct Status: Hashable, Decodable {
        var state: String? = nil
        var startedDate: String? = nil
        var networks: [StatusNetwork] = []

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            state = try? container.decodeIfPresent(String.self, forKey: .state)
            startedDate = try? container.decodeIfPresent(String.self, forKey: .startedDate)
            networks = (try? container.decodeIfPresent([StatusNetwork].self, forKey: .networks)) ?? []
        }

        enum CodingKeys: String, CodingKey {
            case state
            case startedDate
            case networks
        }

        struct StatusNetwork: Hashable, Decodable {
            var network: String? = nil
            var hostname: String? = nil
            var ipv4Address: String? = nil
            var ipv6Address: String? = nil
        }
    }
}

// MARK: - Stats

struct ContainerStats: Identifiable, Hashable, Decodable {
    let id: String
    /// Fraction of a single core (0.0 ... N cores).
    var cpuUtilization: Double?
    var memoryUsageBytes: Int64?
    var memoryLimitBytes: Int64?
    var numProcesses: Int?
    var networkRxBytes: Int64?
    var networkTxBytes: Int64?
    var blockReadBytes: Int64?
    var blockWriteBytes: Int64?
}

// MARK: - System status

struct SystemStatusInfo: Hashable, Decodable {
    var status: String? = nil
    var client: VersionInfo? = nil
    var server: VersionInfo? = nil
    var resources: Resources? = nil
    var paths: Paths? = nil

    struct VersionInfo: Hashable, Decodable {
        var version: String? = nil
    }

    struct Resources: Hashable, Decodable {
        var containersRunning: Int? = nil
        var containersTotal: Int? = nil
        var images: Int? = nil
    }

    struct Paths: Hashable, Decodable {
        var appRoot: String? = nil
        var installRoot: String? = nil
        var logRoot: String? = nil
    }

    var isRunning: Bool { status?.lowercased() == "running" }
}

// MARK: - Images

struct ImageInfo: Identifiable, Hashable, Decodable {
    let id: String
    var configuration: Configuration? = nil
    var variants: [Variant]? = nil

    struct Configuration: Hashable, Decodable {
        var name: String? = nil
        var creationDate: String? = nil
    }

    struct Variant: Hashable, Decodable {
        var digest: String? = nil
        var size: Int64? = nil
        var platform: Platform? = nil

        struct Platform: Hashable, Decodable {
            var architecture: String? = nil
            var os: String? = nil
            var variant: String? = nil
        }
    }

    var name: String? { configuration?.name }

    /// Registry host, e.g. "docker.io" or "ghcr.io". Nil for local/unnamed images.
    var host: String? {
        guard let name else { return nil }
        let first = name.components(separatedBy: "/").first ?? ""
        return first.contains(".") ? first : nil
    }

    /// Compact display name: host and the implicit "library/" scope removed.
    var displayName: String {
        guard let name else { return shortID }
        var text = name
        if let host { text = String(text.dropFirst(host.count + 1)) }
        if text.hasPrefix("library/") { text = String(text.dropFirst("library/".count)) }
        return text
    }

    var shortID: String { String(id.prefix(12)) }

    /// Size to display: prefer the native (arm64/linux) variant when present.
    var preferredSize: Int64? {
        let list = variants ?? []
        if let arm64 = list.first(where: { $0.platform?.architecture == "arm64" && $0.platform?.os == "linux" })?.size {
            return arm64
        }
        if let any = list.first(where: { ($0.platform?.architecture ?? "unknown") != "unknown" })?.size {
            return any
        }
        return list.first?.size
    }

    var creationDate: Date? { ContainerDate.parse(configuration?.creationDate) }
}

// MARK: - Resource history

/// A single per-container resource sample, taken on every poll.
/// Cumulative counters (network, disk) are stored as-is; rates are derived
/// between consecutive samples.
struct ResourceSample: Identifiable, Hashable {
    var id: Date { date }
    let date: Date
    /// Fraction of a single core.
    let cpu: Double?
    let memoryBytes: Int64?
    let memoryLimitBytes: Int64?
    let netRxBytes: Int64?
    let netTxBytes: Int64?
    let blockReadBytes: Int64?
    let blockWriteBytes: Int64?
}

/// One minute of aggregated activity for a container. Persisted to disk so
/// the 24-hour view and the per-row utilization strip survive app
/// restarts; the service prunes them to a rolling 24 hours.
struct MinuteBucket: Codable, Hashable {
    /// Unix time in whole minutes.
    var minute: Int
    /// Stats samples recorded in this minute.
    var samples: Int
    /// Samples whose CPU/network delta crossed the activity threshold.
    var activeSamples: Int
    /// Sum of per-sample CPU fractions; divide by `samples` for the mean.
    var cpuSum: Double
    /// Peak memory observed in this minute.
    var maxMem: Int64
}

// MARK: - Lifecycle events

struct ContainerEvent: Identifiable, Hashable, Codable {
    enum Kind: String, Hashable, Codable {
        case started
        case stopped
        case disappeared
    }

    let id: UUID
    let containerID: String
    let kind: Kind
    let date: Date

    init(id: UUID = UUID(), containerID: String, kind: Kind, date: Date) {
        self.id = id
        self.containerID = containerID
        self.kind = kind
        self.date = date
    }
}

// MARK: - JSON decoding (with lenient fallbacks)

enum ContainerJSON {
    static func containers(from data: Data) -> [ContainerInfo] {
        if let containers = try? JSONDecoder().decode([ContainerInfo].self, from: data) {
            return containers
        }
        // Fallback: keep rows visible even if the CLI output shape changes.
        struct Minimal: Decodable {
            let id: String?
            let status: MinimalStatus?

            struct MinimalStatus: Decodable {
                var state: String? = nil
            }
        }
        guard let minimal = try? JSONDecoder().decode([Minimal].self, from: data) else { return [] }
        return minimal.compactMap { item in
            guard let id = item.id else { return nil }
            var status = ContainerInfo.Status()
            status.state = item.status?.state
            return ContainerInfo(id: id, configuration: ContainerInfo.Configuration(), status: status)
        }
    }

    static func stats(from data: Data) -> [ContainerStats] {
        (try? JSONDecoder().decode([ContainerStats].self, from: data)) ?? []
    }

    static func images(from data: Data) -> [ImageInfo] {
        guard let entries = try? JSONDecoder().decode([ImageInfo].self, from: data) else { return [] }
        var seen = Set<String>()
        var result: [ImageInfo] = []
        // Prefer entries that carry a human-readable name when the same id appears twice.
        for image in entries.sorted(by: { !($0.name ?? "").isEmpty && ($1.name ?? "").isEmpty }) {
            guard !seen.contains(image.id) else { continue }
            seen.insert(image.id)
            result.append(image)
        }
        return result
    }

    static func system(from data: Data) -> SystemStatusInfo? {
        try? JSONDecoder().decode(SystemStatusInfo.self, from: data)
    }
}
