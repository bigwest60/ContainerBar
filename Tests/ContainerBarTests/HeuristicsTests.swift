import XCTest
@testable import ContainerBar

/// Unit tests for the pure heuristics that drive the UI: state parsing,
/// activity thresholds, crash-loop detection, pin matching, unused-image
/// accounting, bucket aggregation, and lenient JSON decoding.
@MainActor
final class HeuristicsTests: XCTestCase {

    // MARK: - Fixtures

    private func sample(
        _ date: Date,
        cpu: Double? = nil,
        mem: Int64? = nil,
        rx: Int64? = nil,
        tx: Int64? = nil
    ) -> ResourceSample {
        ResourceSample(
            date: date,
            cpu: cpu,
            memoryBytes: mem,
            memoryLimitBytes: nil,
            netRxBytes: rx,
            netTxBytes: tx,
            blockReadBytes: nil,
            blockWriteBytes: nil
        )
    }

    private func container(_ id: String, state: String, image: String? = nil) -> ContainerInfo {
        var configuration = ContainerInfo.Configuration()
        if let image { configuration.image = .init(reference: image) }
        var status = ContainerInfo.Status()
        status.state = state
        return ContainerInfo(id: id, configuration: configuration, status: status)
    }

    private func image(_ id: String, name: String?) -> ImageInfo {
        var configuration = ImageInfo.Configuration()
        configuration.name = name
        return ImageInfo(id: id, configuration: configuration, variants: nil)
    }

    private func event(_ id: String, _ kind: ContainerEvent.Kind, _ date: Date) -> ContainerEvent {
        ContainerEvent(containerID: id, kind: kind, date: date)
    }

    // MARK: - ContainerState

    func testContainerStateParsing() {
        XCTAssertEqual(ContainerState(raw: " RUNNING "), .running)
        XCTAssertEqual(ContainerState(raw: "stopped"), .stopped)
        XCTAssertEqual(ContainerState(raw: "dead"), .exited)
        XCTAssertEqual(ContainerState(raw: "removing"), .exited)
        XCTAssertEqual(ContainerState(raw: nil), .unknown)
        XCTAssertEqual(ContainerState(raw: "nonsense"), .unknown)

        XCTAssertTrue(ContainerState(raw: "stopped").isStopped)
        XCTAssertTrue(ContainerState(raw: "exited").isStopped)
        XCTAssertFalse(ContainerState(raw: "running").isStopped)

        XCTAssertTrue(ContainerState(raw: "starting").wasLive)
        XCTAssertTrue(ContainerState(raw: "stopping").wasLive)
        XCTAssertTrue(ContainerState(raw: "running").wasLive)
        XCTAssertFalse(ContainerState(raw: "stopped").wasLive)

        XCTAssertEqual(ContainerState(raw: "exited").label, "Exited")
        XCTAssertEqual(ContainerState.unknown.label, "Unknown")
    }

    // MARK: - Activity threshold (must stay consistent with strip, badge, ACT line)

    func testIsActiveThresholds() {
        let service = ContainerService()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // First sample for a container: assume active.
        XCTAssertTrue(service.isActive(sample(t0, cpu: 0), previous: nil))

        // CPU above 0.5% of one core counts as active.
        XCTAssertTrue(service.isActive(sample(t0, cpu: 0.01), previous: sample(t0.addingTimeInterval(-1), cpu: 0)))
        XCTAssertFalse(service.isActive(sample(t0, cpu: 0.005), previous: sample(t0.addingTimeInterval(-1), cpu: 0)))

        // Combined network delta above 512 B/s counts as active.
        let previous = sample(t0.addingTimeInterval(-2), rx: 0, tx: 0)
        XCTAssertFalse(service.isActive(sample(t0, cpu: 0, rx: 1024, tx: 0), previous: previous))
        XCTAssertTrue(service.isActive(sample(t0, cpu: 0, rx: 1025, tx: 0), previous: previous))

        // Non-advancing timestamps never count as activity.
        XCTAssertFalse(service.isActive(sample(t0, cpu: 1), previous: sample(t0, cpu: 0)))
    }

