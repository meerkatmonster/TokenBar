import Foundation

/// Samples memory and disk use in the background and keeps the history on disk, so advice can draw on
/// weeks of behaviour rather than the current moment.
@MainActor
public final class CapacityRecorder {
    public private(set) var history: CapacityHistory
    /// Called on the main actor after each new reading.
    public var onUpdate: (() -> Void)?

    private let fileURL: URL?
    private let queue = DispatchQueue(label: "TokenBarDock.CapacityRecorder", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var samplesSinceSave = 0

    /// Memory moves minute to minute; that is as fine as hourly buckets need.
    private static let sampleInterval: TimeInterval = 60
    private static let saveEverySamples = 10

    public init(fileURL: URL? = CapacityRecorder.defaultFileURL()) {
        self.fileURL = fileURL
        self.history = fileURL.flatMap(Self.load(from:)) ?? CapacityHistory()
    }

    public var advice: CapacityAdvice {
        CapacityAdvisor.advise(history: self.history)
    }

    public func start() {
        guard self.timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: self.queue)
        timer.schedule(deadline: .now() + 5, repeating: Self.sampleInterval, leeway: .seconds(5))
        timer.setEventHandler(handler: Self.makeSampler { [weak self] sample in
            Task { @MainActor [weak self] in
                self?.record(sample)
            }
        })
        timer.resume()
        self.timer = timer
    }

    public func stop() {
        self.timer?.cancel()
        self.timer = nil
        self.save()
    }

    private func record(_ sample: CapacitySample) {
        guard self.timer != nil else { return }
        self.history.record(sample)
        self.samplesSinceSave += 1
        if self.samplesSinceSave >= Self.saveEverySamples {
            self.save()
        }
        self.onUpdate?()
    }

    public func save() {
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

    nonisolated static func load(from url: URL) -> CapacityHistory? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard var history = try? decoder.decode(CapacityHistory.self, from: data) else { return nil }
        history.prune()
        return history
    }

    @discardableResult
    nonisolated static func write(_ history: CapacityHistory, to url: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(history).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
