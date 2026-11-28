import Foundation

/// Samples memory and disk use in the background and keeps the history on disk, so advice can draw on
/// weeks of behaviour rather than the current moment.
@MainActor
public final class CapacityRecorder {
    public private(set) var history: CapacityHistory
    /// Called on the main actor after each new reading.
    public var onUpdate: (() -> Void)?

    private let fileURL: URL?
    /// Serial: every write and the clear's delete run here in the order they were asked for.
    let queue = DispatchQueue(label: "TokenBarDock.CapacityRecorder", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var samplesSinceSave = 0
    /// Bumped by `stop()` and `clear()`, so a reading taken by an earlier timer and still on its way to the main
    /// actor is dropped instead of landing in a history it was not taken for.
    private var generation = 0

    /// Memory moves minute to minute; that is as fine as hourly buckets need.
    private static let sampleInterval: TimeInterval = 60
    private static let saveEverySamples = 10

    public init(fileURL: URL? = CapacityRecorder.defaultFileURL()) {
        self.fileURL = fileURL
        self.history = fileURL.flatMap { Self.load(from: $0) } ?? CapacityHistory()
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
        let generation = self.generation
        let timer = DispatchSource.makeTimerSource(queue: self.queue)
        timer.schedule(deadline: .now() + 5, repeating: Self.sampleInterval, leeway: .seconds(5))
        timer.setEventHandler(handler: Self.makeSampler { [weak self] sample in
            Task { @MainActor [weak self] in
                self?.record(sample, generation: generation)
            }
        })
        timer.resume()
        self.timer = timer
    }

    /// Stops sampling. Readings not yet saved are written before returning, so quitting right after loses
    /// nothing; with none, nothing is written.
    public func stop() {
        self.timer?.cancel()
        self.timer = nil
        self.generation += 1
        let hasUnsavedSamples = self.samplesSinceSave > 0
        self.samplesSinceSave = 0
        guard let fileURL else { return }
        let history = self.history
        // The queue is serial, so this waits for any save still pending on it, and its own write lands last.
        self.queue.sync {
            if hasUnsavedSamples {
                _ = Self.write(history, to: fileURL)
            }
        }
    }

    /// Forgets every reading, in memory and on disk, whether or not the recorder is sampling. Returns once the
    /// file is gone. A save queued before the clear runs first and is deleted with the rest, so it cannot bring
    /// the history back.
    public func clear() {
        self.history = CapacityHistory()
        self.samplesSinceSave = 0
        self.generation += 1
        if self.timer != nil {
            // A fresh timer, so readings from the old one (tagged with the old generation) are dropped.
            self.timer?.cancel()
            self.timer = nil
            self.start()
        }
        if let fileURL {
            self.queue.sync {
                Self.remove(fileURL)
            }
        }
        self.onUpdate?()
    }

    func record(_ sample: CapacitySample, generation: Int? = nil) {
        guard self.timer != nil, generation.map({ $0 == self.generation }) ?? true else { return }
        self.history.record(sample)
        self.samplesSinceSave += 1
        if self.samplesSinceSave >= Self.saveEverySamples {
            self.save()
        }
        self.onUpdate?()
    }

    /// Queues a write of readings not yet saved. With none (recording off, or just cleared) nothing is written.
    public func save() {
        guard self.samplesSinceSave > 0 else { return }
        self.samplesSinceSave = 0
        guard let fileURL else { return }
        let history = self.history
        self.queue.async {
            Self.write(history, to: fileURL)
        }
    }

    // MARK: - Sampling

    /// Builds the timer's handler outside the main actor, since it runs on the sampling queue.
    private nonisolated static func makeSampler(deliver: @escaping @Sendable (CapacitySample) -> Void)
        -> @Sendable () -> Void
    {
        {
            if let sample = self.sampleNow() {
                deliver(sample)
            }
        }
    }

    nonisolated static func sampleNow() -> CapacitySample? {
        guard let memory = SystemStatsReader.readMemory() else { return nil }
        let disk = DiskSource.read()
        return CapacitySample(
            memoryUsed: memory.app + memory.wired + memory.compressed,
            memoryTotal: ProcessInfo.processInfo.physicalMemory,
            pressure: SystemStatsReader.readMemoryPressure(),
            swapUsed: SystemStatsReader.readSwapUsed() ?? 0,
            diskUsed: disk.map { $0.total - min($0.total, $0.available) } ?? 0,
            diskTotal: disk?.total ?? 0)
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
        // O_NOFOLLOW: a symbolic link in place of the file is refused rather than followed.
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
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

    /// Deletes the history file and any temporary file a failed write left beside it. A symbolic link in the
    /// file's place is removed, never followed.
    nonisolated static func remove(_ url: URL) {
        unlink(url.path)
        let directory = url.deletingLastPathComponent()
        let prefix = ".\(url.lastPathComponent)."
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in leftovers where name.hasPrefix(prefix) && name.hasSuffix(".tmp") {
            unlink(directory.appendingPathComponent(name).path)
        }
    }

    /// Writes the history readable by its owner only: the folder is 0700 and the file 0600, including
    /// when either already existed with wider permissions.
    @discardableResult
    nonisolated static func write(_ history: CapacityHistory, to url: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let directory = url.deletingLastPathComponent()
        guard let data = try? encoder.encode(history),
              (try? FileManager.default.createDirectory(
                  at: directory,
                  withIntermediateDirectories: true,
                  attributes: [.posixPermissions: 0o700])) != nil,
              chmod(directory.path, 0o700) == 0
        else { return false }

        // Write a new 0600 file beside the old one and rename it into place: the replacement is atomic and
        // the file is never readable by others, not even briefly.
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        let written = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        let synced = written && fchmod(descriptor, 0o600) == 0 && fsync(descriptor) == 0
        close(descriptor)
        guard synced, rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            return false
        }
        return true
    }
}