    // MARK: - Pins and system images

    func testIsPinnedTagScopedAndFamily() {
        // A pin containing a tag matches that reference by suffix only.
        XCTAssertFalse(ContainerService.isPinned("docker.io/library/x:1.0-baked", refs: ["docker.io/library/x:1.0"]))
        XCTAssertTrue(ContainerService.isPinned("docker.io/library/x:1.0", refs: ["docker.io/library/x:1.0"]))
        XCTAssertTrue(ContainerService.isPinned("docker.io/library/x:1.0", refs: ["x:1.0"]))

        // Bare words match a family by substring.
        XCTAssertTrue(ContainerService.isPinned("docker.io/library/example-ci-runner-docker:1.0", refs: ["example-ci-runner"]))
        XCTAssertTrue(ContainerService.isPinned("alpine:latest", refs: [" alpine "]))

        // Empty or whitespace pins match nothing.
        XCTAssertFalse(ContainerService.isPinned("alpine:latest", refs: ["", "   "]))
        XCTAssertFalse(ContainerService.isPinned("alpine:latest", refs: []))
    }

    func testIsSystemImage() {
        XCTAssertTrue(ContainerService.isSystemImage("ghcr.io/apple/containerization/vminit:0.5.0"))
        XCTAssertFalse(ContainerService.isSystemImage("alpine:latest"))
        // Substring matching over-protects on purpose: an image merely named
        // like the runtime's must never be reported as reclaimable.
        XCTAssertTrue(ContainerService.isSystemImage("ghcr.io/apple/containerization/vminit-extra:0.5.0"))
    }

