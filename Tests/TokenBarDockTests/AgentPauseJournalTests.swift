import Darwin
import Foundation
import Testing
import TokenBarPauseKit

struct AgentPauseJournalTests {
    private static func sample(resumesAt: Date? = nil) -> PauseJournal {
        PauseJournal(
            bootID: "boot-1",
            since: Date(timeIntervalSince1970: 1_800_000_000.5),
            resumesAt: resumesAt,
            agentCount: 2,
            processes: [
                PausedProcess(pid: 301, startTime: 11, role: .shell, bootID: "boot-1"),
                PausedProcess(pid: 302, startTime: 12, role: .leader, bootID: "boot-1"),
                PausedProcess(pid: 303, startTime: 13, role: .member, bootID: "boot-1"),
            ])
    }

    @Test
    func `the journal round-trips with owner-only permissions`() throws {
        let directory = pauseTestDirectory("journal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        #expect(store.readJournal() == .absent)

        for journal in [Self.sample(), Self.sample(resumesAt: Date(timeIntervalSince1970: 1_800_002_700))] {
            try store.writeJournal(journal)
            #expect(store.readJournal() == .journal(journal))
        }
        var info = stat()
        #expect(stat(directory.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
        #expect(stat(store.journalURL.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)

        // No temporary files are left behind.
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names == ["paused.json"])

        store.clear()
        #expect(store.readJournal() == .absent)
    }

