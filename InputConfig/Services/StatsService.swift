import Foundation
import Combine
import AppKit

/// Persistent usage telemetry for InputConfig. Tracks how much time the
/// user spends with controllers connected, which presets they activate
/// most, what buttons they push, total mouse / scroll / MIDI output volume,
/// and similar trivia. Everything is local - nothing is sent over the
/// network.
///
/// Storage: a single `stats.json` next to the presets directory. Reads
/// happen on init; writes are coalesced through the persist queue every
/// few seconds so the 120 Hz mapping loop never serializes JSON on its
/// hot path.
/// Not @MainActor - the engine and GameControllerService already hop to
/// the main actor before calling the recording methods, and the singleton
/// itself is nonisolated so it can be shared across the whole app.
final class StatsService: ObservableObject, @unchecked Sendable {

    // MARK: - Persisted state

    struct PersistentStats: Codable {
        var firstLaunchAt: Date = Date()
        var launchCount: Int = 0
        var totalConnectedTime: TimeInterval = 0
        var totalEngineRunningTime: TimeInterval = 0
        var presetActivationCount: Int = 0
        var presetTimeByName: [String: TimeInterval] = [:]
        var presetActivationCountByName: [String: Int] = [:]
        var totalButtonPresses: Int = 0
        var totalKeyPresses: Int = 0
        var totalMouseClicks: Int = 0
        var totalMidiEvents: Int = 0
        var totalMouseMotionPixels: Int = 0
        var totalScrollTicks: Int = 0
        var totalTouchpadFingerEvents: Int = 0
        var totalMacroExecutions: Int = 0
        /// Presses of a Virtual Controller control, for the Output mix.
        var totalVirtualControllerPresses: Int = 0
        /// Daily connection log - `yyyy-MM-dd` → seconds connected that day.
        var dailyConnectedSeconds: [String: TimeInterval] = [:]
        /// "btn 5" / "axi 0 +" / "tpr <id>" → press counter.
        var inputPressCounts: [String: Int] = [:]
        /// Controller display name → cumulative connected seconds.
        var controllerTimeByName: [String: TimeInterval] = [:]
        /// Controller display name → connection event count.
        var controllerConnectionCount: [String: Int] = [:]
    }

    /// Live stats counters. Plain `var` (not `@Published`) so the
    /// engine's 120 Hz hot path can mutate them without triggering an
    /// ObservableObject publish on every mutation. The throttled
    /// `statsTick` below republishes once per `flushInterval` so views
    /// still update at a comfortable cadence.
    private(set) var stats = PersistentStats()

    /// Bumped by the 1 Hz throttle timer. Views observe this to know
    /// when to re-read `stats`. Lets StatsView refresh at 1 Hz without
    /// the engine paying a publish cost on every button press.
    @Published private(set) var statsTick: Int = 0

    // MARK: - Lifetime / lifecycle

    static let shared = StatsService()

