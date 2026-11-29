import Foundation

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
                PendingHistory(history: self.history, url: fileURL, queue: self.queue),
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

    /// The latest history of each recording recorder, for the SIGTERM handler, which cannot reach the main actor.
    struct PendingHistory: Sendable {
        var history: CapacityHistory
        var url: URL
        /// The recorder's write queue, so the termination write lands after any save already queued.
        var queue: DispatchQueue
    }

    final class PendingHistories: @unchecked Sendable {
        private let lock = NSLock()
        private let drainLock = NSLock()
        private var entries: [ObjectIdentifier: PendingHistory] = [:]
        private var signalSource: DispatchSourceSignal?

        func set(_ entry: PendingHistory?, for id: ObjectIdentifier) {
            self.lock.withLock { self.entries[id] = entry }
        }

        private func take(_ id: ObjectIdentifier) -> PendingHistory? {
            self.lock.withLock { self.entries.removeValue(forKey: id) }
        }

        /// Hands every pending history to `write` once, on its recorder's write queue. Concurrent drains (the
        /// SIGTERM handler and an `exit()` racing it) run one after the other, so the second waits for the first
        /// to finish writing.
        ///
        /// Each history is taken on that queue, not before: the queue orders it against the recorder's saves and
        /// its clear. A clear that ran first has withdrawn it, so the termination write cannot restore a deleted
        /// history; a save queued earlier has already landed, and the history taken is at least as new as it.
        func drain(where include: (PendingHistory) -> Bool = { _ in true }, _ write: (PendingHistory) -> Void) {
            self.drainLock.withLock {
                let candidates = self.lock.withLock {
                    self.entries.filter { include($0.value) }.map { (id: $0.key, queue: $0.value.queue) }
                }
                for candidate in candidates {
                    candidate.queue.sync {
                        if let pending = self.take(candidate.id) {
                            write(pending)
                        }
                    }
                }
            }
        }

        /// Runs `install` the first time only, keeping the source it returns alive.
        func installSignalSourceOnce(_ install: () -> DispatchSourceSignal) {
            self.lock.withLock {
                guard self.signalSource == nil else { return }
                self.signalSource = install()
            }
        }
    }

    nonisolated static let pendingForTermination = PendingHistories()

    /// Makes SIGTERM save unsaved readings before the process ends.
    ///
    /// AppKit does not turn SIGTERM into a normal quit, so `applicationWillTerminate` and `stop()` never run when
    /// the app is killed that way (by `pkill`, `kill`, or a tool restarting the app), and up to
    /// ``saveEverySamples`` minutes of readings were lost. The handler runs off the main actor, writes the
    /// latest history of every recording recorder, then lets SIGTERM end the process exactly as before.
    public nonisolated static func saveOnTerminationSignal() {
        self.pendingForTermination.installSignalSourceOnce {
            let source = DispatchSource.makeSignalSource(
                signal: SIGTERM,
                queue: DispatchQueue(label: "TokenBarDock.CapacityRecorder.terminate", qos: .userInitiated))
            source.setEventHandler {
                self.savePendingForTermination()
                // Restore the default action and resend to the process (not this thread, whose signals
                // Dispatch blocks), so SIGTERM ends it as it would have without this handler.
                signal(SIGTERM, SIG_DFL)
                kill(getpid(), SIGTERM)
            }
            // The source only observes the signal; a do-nothing handler keeps the default action from ending the
            // process before the source's handler has written. Not SIG_IGN: an ignored signal stays ignored in
            // the CLI processes the app spawns, while a caught one is reset to the default by exec.
            signal(SIGTERM) { _ in }
            source.resume()
            // Some system framework may answer SIGTERM with its own `exit()`; this makes that wait for the write.
            atexit { CapacityRecorder.savePendingForTermination() }
            return source
        }
    }

    /// Writes every recorder's unsaved readings, each after its own queued saves. Called by the SIGTERM handler
    /// and at `exit()`; a recorder that stopped normally has nothing pending.
    /// `url` limits it to one history file, for tests.
    /// Returns the failures, for tests: the process is ending, so there is nobody else to tell.
    @discardableResult
    nonisolated static func savePendingForTermination(url: URL? = nil) -> [CapacitySaveFailure] {
        var failures: [CapacitySaveFailure] = []
        // `drain` runs `write` on each recorder's queue, already serialized with its saves and clear.
        self.pendingForTermination.drain(where: { url == nil || $0.url == url }) { pending in
            if let failure = self.persist(pending.history, to: pending.url) {
                failures.append(failure)
            }
        }
        return failures
    }

    // MARK: - Persistence

    public nonisolated static func defaultFileURL(fileManager: FileManager = .default) -> URL? {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Token Bar", isDirectory: true)
            .appendingPathComponent("capacity-history.json")
    }

    /// Larger than 90 days of hourly buckets can be; anything bigger was not written by this app.
    nonisolated static let maximumFileSize = 8 * 1024 * 1024

    /// Loads the history, trusting nothing about the file: it must be a regular file owned by this user
    /// and of a sensible size, and buckets with impossible values are dropped.
    nonisolated static func load(from url: URL, now: Date = Date()) -> CapacityHistory? {
        // O_NOFOLLOW: a symbolic link in place of the file is refused rather than followed. O_NONBLOCK: a named
        // pipe or device in its place opens at once instead of waiting for a writer, and is then refused below.
        // This runs at launch on the main actor, so it must never wait. Reading a regular file ignores the flag.
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == getuid(),
              status.st_size <= Int64(self.maximumFileSize),
              let data = try? handle.read(upToCount: self.maximumFileSize + 1),
              data.count <= self.maximumFileSize
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let history = try? decoder.decode(CapacityHistory.self, from: data) else { return nil }
        return history.validated(now: now)
    }

    private nonisolated static func itemExists(at url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0
    }

    /// Narrows an existing folder to 0700 and history file to 0600, the modes every save writes, so wider modes
    /// left by an earlier build do not survive until the next save. Only items owned by this user are changed;
    /// a symbolic link in the file's place is left alone (loading refuses it, and the next save replaces it).
    nonisolated static func protectStoredHistory(at url: URL) -> [CapacityRecorderEvent] {
        var events: [CapacityRecorderEvent] = []
        let directory = url.deletingLastPathComponent()
        var folder = stat()
        if stat(directory.path, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR, folder.st_uid == getuid() {
            let mode = folder.st_mode & 0o7777
            if mode != 0o700 {
                events.append(chmod(directory.path, 0o700) == 0
                    ? .protected(.folder, previousMode: mode)
                    : .protectFailed(.folder, errno: errno))
            }
        }

        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return events }
        defer { close(descriptor) }
        var file = stat()
        if fstat(descriptor, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_uid == getuid() {
            let mode = file.st_mode & 0o7777
            if mode != 0o600 {
                events.append(fchmod(descriptor, 0o600) == 0
                    ? .protected(.file, previousMode: mode)
                    : .protectFailed(.file, errno: errno))
            }
        }
        return events
    }

    /// Deletes the history file and any temporary file a failed write left beside it. A symbolic link in the
    /// file's place is removed, never followed. Returns nil when none of them is left (a file that was already
    /// missing counts), otherwise the `errno` of the first deletion or folder listing that failed; every other
    /// file is still attempted.
    nonisolated static func remove(_ url: URL) -> Int32? {
        var failure: Int32?
        func note(_ code: Int32) {
            if failure == nil, code != ENOENT { failure = code }
        }
        if unlink(url.path) != 0 { note(errno) }
        let directory = url.deletingLastPathComponent()
        let prefix = ".\(url.lastPathComponent)."
        let leftovers: [String]
        do {
            leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            // No folder means no file either; any other listing failure may hide a temporary copy.
            note(Self.isMissingFile(error) ? ENOENT : (Self.posixCode(of: error).nonZero ?? EIO))
            return failure
        }
        for name in leftovers where name.hasPrefix(prefix) && name.hasSuffix(".tmp") {
            if unlink(directory.appendingPathComponent(name).path) != 0 { note(errno) }
        }
        return failure
    }

    private nonisolated static func isMissingFile(_ error: any Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError)
            || self.posixCode(of: error) == ENOENT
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
        let directory = url.deletingLastPathComponent()
        guard let data = try? encoder.encode(history) else { return CapacitySaveFailure(step: .encode) }
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            return CapacitySaveFailure(step: .createFolder, errno: Self.posixCode(of: error))
        }
        guard chmod(directory.path, 0o700) == 0 else {
            return CapacitySaveFailure(step: .protectFolder, errno: errno)
        }

        // Write a new 0600 file beside the old one and rename it into place: the replacement is atomic and
        // the file is never readable by others, not even briefly.
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            return CapacitySaveFailure(step: .createTemporary, errno: errno)
        }
        var failure: CapacitySaveFailure? = data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    return CapacitySaveFailure(step: .writeTemporary, errno: code)
                }
                guard count > 0 else { return CapacitySaveFailure(step: .writeTemporary, errno: EIO) }
                offset += count
            }
            return nil
        }
        if failure == nil, fchmod(descriptor, 0o600) != 0 {
            failure = CapacitySaveFailure(step: .protectFile, errno: errno)
        }
        if failure == nil, fsync(descriptor) != 0 {
            failure = CapacitySaveFailure(step: .syncTemporary, errno: errno)
        }
        close(descriptor)
        if failure == nil, rename(temporary.path, url.path) != 0 {
            failure = CapacitySaveFailure(step: .replaceFile, errno: errno)
        }
        if failure != nil {
            unlink(temporary.path)
        }
        return failure
    }

    private nonisolated static func posixCode(of error: any Error) -> Int32 {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain {
            return Int32(error.code)
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return Int32(underlying.code)
        }
        return 0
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

extension Int32 {
    /// The value, or nil when it is zero.
    fileprivate var nonZero: Int32? {
        self == 0 ? nil : self
    }
}
