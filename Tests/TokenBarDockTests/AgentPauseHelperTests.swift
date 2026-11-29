import Foundation
import Testing
import TokenBarPauseKit

struct AgentPauseHelperTests {
    private static let tokenBar = ProcessIdentity(pid: 500, startTime: 1)
    private static let relaunched = ProcessIdentity(pid: 600, startTime: 2)
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private static func owner(_ identity: ProcessIdentity, keepPaused: Bool = false) -> PauseOwnerRecord {
        PauseOwnerRecord(pid: identity.pid, startTime: identity.startTime, keepPaused: keepPaused)
    }

    private static func at(_ seconds: TimeInterval) -> Date {
        self.start.addingTimeInterval(seconds)
    }

    @Test
    func `the helper waits while Token Bar runs and exits once the journal is cleared`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let alive: (ProcessIdentity) -> Bool = { $0 == Self.tokenBar }
        let paused = PauseHelperWatch.JournalStatus.present(resumesAt: nil)
        #expect(watch.step(now: Self.at(0), journal: paused, owner: Self.owner(Self.tokenBar), isAlive: alive)
            == .wait)
        #expect(watch.step(now: Self.at(86400), journal: paused, owner: Self.owner(Self.tokenBar), isAlive: alive)
            == .wait)
        #expect(watch.step(now: Self.at(86401), journal: .absent, owner: nil, isAlive: alive)
            == .exit(.journalCleared))
        #expect(watch.step(now: Self.at(1), journal: .unreadable, owner: nil, isAlive: alive)
            == .exit(.journalUnreadable))
    }

    @Test
    func `after a crash the helper waits a minute, then resumes everything`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let nobody: (ProcessIdentity) -> Bool = { _ in false }
        let paused = PauseHelperWatch.JournalStatus.present(resumesAt: nil)
        let owner = Self.owner(Self.tokenBar)
        #expect(watch.step(now: Self.at(0), journal: paused, owner: owner, isAlive: nobody) == .wait)
        #expect(watch.ownerGoneSince == Self.at(0))
        #expect(watch.step(now: Self.at(30), journal: paused, owner: owner, isAlive: nobody) == .wait)
        #expect(watch.step(now: Self.at(59.9), journal: paused, owner: owner, isAlive: nobody) == .wait)
        #expect(watch.step(now: Self.at(60), journal: paused, owner: owner, isAlive: nobody) == .resumeAll(.ownerGone))
    }

    @Test
    func `a relaunched Token Bar takes over within the minute`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let paused = PauseHelperWatch.JournalStatus.present(resumesAt: nil)
        let onlyNew: (ProcessIdentity) -> Bool = { $0 == Self.relaunched }
        #expect(watch.step(now: Self.at(0), journal: paused, owner: Self.owner(Self.tokenBar), isAlive: onlyNew)
            == .wait)
        // The new Token Bar rewrote the owner record.
        #expect(watch.step(now: Self.at(20), journal: paused, owner: Self.owner(Self.relaunched), isAlive: onlyNew)
            == .watch(Self.relaunched))
        #expect(watch.watched == Self.relaunched)
        #expect(watch.ownerGoneSince == nil)
        // Long after the original minute, nothing resumes while the new owner lives.
        #expect(watch.step(now: Self.at(600), journal: paused, owner: Self.owner(Self.relaunched), isAlive: onlyNew)
            == .wait)
        // And the countdown starts afresh if the new owner crashes too.
        let nobody: (ProcessIdentity) -> Bool = { _ in false }
        let relaunchedOwner = Self.owner(Self.relaunched)
        #expect(watch.step(now: Self.at(700), journal: paused, owner: relaunchedOwner, isAlive: nobody) == .wait)
        #expect(watch.step(now: Self.at(759), journal: paused, owner: relaunchedOwner, isAlive: nobody) == .wait)
        #expect(watch.step(now: Self.at(760), journal: paused, owner: relaunchedOwner, isAlive: nobody)
            == .resumeAll(.ownerGone))
    }

    @Test
    func `an owner record naming a dead process is not a takeover`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let paused = PauseHelperWatch.JournalStatus.present(resumesAt: nil)
        let nobody: (ProcessIdentity) -> Bool = { _ in false }
        #expect(watch.step(now: Self.at(0), journal: paused, owner: Self.owner(Self.relaunched), isAlive: nobody)
            == .wait)
        #expect(watch.step(now: Self.at(61), journal: paused, owner: Self.owner(Self.relaunched), isAlive: nobody)
            == .resumeAll(.ownerGone))
    }

    @Test
    func `keep paused makes the helper stand down for an untimed pause`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let nobody: (ProcessIdentity) -> Bool = { _ in false }
        #expect(watch.step(
            now: Self.at(0),
            journal: .present(resumesAt: nil),
            owner: Self.owner(Self.tokenBar, keepPaused: true),
            isAlive: nobody) == .exit(.keptPaused))
    }

    @Test
    func `keep paused still ends a timed pause at its deadline`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let nobody: (ProcessIdentity) -> Bool = { _ in false }
        let timed = PauseHelperWatch.JournalStatus.present(resumesAt: Self.at(900))
        let owner = Self.owner(Self.tokenBar, keepPaused: true)
        #expect(watch.step(now: Self.at(0), journal: timed, owner: owner, isAlive: nobody) == .wait)
        #expect(watch.step(now: Self.at(600), journal: timed, owner: owner, isAlive: nobody) == .wait)
        #expect(watch.step(now: Self.at(900), journal: timed, owner: owner, isAlive: nobody)
            == .resumeAll(.deadlinePassed))
    }

    @Test
    func `a crash after the deadline resumes at once`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let nobody: (ProcessIdentity) -> Bool = { _ in false }
        #expect(watch.step(
            now: Self.at(1000),
            journal: .present(resumesAt: Self.at(900)),
            owner: Self.owner(Self.tokenBar),
            isAlive: nobody) == .resumeAll(.deadlinePassed))
    }

    @Test
    func `the helper backs up a deadline Token Bar missed`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let alive: (ProcessIdentity) -> Bool = { $0 == Self.tokenBar }
        let timed = PauseHelperWatch.JournalStatus.present(resumesAt: Self.at(900))
        let owner = Self.owner(Self.tokenBar)
        #expect(watch.step(now: Self.at(900), journal: timed, owner: owner, isAlive: alive) == .wait)
        #expect(watch.step(now: Self.at(959), journal: timed, owner: owner, isAlive: alive) == .wait)
        #expect(watch.step(now: Self.at(960), journal: timed, owner: owner, isAlive: alive)
            == .resumeAll(.deadlinePassed))
    }

    @Test
    func `a quick relaunch after keep paused is followed`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let timed = PauseHelperWatch.JournalStatus.present(resumesAt: Self.at(900))
        let onlyNew: (ProcessIdentity) -> Bool = { $0 == Self.relaunched }
        #expect(watch.step(
            now: Self.at(0),
            journal: timed,
            owner: Self.owner(Self.tokenBar, keepPaused: true),
            isAlive: onlyNew) == .wait)
        #expect(watch.step(now: Self.at(10), journal: timed, owner: Self.owner(Self.relaunched), isAlive: onlyNew)
            == .watch(Self.relaunched))
    }
}