    private let fileURL: URL
    private let persistQueue = DispatchQueue(label: "com.inputconfig.stats-io", qos: .utility)
    private var flushTimer: Timer?
    /// Spans are measured on the system uptime clock, not the wall clock:
    /// a clock change (NTP, a time zone, daylight saving) moved Date() and
    /// booked hours that never passed, or a negative span.
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    /// Seconds since an uptime stamp, never negative.
    private static func elapsed(since stamp: TimeInterval) -> TimeInterval { max(0, now - stamp) }
    /// True while we have at least one controller connected. Drives the
    /// "total connected time" accumulator.
    private var connectedSince: TimeInterval?
    /// True while MappingEngine is running with an active preset.
    private var engineRunningSince: TimeInterval?
    private var activePresetName: String?
    private var activePresetStartedAt: TimeInterval?
    /// Each connected controller name, how many with that name are
    /// connected, and when its time was last rolled into the totals.
    private var controllerClocks: [String: (count: Int, since: TimeInterval)] = [:]

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("InputConfig", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("stats.json")
        load()
        stats.launchCount += 1
        startFlushTimer()
        // Time asleep is not use: the clocks are rolled up to the moment
        // of sleep and start again at wake, or a night with the lid closed
        // was booked as engine, preset and controller time.
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                StatsService.shared.flushSynchronously()
                StatsService.shared.asleep = true
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                StatsService.shared.restartClocks()
                StatsService.shared.asleep = false
            },
        ]
    }

    private var sleepObservers: [NSObjectProtocol] = []
    /// Between sleep and wake: the periodic flush can run on wake before
    /// the wake notice, and must not book the nap.
    private var asleep = false

    /// Every running clock starts again from now.
    private func restartClocks() {
        let now = Self.now
        if connectedSince != nil { connectedSince = now }
        if engineRunningSince != nil { engineRunningSince = now }
        if activePresetStartedAt != nil { activePresetStartedAt = now }
        for (name, clock) in controllerClocks { controllerClocks[name] = (clock.count, now) }
    }

    // MARK: - Recording API

    /// A connect or disconnect while asleep (a Bluetooth pad dropping as
    /// the Mac sleeps) or on wake before the wake notice: the clocks start
    /// from now first, or the night was booked as use. Still asleep after,
    /// so the periodic flush waits for the wake notice.
    private func wakeIfAsleep() {
        guard asleep else { return }
        restartClocks()
    }

    func controllerConnected(name: String) {
        wakeIfAsleep()
        if connectedSince == nil { connectedSince = Self.now }
        rollControllerClocks()
        var clock = controllerClocks[name] ?? (0, Self.now)
        clock.count += 1
        controllerClocks[name] = clock
        stats.controllerConnectionCount[name, default: 0] += 1
        markDirty()
    }

    /// Called when a controller disconnects.
    func controllerDisconnected(name: String, anyStillConnected: Bool) {
        // Each controller's own time, counted from when it connected (or
        // the last flush). Before, only the seconds since the last flush
        // reached one name, the last to disconnect.
        wakeIfAsleep()
        rollControllerClocks()
        if var clock = controllerClocks[name] {
            clock.count -= 1
            controllerClocks[name] = clock.count > 0 ? clock : nil
        }
        if !anyStillConnected {
            controllerClocks.removeAll()
            if let since = connectedSince {
                let delta = Self.elapsed(since: since)
                stats.totalConnectedTime += delta
                recordDailyConnection(delta: delta)
                connectedSince = nil
            }
        }
        markDirty()
    }

    /// Add each connected controller's time since its clock last ran to
    /// its total, and restart the clocks. Two pads with the same name
    /// both count.
    private func rollControllerClocks() {
        let now = Self.now
        for (name, clock) in controllerClocks {
            stats.controllerTimeByName[name, default: 0] += max(0, now - clock.since) * Double(clock.count)
            controllerClocks[name] = (clock.count, now)
        }
    }

    func engineStarted(presetName: String) {
        engineRunningSince = Self.now
        activePresetName = presetName
        activePresetStartedAt = Self.now
        stats.presetActivationCount += 1
        stats.presetActivationCountByName[presetName, default: 0] += 1
        markDirty()
    }

    func engineStopped() {
        wakeIfAsleep()
        if let s = engineRunningSince {
            stats.totalEngineRunningTime += Self.elapsed(since: s)
            engineRunningSince = nil
        }
        if let name = activePresetName, let s = activePresetStartedAt {
            stats.presetTimeByName[name, default: 0] += Self.elapsed(since: s)
        }
        activePresetName = nil
        activePresetStartedAt = nil
        markDirty()
    }

    func recordButtonPress(inputKey: String) {
        stats.totalButtonPresses += 1
        stats.inputPressCounts[inputKey, default: 0] += 1
        // Bound the dict so months of play with analog-stick micro
        // wiggles don't bloat the persistent file. Prune the bottom
        // quartile by count when we exceed the cap; the top-N readout
        // in StatsView still surfaces the meaningful inputs. Pruning
        // is amortized: only runs once per N inserts past the cap.
        if stats.inputPressCounts.count > Self.inputPressCountsHardCap {
            pruneInputPressCounts()
        }
        markDirty()
    }

    /// Upper bound on distinct input keys we'll track. ~99% of users
    /// have fewer than 500 unique key strings ever; the cap is set
    /// well above that so it never trips in normal use. The prune is
    /// also defensive against bugs that produce churning string keys.
    private static let inputPressCountsHardCap = 2000

    /// Drop the lowest-count quartile of input keys. Called only when
    /// the dict overflows; with the cap at 2000 and a quartile prune
    /// it runs every ~500 unique-input-string adds, which on a real
    /// workload is essentially never.
    private func pruneInputPressCounts() {
        let entries = stats.inputPressCounts.sorted { $0.value < $1.value }
        let dropCount = entries.count / 4
        for (key, _) in entries.prefix(dropCount) {
            stats.inputPressCounts.removeValue(forKey: key)
        }
    }

    func recordKeyPress() { stats.totalKeyPresses += 1; markDirty() }
    func recordMouseClick() { stats.totalMouseClicks += 1; markDirty() }
    func recordMidiEvent() { stats.totalMidiEvents += 1; markDirty() }
    func recordMouseMotion(pixels: Int) { stats.totalMouseMotionPixels += abs(pixels); markDirty() }
    func recordScroll(ticks: Int) { stats.totalScrollTicks += abs(ticks); markDirty() }
    func recordTouchpadEvent() { stats.totalTouchpadFingerEvents += 1; markDirty() }
    func recordMacroExecution() { stats.totalMacroExecutions += 1; markDirty() }
    func recordVirtualControllerPress() { stats.totalVirtualControllerPresses += 1; markDirty() }
    #if DEBUG
    /// Tests only: puts the counts back after a bench run that pressed keys.
    func debugRestore(_ saved: PersistentStats) {
        // The snapshot, with the connected time the clocks flushed since it
        // was taken: a real controller's time during a test run is real use.
        var s = saved
        s.totalConnectedTime = stats.totalConnectedTime
        s.dailyConnectedSeconds = stats.dailyConnectedSeconds
        for (name, time) in stats.controllerTimeByName
        where saved.controllerTimeByName[name] != nil || saved.controllerConnectionCount[name] != nil {
            s.controllerTimeByName[name] = time
        }
        stats = s
        markDirty()
    }
    #endif

    // MARK: - Derived

    var topPresets: [(name: String, count: Int)] {
        stats.presetActivationCountByName
            .sorted { $0.value > $1.value }
            .prefix(5)
            .map { ($0.key, $0.value) }
    }

    var topInputs: [(key: String, count: Int)] {
        stats.inputPressCounts
            .sorted { $0.value > $1.value }
            .prefix(10)
            .map { ($0.key, $0.value) }
    }

    var topControllers: [(name: String, time: TimeInterval)] {
        stats.controllerTimeByName
            .sorted { $0.value > $1.value }
            .prefix(5)
            .map { ($0.key, $0.value) }
    }

    var daysTracked: Int {
        max(1, Int(Date().timeIntervalSince(stats.firstLaunchAt) / 86_400))
    }

    /// Last 14 days of connected seconds, oldest first. Missing days
    /// (no activity) report 0.
    var last14DaysConnected: [(date: Date, seconds: TimeInterval)] {
        let fmt = Self.dailyKeyFormatter
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var out: [(Date, TimeInterval)] = []
        for offset in (0..<14).reversed() {
            let d = cal.date(byAdding: .day, value: -offset, to: today)!
            let key = fmt.string(from: d)
            out.append((d, stats.dailyConnectedSeconds[key] ?? 0))
        }
        return out
    }

    func resetAll() {
        stats = PersistentStats()
        // Zero the totals but keep the clocks running from now: a
        // controller that is still connected, or a preset still running,
        // went on counting nothing until it was reconnected or restarted.
        restartClocks()
        flushNow()
        // Publish right away so the open Statistics sheet shows the zeros
        // instead of waiting for the next dirty flush.
        statsTick &+= 1
    }

    // MARK: - Persistence

    private var dirty = false
    private func markDirty() { dirty = true }

    private func startFlushTimer() {
        flushTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                // Only bump the published tick when a flush happened (a
                // change since the last one, or idle connected time
                // rolled up). Without this gate every view subscribed to
                // `statsTick` would re-render every 5 s even when nothing
                // happened in the engine.
                if self.flushIfDirty() {
                    self.statsTick &+= 1
                }
            }
        }
        if let t = flushTimer { RunLoop.main.add(t, forMode: .common) }
    }

    /// Shared formatter for "yyyy-MM-dd" daily keys. Static so we don't
    /// pay DateFormatter allocation on every flush / read - those
    /// allocations were ~30 µs each and the formatter is re-buildable
    /// many times per second on a hot stats path.
    private static let dailyKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        return f
    }()

    /// True when something was written: the stats changed, or idle
    /// connected time was rolled up (the sheet shows that time too).
    @discardableResult
    private func flushIfDirty() -> Bool {
        guard !asleep else { return false }
        // Connected time is rolled at least once a minute even with no
        // presses, so an idle night is not all booked to the next morning
        // (and a crash keeps it).
        let rollConnected = connectedSince.map { Self.elapsed(since: $0) > 60 } ?? false
        guard dirty || rollConnected else { return false }
        // Roll up any in-flight time so a crash before disconnect doesn't
        // throw away the session. The same delta has to land in the daily
        // bucket too, otherwise connected time that is flushed before the
        // controller disconnects never reaches the 14-day usage chart.
        if let since = connectedSince {
            let delta = Self.elapsed(since: since)
            stats.totalConnectedTime += delta
            recordDailyConnection(delta: delta)
            connectedSince = Self.now
        }
        if let s = engineRunningSince {
            stats.totalEngineRunningTime += Self.elapsed(since: s)
            engineRunningSince = Self.now
        }
        rollControllerClocks()
        if let name = activePresetName, let s = activePresetStartedAt {
            stats.presetTimeByName[name, default: 0] += Self.elapsed(since: s)
            activePresetStartedAt = Self.now
        }
        flushNow()
        return true
    }

    private func flushNow() {
        let snapshot = stats
        let url = fileURL
        let side = virtualCountURL
        persistQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
            Self.writeVirtualCount(snapshot.totalVirtualControllerPresses, since: snapshot.firstLaunchAt, to: side)
        }
        dirty = false
    }

    /// The Virtual Controller press count, also kept in its own small file:
    /// an older copy of the app shares this container, reads stats.json and
    /// writes it back without the keys it does not know.
    private var virtualCountURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("stats-virtual-controller.json")
    }

    nonisolated private static func writeVirtualCount(_ count: Int, since: Date, to url: URL) {
        // With the statistics' own start date: a Reset Statistics in either
        // copy starts a new one, and the count from before it is not taken.
        let record = ["totalVirtualControllerPresses": count, "firstLaunchAt": Int(since.timeIntervalSince1970)]
        if let data = try? JSONEncoder().encode(record) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Synchronous flush for app termination. Rolls up in-flight session time
    /// and writes on the calling thread (persistQueue.sync) so the data reaches
    /// disk before the process exits. The periodic flush uses persistQueue.async,
    /// which is not guaranteed to finish at Cmd+Q, so the last session's counts
    /// and time would otherwise be lost.
    func flushSynchronously() {
        if let since = connectedSince {
            let delta = Self.elapsed(since: since)
            stats.totalConnectedTime += delta
            recordDailyConnection(delta: delta)
            connectedSince = Self.now
        }
        if let s = engineRunningSince {
            stats.totalEngineRunningTime += Self.elapsed(since: s)
            engineRunningSince = Self.now
        }
        rollControllerClocks()
        if let name = activePresetName, let s = activePresetStartedAt {
            stats.presetTimeByName[name, default: 0] += Self.elapsed(since: s)
            activePresetStartedAt = Self.now
        }
        let snapshot = stats
        let url = fileURL
        let side = virtualCountURL
        persistQueue.sync {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
            Self.writeVirtualCount(snapshot.totalVirtualControllerPresses, since: snapshot.firstLaunchAt, to: side)
        }
        dirty = false
    }

    private func load() {
        // The larger of the two: stats.json loses the count when an older
        // copy rewrites it; the side file loses nothing it wrote. Not after
        // a reset in the older copy, which starts the statistics over with a
        // new start date: the side file's date no longer matches.
        var statsRead = false
        defer {
            if let data = try? Data(contentsOf: virtualCountURL),
               let side = try? JSONDecoder().decode([String: Int].self, from: data),
               let count = side["totalVirtualControllerPresses"] {
                let sameStart = side["firstLaunchAt"].map { abs($0 - Int(stats.firstLaunchAt.timeIntervalSince1970)) <= 2 } ?? true
                if sameStart || !statsRead {
                    stats.totalVirtualControllerPresses = max(stats.totalVirtualControllerPresses, count)
                }
            }
        }
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let decoded = try? JSONDecoder().decode(PersistentStats.self, from: data) else {
            // Unreadable: keep it beside the new file instead of letting
            // the next flush write over the only copy of lifetime stats.
            let aside = fileURL.deletingPathExtension()
                .appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: fileURL, to: aside)
            return
        }
        stats = decoded
        statsRead = true
    }

    private func recordDailyConnection(delta: TimeInterval) {
        // Split at each midnight the span crosses, so each day gets its own.
        let end = Date()
        var cursor = end.addingTimeInterval(-max(0, delta))
        let calendar = Calendar.current
        while cursor < end {
            let nextMidnight = calendar.startOfDay(for: cursor).addingTimeInterval(86_400)
            let pieceEnd = min(end, calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: cursor)) ?? nextMidnight)
            let key = Self.dailyKeyFormatter.string(from: cursor)
            stats.dailyConnectedSeconds[key, default: 0] += pieceEnd.timeIntervalSince(cursor)
            cursor = pieceEnd
        }
        // Keep a trailing window so the map can't grow one key per day forever;
        // readers use at most the last 14 days.
        if stats.dailyConnectedSeconds.count > 90 {
            let cutoff = Self.dailyKeyFormatter.string(from: Date().addingTimeInterval(-90 * 86_400))
            stats.dailyConnectedSeconds = stats.dailyConnectedSeconds.filter { $0.key >= cutoff }
        }
    }
}

