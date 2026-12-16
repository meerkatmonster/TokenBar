import Foundation
import TokenBarPauseKit

/// Samples memory and disk use in the background and keeps the history on disk, so advice can draw on
/// weeks of behaviour rather than the current moment.
///
/// The first reading after `start()` is saved right away, then every ``saveEverySamples`` readings, on `stop()`,
/// and, once the host calls ``saveOnTerminationSignal()``, when the process is sent SIGTERM. A failed save keeps
/// its readings unsaved, retries on the next reading, and is reported through the `trace` hook.
@MainActor
public final class CapacityRecorder {
    public private(set) var history: CapacityHistory
    /// Called on the main actor after each new reading.
    public var onUpdate: (() -> Void)?

    private let fileURL: URL?
    /// Receives save failures, recoveries, and permission repairs. The module has no logger; the host decides.
    private let trace: (@MainActor (CapacityRecorderEvent) -> Void)?
    /// Serial: every write and the clear's delete run here in the order they were asked for.
    let queue = DispatchQueue(label: "TokenBarDock.CapacityRecorder", qos: .utility)
    private var timer: DispatchSourceTimer?
    /// Readings recorded, the count covered by the newest queued write, and the count known to be on disk.
    private var recordedCount = 0
    private var queuedCount = 0
    private var savedCount = 0
    /// Save on the next reading instead of waiting for ``saveEverySamples``: after `start()`, so an upgrade
    /// rewrites the file within seconds, and after a failed write, so the retry does not wait ten minutes.
    private var savesNextReading = true
    /// The failure last reported, so a persistent failure is reported once rather than every minute.
    private var reportedFailure: CapacitySaveFailure?
    /// Bumped by `stop()` and `clear()`, so a reading taken by an earlier timer and still on its way to the main
    /// actor is dropped instead of landing in a history it was not taken for.
    private var generation = 0

    /// Memory moves minute to minute; that is as fine as hourly buckets need.
    private static let sampleInterval: TimeInterval = 60
    static let saveEverySamples = 10

    public init(
        fileURL: URL? = CapacityRecorder.defaultFileURL(),
        trace: (@MainActor (CapacityRecorderEvent) -> Void)? = nil)
    {
        self.fileURL = fileURL
        self.trace = trace
        self.history = CapacityHistory()
        guard let fileURL else { return }
        // Before anything is read: a folder or file left readable by an earlier build is fixed at launch, whether
        // or not recording is on, instead of waiting for the next save.
        for event in Self.protectStoredHistory(at: fileURL) {
            trace?(event)
        }
        if let loaded = Self.load(from: fileURL) {
            self.history = loaded
        } else if Self.itemExists(at: fileURL) {
            trace?(.storedHistoryUnreadable)
        }
    }

    deinit {
        Self.pendingForTermination.set(nil, for: ObjectIdentifier(self))
    }

    /// Whether the recorder is sampling. While it is not, nothing new is read or written.
    public var isRecording: Bool {
        self.timer != nil
    }

    public var advice: CapacityAdvice {
        CapacityAdvisor.advise(history: self.history, isRecording: self.isRecording)
    }

    public func start() {
        guard self.timer == nil else { return }
        self.savesNextReading = true
        let generation = self.generation
        let timer = DispatchSource.makeTimerSource(queue: self.queue)
        timer.schedule(deadline: .now() + 5, repeating: Self.sampleInterval, leeway: .seconds(5))
        timer.setEventHandler(handler: Self.makeSampler { [weak self] sample in
            Task { @MainActor in
                self?.record(sample, generation: generation)
            }
        })
        timer.resume()
        self.timer = timer
    }

    /// Stops sampling. Readings not yet known to be on disk are written before returning, so quitting right after
    /// loses nothing; with none, nothing is written.
    public func stop() {
        self.timer?.cancel()
        self.timer = nil
        self.generation += 1
        let hasUnsavedReadings = self.recordedCount > self.savedCount
        guard let fileURL else { return }
        let history = self.history
        // The queue is serial, so this waits for any save still pending on it, and its own write lands last.
        let failure: CapacitySaveFailure? = self.queue.sync {
            hasUnsavedReadings ? Self.persist(history, to: fileURL) : nil
        }
        if let failure {
            // Still unsaved: a later `start()` and reading, or another `stop()`, tries again.
            self.queuedCount = self.savedCount
            self.report(failure)
        } else {
            self.queuedCount = self.recordedCount
            self.savedCount = self.recordedCount
            self.reportRecoveryIfNeeded()
            Self.pendingForTermination.set(nil, for: ObjectIdentifier(self))
        }
    }

