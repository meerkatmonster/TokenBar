import Foundation
import Testing
@testable import TokenBarDock

@MainActor
struct AgentActivityRecorderTests {
    /// A fixed zone, so local midnight is the same wherever the tests run.
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    /// 2026-11-29 10:00 in Berlin.
    static let morning = calendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 10))!
    static let midnight = calendar.date(from: DateComponents(year: 2026, month: 11, day: 30))!

    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-activity-\(UUID().uuidString)", isDirectory: true)
        return folder.appendingPathComponent("agent-activity.json")
    }

    static func agent(_ id: String, _ state: OrcaAgentState, since: Date?) -> OrcaAgent {
        OrcaAgent(
            id: id, kind: .claude, state: state, since: since, unread: false, surface: .chat,
            isOrchestrationWorker: false,
            workspace: OrcaWorkspaceRef(
                displayName: "Example", projectName: "example", activationSelector: nil, isFolderWorkspace: false))
    }

    static func recorder(_ url: URL? = nil, now: Date = morning) -> AgentActivityRecorder {
        AgentActivityRecorder(fileURL: url, calendar: self.calendar, now: now)
    }

    @Test
    func `launch seeds today from the agents still active, dated when they were all active together`() {
        let recorder = Self.recorder()
        let agents = [
            Self.agent("a", .working, since: Self.morning.addingTimeInterval(-3600)),
            Self.agent("b", .needsAnswer, since: Self.morning.addingTimeInterval(-600)),
            Self.agent("c", .monitoring, since: Self.morning.addingTimeInterval(-1200)),
            Self.agent("d", .finished, since: Self.morning.addingTimeInterval(-60)),
        ]
        let peak = recorder.record(agents, at: Self.morning)
        #expect(peak == OrcaAgentsPeak(count: 3, at: Self.morning.addingTimeInterval(-600)))
    }

    @Test
    func `a seed never dates the peak before today began or after now`() {
        let recorder = Self.recorder()
        let since = Self.calendar.startOfDay(for: Self.morning).addingTimeInterval(-7200)
        #expect(recorder.record([Self.agent("a", .working, since: since)], at: Self.morning)
            == OrcaAgentsPeak(count: 1, at: Self.calendar.startOfDay(for: Self.morning)))

        let other = Self.recorder()
        let future = Self.morning.addingTimeInterval(3600)
        #expect(other.record([Self.agent("a", .working, since: future)], at: Self.morning)
            == OrcaAgentsPeak(count: 1, at: Self.morning))
        // An agent whose start is unknown is only known to be active now.
        let unknown = Self.recorder()
        #expect(unknown.record([
            Self.agent("a", .working, since: Self.morning.addingTimeInterval(-60)),
            Self.agent("b", .working, since: nil),
        ], at: Self.morning) == OrcaAgentsPeak(count: 2, at: Self.morning))
    }

    @Test
    func `the peak rises with more agents and never falls during the day`() {
        let recorder = Self.recorder()
        recorder.record(activeCount: 2, at: Self.morning)
        recorder.record(activeCount: 5, at: Self.morning.addingTimeInterval(3))
        recorder.record(activeCount: 1, at: Self.morning.addingTimeInterval(6))
        recorder.record(activeCount: 5, at: Self.morning.addingTimeInterval(9))
        #expect(recorder.peak(now: Self.morning.addingTimeInterval(10))
            == OrcaAgentsPeak(count: 5, at: Self.morning.addingTimeInterval(3)))
    }

    @Test
    func `during a run of readings a rise is dated after the previous reading`() {
        let recorder = Self.recorder()
        recorder.record(activeCount: 1, at: Self.morning)
        // Both agents claim to have started long ago, but the previous reading saw only one.
        let since = Self.morning.addingTimeInterval(-3600)
        let peak = recorder.record(
            [Self.agent("a", .working, since: since), Self.agent("b", .working, since: since)],
            at: Self.morning.addingTimeInterval(3))
        #expect(peak == OrcaAgentsPeak(count: 2, at: Self.morning))
    }

    @Test
    func `midnight starts the new day from the agents active when it began`() {
        let recorder = Self.recorder()
        recorder.record(activeCount: 6, at: Self.midnight.addingTimeInterval(-3600))
        recorder.record(activeCount: 4, at: Self.midnight.addingTimeInterval(-2))
        let peak = recorder.record(activeCount: 1, at: Self.midnight.addingTimeInterval(1))
        #expect(peak == OrcaAgentsPeak(count: 4, at: Self.midnight))
        // Yesterday keeps its own peak.
        #expect(recorder.history.day("2026-11-29") == AgentActivityDay(
            day: "2026-11-29", peak: 6, at: Self.midnight.addingTimeInterval(-3600)))
        #expect(recorder.history.day("2026-11-30")?.peak == 4)
    }

    @Test
    func `a gap across midnight starts the new day from the first reading only`() {
        let recorder = Self.recorder()
        recorder.record(activeCount: 6, at: Self.midnight.addingTimeInterval(-30))
        recorder.markGap()
        #expect(recorder.record(activeCount: 2, at: Self.midnight.addingTimeInterval(20)).count == 2)

        let slept = Self.recorder()
        slept.record(activeCount: 6, at: Self.midnight.addingTimeInterval(-30))
        // Too long between readings to know what ran at midnight.
        #expect(slept.record(activeCount: 0, at: Self.midnight.addingTimeInterval(600)) == .none)
        #expect(slept.peak(now: Self.midnight.addingTimeInterval(600)) == .none)
    }

    @Test
    func `a peak dated after a clock turned back loses its time, not its count`() {
        let recorder = Self.recorder()
        let afternoon = Self.morning.addingTimeInterval(4 * 3600)
        recorder.record(activeCount: 3, at: afternoon)
        let earlier = afternoon.addingTimeInterval(-3600)
        // A smaller count after the clock went back an hour: the 14:00 peak has not happened yet.
        #expect(recorder.record(activeCount: 2, at: earlier) == OrcaAgentsPeak(count: 3, at: nil))
        // The same count again shows when it was reached.
        let again = earlier.addingTimeInterval(3)
        #expect(recorder.record(activeCount: 3, at: again) == OrcaAgentsPeak(count: 3, at: again))
        // Once the clock passes the old time, nothing is hidden.
        let other = Self.recorder()
        other.record(activeCount: 3, at: afternoon)
        #expect(other.peak(now: afternoon.addingTimeInterval(60)) == OrcaAgentsPeak(count: 3, at: afternoon))
        #expect(other.peak(now: earlier).at == nil)
    }

    @Test
    func `a clock turned back never dates a peak in the future`() {
        let recorder = Self.recorder()
        recorder.record(activeCount: 2, at: Self.morning)
        let earlier = Self.morning.addingTimeInterval(-1800)
        let peak = recorder.record(
            [Self.agent("a", .working, since: earlier.addingTimeInterval(-60)),
             Self.agent("b", .working, since: earlier.addingTimeInterval(-60)),
             Self.agent("c", .working, since: earlier.addingTimeInterval(-60))],
            at: earlier)
        #expect(peak.count == 3)
        #expect(peak.at.map { $0 <= earlier } == true)
    }

    @Test
    func `a clock turned back past midnight files readings under the day they claim`() {
        let recorder = Self.recorder()
        recorder.record(activeCount: 2, at: Self.midnight.addingTimeInterval(60))
        let yesterday = Self.midnight.addingTimeInterval(-60)
        recorder.record(activeCount: 3, at: yesterday)
        #expect(recorder.history.day("2026-11-29")?.peak == 3)
        #expect(recorder.history.day("2026-11-30")?.peak == 2)
        #expect(recorder.history.days.map(\.day) == ["2026-11-29", "2026-11-30"])
    }

    @Test
    func `a clock jumped forward does not carry agents over the gap`() {
        let recorder = Self.recorder()
        recorder.record(activeCount: 5, at: Self.morning)
        let jumped = Self.morning.addingTimeInterval(3 * 86400)
        #expect(recorder.record(activeCount: 1, at: jumped) == OrcaAgentsPeak(count: 1, at: jumped))
    }

    @Test
    func `the history round-trips owner-only, and older days expire`() async throws {
        let url = try Self.folder()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = Self.recorder(url)
        let old = Self.morning.addingTimeInterval(-100 * 86400)
        recorder.record(activeCount: 9, at: old)
        recorder.markGap()
        recorder.record(activeCount: 4, at: Self.morning)
        recorder.stop()

        let loaded = try #require(AgentActivityRecorder.load(from: url, now: Self.morning, calendar: Self.calendar))
        #expect(loaded.days == [AgentActivityDay(day: "2026-11-29", peak: 4, at: Self.morning)])
        let reopened = Self.recorder(url)
        #expect(reopened.peak(now: Self.morning) == OrcaAgentsPeak(count: 4, at: Self.morning))

        var file = stat()
        var folder = stat()
        #expect(stat(url.path, &file) == 0)
        #expect(stat(url.deletingLastPathComponent().path, &folder) == 0)
        #expect(file.st_mode & 0o777 == 0o600)
        #expect(folder.st_mode & 0o777 == 0o700)
        // Counts and times only.
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"peak\":4"))
        #expect(!text.contains("Example"))
    }

    @Test
    func `the peak is written as soon as it changes, and on termination`() async throws {
        let url = try Self.folder()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = Self.recorder(url)
        recorder.record(activeCount: 3, at: Self.morning)
        recorder.queue.sync {}
        #expect(AgentActivityRecorder.load(from: url, now: Self.morning, calendar: Self.calendar)?.days.first?.peak
            == 3)

        // What the SIGTERM handler runs: the newest peak lands even if no save has finished.
        let release = DispatchSemaphore(value: 0)
        recorder.queue.async { release.wait() }
        recorder.record(activeCount: 7, at: Self.morning.addingTimeInterval(3))
        let terminated = Task.detached { TerminationSaves.saveAll(url: url) }
        release.signal()
        #expect(await terminated.value.isEmpty)
        #expect(AgentActivityRecorder.load(from: url, now: Self.morning, calendar: Self.calendar)?.days.first?.peak
            == 7)
        recorder.stop()
    }

    @Test
    func `a recorder that stopped leaves nothing for termination to write`() throws {
        let url = try Self.folder()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = Self.recorder(url)
        recorder.record(activeCount: 3, at: Self.morning)
        recorder.stop()
        try FileManager.default.removeItem(at: url)
        TerminationSaves.saveAll(url: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test
    func `wider modes left on disk are narrowed at launch`() throws {
        let url = try Self.folder()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(AgentActivityRecorder.persist(AgentActivityHistory(days: [
            AgentActivityDay(day: "2026-11-29", peak: 2, at: Self.morning),
        ]), to: url) == nil)
        #expect(chmod(folder.path, 0o755) == 0)
        #expect(chmod(url.path, 0o644) == 0)
        var events: [AgentActivityRecorderEvent] = []
        _ = AgentActivityRecorder(
            fileURL: url, calendar: Self.calendar, now: Self.morning, trace: { events.append($0) })
        #expect(events == [.protected(.folder, previousMode: 0o755), .protected(.file, previousMode: 0o644)])
    }

    @Test
    func `a damaged file loses only its bad records, and an unreadable one is reported`() throws {
        let url = try Self.folder()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let now = Self.morning.timeIntervalSince1970
        let json = """
        {"version": 1, "days": [
          {"day": "2026-11-28", "peak": 3, "at": \(now - 86400)},
          {"day": "2026-11-27", "peak": -1, "at": \(now - 2 * 86400)},
          {"day": "yesterday", "peak": 2, "at": \(now)},
          {"day": "2026-11-26", "peak": "many", "at": \(now)},
          {"day": "2027-03-01", "peak": 4, "at": \(now)},
          {"day": "2026-11-30", "peak": 1, "at": \(now)}
        ]}
        """
        #expect(PrivateFileStore.write(Data(json.utf8), to: url) == nil)
        let loaded = try #require(AgentActivityRecorder.load(from: url, now: Self.morning, calendar: Self.calendar))
        // A day ahead is kept (the date line); months ahead came from a wrong clock.
        #expect(loaded.days.map(\.day) == ["2026-11-28", "2026-11-30"])

        #expect(PrivateFileStore.write(Data("not json".utf8), to: url) == nil)
        var events: [AgentActivityRecorderEvent] = []
        let recorder = AgentActivityRecorder(
            fileURL: url, calendar: Self.calendar, now: Self.morning, trace: { events.append($0) })
        #expect(events == [.storedHistoryUnreadable])
        #expect(recorder.history.days.isEmpty)
    }

    @Test
    func `day keys follow the local calendar`() {
        #expect(AgentActivityRecorder.dayKey(for: Self.midnight.addingTimeInterval(-1), calendar: Self.calendar)
            == "2026-11-29")
        #expect(AgentActivityRecorder.dayKey(for: Self.midnight, calendar: Self.calendar) == "2026-11-30")
        #expect(AgentActivityHistory.isDayKey("2026-11-30"))
        #expect(!AgentActivityHistory.isDayKey("2026-13-01"))
        #expect(!AgentActivityHistory.isDayKey("2026-1-01"))
    }
}
