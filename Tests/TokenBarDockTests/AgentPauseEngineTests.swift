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

    static func journal(_ store: PauseJournalStore) -> PauseJournal? {
        if case let .journal(journal) = store.readJournal() { return journal }
        return nil
    }

    /// Resume order for the fixture: deepest first, the shell (301) after its agent, leaders last.
    static let fullResumeOrder: [Int32] = [205, 303, 204, 302, 203, 301, 201]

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
            #expect(store.readJournal() == .absent)
        }
    }

    // MARK: Pause and resume

    @Test
    func `pausing stops top-down and resuming goes deepest first with the shell after its agent`() async throws {
        try await Self.withStore("order") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            let plan = await engine.plan()

            let state = try await engine.pause(plan, duration: .untilResumed)
            #expect(state == .paused(since: Date(timeIntervalSince1970: 1_800_000_001), resumesAt: nil, agentCount: 2))
            #expect(signals.stops == [201, 203, 204, 205, 301, 302, 303])
            #expect(fixture.table.stoppedPIDs == [201, 203, 204, 205, 301, 302, 303])

            let journal = try #require(Self.journal(store))
            #expect(journal.agentCount == 2)
            #expect(journal.resumesAt == nil)
            #expect(journal.durationSeconds == nil)
            #expect(journal.processes.map(\.pid) == [201, 203, 204, 205, 301, 302, 303])
            #expect(journal.processes.allSatisfy { $0.state == .stopped && $0.bootID == OrcaFixture.bootID })
            #expect(store.readOwner() == PauseOwnerRecord(
                pid: 99999,
                startTime: 42,
                generation: journal.generation,
                keepPaused: false))

            let resumed = await engine.resume()
            #expect(resumed == .running)
            #expect(signals.resumes == Self.fullResumeOrder)
            #expect(fixture.table.stoppedPIDs.isEmpty)
            #expect(store.readJournal() == .absent)
            #expect(store.readOwner() == nil)
        }
    }

    // MARK: Finding 2: the crash helper must be armed first

    @Test
    func `the helper is armed for this generation before any stop`() async throws {
        try await Self.withStore("armed") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let helper = RecordingHelperLauncher()
            let engine = fixture.engine(store: store, signals: signals, helper: helper)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)

            let armed = try #require(helper.armed.first)
            #expect(helper.launches == 1)
            guard case let .journal(journal) = armed.journal else {
                Issue.record("The journal must exist when the helper is armed")
                return
            }
            #expect(journal.generation == armed.generation)
            #expect(journal.processes.isEmpty)
            #expect(armed.owner?.generation == armed.generation)
            #expect(armed.owner?.identity == ProcessIdentity(pid: 99999, startTime: 42))
            #expect(Self.journal(store)?.generation == armed.generation)
        }
    }

    @Test
    func `without an acknowledged helper nothing is stopped`() async throws {
        try await Self.withStore("no-helper") { store in
            for helper in [RecordingHelperLauncher(acknowledges: false), nil] {
                let fixture = OrcaFixture.make()
                let signals = RecordingSignals(table: fixture.table)
                let engine = fixture.engine(store: store, signals: signals, helper: helper)
                let plan = await engine.plan()
                await #expect(throws: AgentPauseError.recoveryUnavailable) {
                    try await engine.pause(plan, duration: .untilResumed)
                }
                #expect(signals.sent.isEmpty)
                #expect(store.readJournal() == .absent)
                #expect(store.readOwner() == nil)
                #expect(await engine.currentState() == .running)
            }
        }
    }

    @Test
    func `a missing or untrusted helper binary is refused before spawning`() throws {
        let directory = pauseTestDirectory("helper-binary")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let missing = directory.appendingPathComponent("missing")
        #expect(!BundledPauseHelperLauncher.isTrustedExecutable(missing))

        let binary = directory.appendingPathComponent("helper")
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        chmod(binary.path, 0o777)
        #expect(!BundledPauseHelperLauncher.isTrustedExecutable(binary))
        chmod(binary.path, 0o644)
        #expect(!BundledPauseHelperLauncher.isTrustedExecutable(binary))
        chmod(binary.path, 0o755)
        #expect(BundledPauseHelperLauncher.isTrustedExecutable(binary))

        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)
        #expect(!BundledPauseHelperLauncher.isTrustedExecutable(link))
    }

    @Test
    func `a real launcher without a helper binary refuses to arm`() async throws {
        let directory = pauseTestDirectory("launcher")
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = BundledPauseHelperLauncher(executable: directory.appendingPathComponent("none"), timeout: 0.2)
        let armed = await launcher.arm(
            store: PauseJournalStore(directory: directory),
            owner: ProcessIdentity(pid: getpid(), startTime: 1),
            generation: "g")
        #expect(!armed)
    }

    // MARK: Finding 3: one owner, one transaction

    @Test
    func `a pause or resume waits for the transaction lock and reports busy`() async throws {
        try await Self.withStore("busy") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            let plan = await engine.plan()
            // Another process (a helper resuming, a second Token Bar) holds the lock.
            let held = try #require(store.lockTransaction(timeout: 0).lock)
            await #expect(throws: AgentPauseError.busy) {
                try await engine.pause(plan, duration: .untilResumed)
            }
            #expect(signals.sent.isEmpty)
            held.release()
            _ = try await engine.pause(plan, duration: .untilResumed)

            let again = try #require(store.lockTransaction(timeout: 0).lock)
            let state = await engine.resume()
            guard case .failed = state else {
                Issue.record("Expected a failure while the lock is held, got \(state)")
                return
            }
            #expect(signals.resumes.isEmpty)
            #expect(Self.journal(store) != nil)
            again.release()
            #expect(await engine.resume() == .running)
        }
    }

    @Test
    func `a second Token Bar cannot start another pause or take over a live owner`() async throws {
        try await Self.withStore("second") { store in
            let fixture = OrcaFixture.make()
            let first = fixture.engine(store: store, signals: RecordingSignals(table: fixture.table))
            _ = try await first.pause(await first.plan(), duration: .untilResumed)
            let generation = Self.journal(store)?.generation
            // Token Bar 99999 is alive, so a second instance only mirrors the pause.
            fixture.table.add(
                99999,
                parent: 1,
                path: "/Applications/Best Dock Energy.app/Contents/MacOS/CodexBar",
                start: 42)

            let signals = RecordingSignals(table: fixture.table)
            let second = fixture.engine(store: store, signals: signals, selfPID: 88888)
            #expect(await second.currentState().isPaused)
            await #expect(throws: AgentPauseError.alreadyPaused) {
                try await second.pause(AgentPausePlan(targets: [], takenAt: Date()), duration: .untilResumed)
            }
            #expect(signals.stops.isEmpty)
            #expect(store.readOwner()?.pid == 99999)
            #expect(Self.journal(store)?.generation == generation)
        }
    }

    @Test
    func `each batch is journaled as pending before its stops and committed as stopped`() async throws {
        try await Self.withStore("pending") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let states = LockedStrings()
            signals.afterStop = { pid in
                let entry = Self.journal(store)?.processes.first { $0.pid == pid }
                states.append("\(pid):\(entry?.state.rawValue ?? "missing")")
            }
            let engine = fixture.engine(store: store, signals: signals)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)
            #expect(states.values == ["201", "203", "204", "205", "301", "302", "303"].map { "\($0):pending" })
            #expect(Self.journal(store)?.processes.allSatisfy { $0.state == .stopped } == true)
        }
    }

    // MARK: Finding 4: resume only what this feature stopped

    @Test
    func `a process someone else already stopped is neither paused nor resumed`() async throws {
        try await Self.withStore("pre-stopped") { store in
            let fixture = OrcaFixture.make()
            // The user stopped the build with job control before pausing.
            fixture.table.setStopped(204, true)
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)
            #expect(!signals.stops.contains(204))
            #expect(signals.stops.contains(205))
            #expect(Self.journal(store)?.processes.contains { $0.pid == 204 } == false)
            _ = await engine.resume()
            #expect(!signals.resumes.contains(204))
            #expect(fixture.table.stoppedPIDs == [204])
        }
    }

    @Test
    func `a failed stop is never recorded and never resumed`() async throws {
        try await Self.withStore("failed-stop") { store in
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
            #expect(Self.journal(store)?.processes.map(\.pid) == [201, 203, 204, 205, 301, 302])
            signals.failures = [:]
            #expect(await engine.resume() == .running)
            #expect(signals.resumes == [205, 204, 302, 203, 301, 201])
            #expect(store.readJournal() == .absent)
        }
    }

    @Test
    func `forks are caught, and a tree that never settles is not over-recorded`() async throws {
        try await Self.withStore("forks") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let next = LockedCounter(start: 1000)
            // Each time the compiler or one of its new children is stopped, another child has just been forked.
            signals.afterStop = { pid in
                guard pid == 205 || pid > 1000 else { return }
                fixture.table.add(Int32(next.increment()), parent: 205, path: "/usr/bin/swift-plugin-server")
            }
            let engine = fixture.engine(store: store, signals: signals)
            let state = try await engine.pause(await engine.plan(), duration: .untilResumed)
            guard case .failed = state else {
                Issue.record("A tree that keeps forking must be reported incomplete")
                return
            }
            let journal = try #require(Self.journal(store))
            let recorded = Set(journal.processes.map(\.pid))
            // Everything recorded was stopped, and everything stopped was recorded.
            #expect(recorded == Set(signals.stops))
            #expect(journal.processes.allSatisfy { $0.state == .stopped })
            #expect(signals.stops.count == 7 + AgentPauseEngine.maximumRounds - 1)
            _ = await engine.resume()
            #expect(Set(signals.resumes) == recorded)
        }
    }

    // MARK: Finding 5: unknown is never treated as gone

    @Test
    func `a failed lookup at resume keeps the entry for a retry`() async throws {
        try await Self.withStore("lookup-resume") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)
            fixture.table.setUnavailable(204)
            guard case .failed = await engine.resume() else {
                Issue.record("Expected a failure")
                return
            }
            #expect(Self.journal(store)?.processes.map(\.pid) == [204])
            fixture.table.setUnavailable(204, false)
            #expect(await engine.resume() == .running)
            #expect(fixture.table.stoppedPIDs.isEmpty)
        }
    }

    @Test
    func `an unknown boot keeps the journal and signals nothing`() async throws {
        try await Self.withStore("boot-unknown") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let first = fixture.engine(store: store, signals: signals)
            _ = try await first.pause(await first.plan(), duration: .untilResumed)
            let stops = signals.stops.count

            let relaunched = fixture.engine(store: store, signals: signals, boot: .unavailable, selfPID: 88888)
            #expect(await relaunched.currentState().isPaused)
            guard case .failed = await relaunched.resume() else {
                Issue.record("Expected a failure")
                return
            }
            #expect(signals.resumes.isEmpty)
            #expect(Self.journal(store)?.processes.count == stops)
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
    func `a journal is cleared at launch only when every process is positively gone`() async throws {
        try await Self.withStore("all-gone") { store in
            let fixture = OrcaFixture.make()
            try store.writeJournal(PauseJournal(
                bootID: OrcaFixture.bootID,
                since: Date(),
                resumesAt: nil,
                agentCount: 1,
                processes: [PausedProcess(pid: 201, startTime: 5, role: .leader, bootID: OrcaFixture.bootID)]))
            fixture.table.setUnavailable(201)
            let unsure = fixture.engine(store: store, signals: RecordingSignals(table: fixture.table))
            #expect(await unsure.currentState().isPaused)
            #expect(Self.journal(store) != nil)

            fixture.table.setUnavailable(201, false)
            let sure = fixture.engine(store: store, signals: RecordingSignals(table: fixture.table))
            #expect(await sure.currentState() == .running)
            #expect(store.readJournal() == .absent)
        }
    }

    @Test
    func `an unreadable journal stays failed and is never discarded`() async throws {
        try await Self.withStore("unreadable") { store in
            try store.prepareDirectory()
            let fd = open(store.journalURL.path, O_WRONLY | O_CREAT, 0o600)
            _ = write(fd, "{ not json", 10)
            close(fd)
            let fixture = OrcaFixture.make()
            let engine = fixture.engine(store: store, signals: RecordingSignals(table: fixture.table))
            #expect(await engine.currentState() == .failed(message: AgentPauseEngine.unreadableMessage))
            #expect(await engine.resume() == .failed(message: AgentPauseEngine.unreadableMessage))
            #expect(FileManager.default.fileExists(atPath: store.journalURL.path))
            await #expect(throws: AgentPauseError.alreadyPaused) {
                try await engine.pause(AgentPausePlan(targets: [], takenAt: Date()), duration: .untilResumed)
            }
        }
    }

    @Test
    func `a failed lookup at stop time is not a stop`() async throws {
        try await Self.withStore("lookup-stop") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            let plan = await engine.plan()
            fixture.table.setUnavailable(204)
            guard case .failed = try await engine.pause(plan, duration: .untilResumed) else {
                Issue.record("Expected an incomplete pause")
                return
            }
            // 204 was not signalled, and its child was left alone with it.
            #expect(!signals.stops.contains(204))
            #expect(!signals.stops.contains(205))
        }
    }

    // MARK: Finding 6: membership is checked again at stop time

    @Test
    func `a process that left the tree before its stop is not stopped`() async throws {
        try await Self.withStore("reparented") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            // Just after the build stops, its child is orphaned to launchd.
            signals.afterStop = { pid in if pid == 204 { fixture.table.reparent(205, to: 1) } }
            let engine = fixture.engine(store: store, signals: signals)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)
            #expect(!signals.stops.contains(205))
            #expect(Self.journal(store)?.processes.contains { $0.pid == 205 } == false)
        }
    }

    @Test
    func `a process that exec'd into an excluded bundle is not stopped, nor its children`() async throws {
        try await Self.withStore("exec") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            signals.afterStop = { pid in if pid == 203 { fixture.table.setPath(204, OrcaFixture.providerExec) } }
            let engine = fixture.engine(store: store, signals: signals)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)
            #expect(signals.stops == [201, 203, 301, 302, 303])
        }
    }

    @Test
    func `a leader that fails verification at stop time is not paused`() async throws {
        try await Self.withStore("reverify") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let base = fixture.finder()
            let table = fixture.table
            let finder = FixedLeaderFinder(
                pick: { snapshot in base.leaders(in: snapshot, inspector: table) },
                verify: { $0.leader.pid != 201 })
            let engine = AgentPauseEngine(
                store: store,
                inspector: fixture.table,
                finder: finder,
                signals: signals,
                clock: FakeClock(),
                helper: RecordingHelperLauncher(),
                boot: { .id(OrcaFixture.bootID) },
                measureInterval: 0,
                ownIdentity: ProcessIdentity(pid: 99999, startTime: 42),
                selfPID: 99999)
            let state = try await engine.pause(await engine.plan(), duration: .untilResumed)
            #expect(state == .paused(since: Date(timeIntervalSince1970: 1_800_000_000), resumesAt: nil, agentCount: 1))
            #expect(signals.stops == [301, 302, 303])
        }
    }

    @Test
    func `a terminal agent that exits mid-pause releases its shell`() async throws {
        try await Self.withStore("leader-exit") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            signals.afterStop = { pid in if pid == 301 { fixture.table.remove(302) } }
            let engine = fixture.engine(store: store, signals: signals)
            let state = try await engine.pause(await engine.plan(), duration: .untilResumed)
            #expect(state.isPaused)
            // The shell was stopped first, then its agent was gone: the shell is resumed at once.
            #expect(signals.stops == [201, 203, 204, 205, 301])
            #expect(signals.resumes == [301])
            #expect(!fixture.table.stoppedPIDs.contains(301))
            #expect(Self.journal(store)?.processes.map(\.pid) == [201, 203, 204, 205])
        }
    }

    @Test
    func `a stop the kernel never shows is reported as incomplete`() async throws {
        try await Self.withStore("unacknowledged") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            signals.ignoredStops = [205]
            let engine = fixture.engine(store: store, signals: signals)
            guard case .failed = try await engine.pause(await engine.plan(), duration: .untilResumed) else {
                Issue.record("Expected an incomplete pause")
                return
            }
            // It is still recorded, so Resume sends it the CONT it is owed.
            #expect(Self.journal(store)?.processes.contains { $0.pid == 205 } == true)
        }
    }

    @Test
    func `a failed re-enumeration is reported as incomplete`() async throws {
        try await Self.withStore("enumeration") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            signals.afterStop = { pid in if pid == 303 { fixture.table.setListingFails(true) } }
            let engine = fixture.engine(store: store, signals: signals)
            guard case .failed = try await engine.pause(await engine.plan(), duration: .untilResumed) else {
                Issue.record("Expected an incomplete pause")
                return
            }
            fixture.table.setListingFails(false)
            #expect(await engine.resume() == .running)
        }
    }

    // MARK: Finding 8: interactive shells

    @Test
    func `a background terminal agent is paused without its shell`() async throws {
        try await Self.withStore("background") { store in
            let fixture = OrcaFixture.make()
            // The user moved codex to the background and is using the shell for other work (process group 310).
            fixture.table.add(301, parent: 300, path: "/bin/zsh", foregroundGroup: 310)
            fixture.table.add(310, parent: 301, path: "/usr/bin/make", foregroundGroup: 310)
            fixture.table.add(
                302,
                parent: 301,
                path: "\(OrcaFixture.runtimes)/codex/1.0.0/bin/codex",
                foregroundGroup: 310)
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            let plan = await engine.plan()
            #expect(plan.targets.first { $0.isTerminalAgent }?.processCount == 2)
            _ = try await engine.pause(plan, duration: .untilResumed)
            #expect(!signals.stops.contains(301))
            #expect(!signals.stops.contains(310))
            #expect(signals.stops.contains(302))
        }
    }

    @Test
    func `a shell shared by two agents is stopped once and resumed after both`() async throws {
        try await Self.withStore("shared-shell") { store in
            var fixture = OrcaFixture.make()
            // A second, background claude in the same shell as the foreground codex.
            fixture.table.add(
                304,
                parent: 301,
                path: "\(OrcaFixture.runtimes)/claude/9.9.9/claude",
                foregroundGroup: 302)
            fixture.trust(304, [OrcaFixture.claudeRequirement])
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            _ = try await engine.pause(await engine.plan(), duration: .untilResumed)
            #expect(signals.stops.count { $0 == 301 } == 1)
            #expect(signals.stops.contains(304))
            _ = await engine.resume()
            let resumes = signals.resumes
            let shell = try #require(resumes.firstIndex(of: 301))
            #expect(try #require(resumes.firstIndex(of: 302)) < shell)
            #expect(try #require(resumes.firstIndex(of: 304)) < shell)
        }
    }

    // MARK: Finding 18: timing on the boot clock

    @Test
    func `a timed pause resumes at its deadline`() async throws {
        try await Self.withStore("timed") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let clock = FakeClock()
            let engine = fixture.engine(store: store, signals: signals, clock: clock)
            let plan = await engine.plan()
            let start = clock.bootSeconds()
            let state = try await engine.pause(plan, duration: .minutes(15))
            guard case let .paused(since, resumesAt, _) = state else {
                Issue.record("Expected paused")
                return
            }
            #expect(resumesAt == since.addingTimeInterval(15 * 60))
            #expect(Self.journal(store)?.deadlineBootSeconds == start + 15 * 60)
            // The deadline task runs on the fake clock, which advances as it sleeps.
            try await waitUntil { store.readJournal() == .absent }
            #expect(await engine.currentState() == .running)
            #expect(fixture.table.stoppedPIDs.isEmpty)
            #expect(clock.bootSeconds() >= start + 15 * 60)
        }
    }

    @Test
    func `changing the wall clock neither ends nor extends a timed pause`() async throws {
        try await Self.withStore("clock-change") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let clock = SleepingClock()
            let engine = AgentPauseEngine(
                store: store,
                inspector: fixture.table,
                finder: fixture.finder(),
                signals: signals,
                clock: clock,
                helper: RecordingHelperLauncher(),
                boot: { .id(OrcaFixture.bootID) },
                measureInterval: 0,
                ownIdentity: ProcessIdentity(pid: 99999, startTime: 42),
                selfPID: 99999)
            _ = try await engine.pause(await engine.plan(), duration: .minutes(45))

            // Three hours forward on the wall clock: still paused.
            clock.base.jumpWallClock(3 * 3600)
            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(await engine.currentState().isPaused)
            // A day back, then 44 minutes of sleep: still paused.
            clock.base.jumpWallClock(-27 * 3600)
            clock.base.sleepSystem(44 * 60)
            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(await engine.currentState().isPaused)
            // 45 minutes after it began, by the boot clock, it ends.
            clock.base.sleepSystem(60)
            try await waitUntil { store.readJournal() == .absent }
            #expect(fixture.table.stoppedPIDs.isEmpty)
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
            clock.sleepSystem(7 * 24 * 3600)
            for _ in 0..<50 { await Task.yield() }
            #expect(await engine.currentState().isPaused)
            #expect(signals.resumes.isEmpty)
        }
    }

    @Test
    func `a launch after the deadline resumes at once`() async throws {
        try await Self.withStore("late-launch") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let first = fixture.engine(store: store, signals: signals)
            _ = try await first.pause(await first.plan(), duration: .untilResumed)
            // Rewrite the journal as a timed pause whose deadline passed while Token Bar was not running.
            var journal = try #require(Self.journal(store))
            journal.startedBootSeconds = 100
            journal.durationSeconds = 60
            try store.writeJournal(journal)

            let relaunched = fixture.engine(store: store, signals: signals, selfPID: 88888)
            _ = await relaunched.currentState()
            try await waitUntil { store.readJournal() == .absent }
            #expect(fixture.table.stoppedPIDs.isEmpty)
        }
    }

    // MARK: Launch and quitting

    @Test
    func `a launch restores the paused state and takes over the journal`() async throws {
        try await Self.withStore("restore") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let first = fixture.engine(store: store, signals: signals)
            _ = try await first.pause(await first.plan(), duration: .untilResumed)
            #expect(await first.keepPausedForQuit())
            let generation = try #require(Self.journal(store)?.generation)
            #expect(store.readOwner() == PauseOwnerRecord(
                pid: 99999,
                startTime: 42,
                generation: generation,
                keepPaused: true))

            // The chat agent's compiler exits while Token Bar is away.
            fixture.table.remove(205)
            let helper = RecordingHelperLauncher()
            let second = fixture.engine(store: store, signals: signals, helper: helper, selfPID: 88888)
            let state = await second.currentState()
            #expect(state == .paused(since: Date(timeIntervalSince1970: 1_800_000_001), resumesAt: nil, agentCount: 2))
            #expect(store.readOwner() == PauseOwnerRecord(
                pid: 88888,
                startTime: 42,
                generation: generation,
                keepPaused: false))
            #expect(helper.armed.map(\.generation) == [generation])

            #expect(await second.resume() == .running)
            #expect(fixture.table.stoppedPIDs.isEmpty)
        }
    }

    @Test
    func `keep paused marks only the generation this Token Bar owns`() async throws {
        try await Self.withStore("keep") { store in
            let fixture = OrcaFixture.make()
            let owner = fixture.engine(store: store, signals: RecordingSignals(table: fixture.table))
            #expect(!(await owner.keepPausedForQuit()))
            _ = try await owner.pause(await owner.plan(), duration: .untilResumed)
            let other = fixture.engine(store: store, signals: RecordingSignals(table: fixture.table), selfPID: 77777)
            #expect(!other.prepareForQuit(keepPaused: true))
            #expect(store.readOwner()?.keepPaused == false)
            await owner.keepPausedAfterQuit()
            #expect(store.readOwner()?.keepPaused == true)
            #expect(Self.journal(store) != nil)
        }
    }

    @Test
    func `state reads running once the helper has resumed everything`() async throws {
        try await Self.withStore("helper-resumed") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            signals.failures[205] = EPERM
            let engine = fixture.engine(store: store, signals: signals)
            guard case .failed = try await engine.pause(await engine.plan(), duration: .untilResumed) else {
                Issue.record("Expected an incomplete pause")
                return
            }
            store.clear()
            #expect(await engine.currentState() == .running)
        }
    }

    @Test
    func `pausing with nothing to pause throws without signalling`() async throws {
        try await Self.withStore("nothing") { store in
            let fixture = OrcaFixture.make()
            let signals = RecordingSignals(table: fixture.table)
            let engine = fixture.engine(store: store, signals: signals)
            await #expect(throws: AgentPauseError.nothingToPause) {
                try await engine.pause(AgentPausePlan(targets: [], takenAt: Date()), duration: .untilResumed)
            }
            #expect(signals.sent.isEmpty)
            #expect(store.readJournal() == .absent)
        }
    }

    @Test
    func `an unwritable journal aborts the pause before any signal`() async throws {
        let directory = pauseTestDirectory("unwritable")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        // A file where the folder should be.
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

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count: Int

    init(start: Int = 0) {
        self.count = start
    }

    var value: Int { self.lock.withLock { self.count } }

    @discardableResult
    func increment() -> Int {
        self.lock.withLock {
            self.count += 1
            return self.count
        }
    }
}

final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var strings: [String] = []

    var values: [String] { self.lock.withLock { self.strings } }

    func append(_ value: String) { self.lock.withLock { self.strings.append(value) } }
}

final class LockedStates: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [AgentPauseState] = []

    var values: [AgentPauseState] { self.lock.withLock { self.states } }

    func append(_ state: AgentPauseState) { self.lock.withLock { self.states.append(state) } }
}

/// A clock whose sleeps take a millisecond of real time without advancing it, so only explicit changes move time.
final class SleepingClock: AgentPauseClock, @unchecked Sendable {
    let base = FakeClock()

    func now() -> Date { self.base.now() }
    func bootSeconds() -> Double { self.base.bootSeconds() }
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