extension StatsService.PersistentStats {
    enum CodingKeys: String, CodingKey {
        case firstLaunchAt, launchCount, totalConnectedTime, totalEngineRunningTime
        case presetActivationCount, presetTimeByName, presetActivationCountByName
        case totalButtonPresses, totalKeyPresses, totalMouseClicks, totalMidiEvents
        case totalMouseMotionPixels, totalScrollTicks, totalTouchpadFingerEvents
        case totalMacroExecutions, totalVirtualControllerPresses, dailyConnectedSeconds, inputPressCounts
        case controllerTimeByName, controllerConnectionCount
    }

    /// Lenient decode: each field falls back to its default when the key is
    /// missing. The synthesized Decodable would throw keyNotFound on a
    /// stats.json written by an older build that lacks a newer counter, and the
    /// load path then resets the whole file - wiping all lifetime usage
    /// telemetry. This keeps existing counters and defaults only the new ones.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var s = Self()
        s.firstLaunchAt = try c.decodeIfPresent(Date.self, forKey: .firstLaunchAt) ?? s.firstLaunchAt
        s.launchCount = try c.decodeIfPresent(Int.self, forKey: .launchCount) ?? s.launchCount
        s.totalConnectedTime = try c.decodeIfPresent(TimeInterval.self, forKey: .totalConnectedTime) ?? s.totalConnectedTime
        s.totalEngineRunningTime = try c.decodeIfPresent(TimeInterval.self, forKey: .totalEngineRunningTime) ?? s.totalEngineRunningTime
        s.presetActivationCount = try c.decodeIfPresent(Int.self, forKey: .presetActivationCount) ?? s.presetActivationCount
        s.presetTimeByName = try c.decodeIfPresent([String: TimeInterval].self, forKey: .presetTimeByName) ?? s.presetTimeByName
        s.presetActivationCountByName = try c.decodeIfPresent([String: Int].self, forKey: .presetActivationCountByName) ?? s.presetActivationCountByName
        s.totalButtonPresses = try c.decodeIfPresent(Int.self, forKey: .totalButtonPresses) ?? s.totalButtonPresses
        s.totalKeyPresses = try c.decodeIfPresent(Int.self, forKey: .totalKeyPresses) ?? s.totalKeyPresses
        s.totalMouseClicks = try c.decodeIfPresent(Int.self, forKey: .totalMouseClicks) ?? s.totalMouseClicks
        s.totalMidiEvents = try c.decodeIfPresent(Int.self, forKey: .totalMidiEvents) ?? s.totalMidiEvents
        s.totalMouseMotionPixels = try c.decodeIfPresent(Int.self, forKey: .totalMouseMotionPixels) ?? s.totalMouseMotionPixels
        s.totalScrollTicks = try c.decodeIfPresent(Int.self, forKey: .totalScrollTicks) ?? s.totalScrollTicks
        s.totalTouchpadFingerEvents = try c.decodeIfPresent(Int.self, forKey: .totalTouchpadFingerEvents) ?? s.totalTouchpadFingerEvents
        s.totalMacroExecutions = try c.decodeIfPresent(Int.self, forKey: .totalMacroExecutions) ?? s.totalMacroExecutions
        s.totalVirtualControllerPresses = try c.decodeIfPresent(Int.self, forKey: .totalVirtualControllerPresses) ?? s.totalVirtualControllerPresses
        s.dailyConnectedSeconds = try c.decodeIfPresent([String: TimeInterval].self, forKey: .dailyConnectedSeconds) ?? s.dailyConnectedSeconds
        s.inputPressCounts = try c.decodeIfPresent([String: Int].self, forKey: .inputPressCounts) ?? s.inputPressCounts
        s.controllerTimeByName = try c.decodeIfPresent([String: TimeInterval].self, forKey: .controllerTimeByName) ?? s.controllerTimeByName
        s.controllerConnectionCount = try c.decodeIfPresent([String: Int].self, forKey: .controllerConnectionCount) ?? s.controllerConnectionCount
        self = s
    }
}