    /// Forgets every reading, in memory and on disk, whether or not the recorder is sampling, and returns true
    /// once the file and any temporary file beside it are gone. A save queued before the clear runs first and is
    /// deleted with the rest, so it cannot bring the history back; so does a termination write, which takes its
    /// history on the same queue.
    ///
    /// When something cannot be deleted, nothing is forgotten: the readings stay in memory and the advice is
    /// unchanged, so what the app shows matches what is still stored. The failure is reported through `trace`,
    /// and the function returns false so the caller can say so and offer to try again.
    @discardableResult
    public func clear() -> Bool {
        let id = ObjectIdentifier(self)
        if let fileURL {
            let failure: Int32? = self.queue.sync {
                let failure = Self.remove(fileURL)
                if failure == nil {
                    // Withdrawn on the write queue: a termination write that runs before this has been deleted
                    // above, and one that runs after finds nothing to write.
                    Self.pendingForTermination.set(nil, for: id)
                }
                return failure
            }
            if let failure {
                self.trace?(.clearFailed(errno: failure))
                return false
            }
        }
        Self.pendingForTermination.set(nil, for: id)
        self.history = CapacityHistory()
        self.recordedCount = 0
        self.queuedCount = 0
        self.savedCount = 0
        self.generation += 1
        if self.timer != nil {
            // A fresh timer, so readings from the old one (tagged with the old generation) are dropped.
            self.timer?.cancel()
            self.timer = nil
            self.start()
        }
        self.onUpdate?()
        return true
    }

    func record(_ sample: CapacitySample, generation: Int? = nil) {
        guard self.timer != nil, generation.map({ $0 == self.generation }) ?? true else { return }
        self.history.record(sample, at: sample.takenAt)
        self.recordedCount += 1
        if let fileURL {
            Self.pendingForTermination.set(
                Self.pendingWrite(of: self.history, to: fileURL, queue: self.queue),
                for: ObjectIdentifier(self))
        }
        if self.savesNextReading || self.recordedCount - self.queuedCount >= Self.saveEverySamples {
            self.save()
        }
        self.onUpdate?()
    }

    /// Queues a write of readings not yet saved. With none (recording off, or just cleared) nothing is written.
    public func save() {
        guard self.recordedCount > self.queuedCount else { return }
        self.savesNextReading = false
        let count = self.recordedCount
        self.queuedCount = count
        guard let fileURL else { return }
        let history = self.history
        let generation = self.generation
        self.queue.async { [weak self] in
            let failure = Self.persist(history, to: fileURL)
            Task { @MainActor in
                self?.finishSave(covering: count, failure: failure, generation: generation)
            }
        }
    }

    private func finishSave(covering count: Int, failure: CapacitySaveFailure?, generation: Int) {
        // After a stop or clear, that call already settled what is on disk.
        guard generation == self.generation else { return }
        if let failure {
            // The readings are still in memory. Count them as unsaved again, so the next reading retries the
            // write and `stop()` writes them, rather than dropping them for the rest of the session.
            self.queuedCount = min(self.queuedCount, self.savedCount)
            self.savesNextReading = true
            self.report(failure)
        } else {
            self.savedCount = max(self.savedCount, count)
            self.reportRecoveryIfNeeded()
        }
    }

    private func report(_ failure: CapacitySaveFailure) {
        guard failure != self.reportedFailure else { return }
        self.reportedFailure = failure
        self.trace?(.saveFailed(failure))
    }

    private func reportRecoveryIfNeeded() {
        guard self.reportedFailure != nil else { return }
        self.reportedFailure = nil
        self.trace?(.saveRecovered)
    }

    // MARK: - Sampling

    /// Builds the timer's handler outside the main actor, since it runs on the sampling queue.
    private nonisolated static func makeSampler(deliver: @escaping @Sendable (CapacitySample) -> Void)
        -> @Sendable () -> Void
    {
        // One per timer, so each run measures swap traffic from its own first reading.
        let swapTraffic = SwapTrafficMeter()
        return {
            if let sample = self.sampleNow(swapTraffic: swapTraffic) {
                deliver(sample)
            }
        }
    }