    func testContainerStorageFolderAtStartup() throws {
        XCTAssertEqual(try ContainerCLI.systemStartArguments(storageFolder: ""), ["system", "start"])
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("Container storage " + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        XCTAssertEqual(try ContainerCLI.systemStartArguments(storageFolder: folder.path),
                       ["system", "start", "--app-root", folder.path])
        XCTAssertThrowsError(try ContainerCLI.systemStartArguments(storageFolder: folder.appendingPathComponent("offline").path))
        let file = folder.appendingPathComponent("file")
        try Data().write(to: file)
        XCTAssertThrowsError(try ContainerCLI.systemStartArguments(storageFolder: file.path))
    }

    // MARK: - Shell quoting

    func testShellQuote() {
        XCTAssertEqual(ContainerService.shellQuote("abc123"), "abc123")
        XCTAssertEqual(ContainerService.shellQuote("a b"), "'a b'")
        XCTAssertEqual(ContainerService.shellQuote("it's"), "'it'\\''s'")
    }

    func testShellCommandPreservesExecutablePathAndContainerID() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let executable = dir.appendingPathComponent("project's cli")
        try fm.createSymbolicLink(atPath: executable.path, withDestinationPath: "/bin/echo")

        let id = "demo $USER"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-fc", ContainerService.execCommand(path: executable.path, id: id)]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8),
                       "exec -it \(id) /bin/sh\n")
    }

    // MARK: - Failure messages

    func testFailureMessage() {
        let twoLines = ContainerCLI.failureMessage(
            command: ["list"],
            stderr: "Error: internalError: \"boom\"\ncause: nope\n",
            stdout: ""
        )
        XCTAssertTrue(twoLines.hasPrefix("internalError: \"boom\""), twoLines)
        XCTAssertTrue(twoLines.contains("(cause: nope)"), twoLines)

        // Usage blocks are noise; the first real line wins.
        let usage = ContainerCLI.failureMessage(
            command: ["image", "delete"],
            stderr: "",
            stdout: "Usage: container image delete\nError: nope\n"
        )
        XCTAssertEqual(usage, "nope")

        // No output at all: fall back to a generic message naming the verb.
        let empty = ContainerCLI.failureMessage(command: ["image", "delete", "--force"], stderr: "", stdout: "")
        XCTAssertEqual(empty, "container image failed")
    }

    // MARK: - Unused image accounting

    func testUnusedImageIDsRespectSystemAndPins() {
        let service = ContainerService()
        service.containers = [container("c1", state: "running", image: "alpine:latest")]
        service.images = [
            image("i1", name: "alpine:latest"),
            image("i2", name: "archlinux:latest"),
            image("i3", name: "ghcr.io/apple/containerization/vminit:0.5.0"),
            image("i4", name: "nginx:latest"),
        ]

        service.pinnedImageRefs = ["nginx"]
        XCTAssertEqual(service.unusedImageIDs, ["i2"], "referenced, system, and pinned images are not unused")

        service.pinnedImageRefs = []
        XCTAssertEqual(service.unusedImageIDs, ["i2", "i4"])
        XCTAssertEqual(service.pinnedImageIDs, [])
    }

    // MARK: - Crash loop and run duration

    func testCrashLoopingRequiresTwoObservedShortStops() {
        let now = Date()
        let service = ContainerService()

        // Two observed stops, each ending a run under two minutes: crash loop.
        service.events = [
            event("c", .stopped, now.addingTimeInterval(-100)),
            event("c", .started, now.addingTimeInterval(-110)),
            event("c", .stopped, now.addingTimeInterval(-500)),
            event("c", .started, now.addingTimeInterval(-510)),
        ]
        XCTAssertTrue(service.isCrashLooping(for: "c"))

        // One short stop is churn, not a loop.
        service.events = [
            event("c", .stopped, now.addingTimeInterval(-100)),
            event("c", .started, now.addingTimeInterval(-110)),
        ]
        XCTAssertFalse(service.isCrashLooping(for: "c"))

        // Long runs are normal restarts, not a loop.
        service.events = [
            event("c", .stopped, now.addingTimeInterval(-100)),
            event("c", .started, now.addingTimeInterval(-1100)),
            event("c", .stopped, now.addingTimeInterval(-2000)),
            event("c", .started, now.addingTimeInterval(-3000)),
        ]
        XCTAssertFalse(service.isCrashLooping(for: "c"))

        // Stops older than an hour do not count.
        service.events = [
            event("c", .stopped, now.addingTimeInterval(-7000)),
            event("c", .started, now.addingTimeInterval(-7010)),
            event("c", .stopped, now.addingTimeInterval(-7500)),
            event("c", .started, now.addingTimeInterval(-7510)),
        ]
        XCTAssertFalse(service.isCrashLooping(for: "c"))

        // CI delete/recreate churn disappears instead of stopping: never red.
        service.events = [
            event("c", .disappeared, now.addingTimeInterval(-100)),
            event("c", .started, now.addingTimeInterval(-110)),
            event("c", .disappeared, now.addingTimeInterval(-500)),
            event("c", .started, now.addingTimeInterval(-510)),
        ]
        XCTAssertFalse(service.isCrashLooping(for: "c"))
    }

    func testLastRunDuration() {
        let now = Date()
        let service = ContainerService()
        service.events = [
            event("c", .stopped, now),
            event("c", .started, now.addingTimeInterval(-300)),
        ]
        XCTAssertEqual(service.lastRunDuration(for: "c") ?? -1, 300, accuracy: 1)

        service.events = [event("c", .started, now)]
        XCTAssertNil(service.lastRunDuration(for: "c"))

        service.events = [
            event("c", .stopped, now.addingTimeInterval(-300)),
            event("c", .started, now),
        ]
        XCTAssertNil(service.lastRunDuration(for: "c"), "a stop before any start has no duration")
    }

    // MARK: - Minute buckets

    func testRecordBucketAggregates() {
        let service = ContainerService()
        let minute = Int(1_700_000_000 / 60)
        let base = Date(timeIntervalSince1970: Double(minute * 60))

        service.recordBucket(for: "c", sample:  sample(base.addingTimeInterval(5), cpu: 0.1, mem: 100), previous: nil)
        service.recordBucket(
            for: "c",
            sample: sample(base.addingTimeInterval(20), cpu: 0.2, mem: 300),
            previous: sample(base.addingTimeInterval(5), cpu: 0.1, mem: 100)
        )
        // Idle sample in the same minute: counted, but not active.
        service.recordBucket(
            for: "c",
            sample: sample(base.addingTimeInterval(40), cpu: 0, mem: 50),
            previous: sample(base.addingTimeInterval(20), cpu: 0.2, mem: 300)
        )

        let bucket = try! XCTUnwrap(service.minuteBuckets["c"]?[minute])
        XCTAssertEqual(bucket.minute, minute)
        XCTAssertEqual(bucket.samples, 3)
        XCTAssertEqual(bucket.activeSamples, 2)
        XCTAssertEqual(bucket.cpuSum, 0.3, accuracy: 1e-9)
        XCTAssertEqual(bucket.maxMem, 300)
    }

    func testHourlyActivityAndSummary() {
        let service = ContainerService()
        let minute = Int(1_700_000_000 / 60)
        let base = Date(timeIntervalSince1970: Double(minute * 60))
        let now = base.addingTimeInterval(30)

        // One active minute in the current hour.
        service.recordBucket(for: "c", sample:  sample(base.addingTimeInterval(5), cpu: 0.5, mem: 1), previous: nil)
        XCTAssertEqual(service.hourlyActivity(for: "c", hours: 3, now: now), [nil, nil, 1.0])
        let summary = try! XCTUnwrap(service.activitySummary24h(for: "c", now: now))
        XCTAssertEqual(summary.fraction, 1.0, accuracy: 1e-9)
        XCTAssertEqual(summary.observedMinutes, 1)

        // An idle minute in the previous hour: observed, but not active.
        let prev = Date(timeIntervalSince1970: Double((minute - 60) * 60) + 5)
        service.recordBucket(for: "c", sample:  sample(prev, cpu: 0), previous: sample(prev.addingTimeInterval(-1), cpu: 0))
        XCTAssertEqual(service.hourlyActivity(for: "c", hours: 3, now: now), [nil, 0.0, 1.0])
        let both = try! XCTUnwrap(service.activitySummary24h(for: "c", now: now))
        XCTAssertEqual(both.fraction, 0.5, accuracy: 1e-9)
        XCTAssertEqual(both.observedMinutes, 2)

        // Unknown containers have no history at all.
        XCTAssertEqual(service.hourlyActivity(for: "nope", hours: 3, now: now), [])
        XCTAssertNil(service.activitySummary24h(for: "nope", now: now))
    }

    // MARK: - Monitor window label

    func testWindowLabel() {
        XCTAssertEqual(ContainerRowView.windowLabel(1440), "24h")
        XCTAssertEqual(ContainerRowView.windowLabel(90), "1h 30m")
        XCTAssertEqual(ContainerRowView.windowLabel(60), "1h")
        XCTAssertEqual(ContainerRowView.windowLabel(5), "5m")
        XCTAssertEqual(ContainerRowView.windowLabel(0), "0m")
    }

    // MARK: - Lenient JSON decoding

    func testContainerJSONFallbackKeepsRowsVisible() {
        // A shape change that breaks the strict decode must not blank the list.
        let broken = Data(#"[{"id":"a","configuration":{},"status":{"state":"running","networks":"oops"}}]"#.utf8)
        let containers = ContainerJSON.containers(from: broken)
        XCTAssertEqual(containers.count, 1)
        XCTAssertEqual(containers.first?.state, .running)
        XCTAssertNil(containers.first?.imageReference)

        let good = Data(#"[{"id":"a","configuration":{"image":{"reference":"alpine:latest"}},"status":{"state":"running"}}]"#.utf8)
        XCTAssertEqual(ContainerJSON.containers(from: good).first?.imageReference, "alpine:latest")
    }

    func testImageListPrefersNamedDuplicateIDs() {
        let data = Data(
            #"[{"id":"x","configuration":{}},{"id":"x","configuration":{"name":"alpine:latest"}}]"#.utf8
        )
        let images = ContainerJSON.images(from: data)
        XCTAssertEqual(images.count, 1)
        XCTAssertEqual(images.first?.name, "alpine:latest")
    }
}