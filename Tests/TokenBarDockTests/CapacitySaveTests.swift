import Foundation
import Testing
@testable import TokenBarDock

/// Saving on a Mac upgraded from a build that wrote the history with default (0755 folder, 0644 file) modes, and
/// what happens when a save fails.
///
/// Serialized: termination writes share one process-wide registry and drain one at a time, and a test that holds a
/// recorder's queue while its drain waits must not have another test's drain block the main actor behind it.
@MainActor
@Suite(.serialized)
struct CapacitySaveTests {
    private static let gigabyte: UInt64 = 1_073_741_824
    private static let sample = CapacitySample(
        memoryUsed: 6 * gigabyte,
        memoryTotal: 24 * gigabyte,
        diskUsed: 100_000_000_000,
        diskTotal: 500_000_000_000)

    /// A folder and file exactly as the build before the owner-only change left them: written with
    /// `Data.write(options: .atomic)` under a folder made with default attributes, so 0755 and 0644.
    private static func previousBuildFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("capacity-upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        var history = CapacityHistory()
        let now = Date()
        for age in [50, 49, 26, 25, 2] {
            history.record(Self.sample, at: now.addingTimeInterval(-Double(age) * 3600))
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let url = folder.appendingPathComponent("capacity-history.json")
        try encoder.encode(history).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        return url
    }

    private static func mode(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    private static func readings(_ url: URL) -> Int? {
        CapacityRecorder.load(from: url).map { $0.buckets.reduce(0) { $0 + $1.sampleCount } }
    }

    /// Waits for queued writes and for their results to reach the main actor.
    private static func settle(_ recorder: CapacityRecorder, until done: () -> Bool = { false }) async {
        recorder.queue.sync {}
        for _ in 0..<200 where !done() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test
    func `an upgrade narrows a loose folder and file at launch, before any save`() throws {
        let url = try Self.previousBuildFolder()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try Data(contentsOf: url)
        var events: [CapacityRecorderEvent] = []

        let recorder = CapacityRecorder(fileURL: url, trace: { events.append($0) })

        #expect(try Self.mode(of: folder) == 0o700)
        #expect(try Self.mode(of: url) == 0o600)
        #expect(events == [.protected(.folder, previousMode: 0o755), .protected(.file, previousMode: 0o644)])
        // Only the modes changed: the old file was read as it was, and not rewritten.
        #expect(try Data(contentsOf: url) == before)
        #expect(Self.readings(url) == 5)
        #expect(recorder.history.buckets.count == 5)
        #expect(!recorder.isRecording)

        // A second launch finds nothing to repair.
        events.removeAll()
        _ = CapacityRecorder(fileURL: url, trace: { events.append($0) })
        #expect(events.isEmpty)
    }

    @Test
    func `after an upgrade the first reading is saved within seconds, not after ten minutes`() async throws {
        let url = try Self.previousBuildFolder()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        var events: [CapacityRecorderEvent] = []
        let recorder = CapacityRecorder(fileURL: url, trace: { events.append($0) })
        recorder.start()
        defer { recorder.stop() }

        recorder.record(Self.sample)
        await Self.settle(recorder)
        #expect(Self.readings(url) == 6)
        #expect(try Self.mode(of: folder) == 0o700)
        #expect(try Self.mode(of: url) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["capacity-history.json"])

        // Then every ten readings.
        for _ in 0..<(CapacityRecorder.saveEverySamples - 1) {
            recorder.record(Self.sample)
        }
        await Self.settle(recorder)
        #expect(Self.readings(url) == 6)
        recorder.record(Self.sample)
        await Self.settle(recorder)
        #expect(Self.readings(url) == 6 + CapacityRecorder.saveEverySamples)
        #expect(!events.contains { $0.isFailure })
    }

    @Test
    func `readings since the last save are written when the process is terminated`() async throws {
        let url = try Self.previousBuildFolder()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = CapacityRecorder(fileURL: url)
        recorder.start()
        defer { recorder.stop() }
        // Eight minutes of readings: one saved straight away, seven waiting for the periodic save.
        for _ in 0..<8 {
            recorder.record(Self.sample)
        }
        await Self.settle(recorder)
        #expect(Self.readings(url) == 6)

        // What the SIGTERM handler (and an `exit()`) run.
        CapacityRecorder.savePendingForTermination(url: url)
        #expect(Self.readings(url) == 13)
        #expect(CapacityRecorder.load(from: url) == recorder.history)
    }

    @Test
    func `a termination write that waited behind a clear does not restore the history`() throws {
        let url = try Self.previousBuildFolder()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = CapacityRecorder(fileURL: url)
        recorder.start()
        defer { recorder.stop() }
        recorder.record(Self.sample)
        recorder.queue.sync {}

        // Hold the write queue, so the clear queues behind it; the termination write starts after the clear began
        // and queues behind that. The old code took the history before queueing and wrote it after the delete.
        let release = DispatchSemaphore(value: 0)
        recorder.queue.async { release.wait() }
        let terminated = DispatchGroup()
        terminated.enter()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            CapacityRecorder.savePendingForTermination(url: url)
            terminated.leave()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { release.signal() }
        #expect(recorder.clear())

        #expect(terminated.wait(timeout: .now() + 5) == .success)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test
    func `a termination write takes the newest history, not the one present when it started`() async throws {
        let url = try Self.previousBuildFolder()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = CapacityRecorder(fileURL: url)
        recorder.start()
        defer { recorder.stop() }
        recorder.record(Self.sample)
        await Self.settle(recorder)

        let release = DispatchSemaphore(value: 0)
        recorder.queue.async { release.wait() }
        let terminated = Task.detached {
            CapacityRecorder.savePendingForTermination(url: url)
        }
        try await Task.sleep(for: .milliseconds(100))
        // Readings taken while the termination write waits for the queue are in what it writes. The queue is
        // released only after them, so the order does not depend on timing.
        recorder.record(Self.sample)
        recorder.record(Self.sample)
        release.signal()
        #expect(await terminated.value.isEmpty)
        #expect(CapacityRecorder.load(from: url) == recorder.history)
    }

    @Test
    func `a clear that cannot delete the history keeps it and says so`() throws {
        let url = try Self.previousBuildFolder()
        let folder = url.deletingLastPathComponent()
        defer {
            chmod(folder.path, 0o700)
            try? FileManager.default.removeItem(at: folder)
        }
        var events: [CapacityRecorderEvent] = []
        let recorder = CapacityRecorder(fileURL: url, trace: { events.append($0) })
        events.removeAll()
        let stored = recorder.history
        #expect(!stored.buckets.isEmpty)
        var updates = 0
        recorder.onUpdate = { updates += 1 }

        // A folder the history cannot be deleted from.
        #expect(chmod(folder.path, 0o500) == 0)
        #expect(!recorder.clear())
        #expect(events == [.clearFailed(errno: EACCES)])
        #expect(events.first?.isFailure == true)
        // Nothing was forgotten, so the advice and the stored day count still describe what is on disk.
        #expect(recorder.history == stored)
        #expect(recorder.advice.daysStored == stored.daysStored())
        #expect(updates == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))

        // Trying again once the folder allows it clears everything.
        #expect(chmod(folder.path, 0o700) == 0)
        #expect(recorder.clear())
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(recorder.history == CapacityHistory())
        #expect(updates == 1)
    }

    @Test
    func `clearing a history that was never saved succeeds`() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capacity-missing-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("capacity-history.json")
        #expect(CapacityRecorder.remove(url) == nil)
        #expect(CapacityRecorder(fileURL: url).clear())
    }

    @Test
    func `a recorder that stopped normally leaves nothing for termination to write`() throws {
        let url = try Self.previousBuildFolder()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = CapacityRecorder(fileURL: url)
        recorder.start()
        recorder.record(Self.sample)
        recorder.stop()
        try FileManager.default.removeItem(at: url)

        CapacityRecorder.savePendingForTermination(url: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test(arguments: [false, true])
    func `a failed save is reported with its errno, keeps its readings, and is retried`(retryByStopping: Bool)
        async throws
    {
        let url = try Self.previousBuildFolder()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        var events: [CapacityRecorderEvent] = []
        let recorder = CapacityRecorder(fileURL: url, trace: { events.append($0) })
        events.removeAll()
        // A non-empty folder in the file's place: every write gets as far as the rename and fails there.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data().write(to: url.appendingPathComponent("keep"))
        recorder.start()

        recorder.record(Self.sample)
        await Self.settle(recorder) { !events.isEmpty }
        let failure = CapacitySaveFailure(step: .replaceFile, errno: EISDIR)
        #expect(events == [.saveFailed(failure)])
        #expect(events.first?.description.contains("errno 21") == true)
        // The temporary file is cleaned up.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["capacity-history.json"])

        // The next reading retries at once instead of waiting for ten more; the same failure is not reported again.
        recorder.record(Self.sample)
        await Self.settle(recorder)
        #expect(events == [.saveFailed(failure)])

        try FileManager.default.removeItem(at: url)
        if retryByStopping {
            recorder.stop()
        } else {
            recorder.record(Self.sample)
            await Self.settle(recorder) { events.count > 1 }
            recorder.stop()
        }
        #expect(events == [.saveFailed(failure), .saveRecovered])
        // Every reading taken while saving failed is on disk.
        #expect(Self.readings(url) == 5 + (retryByStopping ? 2 : 3))
    }

    @Test
    func `each step of a failed write names itself and its errno`() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("capacity-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var history = CapacityHistory()
        history.record(Self.sample)

        // A file where the folder should be.
        let blocker = root.appendingPathComponent("Best Dock Energy")
        try Data().write(to: blocker)
        let createFolder = CapacityRecorder.persist(history, to: blocker.appendingPathComponent("history.json"))
        #expect(createFolder?.step == .createFolder)
        #expect(createFolder?.errno != 0)

        let fine = root.appendingPathComponent("ok/history.json")
        #expect(CapacityRecorder.persist(history, to: fine) == nil)
        #expect(CapacityRecorder.write(history, to: fine))
    }
}