    nonisolated static func sampleNow(swapTraffic: SwapTrafficMeter? = nil) -> CapacitySample? {
        // Taken first, on the sampling queue, so the reading is filed under the time it describes.
        let takenAt = Date()
        guard let memory = SystemStatsReader.readMemory() else { return nil }
        let disk = DiskSource.read()
        return CapacitySample(
            memoryUsed: memory.app + memory.wired + memory.compressed,
            memoryTotal: ProcessInfo.processInfo.physicalMemory,
            pressure: SystemStatsReader.readMemoryPressure(),
            swapUsed: SystemStatsReader.readSwapUsed() ?? 0,
            // Capacity less what is available for important use, which counts space macOS can reclaim.
            diskUsed: disk.map { $0.total - min($0.total, $0.available) } ?? 0,
            diskTotal: disk?.total ?? 0,
            swapTraffic: swapTraffic?.next(SwapTrafficMeter.readTotal()),
            takenAt: takenAt)
    }

    /// Turns the kernel's running count of bytes swapped in and out into the amount moved between readings.
    final class SwapTrafficMeter: @unchecked Sendable {
        private let lock = NSLock()
        private var previous: UInt64?

        /// Bytes moved since the previous total, or nil for the first total, an unreadable one, or a count that
        /// went backwards.
        func next(_ total: UInt64?) -> UInt64? {
            self.lock.withLock {
                defer { self.previous = total }
                guard let total, let previous = self.previous, total >= previous else { return nil }
                return total - previous
            }
        }

        /// Bytes swapped in plus bytes swapped out since boot.
        static func readTotal() -> UInt64? {
            var statistics = vm_statistics64_data_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &statistics) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    host_statistics64(MachHost.port, HOST_VM_INFO64, $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { return nil }
            var pageSize: vm_size_t = 0
            guard host_page_size(MachHost.port, &pageSize) == KERN_SUCCESS else { return nil }
            let (pages, overflow) = statistics.swapins.addingReportingOverflow(statistics.swapouts)
            guard !overflow else { return nil }
            let (bytes, tooLarge) = pages.multipliedReportingOverflow(by: UInt64(pageSize))
            return tooLarge ? nil : bytes
        }
    }

    // MARK: - Termination

    /// Every recorder's unsaved history, shared with the other recorders that save on SIGTERM.
    nonisolated static var pendingForTermination: TerminationSaves {
        .shared
    }

    private nonisolated static func pendingWrite(
        of history: CapacityHistory,
        to url: URL,
        queue: DispatchQueue) -> TerminationSaves.Pending
    {
        TerminationSaves.Pending(url: url, queue: queue, write: { self.persist(history, to: url) })
    }

    /// Makes SIGTERM save unsaved readings before the process ends.
    ///
    /// AppKit does not turn SIGTERM into a normal quit, so `applicationWillTerminate` and `stop()` never run when
    /// the app is killed that way (by `pkill`, `kill`, or a tool restarting the app), and up to
    /// ``saveEverySamples`` minutes of readings were lost. The handler runs off the main actor, writes the
    /// latest history of every recording recorder (and of every other recorder registered with
    /// `TerminationSaves`, such as ``AgentActivityRecorder``), then lets SIGTERM end the process exactly as before.
    public nonisolated static func saveOnTerminationSignal() {
        TerminationSaves.installSignalHandler()
    }

    /// Writes every recorder's unsaved readings, each after its own queued saves. Called by the SIGTERM handler
    /// and at `exit()`; a recorder that stopped normally has nothing pending.
    /// `url` limits it to one history file, for tests.
    /// Returns the failures, for tests: the process is ending, so there is nobody else to tell.
    @discardableResult
    nonisolated static func savePendingForTermination(url: URL? = nil) -> [CapacitySaveFailure] {
        TerminationSaves.saveAll(url: url)
    }

    // MARK: - Persistence

    public nonisolated static func defaultFileURL(fileManager: FileManager = .default) -> URL? {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(TokenBarProduct.folderName, isDirectory: true)
            .appendingPathComponent("capacity-history.json")
    }

    /// Larger than 90 days of hourly buckets can be; anything bigger was not written by this app.
    nonisolated static let maximumFileSize = 8 * 1024 * 1024

    /// Loads the history, trusting nothing about the file: it must be a regular file owned by this user
    /// and of a sensible size, and buckets with impossible values are dropped.
    nonisolated static func load(from url: URL, now: Date = Date()) -> CapacityHistory? {
        guard let data = PrivateFileStore.read(from: url, maximumSize: self.maximumFileSize) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let history = try? decoder.decode(CapacityHistory.self, from: data) else { return nil }
        return history.validated(now: now)
    }

    private nonisolated static func itemExists(at url: URL) -> Bool {
        PrivateFileStore.itemExists(at: url)
    }

