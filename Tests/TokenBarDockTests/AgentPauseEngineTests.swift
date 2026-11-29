import Darwin
import Foundation
import Testing
@testable import TokenBarDock
import TokenBarPauseKit

struct AgentPauseEngineTests {
    private static func withStore(_ name: String, _ body: (PauseJournalStore) async throws -> Void) async rethrows {
        let directory = pauseTestDirectory(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(PauseJournalStore(directory: directory))
    }

    // MARK: Plan

    @Test
    func `the plan measures CPU and memory per tree without signalling`() async {
        await Self.withStore("plan") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let clock = FakeClock()
            // During the one-second measurement the compiler uses 1.5 cores and the codex agent 0.25.
            clock.duringSleep = { _ in
                fixture.table.addCPU(205, nanoseconds: 1_500_000_000)
                fixture.table.addCPU(302, nanoseconds: 250_000_000)
            }
            let engine = fixture.engine(store: store, signals: signals, clock: clock)
            let plan = await engine.plan()

            #expect(signals.sent.isEmpty)
            #expect(plan.targets.count == 2)
            let chat = plan.targets[0]
            #expect(chat.kind == .claude)
            #expect(chat.workspaceName == "Alpha")
            #expect(!chat.isTerminalAgent)
            #expect(chat.processCount == 4)
            #expect(abs(chat.cpuPercent - 150) < 0.001)
            #expect(chat.residentBytes == 3110)
            let terminal = plan.targets[1]
            #expect(terminal.kind == .codex)
            #expect(terminal.isTerminalAgent)
            #expect(terminal.workspaceName == nil)
            #expect(abs(terminal.cpuPercent - 25) < 0.001)
            #expect(abs(plan.totalCPUPercent - 175) < 0.001)
            // Only the codex agent's own process was busy, so only it looks mid-turn.
            #expect(chat.leaderCPUPercent == 0)
            #expect(!chat.isMidTurn)
            #expect(abs(terminal.leaderCPUPercent - 25) < 0.001)
            #expect(terminal.isMidTurn)
            #expect(plan.midTurnCount == 1)
            #expect(!FileManager.default.fileExists(atPath: store.journalURL.path))
        }
    }

    // MARK: Pause and resume

