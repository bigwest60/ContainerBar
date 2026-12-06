import Foundation
import AppKit
import ServiceManagement
import UserNotifications

// MARK: - Service

@MainActor
final class ContainerService: ObservableObject {

    // MARK: Published state

    @Published var containers: [ContainerInfo] = []
    @Published private(set) var stats: [String: ContainerStats] = [:]
    @Published var images: [ImageInfo] = []
    @Published private(set) var system: SystemStatusInfo?
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var cliPath: String?
    @Published private(set) var busy: Set<String> = []
    @Published private(set) var isBusyGlobal = false
    @Published private(set) var toast: Toast?
    /// Rolling per-container resource samples (for sparklines), newest last.
    @Published private(set) var history: [String: [ResourceSample]] = [:]
    /// Recent lifecycle events (starts/stops/disappearances), newest first.
    @Published var events: [ContainerEvent] = []
    @Published private(set) var diskInfo: DiskInfo?
    /// Consecutive poll cycles where the container list fetch failed.
    @Published private(set) var consecutiveFailures = 0
    @Published private(set) var lastError: String?

    struct Toast: Equatable {
        enum Kind: Equatable { case info, success, error }
        let kind: Kind
        let message: String
    }

    struct FailureNotice {
        let message: String
        let lastGood: Date?
    }

    /// Non-nil when repeated polls have failed while the runtime believes
    /// it should be running. Without this the panel silently shows stale
    /// data — the failure mode that hid a dead poller once already.
    var cliFailureNotice: FailureNotice? {
        guard consecutiveFailures >= 2 else { return nil }
        // Services stopped is an explained state with its own empty state;
        // only unexplained failures deserve the banner.
        if let system, !system.isRunning { return nil }
        return FailureNotice(message: lastError ?? "unknown error", lastGood: lastUpdated)
    }

    // MARK: Settings

    private enum Keys {
        static let interval = "refreshInterval"
        static let viewedFolders = "viewedContainerFolders"
        static let storageFolder = "containerStorageFolder"
        static let cliPath = "cliPath"
        static let notificationLogPreviews = "notificationLogPreviews"
        static let notifications = "notificationsEnabled"
        static let idleThreshold = "idleThresholdMinutes"
        static let autoStopIdle = "autoStopIdleEnabled"
        static let autoStopMinutes = "autoStopIdleMinutes"
        static let pinnedImages = "pinnedImageRefs"
    }

    @Published var refreshInterval: Double {
        didSet {
            UserDefaults.standard.set(refreshInterval, forKey: Keys.interval)
            if started { startPolling() }
        }
    }

    @Published var viewedFolders: [String] {
        didSet { UserDefaults.standard.set(viewedFolders, forKey: Keys.viewedFolders) }
    }

    @Published var storageFolder: String {
        didSet { UserDefaults.standard.set(storageFolder, forKey: Keys.storageFolder) }
    }

    @Published var cliPathSetting: String {
        didSet { UserDefaults.standard.set(cliPathSetting, forKey: Keys.cliPath) }
    }

