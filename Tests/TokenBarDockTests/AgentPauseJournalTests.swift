import Darwin
import Foundation
import Testing
import TokenBarPauseKit

struct AgentPauseJournalTests {
    private static func sample(duration: Double? = nil, generation: String = "G1") -> PauseJournal {
        PauseJournal(
            generation: generation,
            bootID: "boot-1",
            since: Date(timeIntervalSince1970: 1_800_000_000.5),
            resumesAt: duration.map { Date(timeIntervalSince1970: 1_800_000_000.5 + $0) },
            startedBootSeconds: 1000,
            durationSeconds: duration,
            agentCount: 2,
            processes: [
                PausedProcess(pid: 301, startTime: 11, role: .shell, bootID: "boot-1", depth: 2),
                PausedProcess(pid: 302, startTime: 12, role: .leader, bootID: "boot-1", depth: 3),
                PausedProcess(pid: 303, startTime: 13, role: .member, bootID: "boot-1", depth: 4),
            ])
    }

    private static func withStore(_ name: String, _ body: (PauseJournalStore) throws -> Void) rethrows {
        let directory = pauseTestDirectory(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(PauseJournalStore(directory: directory))
    }

    private static func writeRaw(_ text: String, to url: URL, mode: mode_t = 0o600) {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, mode)
        _ = text.withCString { write(fd, $0, strlen($0)) }
        fchmod(fd, mode)
        close(fd)
    }

    private static func process(_ pid: Int32, start: Int64, stopped: Bool = true, uid: UInt32 = getuid())
        -> KernelProcess
    {
        KernelProcess(pid: pid, ppid: 1, uid: uid, startTime: start, name: "p\(pid)", isStopped: stopped)
    }

    // MARK: Store

    @Test
    func `the journal round-trips with owner-only permissions and a backup`() throws {
        try Self.withStore("journal") { store in
            #expect(store.readJournal() == .absent)
            for journal in [Self.sample(), Self.sample(duration: 2700)] {
                try store.writeJournal(journal)
                #expect(store.readJournal() == .journal(journal))
            }
            #expect(Self.sample(duration: 2700).deadlineBootSeconds == 3700)
            var info = stat()
            #expect(stat(store.directory.path, &info) == 0)
            #expect(info.st_mode & 0o777 == 0o700)
            for url in [store.journalURL, store.backupURL] {
                #expect(stat(url.path, &info) == 0)
                #expect(info.st_mode & 0o777 == 0o600)
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: store.directory.path).sorted()
            #expect(names == ["paused.backup.json", "paused.json"])
            store.clear()
            #expect(store.readJournal() == .absent)
        }
    }

    @Test
    func `a damaged journal falls back to its backup, and a missing one is absent`() throws {
        try Self.withStore("backup") { store in
            try store.writeJournal(Self.sample())
            Self.writeRaw("{ damaged", to: store.journalURL)
            #expect(store.readJournal() == .journal(Self.sample()))
            Self.writeRaw("{ damaged too", to: store.backupURL)
            #expect(store.readJournal() == .unreadable)
            // Clearing removes the backup first; a leftover backup alone never resurrects a pause.
            try store.writeJournal(Self.sample())
            unlink(store.journalURL.path)
            #expect(store.readJournal() == .absent)
        }
    }