    @Test
    func `the journal format is stable`() throws {
        let directory = pauseTestDirectory("format")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        try store.writeJournal(Self.sample(resumesAt: Date(timeIntervalSince1970: 1_800_002_700)))
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: store.journalURL)) as? [String: Any])
        #expect(Set(object.keys) == ["version", "bootId", "since", "resumesAt", "agentCount", "processes"])
        #expect(object["version"] as? Int == 1)
        #expect(object["resumesAt"] as? Double == 1_800_002_700)
        let first = try #require((object["processes"] as? [[String: Any]])?.first)
        #expect(Set(first.keys) == ["pid", "startTime", "role", "bootId"])
        #expect(first["role"] as? String == "shell")

        // An untimed pause has no deadline.
        try store.writeJournal(Self.sample())
        let untimed = try JSONSerialization.jsonObject(with: Data(contentsOf: store.journalURL)) as? [String: Any]
        #expect(untimed?["resumesAt"] == nil)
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
    func `a symlinked folder or journal is refused`() throws {
        let base = pauseTestDirectory("symlink")
        defer { try? FileManager.default.removeItem(at: base) }
        let real = base.appendingPathComponent("real")
        let link = base.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(throws: PauseJournalError.unsafeDirectory) {
            try PauseJournalStore(directory: link).writeJournal(Self.sample())
        }

        let store = PauseJournalStore(directory: real)
        let target = base.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: store.journalURL, withDestinationURL: target)
        #expect(store.readJournal() == .unreadable)
    }

    @Test
    func `unknown versions and garbage read as unreadable, never as absent`() throws {
        let directory = pauseTestDirectory("garbage")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        try store.prepareDirectory()
        try Data("garbage".utf8).write(to: store.journalURL)
        #expect(store.readJournal() == .unreadable)

        var future = Self.sample()
        future.version = 2
        try store.writeJournal(future)
        #expect(store.readJournal() == .unreadable)

        store.setAsideUnreadableJournal(now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(store.readJournal() == .absent)
        #expect(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("paused.unreadable-1800000000.json").path))
    }

    @Test
    func `the owner record round-trips and clears with the journal`() throws {
        let directory = pauseTestDirectory("owner")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        #expect(store.readOwner() == nil)
        let owner = PauseOwnerRecord(pid: 4242, startTime: 99, keepPaused: true)
        try store.writeOwner(owner)
        #expect(store.readOwner() == owner)
        try store.writeJournal(Self.sample())
        store.clear()
        #expect(store.readOwner() == nil)
        #expect(store.readJournal() == .absent)
    }

    @Test
    func `the helper lock admits one holder at a time`() throws {
        let directory = pauseTestDirectory("lock")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        #expect(!store.isHelperRunning())
        guard case let .acquired(fd) = store.lockHelper() else {
            Issue.record("Expected the lock")
            return
        }
        #expect(store.lockHelper() == .heldElsewhere)
        #expect(store.isHelperRunning())
        close(fd)
        #expect(!store.isHelperRunning())
    }

    // MARK: Resume

    @Test
    func `resume walks the journal backwards and checks every start time`() {
        let journal = Self.sample()
        let lookup = StaticLookup(processes: [
            KernelProcess(pid: 301, ppid: 1, uid: getuid(), startTime: 11, name: "zsh"),
            // 302's pid now belongs to another process.
            KernelProcess(pid: 302, ppid: 1, uid: getuid(), startTime: 999, name: "other"),
            KernelProcess(pid: 303, ppid: 302, uid: getuid(), startTime: 13, name: "child"),
        ])
        let signals = RecordingSignals()
        let report = PauseResumer.resume(journal, currentBootID: "boot-1", lookup: lookup, signals: signals)
        #expect(signals.resumes == [303, 301])
        #expect(signals.stops.isEmpty)
        #expect(report == PauseResumeReport(resumed: 2, gone: 1, failed: []))
    }

    @Test
    func `resume refuses another boot's journal and other users' processes`() {
        let journal = Self.sample()
        let lookup = StaticLookup(processes: [
            KernelProcess(pid: 301, ppid: 1, uid: getuid(), startTime: 11, name: "zsh"),
            KernelProcess(pid: 302, ppid: 1, uid: getuid() &+ 1, startTime: 12, name: "other user"),
            KernelProcess(pid: 303, ppid: 1, uid: getuid(), realUID: 0, startTime: 13, name: "setuid"),
        ])
        let signals = RecordingSignals()
        let stale = PauseResumer.resume(journal, currentBootID: "boot-2", lookup: lookup, signals: signals)
        #expect(stale == PauseResumeReport(resumed: 0, gone: 3, failed: []))
        #expect(PauseResumer.resume(journal, currentBootID: nil, lookup: lookup, signals: signals).gone == 3)
        #expect(signals.sent.isEmpty)

        let report = PauseResumer.resume(journal, currentBootID: "boot-1", lookup: lookup, signals: signals)
        #expect(signals.resumes == [301])
        #expect(report.gone == 2)
    }

    @Test
    func `the store resume clears a complete resume and keeps failures`() throws {
        let directory = pauseTestDirectory("store-resume")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        try store.writeJournal(Self.sample())
        let lookup = StaticLookup(processes: [
            KernelProcess(pid: 301, ppid: 1, uid: getuid(), startTime: 11, name: "zsh"),
            KernelProcess(pid: 302, ppid: 301, uid: getuid(), startTime: 12, name: "agent"),
        ])
        let signals = RecordingSignals()
        signals.failures[302] = EPERM
        let report = PauseResumer.resume(store: store, currentBootID: "boot-1", lookup: lookup, signals: signals)
        #expect(report?.failed.map(\.pid) == [302])
        guard case let .journal(remaining) = store.readJournal() else {
            Issue.record("Failures must stay in the journal")
            return
        }
        #expect(remaining.processes.map(\.pid) == [302])

        signals.failures = [:]
        _ = PauseResumer.resume(store: store, currentBootID: "boot-1", lookup: lookup, signals: signals)
        #expect(store.readJournal() == .absent)
        #expect(PauseResumer.resume(store: store, currentBootID: "boot-1", lookup: lookup, signals: signals) == nil)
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
    func `the kernel table describes this process`() throws {
        let me = try #require(KernelProcessTable.process(getpid()))
        #expect(me.pid == getpid())
        #expect(me.ppid == getppid())
        #expect(me.uid == getuid())
        #expect(!me.isStopped)
        #expect(me.startTime > 1_600_000_000_000_000)
        #expect(KernelProcessTable.processes().contains { $0.pid == getpid() && $0.startTime == me.startTime })
        #expect(KernelProcessTable.process(-1) == nil)
        #expect(KernelProcessTable.bootSessionID()?.isEmpty == false)
    }
}

struct StaticLookup: ProcessLookup {
    var processes: [KernelProcess]

    func process(_ pid: Int32) -> KernelProcess? {
        self.processes.first { $0.pid == pid }
    }
}