    @Published var notificationsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(notificationsEnabled, forKey: Keys.notifications)
            if notificationsEnabled { requestNotificationAuthorization() }
        }
    }

    @Published var notificationLogPreviews: Bool {
        didSet { UserDefaults.standard.set(notificationLogPreviews, forKey: Keys.notificationLogPreviews) }
    }

    @Published var launchAtLogin: Bool {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    /// Minutes of combined CPU/network silence before a running container
    /// is badged as idle. CI runners sit around after jobs finish; a hung
    /// runner looks identical to an idle one, so this covers both.
    @Published var idleThresholdMinutes: Int {
        didSet { UserDefaults.standard.set(idleThresholdMinutes, forKey: Keys.idleThreshold) }
    }

    /// When enabled, running containers that have been idle longer than
    /// `autoStopIdleMinutes` are stopped automatically (with a note).
    @Published var autoStopIdleEnabled: Bool {
        didSet { UserDefaults.standard.set(autoStopIdleEnabled, forKey: Keys.autoStopIdle) }
    }

    @Published var autoStopIdleMinutes: Int {
        didSet { UserDefaults.standard.set(autoStopIdleMinutes, forKey: Keys.autoStopMinutes) }
    }

    /// Image-reference pins excluded from unused/reclaimable accounting.
    /// A pin with a tag matches that reference exactly; a bare word matches
    /// a family by substring. "Unused" cannot tell garbage from warm cache
    /// or a deliberate fallback tag, so pins make the count trustworthy.
    @Published var pinnedImageRefs: [String] {
        didSet { UserDefaults.standard.set(pinnedImageRefs, forKey: Keys.pinnedImages) }
    }

    // MARK: Private

    private var cli: ContainerCLI?
    private var pollTask: Task<Void, Never>?
    private var panelVisible = false
    private static let historyLimit = 400

    /// Last observed state per container id. Kept (not deleted) when a
    /// container disappears so the "disappeared" event is recorded exactly
    /// once, and so a same-named container reappearing is still tracked.
    ///
    /// Note: the CLI exposes no per-instance container id (the `id` field
    /// is the name, and `configuration.creationDate` is the *image's*
    /// creation date, identical for containers from the same image), so a
    /// stop-then-start cannot be reliably told apart from a delete-then-
    /// recreate. The crash-loop alarm therefore relies on *observed*
    /// stop states instead.
    private struct ContainerSnapshot {
        var state: ContainerState
        /// Set once a "disappeared" event has been recorded for this id,
        /// so it is not recorded again on every subsequent poll.
        var goneRecorded = false
        /// When this container was last observed in the list. Gone
        /// snapshots older than a day are pruned (see trackLifecycle).
        var lastSeen = Date()
    }
    private var previousStates: [String: ContainerSnapshot] = [:]
    private var autoStopping: Set<String> = []
    private var lastImageFetch: Date?
    private var started = false

    init() {
        let defaults = UserDefaults.standard
        refreshInterval = defaults.object(forKey: Keys.interval) as? Double ?? 3
        viewedFolders = defaults.stringArray(forKey: Keys.viewedFolders) ?? []
        storageFolder = defaults.string(forKey: Keys.storageFolder) ?? ""
        cliPathSetting = defaults.string(forKey: Keys.cliPath) ?? ""
        notificationLogPreviews = defaults.bool(forKey: Keys.notificationLogPreviews)
        notificationsEnabled = defaults.bool(forKey: Keys.notifications)
        idleThresholdMinutes = defaults.object(forKey: Keys.idleThreshold) as? Int ?? 15
        autoStopIdleEnabled = defaults.bool(forKey: Keys.autoStopIdle)
        autoStopIdleMinutes = defaults.object(forKey: Keys.autoStopMinutes) as? Int ?? 60
        pinnedImageRefs = defaults.stringArray(forKey: Keys.pinnedImages) ?? []
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
        loadEvents()
    }

    // MARK: Derived

    var runningCount: Int { containers.filter(\.isRunning).count }
    var hasStoppedContainers: Bool { containers.contains { !$0.isRunning } }

    // MARK: Lifecycle

    func startIfNeeded() {
        guard !started else { return }
        started = true
        rebuildCLI()
        DebugLog.line("startIfNeeded: cliPath=\(cliPath ?? "nil")")
        loadBucketsIfNeeded()
        if notificationsEnabled { requestNotificationAuthorization() }
        startPolling()
    }

    func reconfigureCLI() {
        rebuildCLI()
        Task { await refresh(force: true) }
    }

    private func rebuildCLI() {
        if let detected = ContainerCLI.detectPath(preferred: cliPathSetting) {
            cli = ContainerCLI(path: detected)
            cliPath = detected
            return
        }
        cli = nil
        cliPath = nil
        // The fast paths missed. The login-shell lookup spawns /bin/zsh and
        // can be slow (or hang on a bad .zshrc), so it runs off the main
        // thread with bounded deadlines and adopts its result when it lands.
        Task.detached { [weak self] in
            guard let self else { return }
            let found = ContainerCLI.detectPathViaLoginShell()
            guard let found else { return }
            await MainActor.run {
                guard self.cli == nil else { return }
                self.cli = ContainerCLI(path: found)
                self.cliPath = found
                DebugLog.line("CLI found via login shell: \(found)")
                Task { await self.refresh(force: true) }
            }
        }
    }

    // MARK: Polling

    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            var lastBeat = Date.distantPast
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                let now = Date()
                if now.timeIntervalSince(lastBeat) >= 60 {
                    lastBeat = now
                    DebugLog.line("poll heartbeat: containers=\(self.containers.count)")
                }
                // Sleep in small increments and re-check the desired
                // interval, so opening or closing the panel (or a crash
                // loop starting) takes effect within ~0.5 s instead of
                // after a long backoff sleep.
                let planned = self.currentInterval
                let deadline = Date().addingTimeInterval(planned)
                while Date() < deadline && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    if self.currentInterval != planned { break }
                }
            }
        }
    }

    /// Poll faster while the panel is open so sparklines and rates feel
    /// live; back off well beyond the configured interval while closed —
    /// each poll spawns three CLI processes, and a menu-bar app runs for
    /// weeks. An active crash loop keeps the configured cadence so its
    /// stops stay observable.
    var currentInterval: Double {
        let base = max(1, refreshInterval)
        if panelVisible { return min(base, 1.5) }
        if containers.contains(where: { isCrashLooping(for: $0.id) }) { return base }
        return max(base, 30)
    }

    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        if visible {
            // The backoff sleep may be up to 30 s old; refresh immediately
            // so the panel never opens onto stale data.
            Task { await refresh() }
        }
    }

    // MARK: Refresh

    func refresh(force: Bool = false) async {
        guard !isRefreshing else { return }
        guard let cli else {
            DebugLog.line("refresh skipped: cli=nil")
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        // Images change rarely; their JSON payload is the largest by far.
        let needImages = force || lastImageFetch.map { Date().timeIntervalSince($0) > 60 } ?? true

        async let listTask: Result<Data, Error> = {
            do { return .success(try await cli.runJSON(["list", "--all", "--format", "json"])) }
            catch { return .failure(error) }
        }()
        async let statsTask: Result<Data, Error> = {
            do { return .success(try await cli.runJSON(["stats", "--no-stream", "--format", "json"])) }
            catch { return .failure(error) }
        }()
        async let systemTask: Result<Data, Error> = {
            do { return .success(try await cli.runJSON(["system", "status", "--format", "json"])) }
            catch { return .failure(error) }
        }()

        let (listResult, statsResult, systemResult) = await (listTask, statsTask, systemTask)
        let listFailed: Bool = { if case .failure = listResult { return true }; return false }()

        var gotSystemStatus = false
        if case .success(let data) = systemResult {
            if let sys = ContainerJSON.system(from: data) {
                system = sys
                gotSystemStatus = true
            }
        }

        if case .success(let data) = listResult {
            containers = ContainerJSON.containers(from: data)
            // Honest freshness: only stamp lastUpdated when the container
            // list actually arrived, so the footer can't claim "updated
            // just now" after a fully failed poll.
            lastUpdated = Date()
            consecutiveFailures = 0
            lastError = nil
        } else if case .failure(let error) = listResult {
            consecutiveFailures += 1
            lastError = error.localizedDescription
            if !gotSystemStatus {
                // The usual cause is the container services being down.
                let message = error.localizedDescription
                if message.contains("not running") || message.lowercased().contains("connection") {
                    system = SystemStatusInfo(status: "stopped", client: nil, server: nil, resources: nil)
                }
            }
        }

        if case .success(let data) = statsResult {
            let entries = ContainerJSON.stats(from: data)
            stats = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            recordSamples(entries)
            updateLastActivity()
        } else {
            stats = [:]
        }

        if needImages {
            do {
                let data = try await cli.runJSON(["image", "list", "--format", "json"], timeout: 30)
                images = ContainerJSON.images(from: data)
                lastImageFetch = Date()
            } catch {
                // Non-fatal: the image list simply stays stale.
            }
        }

        trackLifecycle()
        autoStopIdleContainers()
        updateDiskInfo()
        var summary = "refresh done: containers=\(containers.count) running=\(runningCount) images=\(images.count)"
        if listFailed { summary += " list=FAILED" }
        if consecutiveFailures > 0 { summary += " consecutive=\(consecutiveFailures)" }
        DebugLog.line(summary)
    }

    // MARK: Disk

    struct DiskInfo {
        let imageBytes: Int64
        let reclaimableBytes: Int64
        let volumeFreeBytes: Int64?
        let volumeTotalBytes: Int64?
    }

    /// Totals for the footer's disk line: stored image sizes, how much of
    /// that is reclaimable (unused, non-system), and free space on the
    /// volume holding the container data root (which may be an external
    /// drive, as it is on this machine).
    private func updateDiskInfo() {
        let imageBytes = Int64(images.compactMap(\.preferredSize).reduce(0) { $0 + $1 })
        let unused = unusedImageIDs
        let reclaimableBytes = Int64(
            images.filter { unused.contains($0.id) }
                .compactMap(\.preferredSize)
                .reduce(0) { $0 + $1 }
        )
        var free: Int64? = nil
        var total: Int64? = nil
        if let root = system?.paths?.appRoot {
            let path = (root as NSString).expandingTildeInPath
            var buf = statfs()
            if statfs(path, &buf) == 0 {
                free = Int64(buf.f_bavail) * Int64(buf.f_bsize)
                total = Int64(buf.f_blocks) * Int64(buf.f_bsize)
            }
        }
        diskInfo = DiskInfo(
            imageBytes: imageBytes,
            reclaimableBytes: reclaimableBytes,
            volumeFreeBytes: free,
            volumeTotalBytes: total
        )
    }

    // MARK: Crash-loop heuristic

    /// Duration of the container's most recent completed run (started →
    /// stopped/disappeared), or nil if it has not completed a run since
    /// tracking began.
    func lastRunDuration(for id: String) -> TimeInterval? {
        // events are newest-first
        let evts = events.filter { $0.containerID == id }
        guard let end = evts.first(where: { $0.kind == .stopped || $0.kind == .disappeared }) else {
            return nil
        }
        guard let start = evts.first(where: { $0.kind == .started && $0.date <= end.date }) else {
            return nil
        }
        let duration = end.date.timeIntervalSince(start.date)
        return duration > 0 ? duration : nil
    }

    /// True when there is hard evidence of a crash loop: at least two runs
    /// in the last hour that ended in an *observed stop* (the container was
    /// seen in its stopped state — a deleted-and-recreated container
    /// instead disappears from the list) and were under two minutes.
    /// CI delete/recreate churn never produces observed stops, so a runner
    /// that is merely recycling stays orange (churning), not red.
    func isCrashLooping(for id: String) -> Bool {
        let cutoff = Date().addingTimeInterval(-3600)
        var shortStops = 0
        // `events` is newest-first, so the *first* matching start before a
        // stop is the one that began the run which that stop ended.
        for event in events where event.containerID == id && event.kind == .stopped && event.date >= cutoff {
            guard let start = events.first(where: {
                $0.containerID == id && $0.kind == .started && $0.date < event.date
            }) else { continue }
            if event.date.timeIntervalSince(start.date) < 120 {
                shortStops += 1
            }
        }
        return shortStops >= 2
    }

    // MARK: Resource history & lifecycle

    private func recordSamples(_ entries: [ContainerStats]) {
        let now = Date()
        var bucketsTouched = false
        for entry in entries {
            let sample = ResourceSample(
                date: now,
                cpu: entry.cpuUtilization,
                memoryBytes: entry.memoryUsageBytes,
                memoryLimitBytes: entry.memoryLimitBytes,
                netRxBytes: entry.networkRxBytes,
                netTxBytes: entry.networkTxBytes,
                blockReadBytes: entry.blockReadBytes,
                blockWriteBytes: entry.blockWriteBytes
            )
            var series = history[entry.id] ?? []
            let previous = series.last
            series.append(sample)
            if series.count > Self.historyLimit {
                series.removeFirst(series.count - Self.historyLimit)
            }
            history[entry.id] = series
            recordBucket(for: entry.id, sample: sample, previous: previous)
            bucketsTouched = true
        }
        // Drop series for containers that have been gone for a while.
        let cutoff = now.addingTimeInterval(-1800)
        for (id, series) in history where series.last.map({ $0.date < cutoff }) == true {
            history[id] = nil
        }
        if bucketsTouched { saveBucketsIfStale(now: now) }
    }

    // MARK: 24-hour activity buckets

    /// Per-container per-minute activity aggregates, keyed by container id
    /// then Unix minute. The in-memory sample history only covers ~10-20
    /// minutes, so the 24-hour view and the utilization strip need their
    /// own persisted store.
    var minuteBuckets: [String: [Int: MinuteBucket]] = [:]
    private var bucketsLoaded = false
    private var lastBucketSave: Date?

    private static let bucketKeepMinutes = 1440

    private static var bucketsFileURL: URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("local.containerbar", isDirectory: true)
            .appendingPathComponent("minute-buckets.json")
    }

    private func loadBucketsIfNeeded() {
        guard !bucketsLoaded else { return }
        bucketsLoaded = true
        guard let url = Self.bucketsFileURL,
              let data = try? Data(contentsOf: url),
              let loaded = try? JSONDecoder().decode([String: [Int: MinuteBucket]].self, from: data)
        else { return }
        let cutoff = minuteCutoff()
        minuteBuckets = loaded.reduce(into: [String: [Int: MinuteBucket]]()) { result, entry in
            let kept = entry.value.filter { $0.key >= cutoff }
            if !kept.isEmpty { result[entry.key] = kept }
        }
        let minutes = minuteBuckets.values.reduce(0) { $0 + $1.count }
        DebugLog.line("buckets loaded: \(minuteBuckets.count) containers, \(minutes) minutes")
    }

    private func minuteCutoff(now: Date = Date()) -> Int {
        Int(now.timeIntervalSince1970 / 60) - Self.bucketKeepMinutes
    }

    func recordBucket(for id: String, sample: ResourceSample, previous: ResourceSample?) {
        let minute = Int(sample.date.timeIntervalSince1970 / 60)
        var minutes = minuteBuckets[id] ?? [:]
        var bucket = minutes[minute] ?? MinuteBucket(minute: minute, samples: 0, activeSamples: 0, cpuSum: 0, maxMem: 0)
        bucket.samples += 1
        if isActive(sample, previous: previous) { bucket.activeSamples += 1 }
        bucket.cpuSum += sample.cpu ?? 0
        bucket.maxMem = max(bucket.maxMem, sample.memoryBytes ?? 0)
        minutes[minute] = bucket
        minuteBuckets[id] = minutes
    }

    /// Throttled so a 1.5 s poll cadence does not rewrite the file every
    /// cycle; five minutes of data at worst is lost on a crash.
    private func saveBucketsIfStale(now: Date = Date()) {
        if let last = lastBucketSave, now.timeIntervalSince(last) < 300 { return }
        saveBuckets()
    }

    private func saveBuckets() {
        lastBucketSave = Date()
        // Prune here rather than per sample: once per save is plenty.
        let cutoff = minuteCutoff()
        minuteBuckets = minuteBuckets.reduce(into: [String: [Int: MinuteBucket]]()) { result, entry in
            let kept = entry.value.filter { $0.key >= cutoff }
            if !kept.isEmpty { result[entry.key] = kept }
        }
        guard let url = Self.bucketsFileURL else { return }
        do {
            let data = try JSONEncoder().encode(minuteBuckets)
            try data.write(to: url, options: .atomic)
            DebugLog.line("buckets saved: \(minuteBuckets.count) containers")
        } catch {
            DebugLog.line("buckets save failed: \(error.localizedDescription)")
        }
    }

    /// Sorted minute buckets for a container, oldest first.
    func buckets(for id: String) -> [MinuteBucket] {
        guard let minutes = minuteBuckets[id] else { return [] }
        return minutes.values.sorted { $0.minute < $1.minute }
    }

    /// Activity fraction (0...1) per hour for the last `hours` hours,
    /// oldest first; nil where an hour has no observed minutes at all.
    /// The denominator is observed minutes, so app downtime mid-hour does
    /// not read as idle time.
    func hourlyActivity(for id: String, hours: Int = 24, now: Date = Date()) -> [Double?] {
        let all = buckets(for: id)
        guard !all.isEmpty else { return [] }
        let currentHour = Int(now.timeIntervalSince1970 / 60) / 60
        var active: [Int: Int] = [:]
        var observed: [Int: Int] = [:]
        for bucket in all {
            let hour = bucket.minute / 60
            observed[hour, default: 0] += 1
            if bucket.activeSamples > 0 { active[hour, default: 0] += 1 }
        }
        return (0..<hours).map { offset in
            let hour = currentHour - (hours - 1 - offset)
            guard let seen = observed[hour], seen > 0 else { return nil }
            return Double(active[hour] ?? 0) / Double(seen)
        }
    }

    /// Share of the observed last-24h window the container showed
    /// activity, plus how many minutes of that window were observed.
    func activitySummary24h(for id: String, now: Date = Date()) -> (fraction: Double, observedMinutes: Int)? {
        let cutoffMinute = Int(now.addingTimeInterval(-86_400).timeIntervalSince1970 / 60)
        let recent = buckets(for: id).filter { $0.minute >= cutoffMinute }
        guard !recent.isEmpty else { return nil }
        let activeMinutes = recent.filter { $0.activeSamples > 0 }.count
        return (Double(activeMinutes) / Double(recent.count), recent.count)
    }

    /// Tracks container start/stop/disappear transitions, feeds the event log,
    /// and posts notifications (log previews are opt-in).
    private func trackLifecycle() {
        let now = Date()
        var newEvents: [ContainerEvent] = []

        for container in containers {
            guard let previous = previousStates[container.id] else {
                if container.isRunning, !isDuplicateFirstSightingStart(container.id, at: now) {
                    newEvents.append(ContainerEvent(containerID: container.id, kind: .started, date: now))
                    lastActivity[container.id] = now
                }
                continue
            }
            if previous.state.wasLive, container.isStopped {
                newEvents.append(ContainerEvent(containerID: container.id, kind: .stopped, date: now))
                notifyStopped(container.id)
            } else if container.isRunning, !previous.state.isRunning {
                newEvents.append(ContainerEvent(containerID: container.id, kind: .started, date: now))
                // A restart is activity by definition. The first sample after
                // the stop gap spans the whole gap, which would dilute the
                // start burst below the idle threshold and misreport a long
                // idle duration for a freshly started container.
                lastActivity[container.id] = now
            }
        }

        let currentIDs = Set(containers.map(\.id))
        for (id, previous) in previousStates where !currentIDs.contains(id) {
            if previous.state.wasLive, !previous.goneRecorded {
                newEvents.append(ContainerEvent(containerID: id, kind: .disappeared, date: now))
                if notificationsEnabled {
                    postNotification(
                        title: "Container removed: \(id)",
                        body: "It was running moments ago but is no longer listed (probably deleted by its owner)."
                    )
                }
            }
        }

        if !newEvents.isEmpty {
            events = Array((newEvents + events).prefix(100))
            saveEvents()
            for event in newEvents {
                DebugLog.line("event: \(event.kind) \(event.containerID)")
            }
        }

        // Keep snapshots of disappeared containers (flagged gone) so the
        // disappeared event is not repeated on every poll. New containers
        // are upserted so they get a snapshot on first sighting.
        var updated = previousStates
        for id in previousStates.keys where !currentIDs.contains(id) {
            var gone = updated[id]!
            gone.goneRecorded = true
            updated[id] = gone
        }
        for container in containers {
            updated[container.id] = ContainerSnapshot(state: container.state, lastSeen: now)
        }
        // Prune snapshots of containers that vanished more than a day ago:
        // they only exist to suppress duplicate "disappeared" events, and
        // CI container names churn constantly, so keeping every name
        // forever would grow this dictionary without bound.
        let pruneCutoff = now.addingTimeInterval(-86_400)
        updated = updated.filter { !($0.value.goneRecorded && $0.value.lastSeen < pruneCutoff) }
        previousStates = updated
    }

    /// After an app restart every running container is a "first sighting".
    /// If the last persisted event for that id is a start (no stop or
    /// removal after it), the container was already running when tracking
    /// last paused — this is the same run, not a new one, so don't record
    /// a duplicate start or app restarts would inflate flap counts.
    private func isDuplicateFirstSightingStart(_ id: String, at now: Date) -> Bool {
        guard let last = events.first(where: { $0.containerID == id }) else { return false }
        return last.kind == .started
    }

    // MARK: Idle detection

    /// When each running container last showed activity. Kept across
    /// refreshes so idle duration is not capped by the in-memory sample
    /// history (400 samples ≈ 10–20 min), which would break the badge and
    /// the auto-stop threshold for longer-idle containers.
    private var lastActivity: [String: Date] = [:]

    func isActive(_ current: ResourceSample, previous: ResourceSample?) -> Bool {
        guard let previous else { return true } // first sample: assume active
        let dt = current.date.timeIntervalSince(previous.date)
        guard dt > 0 else { return false }
        let cpu = current.cpu ?? 0
        let rx = Double((current.netRxBytes ?? 0) - (previous.netRxBytes ?? 0)) / dt
        let tx = Double((current.netTxBytes ?? 0) - (previous.netTxBytes ?? 0)) / dt
        return cpu > 0.005 || rx + tx > 512
    }

    private func updateLastActivity() {
        let now = Date()
        for container in containers where container.isRunning {
            guard let samples = history[container.id], samples.count >= 2 else {
                lastActivity[container.id] = lastActivity[container.id] ?? now
                continue
            }
            let previous = samples[samples.count - 2], current = samples[samples.count - 1]
            if isActive(current, previous: previous) {
                lastActivity[container.id] = current.date
            }
            // Otherwise keep the stored timestamp: the last active moment.
        }
        let ids = Set(containers.map(\.id))
        for id in lastActivity.keys where !ids.contains(id) {
            lastActivity[id] = nil
        }
    }

    /// The most recent sample at which the container was doing anything:
    /// CPU above 0.5% of one core, or network above 512 B/s in either
    /// direction. Combines the running session state with a scan of the
    /// available sample history (covers activity between updates).
    func lastActiveDate(for id: String) -> Date? {
        let fromState = lastActivity[id]
        let fromHistory = historyLastActive(for: id)
        switch (fromState, fromHistory) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    private func historyLastActive(for id: String) -> Date? {
        guard let samples = history[id], samples.count >= 2 else { return nil }
        var lastActive = samples[0].date
        for i in 1..<samples.count {
            if isActive(samples[i], previous: samples[i - 1]) {
                lastActive = samples[i].date
            }
        }
        return lastActive
    }

    /// Whole minutes the container has been idle, or nil if it is not
    /// running or has not been quiet for the configured threshold.
    func idleMinutes(for id: String) -> Int? {
        guard let container = containers.first(where: { $0.id == id }), container.isRunning,
              let lastActive = lastActiveDate(for: id) else { return nil }
        let idle = Date().timeIntervalSince(lastActive)
        guard idle >= Double(idleThresholdMinutes) * 60 else { return nil }
        return max(1, Int(idle / 60))
    }

    /// Stops running containers that have been idle past the auto-stop
    /// threshold. Guarded per-container so a slow `stop` cannot retrigger.
    private func autoStopIdleContainers() {
        guard autoStopIdleEnabled, let cli else { return }
        let limit = Double(autoStopIdleMinutes) * 60
        for container in containers where container.isRunning {
            guard !autoStopping.contains(container.id), !busy.contains(container.id) else { continue }
            guard let lastActive = lastActiveDate(for: container.id) else { continue }
            let idle = Date().timeIntervalSince(lastActive)
            guard idle >= limit else { continue }
            autoStopping.insert(container.id)
            let minutes = Int(idle / 60)
            DebugLog.line("auto-stop: \(container.id) idle \(minutes)m")
            Task { [weak self] in
                do {
                    _ = try await cli.run(["stop", container.id], timeout: 60)
                    self?.showToast(kind: .success, message: "Auto-stopped \(container.id) (idle \(minutes)m)")
                    if self?.notificationsEnabled == true {
                        self?.postNotification(
                            title: "Auto-stopped: \(container.id)",
                            body: "It had been idle for \(minutes) minutes. Start it again when you need it."
                        )
                    }
                } catch {
                    self?.showToast(kind: .error, message: "Auto-stop failed for \(container.id): \(error.localizedDescription)")
                }
                self?.autoStopping.remove(container.id)
                await self?.refresh(force: true)
            }
        }
    }

    // MARK: Logs

    /// Fetches a log tail for display in the panel. `boot: true` returns
    /// the VM boot log instead (useful when a container refuses to start).
    func fetchLogs(containerID: String, lines: Int = 120, boot: Bool = false) async -> String {
        guard let cli else { return "(container CLI not found)" }
        var args = ["logs"]
        if boot { args.append("--boot") }
        args += ["-n", "\(lines)", containerID]
        do {
            let output = try await cli.run(args, timeout: 15)
            var text = output.stdoutText
            if !output.stderrTrimmed.isEmpty { text += (text.isEmpty ? "" : "\n") + output.stderrTrimmed }
            // Keep the pane bounded no matter how chatty the container is.
            let all = text.split(separator: "\n").map(String.init)
            return all.suffix(200).joined(separator: "\n")
        } catch {
            return "(log fetch failed: \(error.localizedDescription))"
        }
    }

    // MARK: Event persistence

    /// Lifecycle events survive app restarts so the restart ("flap") count
    /// reflects a true rolling hour, not just the current app session.
    private static var eventsFileURL: URL? {
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("local.containerbar", isDirectory: true)
        guard let dir else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("lifecycle-events.json")
    }

    private func loadEvents() {
        guard let url = Self.eventsFileURL,
              let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([ContainerEvent].self, from: data) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        events = decoded.filter { $0.date >= cutoff }
    }

    private func saveEvents() {
        guard let url = Self.eventsFileURL else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(events) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func notifyStopped(_ containerID: String) {
        guard notificationsEnabled else { return }
        let title = "Container stopped: \(containerID)"
        let fallback = "State changed from running to exited."
        guard notificationLogPreviews else {
            postNotification(title: title, body: fallback)
            return
        }
        Task { [weak self] in
            guard let self, let cli = self.cli else { return }
            var tail = ""
            do {
                let output = try await cli.run(["logs", "-n", "8", containerID], timeout: 15)
                let lines = output.stdoutText
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                tail = lines.suffix(2).joined(separator: " … ")
            } catch {
                // Container is probably already deleted; the generic note suffices.
            }
            guard self.notificationsEnabled else { return }
            let body = tail.isEmpty || !self.notificationLogPreviews
                ? fallback
                : "Last log: \(String(tail.prefix(180)))"
            self.postNotification(title: title, body: body)
        }
    }

    // MARK: Notifications

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, error in
            guard let error else { return }
            Task { @MainActor in
                self.showToast(kind: .error, message: "Notifications unavailable: \(error.localizedDescription)")
            }
        }
    }

    private func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: Actions

    func startContainer(_ container: ContainerInfo) {
        runContainerAction(container.id, "Started", ["start", container.id])
    }

    func stopContainer(_ container: ContainerInfo) {
        runContainerAction(container.id, "Stopping", ["stop", container.id])
    }

    func deleteContainer(_ container: ContainerInfo, force: Bool) {
        var args = ["delete"]
        if force { args.append("--force") }
        args.append(container.id)
        runContainerAction(container.id, "Deleted", args)
    }

    private func runContainerAction(_ id: String, _ label: String, _ args: [String]) {
        Task {
            guard let cli, !busy.contains(id) else { return }
            busy.insert(id)
            defer { busy.remove(id) }
            do {
                _ = try await cli.run(args, timeout: 60)
                showToast(kind: .success, message: "\(label) \(id)")
            } catch {
                showToast(kind: .error, message: error.localizedDescription)
            }
            await refresh(force: true)
        }
    }

    func pullImage(_ reference: String) {
        let ref = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else { return }
        Task {
            guard let cli, !isBusyGlobal else { return }
            isBusyGlobal = true
            defer { isBusyGlobal = false }
            do {
                _ = try await cli.run(["image", "pull", ref], timeout: 600)
                showToast(kind: .success, message: "Pulled \(ref)")
            } catch {
                showToast(kind: .error, message: error.localizedDescription)
            }
            await refresh(force: true)
        }
    }

    func deleteImage(_ image: ImageInfo) {
        let reference = image.name ?? image.id
        Task {
            guard let cli, !isBusyGlobal else { return }
            isBusyGlobal = true
            defer { isBusyGlobal = false }
            do {
                _ = try await cli.run(["image", "delete", reference])
                showToast(kind: .success, message: "Deleted image \(image.displayName)")
            } catch {
                showToast(kind: .error, message: error.localizedDescription)
            }
            await refresh(force: true)
        }
    }

    func pruneStoppedContainers() {
        Task {
            guard let cli, !isBusyGlobal else { return }
            isBusyGlobal = true
            defer { isBusyGlobal = false }
            do {
                _ = try await cli.run(["prune"])
                showToast(kind: .success, message: "Pruned stopped containers")
            } catch {
                showToast(kind: .error, message: error.localizedDescription)
            }
            await refresh(force: true)
        }
    }

    func startContainerSystem() {
        Task {
            guard let cli, !isBusyGlobal else { return }
            isBusyGlobal = true
            defer { isBusyGlobal = false }
            do {
                let arguments = try ContainerCLI.systemStartArguments(storageFolder: storageFolder)
                _ = try await cli.run(arguments, timeout: 120)
                showToast(kind: .success, message: "Container services started")
            } catch {
                showToast(kind: .error, message: error.localizedDescription)
            }
            await refresh(force: true)
        }
    }

    // MARK: Convenience actions

    /// Opens an interactive shell inside the container in a new Terminal window.
    ///
    /// Uses a temporary `.command` file opened through LaunchServices rather than
    /// AppleScript: launching Terminal this way needs no Automation (TCC) permission,
    /// which ad-hoc signed apps can't be granted without a user-visible prompt.
    ///
    /// Re-checks liveness first: external runners (e.g. CI agents) start containers
    /// with `--rm` and delete them at any time, so a container that looked running
    /// in the last poll may already be gone.
    func openShell(_ container: ContainerInfo) {
        guard let cli else { return }
        Task {
            do {
                let data = try await cli.runJSON(["list", "--all", "--format", "json"], timeout: 10)
                let live = ContainerJSON.containers(from: data).first { $0.id == container.id }
                guard let live else {
                    await refresh(force: true)
                    showToast(kind: .error, message: "\(container.id) no longer exists")
                    return
                }
                guard live.isRunning else {
                    await refresh(force: true)
                    showToast(kind: .error, message: "\(container.id) is not running")
                    return
                }

                let command = Self.execCommand(path: cli.path, id: live.id)
                // No `exec`: run as a child so the script can clean itself up after.
                let script = "#!/bin/zsh\n\(command)\nresult=$?\nrm -f \"$0\"\nexit $result\n"
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("containerbar-shell-\(UUID().uuidString).command")
                try script.write(to: url, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o700], ofItemAtPath: url.path
                )
                _ = try await NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
            } catch {
                showToast(kind: .error, message: "Could not open a shell: \(error.localizedDescription)")
            }
        }
    }

    func copyExecCommand(_ container: ContainerInfo) {
        guard let cli else { return }
        copyString(Self.execCommand(path: cli.path, id: container.id), what: "shell command")
    }

    // MARK: Live rates & history helpers

    /// Network transfer rate (bytes/s) derived from the last two samples.
    func liveRates(for id: String) -> (rx: Double, tx: Double)? {
        guard let series = history[id], series.count >= 2 else { return nil }
        let previous = series[series.count - 2]
        let current = series[series.count - 1]
        let dt = current.date.timeIntervalSince(previous.date)
        guard dt > 0 else { return nil }
        let rx = Double((current.netRxBytes ?? 0) - (previous.netRxBytes ?? 0)) / dt
        let tx = Double((current.netTxBytes ?? 0) - (previous.netTxBytes ?? 0)) / dt
        return (max(0, rx), max(0, tx))
    }

    /// True when the container is moving more than ~1 KB/s of network traffic.
    func isNetworkActive(for id: String) -> Bool {
        guard let rates = liveRates(for: id) else { return false }
        return rates.rx + rates.tx > 1024
    }

    /// How many times this container was observed starting in the last hour.
    /// Counts both in-place restarts and delete-and-recreate cycles — the
    /// badge is an information signal ("this churns"), not an alarm.
    func restartCount(for id: String) -> Int {
        let cutoff = Date().addingTimeInterval(-3600)
        return events.filter { $0.containerID == id && $0.kind == .started && $0.date >= cutoff }.count
    }

    /// The container runtime's own VM-init image (baked in at 1970-01-01,
    /// pulled from ghcr.io/apple/containerization). Deleting it can break
    /// or slow new-VM boot, so it is never reported as "unused".
    static let systemImageRefs = [
        "ghcr.io/apple/containerization/vminit",
    ]

    /// IDs of images not referenced by any known container, and not pinned.
    var unusedImageIDs: Set<String> {
        let inUse = Set(containers.compactMap(\.imageReference))
        return Set(
            images.lazy
                .filter { image in
                    guard let name = image.name else { return false }
                    return !inUse.contains(name)
                        && !Self.isSystemImage(name)
                        && !Self.isPinned(name, refs: self.pinnedImageRefs)
                }
                .map(\.id)
        )
    }

    /// IDs of images matching a pin: badged "pinned" and excluded from
    /// unused/reclaimable accounting.
    var pinnedImageIDs: Set<String> {
        Set(
            images.lazy
                .filter { image in image.name.map { Self.isPinned($0, refs: self.pinnedImageRefs) } ?? false }
                .map(\.id)
        )
    }

    /// True when an image name matches a pin. A pin with a tag (`:`) is
    /// matched as a reference suffix, so pinning `…:1.0` does not also
    /// pin `…:1.0-baked`; bare words match by substring to pin a family
    /// (e.g. `example-ci-runner`), like the system-image protection.
    static func isPinned(_ name: String, refs: [String]) -> Bool {
        refs.contains { ref in
            let trimmed = ref.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return false }
            if trimmed.contains(":") {
                return name.hasSuffix(trimmed)
            }
            return name.contains(trimmed)
        }
    }

    /// Pin or unpin an image reference. Unnamed images cannot be pinned.
    /// Unpinning removes every stored ref that matches this image, since
    /// pins are substring matches and may be broader than the full name.
    func togglePin(_ image: ImageInfo) {
        guard let name = image.name else { return }
        if Self.isPinned(name, refs: pinnedImageRefs) {
            pinnedImageRefs.removeAll { Self.isPinned(name, refs: [$0]) }
            showToast(kind: .success, message: "Unpinned \(name)")
        } else {
            pinnedImageRefs.append(name)
            showToast(kind: .success, message: "Pinned \(name) — excluded from unused/reclaimable")
        }
    }

    /// IDs of the runtime's own system images, shown with a distinct badge
    /// instead of the "unused" one.
    var systemImageIDs: Set<String> {
        Set(
            images.lazy
                .filter { image in image.name.map(Self.isSystemImage) ?? false }
                .map(\.id)
        )
    }

    static func isSystemImage(_ name: String) -> Bool {
        systemImageRefs.contains { name.contains($0) }
    }

    func copyLogs(_ container: ContainerInfo, lines: Int = 200) {
        Task {
            guard let cli else { return }
            do {
                let output = try await cli.run(["logs", "-n", "\(lines)", container.id], timeout: 30)
                let text = output.stdoutText.isEmpty ? output.stderrTrimmed : output.stdoutText
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                showToast(kind: .success, message: "Copied \(container.id) logs to clipboard")
            } catch {
                showToast(kind: .error, message: error.localizedDescription)
            }
        }
    }

    func copyString(_ value: String, what: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        showToast(kind: .info, message: "Copied \(what)")
    }

    // MARK: Toasts

    private func showToast(kind: Toast.Kind, message: String) {
        // Keep toasts readable: never dump raw error dictionaries into the panel.
        var text = message
        if text.contains("NSAppleScriptError") {
            text = "Terminal refused the request (Automation permission denied)"
        }
        if text.count > 160 {
            text = String(text.prefix(160)) + "…"
        }
        toast = Toast(kind: kind, message: text)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.toast?.message == message else { return }
            self.toast = nil
        }
    }

    // MARK: Login item

    private func setLaunchAtLogin(_ enable: Bool) {
        do {
            if enable {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            showToast(kind: .error, message: "Login item: \(error.localizedDescription)")
        }
    }

    // MARK: Utilities

    static func execCommand(path: String, id: String) -> String {
        "\(shellQuote(path)) exec -it \(shellQuote(id)) /bin/sh"
    }

    static func shellQuote(_ value: String) -> String {
        if value.rangeOfCharacter(from: .alphanumerics.inverted) == nil { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - Debug log

/// Append-only log at ~/Library/Logs/ContainerBar.log. Kept intentionally
/// tiny; it is the only window into what a menu-bar app is doing when
/// nothing is visibly wrong.
enum DebugLog {
    private static let iso8601: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); return f }()

    /// The log exists to diagnose silent failures, so it must not grow
    /// without bound on the (possibly external) home volume. Above
    /// `maxBytes` it is truncated to the most recent `keepBytes`.
    private static let maxBytes = 1_000_000
    private static let keepBytes = 256 * 1024

    static var url: URL? = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs")
        guard let dir else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ContainerBar.log")
    }()

    static func line(_ message: String) {
        guard let url else { return }
        let text = "\(iso8601.string(from: Date())) \(message)\n"
        guard let data = text.data(using: .utf8) else { return }
        rotateIfNeeded(url: url)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private static func rotateIfNeeded(url: URL) {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        let size = (attrs[.size] as? Int) ?? 0
        guard size > maxBytes else { return }
        if let handle = try? FileHandle(forReadingFrom: url) {
            let keep = min(keepBytes, size)
            try? handle.seek(toOffset: UInt64(size - keep))
            let tail = (try? handle.read(upToCount: keep)) ?? Data()
            try? handle.close()
            if let trimmed = String(data: tail, encoding: .utf8) {
                // Don't start mid-line: cut after the first newline.
                let cut = trimmed.firstIndex(of: "\n").map { trimmed.index(after: $0) } ?? trimmed.startIndex
                try? Data(trimmed[cut...].utf8).write(to: url, options: .atomic)
            }
        }
    }
}