    @Test
    func `the journal format is stable`() throws {
        try Self.withStore("format") { store in
            try store.writeJournal(Self.sample(duration: 2700))
            let object = try #require(
                try JSONSerialization.jsonObject(with: Data(contentsOf: store.journalURL)) as? [String: Any])
            #expect(Set(object.keys) == [
                "version", "generation", "bootId", "since", "resumesAt", "startedBootSeconds", "durationSeconds",
                "agentCount", "processes",
            ])
            #expect(object["version"] as? Int == 2)
            let first = try #require((object["processes"] as? [[String: Any]])?.first)
            #expect(Set(first.keys) == ["pid", "startTime", "role", "bootId", "state", "depth"])
            #expect(first["role"] as? String == "shell")
            #expect(first["state"] as? String == "stopped")
        }
    }

    @Test
    func `journals that fail validation read as unreadable, never absent`() throws {
        try Self.withStore("validation") { store in
            var invalid: [PauseJournal] = []
            var version = Self.sample()
            version.version = 1
            invalid.append(version)
            var duplicate = Self.sample()
            duplicate.processes.append(duplicate.processes[0])
            invalid.append(duplicate)
            var otherBoot = Self.sample()
            otherBoot.processes[1].bootID = "boot-2"
            invalid.append(otherBoot)
            var initPID = Self.sample()
            initPID.processes[0].pid = 1
            invalid.append(initPID)
            var noGeneration = Self.sample()
            noGeneration.generation = ""
            invalid.append(noGeneration)
            var negative = Self.sample()
            negative.durationSeconds = -5
            invalid.append(negative)
            for journal in invalid {
                try store.writeJournal(journal)
                #expect(store.readJournal() == .unreadable)
            }
        }
    }

    @Test
    func `untrusted files are refused without blocking`() throws {
        try Self.withStore("untrusted") { store in
            try store.prepareDirectory()
            // Readable by others.
            try store.writeJournal(Self.sample())
            chmod(store.journalURL.path, 0o644)
            chmod(store.backupURL.path, 0o644)
            #expect(store.readJournal() == .unreadable)
            unlink(store.journalURL.path)
            unlink(store.backupURL.path)

            // A FIFO in place of the journal must not hang the reader.
            #expect(mkfifo(store.journalURL.path, 0o600) == 0)
            #expect(store.readJournal() == .unreadable)
            unlink(store.journalURL.path)

            // A symlink in place of the journal is never followed.
            let elsewhere = store.directory.deletingLastPathComponent().appendingPathComponent("elsewhere.json")
            try store.writeJournal(Self.sample())
            try FileManager.default.moveItem(at: store.journalURL, to: elsewhere)
            defer { try? FileManager.default.removeItem(at: elsewhere) }
            unlink(store.backupURL.path)
            try FileManager.default.createSymbolicLink(at: store.journalURL, withDestinationURL: elsewhere)
            #expect(store.readJournal() == .unreadable)

            // A hard link (two names for one file) is refused too.
            unlink(store.journalURL.path)
            #expect(link(elsewhere.path, store.journalURL.path) == 0)
            #expect(store.readJournal() == .unreadable)
        }
    }

    @Test
    func `a symlinked or foreign folder is refused`() throws {
        let base = pauseTestDirectory("symlink")
        defer { try? FileManager.default.removeItem(at: base) }
        let real = base.appendingPathComponent("real")
        let link = base.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let store = PauseJournalStore(directory: link)
        #expect(throws: PauseJournalError.unsafeDirectory) { try store.writeJournal(Self.sample()) }
        #expect(store.readJournal() == .unreadable)
        #expect(store.lockTransaction(timeout: 0).lock == nil)
    }

    @Test
    func `an existing folder is tightened to 0700`() throws {
        let directory = pauseTestDirectory("tighten")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        try PauseJournalStore(directory: directory).writeJournal(Self.sample())
        var info = stat()
        #expect(stat(directory.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
    }

    @Test
    func `owner and acknowledgement records round-trip and clear with the journal`() throws {
        try Self.withStore("owner") { store in
            #expect(store.readOwner() == nil)
            let owner = PauseOwnerRecord(pid: 4242, startTime: 99, generation: "G1", keepPaused: true)
            try store.writeOwner(owner)
            #expect(store.readOwner() == owner)
            let ack = PauseHelperAcknowledgement(
                helper: ProcessIdentity(pid: 5, startTime: 6),
                owner: owner.identity,
                generation: "G1")
            try store.writeAcknowledgement(ack)
            #expect(store.readAcknowledgement() == ack)
            try store.writeJournal(Self.sample())
            store.clear()
            #expect(store.readOwner() == nil)
            #expect(store.readAcknowledgement() == nil)
            #expect(store.readJournal() == .absent)
        }
    }

    @Test
    func `the transaction and helper locks admit one holder at a time`() throws {
        try Self.withStore("lock") { store in
            let transaction = try #require(store.lockTransaction(timeout: 0).lock)
            guard case .busy = store.lockTransaction(timeout: 0.1) else {
                Issue.record("A second holder must be refused")
                return
            }
            transaction.release()
            #expect(store.lockTransaction(timeout: 0).lock != nil)

            #expect(store.isHelperRunning() == false)
            let helper = try #require(store.lockHelper().lock)
            #expect(store.isHelperRunning() == true)
            helper.release()
            #expect(store.isHelperRunning() == false)
        }
    }

    // MARK: Resume

    @Test
    func `resume goes deepest first and checks every identity`() {
        let lookup = StaticLookup(processes: [
            Self.process(301, start: 11),
            // 302's pid now belongs to another process.
            Self.process(302, start: 999),
            Self.process(303, start: 13),
        ])
        let signals = RecordingSignals()
        let report = PauseResumer.resume(Self.sample(), boot: .id("boot-1"), lookup: lookup, signals: signals)
        #expect(signals.resumes == [303, 301])
        #expect(signals.stops.isEmpty)
        #expect(report == PauseResumeReport(resumed: 2, gone: 1))
    }

    @Test
    func `pending entries are resumed only if they are stopped now`() {
        var journal = Self.sample()
        journal.processes[1].state = .pending
        journal.processes[2].state = .pending
        // A crash came after 302's stop but before 303's.
        let lookup = StaticLookup(processes: [
            Self.process(301, start: 11),
            Self.process(302, start: 12, stopped: true),
            Self.process(303, start: 13, stopped: false),
        ])
        let signals = RecordingSignals()
        let report = PauseResumer.resume(journal, boot: .id("boot-1"), lookup: lookup, signals: signals)
        #expect(signals.resumes == [302, 301])
        #expect(report.isComplete)
    }

    @Test
    func `unknown lookups and an unknown boot keep entries for a retry`() {
        let journal = Self.sample()
        let signals = RecordingSignals()
        let lookup = StaticLookup(processes: [Self.process(301, start: 11), Self.process(303, start: 13)],
                                  unavailable: [302])
        let report = PauseResumer.resume(journal, boot: .id("boot-1"), lookup: lookup, signals: signals)
        #expect(report.kept.map(\.pid) == [302])
        #expect(signals.resumes == [303, 301])

        let unknownBoot = PauseResumer.resume(journal, boot: .unavailable, lookup: lookup, signals: signals)
        #expect(unknownBoot.bootUnavailable)
        #expect(unknownBoot.kept == journal.processes)
        #expect(!unknownBoot.isComplete)
        #expect(signals.resumes == [303, 301])

        let otherBoot = PauseResumer.resume(journal, boot: .id("boot-2"), lookup: lookup, signals: signals)
        #expect(otherBoot == PauseResumeReport(gone: 3))
    }

    @Test
    func `resume refuses other users' processes`() {
        let lookup = StaticLookup(processes: [
            Self.process(301, start: 11),
            Self.process(302, start: 12, uid: getuid() &+ 1),
            KernelProcess(pid: 303, ppid: 1, uid: getuid(), realUID: 0, startTime: 13, name: "setuid", isStopped: true),
        ])
        let signals = RecordingSignals()
        let report = PauseResumer.resume(Self.sample(), boot: .id("boot-1"), lookup: lookup, signals: signals)
        #expect(signals.resumes == [301])
        #expect(report.gone == 2)
    }

    @Test
    func `the recovery transaction clears a complete resume and keeps what is left`() throws {
        try Self.withStore("recovery") { store in
            try store.writeJournal(Self.sample())
            let lookup = StaticLookup(processes: [Self.process(301, start: 11), Self.process(302, start: 12)])
            let signals = RecordingSignals()
            signals.failures[302] = EPERM
            guard case let .resumed(report) = PauseRecovery.resume(
                store: store, boot: .id("boot-1"), lookup: lookup, signals: signals)
            else {
                Issue.record("Expected a resume")
                return
            }
            #expect(report.kept.map(\.pid) == [302])
            guard case let .journal(remaining) = store.readJournal() else {
                Issue.record("What is left must stay in the journal")
                return
            }
            #expect(remaining.processes.map(\.pid) == [302])
            signals.failures = [:]
            _ = PauseRecovery.resume(store: store, boot: .id("boot-1"), lookup: lookup, signals: signals)
            #expect(store.readJournal() == .absent)
            #expect(PauseRecovery.resume(store: store, boot: .id("boot-1"), lookup: lookup, signals: signals)
                == .noJournal)
        }
    }

    @Test
    func `the recovery transaction is busy, superseded or unreadable without touching anything`() throws {
        try Self.withStore("recovery-guards") { store in
            try store.writeJournal(Self.sample())
            let lookup = StaticLookup(processes: [Self.process(301, start: 11)])
            let signals = RecordingSignals()
            let held = try #require(store.lockTransaction(timeout: 0).lock)
            #expect(PauseRecovery.resume(
                store: store, lockTimeout: 0.1, boot: .id("boot-1"), lookup: lookup, signals: signals) == .busy)
            held.release()
            #expect(PauseRecovery.resume(
                store: store, boot: .id("boot-1"), lookup: lookup, signals: signals,
                shouldProceed: { journal, _ in journal.generation == "G-other" }) == .superseded)
            Self.writeRaw("garbage", to: store.journalURL)
            Self.writeRaw("garbage", to: store.backupURL)
            #expect(PauseRecovery.resume(store: store, boot: .id("boot-1"), lookup: lookup, signals: signals)
                == .unreadable)
            #expect(signals.sent.isEmpty)
            #expect(FileManager.default.fileExists(atPath: store.journalURL.path))
        }
    }

    // MARK: Signals

    @Test
    func `a guarded signal checks identity and parent before, and identity after`() {
        let parent = Self.process(40, start: 4, stopped: false)
        var child = Self.process(41, start: 5, stopped: false)
        child.ppid = 40
        let signals = RecordingSignals()
        let lookup = StaticLookup(processes: [parent, child])
        func send(_ identity: ProcessIdentity, parent: ProcessIdentity?) -> GuardedSignalOutcome {
            GuardedSignal.send(.stop, to: identity, parent: parent, uid: getuid(), lookup: lookup, signals: signals)
        }
        #expect(send(child.identity, parent: parent.identity) == .sent)
        #expect(send(ProcessIdentity(pid: 41, startTime: 6), parent: nil) == .gone)
        #expect(send(child.identity, parent: ProcessIdentity(pid: 40, startTime: 9)) == .mismatch)
        #expect(send(child.identity, parent: ProcessIdentity(pid: 39, startTime: 4)) == .mismatch)
        #expect(send(ProcessIdentity(pid: 42, startTime: 1), parent: nil) == .gone)
        #expect(send(ProcessIdentity(pid: 1, startTime: 1), parent: nil) == .mismatch)
        #expect(signals.stops == [41])
        #expect(GuardedSignal.send(
            .stop, to: child.identity, parent: nil, uid: getuid(), lookup: lookup, signals: signals,
            accept: { _ in false }) == .mismatch)
        let unknown = StaticLookup(processes: [], unavailable: [41])
        #expect(GuardedSignal.send(
            .stop, to: child.identity, parent: nil, uid: getuid(), lookup: unknown, signals: signals) == .unavailable)
    }

    @Test
    func `a stop that reached a reissued pid is undone at once`() {
        let original = ProcessIdentity(pid: 50, startTime: 1)
        // The lookup answers the original before the signal and a successor after it.
        let lookup = SequenceLookup(answers: [
            .found(Self.process(50, start: 1, stopped: false)),
            .found(Self.process(50, start: 2, stopped: false)),
        ])
        let signals = RecordingSignals()
        let outcome = GuardedSignal.send(
            .stop, to: original, parent: nil, uid: getuid(), lookup: lookup, signals: signals)
        #expect(outcome == .mismatch)
        #expect(signals.sent.map(\.0) == [.stop, .resume])
    }

    @Test
    func `the kill sender refuses init, process groups and itself`() {
        let sender = KillSignalSender()
        #expect(sender.send(.resume, to: 1) == EPERM)
        #expect(sender.send(.resume, to: 0) == EPERM)
        #expect(sender.send(.resume, to: -5) == EPERM)
        #expect(sender.send(.stop, to: getpid()) == EPERM)
        #expect(PauseSignal.stop.rawSignal == SIGSTOP)
        #expect(PauseSignal.resume.rawSignal == SIGCONT)
    }

    @Test
    func `the kernel table describes this process and tells absence from failure`() throws {
        let me = try #require(KernelProcessTable.process(getpid()))
        #expect(me.pid == getpid())
        #expect(me.ppid == getppid())
        #expect(me.uid == getuid())
        #expect(!me.isStopped)
        #expect(!me.isZombie)
        #expect(me.startTime > 1_600_000_000_000_000)
        #expect(KernelProcessTable.processes()?.contains { $0.pid == getpid() && $0.startTime == me.startTime } == true)
        #expect(KernelProcessTable.lookup(-1) == .absent)
        #expect(KernelProcessTable.lookup(99998) == .absent || KernelProcessTable.process(99998) != nil)
        #expect(KernelProcessTable.bootSessionID()?.isEmpty == false)
        let first = BootClock.seconds()
        #expect(first > 0)
        #expect(BootClock.seconds() >= first)
    }
}

struct StaticLookup: ProcessLookup {
    var processes: [KernelProcess]
    var unavailable: Set<Int32> = []

    func lookup(_ pid: Int32) -> ProcessLookupResult {
        if self.unavailable.contains(pid) { return .unavailable(EIO) }
        return self.processes.first { $0.pid == pid }.map { .found($0) } ?? .absent
    }
}

/// Answers each lookup with the next result in turn, repeating the last.
final class SequenceLookup: ProcessLookup, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [ProcessLookupResult]

    init(answers: [ProcessLookupResult]) {
        self.answers = answers
    }

    func lookup(_ pid: Int32) -> ProcessLookupResult {
        self.lock.withLock { self.answers.count > 1 ? self.answers.removeFirst() : self.answers[0] }
    }
}