    /// Narrows an existing folder to 0700 and history file to 0600, the modes every save writes, so wider modes
    /// left by an earlier build do not survive until the next save. Only items owned by this user are changed;
    /// a symbolic link in the file's place is left alone (loading refuses it, and the next save replaces it).
    nonisolated static func protectStoredHistory(at url: URL) -> [CapacityRecorderEvent] {
        PrivateFileStore.protect(at: url).map { protection in
            switch protection {
            case let .narrowed(item, previousMode):
                .protected(CapacityRecorderEvent.Item(item), previousMode: previousMode)
            case let .failed(item, code):
                .protectFailed(CapacityRecorderEvent.Item(item), errno: code)
            }
        }
    }

    /// Deletes the history file and any temporary file a failed write left beside it. A symbolic link in the
    /// file's place is removed, never followed. Returns nil when none of them is left (a file that was already
    /// missing counts), otherwise the `errno` of the first deletion or folder listing that failed; every other
    /// file is still attempted.
    nonisolated static func remove(_ url: URL) -> Int32? {
        PrivateFileStore.remove(url)
    }

    /// Whether ``persist(_:to:)`` succeeded.
    @discardableResult
    nonisolated static func write(_ history: CapacityHistory, to url: URL) -> Bool {
        self.persist(history, to: url) == nil
    }

    /// Writes the history readable by its owner only: the folder is 0700 and the file 0600, including
    /// when either already existed with wider permissions. Returns the step that failed and its `errno`, or nil.
    nonisolated static func persist(_ history: CapacityHistory, to url: URL) -> CapacitySaveFailure? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(history) else { return CapacitySaveFailure(step: .encode) }
        return PrivateFileStore.write(data, to: url)
    }
}

/// Why a save of the capacity history did not land: the step that failed and the `errno` it left (0 when the
/// step sets none). Carries no history contents or paths, so it is safe to log.
public struct CapacitySaveFailure: Equatable, Sendable, CustomStringConvertible {
    public enum Step: String, Sendable {
        case encode = "encoding the history"
        case createFolder = "creating the folder"
        case protectFolder = "setting the folder to 0700"
        case createTemporary = "creating the temporary file"
        case writeTemporary = "writing the temporary file"
        case protectFile = "setting the file to 0600"
        case syncTemporary = "syncing the temporary file"
        case replaceFile = "renaming the temporary file into place"
    }

    public var step: Step
    public var errno: Int32

    public init(step: Step, errno: Int32 = 0) {
        self.step = step
        self.errno = errno
    }

    public var description: String {
        guard self.errno != 0 else { return "failed \(self.step.rawValue)" }
        return "failed \(self.step.rawValue): errno \(self.errno) (\(String(cString: strerror(self.errno))))"
    }
}

/// What the recorder reports through its `trace` hook.
public enum CapacityRecorderEvent: Equatable, Sendable, CustomStringConvertible {
    public enum Item: String, Sendable {
        case folder
        case file

        init(_ item: PrivateFileStore.Item) {
            switch item {
            case .folder: self = .folder
            case .file: self = .file
            }
        }
    }

    /// A save failed. Its readings stay in memory and are retried on the next reading and on `stop()`.
    /// A failure identical to the last one reported is not reported again until a save succeeds.
    case saveFailed(CapacitySaveFailure)
    /// A save succeeded after a reported failure.
    case saveRecovered
    /// An existing folder or file was narrowed to 0700 or 0600 at launch.
    case protected(Item, previousMode: mode_t)
    case protectFailed(Item, errno: Int32)
    /// A history file exists but was refused or could not be decoded; the next save replaces it.
    case storedHistoryUnreadable
    /// Clearing could not delete the history file or a temporary copy, so the history was kept.
    case clearFailed(errno: Int32)

    public var isFailure: Bool {
        switch self {
        case .saveFailed, .protectFailed, .storedHistoryUnreadable, .clearFailed: true
        case .saveRecovered, .protected: false
        }
    }

    public var description: String {
        switch self {
        case let .saveFailed(failure):
            "Capacity history save \(failure); readings kept in memory and retried"
        case .saveRecovered:
            "Capacity history saved again after an earlier failure"
        case let .protected(item, previousMode):
            "Capacity history \(item.rawValue) narrowed from \(String(previousMode, radix: 8)) to "
                + (item == .folder ? "700" : "600")
        case let .protectFailed(item, code):
            "Capacity history \(item.rawValue) could not be narrowed: errno \(code) "
                + "(\(String(cString: strerror(code))))"
        case .storedHistoryUnreadable:
            "Capacity history file was refused or unreadable; the next save replaces it"
        case let .clearFailed(code):
            "Capacity history could not be cleared: errno \(code) (\(String(cString: strerror(code)))); "
                + "the history was kept"
        }
    }
}