    @Test
    func `pausing stops top-down and resuming goes bottom-up with the shell last`() async throws {
        try await Self.withStore("order") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let helper = RecordingHelperLauncher()
            let engine = fixture.engine(store: store, signals: signals, helper: helper)
            let plan = await engine.plan()

            let state = try await engine.pause(plan, duration: .untilResumed)
            #expect(state == .paused(since: Date(timeIntervalSince1970: 1_800_000_001), resumesAt: nil, agentCount: 2))
            #expect(signals.stops == [201, 203, 204, 205, 301, 302, 303])
            #expect(fixture.table.stoppedPIDs == [201, 203, 204, 205, 301, 302, 303])
            #expect(helper.journalExistedAtLaunch == [true])

            guard case let .journal(journal) = store.readJournal() else {
                Issue.record("No journal after pausing")
                return
            }
            #expect(journal.agentCount == 2)
            #expect(journal.resumesAt == nil)
            #expect(journal.processes.map(\.pid) == [201, 203, 204, 205, 301, 302, 303])
            #expect(journal.processes.allSatisfy { $0.bootID == OrcaFixture.bootID })
            #expect(store.readOwner() == PauseOwnerRecord(pid: 99999, startTime: 42, keepPaused: false))

            let resumed = await engine.resume()
            #expect(resumed == .running)
            #expect(signals.resumes == [303, 302, 301, 205, 204, 203, 201])
            #expect(fixture.table.stoppedPIDs.isEmpty)
            #expect(store.readJournal() == .absent)
            #expect(store.readOwner() == nil)
        }
    }

    @Test
    func `the journal is on disk before the first stop`() async throws {
        try await Self.withStore("journal-first") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let seen = LockedFlag()
            signals.afterStop = { _ in
                if case .journal = store.readJournal() { seen.set() } else { seen.fail() }
            }
            let engine = fixture.engine(store: store, signals: signals)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)
            #expect(seen.value == true)
        }
    }

    @Test
    func `forks made while pausing are caught by re-enumerating`() async throws {
        try await Self.withStore("forks") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let forked = LockedFlag()
            // The compiler forks a child just as it is being stopped, and that child forks once more.
            signals.afterStop = { pid in
                if pid == 205, forked.value != true {
                    forked.set()
                    fixture.table.add(250, parent: 205, path: "/usr/bin/swift-plugin-server")
                }
                if pid == 250 {
                    fixture.table.add(251, parent: 250, path: "/usr/bin/clang")
                }
            }
            let engine = fixture.engine(store: store, signals: signals)
            let plan = await engine.plan()
            _ = try await engine.pause(plan, duration: .untilResumed)

            #expect(signals.stops == [201, 203, 204, 205, 301, 302, 303, 250, 251])
            guard case let .journal(journal) = store.readJournal() else {
                Issue.record("No journal")
                return
            }
            #expect(journal.processes.map(\.pid) == [201, 203, 204, 205, 301, 302, 303, 250, 251])

            _ = await engine.resume()
            #expect(signals.resumes == [251, 250, 303, 302, 301, 205, 204, 203, 201])
        }
    }

    @Test
    func `a reused pid is never signalled`() async throws {
        try await Self.withStore("reuse") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            let plan = await engine.plan()
            _ = try await engine.pause(plan, duration: .untilResumed)

            // While paused, 204 exits and its pid is reused by an unrelated process; 205 exits for good.
            fixture.table.add(204, parent: 1, path: "/usr/bin/unrelated", start: 1_900_000_000_000_000)
            fixture.table.remove(205)
            _ = await engine.resume()
            #expect(signals.resumes == [303, 302, 301, 203, 201])
        }
    }

    @Test
    func `only the targets in the plan are paused`() async throws {
        try await Self.withStore("subset") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            var plan = await engine.plan()
            plan.targets.removeAll { $0.isTerminalAgent }
            let state = try await engine.pause(plan, duration: .untilResumed)
            #expect(state.isPaused)
            #expect(signals.stops == [201, 203, 204, 205])
        }
    }

    @Test
    func `pausing twice or with nothing to pause throws without signalling`() async throws {
        try await Self.withStore("errors") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            let empty = AgentPausePlan(targets: [], takenAt: Date())
            await #expect(throws: AgentPauseError.nothingToPause) {
                try await engine.pause(empty, duration: .untilResumed)
            }
            let plan = await engine.plan()
            _ = try await engine.pause(plan, duration: .untilResumed)
            let count = signals.sent.count
            await #expect(throws: AgentPauseError.alreadyPaused) {
                try await engine.pause(plan, duration: .minutes(45))
            }
            #expect(signals.sent.count == count)
        }
    }

    @Test
    func `an unwritable journal aborts the pause before any signal`() async throws {
        let directory = pauseTestDirectory("unwritable")
        defer { try? FileManager.default.removeItem(at: directory) }
        // A file where the folder should be.
        try FileManager.default.createDirectory(
            at: directory.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data().write(to: directory)
        let store = PauseJournalStore(directory: directory)
        let fixture = OrcaFixture.make()
        let signals = RecordingSignals(table: fixture.table)
        let engine = fixture.engine(store: store, signals: signals)
        let plan = await engine.plan()
        await #expect(throws: AgentPauseError.journalUnavailable) {
            try await engine.pause(plan, duration: .untilResumed)
        }
        #expect(signals.sent.isEmpty)
        #expect(await engine.currentState() == .running)
    }

    @Test
    func `a partial pause reports failure and resume still works`() async throws {
        try await Self.withStore("partial-pause") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            signals.failures[303] = EPERM
            let engine = fixture.engine(store: store, signals: signals)
            let state = try await engine.pause(await engine.plan(), duration: .untilResumed)
            guard case let .failed(message) = state else {
                Issue.record("Expected a failure, got \(state)")
                return
            }
            #expect(message == "Some agents could not be paused. Resume restarts the ones that were.")
            #expect(fixture.table.stoppedPIDs == [201, 203, 204, 205, 301, 302])

            signals.failures = [:]
            #expect(await engine.resume() == .running)
            #expect(fixture.table.stoppedPIDs.isEmpty)
            #expect(store.readJournal() == .absent)
        }
    }

    @Test
    func `a partial resume keeps what failed so Resume can try again`() async throws {
        try await Self.withStore("partial-resume") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)

            signals.failures[204] = EPERM
            guard case .failed = await engine.resume() else {
                Issue.record("Expected a failure")
                return
            }
            guard case let .journal(journal) = store.readJournal() else {
                Issue.record("The journal must survive a partial resume")
                return
            }
            #expect(journal.processes.map(\.pid) == [204])

            signals.failures = [:]
            #expect(await engine.resume() == .running)
            #expect(fixture.table.stoppedPIDs.isEmpty)
            #expect(store.readJournal() == .absent)
        }
    }

    // MARK: Timing

    @Test
    func `a timed pause resumes at its deadline`() async throws {
        try await Self.withStore("timed") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let clock = FakeClock()
            let engine = fixture.engine(store: store, signals: signals, clock: clock)
            let plan = await engine.plan()
            let state = try await engine.pause(plan, duration: .minutes(15))
            guard case let .paused(since, resumesAt, _) = state else {
                Issue.record("Expected paused")
                return
            }
            #expect(resumesAt == since.addingTimeInterval(15 * 60))
            // The deadline task runs on the fake clock, which advances as it sleeps.
            try await waitUntil { store.readJournal() == .absent }
            #expect(await engine.currentState() == .running)
            #expect(fixture.table.stoppedPIDs.isEmpty)
            #expect(clock.now() >= resumesAt!)
        }
    }

    @Test
    func `an untimed pause never resumes on its own`() async throws {
        try await Self.withStore("untimed") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let clock = FakeClock()
            let engine = fixture.engine(store: store, signals: signals, clock: clock)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)
            clock.jumpWallClock(7 * 24 * 3600)
            for _ in 0..<50 { await Task.yield() }
            #expect(await engine.currentState().isPaused)
            #expect(signals.resumes.isEmpty)
        }
    }

    @Test
    func `a deadline that passed during sleep resumes on the next check`() async throws {
        try await Self.withStore("wake") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            // The waiting task's timer does not advance while the Mac sleeps; only the wall clock moves.
            let clock = SleepingClock()
            let engine = fixture.engine(store: store, signals: signals, clock: clock.base)
            let paused = AgentPauseEngine(
                store: store,
                inspector: fixture.table,
                finder: fixture.finder(),
                signals: signals,
                clock: clock,
                helper: nil,
                bootID: { OrcaFixture.bootID },
                ownIdentity: ProcessIdentity(pid: 99999, startTime: 42),
                selfPID: 99999)
            let plan = await engine.plan()
            _ = try await paused.pause(plan, duration: .minutes(45))
            for _ in 0..<20 { await Task.yield() }
            #expect(await paused.currentState().isPaused)

            clock.base.jumpWallClock(3 * 3600)
            try await waitUntil { store.readJournal() == .absent }
            #expect(fixture.table.stoppedPIDs.isEmpty)
            #expect(await paused.currentState() == .running)
        }
    }

    @Test
    func `a launch after the deadline resumes at once`() async throws {
        try await Self.withStore("late-launch") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let clock = SleepingClock()
            let first = AgentPauseEngine(
                store: store,
                inspector: fixture.table,
                finder: fixture.finder(),
                signals: signals,
                clock: clock,
                helper: nil,
                bootID: { OrcaFixture.bootID },
                ownIdentity: ProcessIdentity(pid: 99999, startTime: 42),
                selfPID: 99999)
            let plan = AgentPausePlan(
                targets: [AgentPauseTarget(
                    id: "201-\(1_700_000_000_000_000 + 201)",
                    kind: .claude,
                    workspaceName: nil,
                    isTerminalAgent: false,
                    processCount: 4,
                    cpuPercent: 0,
                    residentBytes: 0)],
                takenAt: clock.now())
            _ = try await first.pause(plan, duration: .untilResumed)
            // Rewrite the journal as a timed pause whose deadline passed while Token Bar was not running.
            guard case var .journal(journal) = store.readJournal() else {
                Issue.record("No journal")
                return
            }
            journal.resumesAt = clock.now().addingTimeInterval(-60)
            try store.writeJournal(journal)

            let relaunched = fixture.engine(store: store, signals: signals, selfPID: 88888)
            _ = await relaunched.currentState()
            try await waitUntil { store.readJournal() == .absent }
            #expect(fixture.table.stoppedPIDs.isEmpty)
        }
    }

    // MARK: Launch

    @Test
    func `a launch restores the paused state and takes over the journal`() async throws {
        try await Self.withStore("restore") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let first = fixture.engine(store: store, signals: signals)
            _ = try await first.pause(await first.plan(), duration: .untilResumed)
            await first.keepPausedAfterQuit()
            #expect(store.readOwner()?.keepPaused == true)
            guard case .journal = store.readJournal() else {
                Issue.record("Keep Paused must leave the journal in place")
                return
            }

            // The chat agent's compiler exits while Token Bar is away.
            fixture.table.remove(205)
            let helper = RecordingHelperLauncher()
            let second = fixture.engine(store: store, signals: signals, helper: helper, selfPID: 88888)
            let state = await second.currentState()
            #expect(state == .paused(since: Date(timeIntervalSince1970: 1_800_000_001), resumesAt: nil, agentCount: 2))
            #expect(store.readOwner() == PauseOwnerRecord(pid: 88888, startTime: 42, keepPaused: false))
            #expect(helper.launches == 1)

            #expect(await second.resume() == .running)
            #expect(fixture.table.stoppedPIDs.isEmpty)
        }
    }

    @Test
    func `a journal from another boot is cleared at launch`() async throws {
        try await Self.withStore("stale-boot") { store in
            let fixture = OrcaFixture.make()
            try store.writeJournal(PauseJournal(
                bootID: "an-earlier-boot",
                since: Date(timeIntervalSince1970: 1_700_000_000),
                resumesAt: nil,
                agentCount: 1,
                processes: [PausedProcess(pid: 201, startTime: 1, role: .leader, bootID: "an-earlier-boot")]))
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            #expect(await engine.currentState() == .running)
            #expect(store.readJournal() == .absent)
            #expect(signals.sent.isEmpty)
        }
    }

    @Test
    func `a journal whose processes are all gone is cleared at launch`() async throws {
        try await Self.withStore("all-gone") { store in
            let fixture = OrcaFixture.make()
            try store.writeJournal(PauseJournal(
                bootID: OrcaFixture.bootID,
                since: Date(),
                resumesAt: nil,
                agentCount: 1,
                processes: [PausedProcess(pid: 201, startTime: 5, role: .leader, bootID: OrcaFixture.bootID)]))
            let engine = fixture.engine(store: store, signals: RecordingSignals(table: fixture.table))
            #expect(await engine.currentState() == .running)
            #expect(store.readJournal() == .absent)
        }
    }

    @Test
    func `an unreadable journal is reported and set aside by Resume`() async throws {
        try await Self.withStore("unreadable") { store in
            try store.prepareDirectory()
            try Data("{ not json".utf8).write(to: store.journalURL)
            let fixture = OrcaFixture.make()
            let engine = fixture.engine(store: store, signals: RecordingSignals(table: fixture.table))
            guard case .failed = await engine.currentState() else {
                Issue.record("Expected a failure")
                return
            }
            #expect(await engine.resume() == .running)
            #expect(store.readJournal() == .absent)
            let names = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
            #expect(names.contains { $0.hasPrefix("paused.unreadable-") })
        }
    }

    @Test
    func `state reads running once the helper has resumed everything`() async throws {
        try await Self.withStore("helper-resumed") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)
            store.clear()
            #expect(await engine.currentState() == .running)
        }
    }

    @Test
    func `state changes reach the observer`() async throws {
        try await Self.withStore("observer") { store in
            let fixture = OrcaFixture.make()
            let engine = fixture.engine(store: store, signals: RecordingSignals(table: fixture.table))
            let seen = LockedStates()
            await engine.setStateObserver { seen.append($0) }
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)
            _ = await engine.resume()
            let states = seen.values
            #expect(states.first == .pausing)
            #expect(states.contains { $0.isPaused })
            #expect(states.suffix(2) == [.resuming, .running])
        }
    }
}

// MARK: - Helpers

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var state: Bool?

    var value: Bool? { self.lock.withLock { self.state } }

    func set() { self.lock.withLock { if self.state == nil { self.state = true } } }
    func fail() { self.lock.withLock { self.state = false } }
}

final class LockedStates: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [AgentPauseState] = []

    var values: [AgentPauseState] { self.lock.withLock { self.states } }

    func append(_ state: AgentPauseState) { self.lock.withLock { self.states.append(state) } }
}

/// A clock whose sleeps return at once without advancing time, so only a wall-clock jump can pass a deadline.
final class SleepingClock: AgentPauseClock, @unchecked Sendable {
    let base = FakeClock()

    func now() -> Date { self.base.now() }
    func uptimeNanoseconds() -> UInt64 { self.base.uptimeNanoseconds() }
    func sleep(seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}

func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else {
            Issue.record("Timed out waiting")
            return
        }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}
