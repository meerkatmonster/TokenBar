import Foundation
import Testing
import TokenBarPauseKit

struct AgentPauseHelperTests {
    private static let tokenBar = ProcessIdentity(pid: 500, startTime: 1)
    private static let relaunched = ProcessIdentity(pid: 600, startTime: 2)
    private static let helper = ProcessIdentity(pid: 700, startTime: 3)
    private static let generation = "G1"
    private static let untimed = PauseHelperWatch.JournalStatus.present(generation: generation, deadline: nil)

    private static func timed(_ deadline: Double) -> PauseHelperWatch.JournalStatus {
        .present(generation: self.generation, deadline: deadline)
    }

    private static func owner(
        _ identity: ProcessIdentity,
        keepPaused: Bool = false,
        generation: String = AgentPauseHelperTests.generation)
        -> PauseOwnerRecord
    {
        PauseOwnerRecord(
            pid: identity.pid,
            startTime: identity.startTime,
            generation: generation,
            keepPaused: keepPaused)
    }

    private static func only(_ alive: ProcessIdentity...) -> (ProcessIdentity) -> PauseHelperWatch.OwnerStatus {
        { alive.contains($0) ? .alive : .gone }
    }

    private static let nobody: @Sendable (ProcessIdentity) -> PauseHelperWatch.OwnerStatus = { _ in .gone }

    @Test
    func `the helper waits while Token Bar runs and exits once the journal is cleared`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let owner = Self.owner(Self.tokenBar)
        #expect(watch.step(now: 0, journal: Self.untimed, owner: owner, status: Self.only(Self.tokenBar)) == .wait)
        #expect(watch.step(now: 86400, journal: Self.untimed, owner: owner, status: Self.only(Self.tokenBar)) == .wait)
        #expect(watch.step(now: 86401, journal: .absent, owner: nil, status: Self.only(Self.tokenBar))
            == .exit(.journalCleared))
    }

    @Test
    func `after a crash the helper waits a minute, then resumes everything`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let owner = Self.owner(Self.tokenBar)
        #expect(watch.step(now: 1000, journal: Self.untimed, owner: owner, status: Self.nobody) == .wait)
        #expect(watch.ownerGoneSince == 1000)
        #expect(watch.step(now: 1059.9, journal: Self.untimed, owner: owner, status: Self.nobody) == .wait)
        #expect(watch.step(now: 1060, journal: Self.untimed, owner: owner, status: Self.nobody)
            == .resumeAll(.ownerGone))
    }

    @Test
    func `an owner whose state cannot be determined is never treated as gone`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let unknown: (ProcessIdentity) -> PauseHelperWatch.OwnerStatus = { _ in .unknown }
        for now in stride(from: 0.0, through: 600, by: 60) {
            #expect(watch.step(now: now, journal: Self.untimed, owner: Self.owner(Self.tokenBar), status: unknown)
                == .wait)
        }
    }

    @Test
    func `an unreadable journal is retried, then left in place`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        for tick in 1..<PauseHelperWatch.unreadableTicks {
            #expect(watch.step(now: Double(tick), journal: .unreadable, owner: nil, status: Self.nobody) == .wait)
        }
        // A readable journal in between resets the count.
        #expect(watch.step(now: 100, journal: Self.untimed, owner: nil, status: Self.only(Self.tokenBar)) == .wait)
        #expect(watch.step(now: 101, journal: .unreadable, owner: nil, status: Self.nobody) == .wait)
        for tick in 2...PauseHelperWatch.unreadableTicks {
            let action = watch.step(now: 100 + Double(tick), journal: .unreadable, owner: nil, status: Self.nobody)
            #expect(action == (tick == PauseHelperWatch.unreadableTicks ? .exit(.journalUnreadable) : .wait))
        }
    }

    @Test
    func `a relaunched Token Bar takes over within the minute`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let onlyNew = Self.only(Self.relaunched)
        #expect(watch.step(now: 0, journal: Self.untimed, owner: Self.owner(Self.tokenBar), status: onlyNew) == .wait)
        #expect(watch.step(now: 20, journal: Self.untimed, owner: Self.owner(Self.relaunched), status: onlyNew)
            == .watch(Self.relaunched))
        #expect(watch.watched == Self.relaunched)
        #expect(watch.ownerGoneSince == nil)
        #expect(watch.step(now: 600, journal: Self.untimed, owner: Self.owner(Self.relaunched), status: onlyNew)
            == .wait)
        // The countdown starts afresh if the new owner crashes too.
        let record = Self.owner(Self.relaunched)
        #expect(watch.step(now: 700, journal: Self.untimed, owner: record, status: Self.nobody) == .wait)
        #expect(watch.step(now: 759, journal: Self.untimed, owner: record, status: Self.nobody) == .wait)
        #expect(watch.step(now: 760, journal: Self.untimed, owner: record, status: Self.nobody)
            == .resumeAll(.ownerGone))
    }

    @Test
    func `an owner record for another generation is ignored`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let stale = Self.owner(Self.relaunched, keepPaused: true, generation: "G0")
        #expect(watch.step(now: 0, journal: Self.untimed, owner: stale, status: Self.only(Self.relaunched)) == .wait)
        #expect(watch.watched == Self.tokenBar)
        #expect(watch.step(now: 61, journal: Self.untimed, owner: stale, status: Self.only(Self.relaunched))
            == .resumeAll(.ownerGone))
    }

    @Test
    func `an owner record naming a dead process is not a takeover`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let record = Self.owner(Self.relaunched)
        #expect(watch.step(now: 0, journal: Self.untimed, owner: record, status: Self.nobody) == .wait)
        #expect(watch.step(now: 61, journal: Self.untimed, owner: record, status: Self.nobody)
            == .resumeAll(.ownerGone))
    }

    @Test
    func `keep paused makes the helper stand down for an untimed pause`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        #expect(watch.step(
            now: 0,
            journal: Self.untimed,
            owner: Self.owner(Self.tokenBar, keepPaused: true),
            status: Self.nobody) == .exit(.keptPaused))
    }

    @Test
    func `a short-lived relaunch that chose keep paused is honoured`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        // The relaunched Token Bar wrote its record, chose Keep Paused and quit before the helper's next tick.
        let record = Self.owner(Self.relaunched, keepPaused: true)
        #expect(watch.step(now: 0, journal: Self.untimed, owner: record, status: Self.nobody)
            == .watch(Self.relaunched))
        #expect(watch.step(now: 1, journal: Self.untimed, owner: record, status: Self.nobody) == .exit(.keptPaused))
    }

    @Test
    func `keep paused still ends a timed pause at its deadline`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let owner = Self.owner(Self.tokenBar, keepPaused: true)
        #expect(watch.step(now: 0, journal: Self.timed(900), owner: owner, status: Self.nobody) == .wait)
        #expect(watch.step(now: 600, journal: Self.timed(900), owner: owner, status: Self.nobody) == .wait)
        #expect(watch.step(now: 900, journal: Self.timed(900), owner: owner, status: Self.nobody)
            == .resumeAll(.deadlinePassed))
    }

    @Test
    func `a crash after the deadline resumes at once`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        #expect(watch.step(now: 1000, journal: Self.timed(900), owner: Self.owner(Self.tokenBar), status: Self.nobody)
            == .resumeAll(.deadlinePassed))
    }

    @Test
    func `the helper backs up a deadline Token Bar missed`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let alive = Self.only(Self.tokenBar)
        let owner = Self.owner(Self.tokenBar)
        #expect(watch.step(now: 900, journal: Self.timed(900), owner: owner, status: alive) == .wait)
        #expect(watch.step(now: 959, journal: Self.timed(900), owner: owner, status: alive) == .wait)
        #expect(watch.step(now: 960, journal: Self.timed(900), owner: owner, status: alive)
            == .resumeAll(.deadlinePassed))
    }

    @Test
    func `a resume decided earlier is dropped if a takeover or new pause lands first`() {
        var watch = PauseHelperWatch(watching: Self.tokenBar)
        let record = Self.owner(Self.tokenBar)
        _ = watch.step(now: 0, journal: Self.untimed, owner: record, status: Self.nobody)
        #expect(watch.step(now: 60, journal: Self.untimed, owner: record, status: Self.nobody)
            == .resumeAll(.ownerGone))
        let journal = PauseJournal(
            generation: Self.generation,
            bootID: "boot",
            since: Date(),
            resumesAt: nil,
            agentCount: 1,
            processes: [])
        // Unchanged under the lock: go ahead.
        #expect(watch.confirms(.ownerGone, generation: Self.generation, now: 61, journal: journal, owner: record,
                               status: Self.nobody))
        // A new Token Bar took over between the decision and the lock.
        #expect(!watch.confirms(.ownerGone, generation: Self.generation, now: 61, journal: journal,
                                owner: Self.owner(Self.relaunched), status: Self.only(Self.relaunched)))
        // A new pause replaced the journal.
        var newer = journal
        newer.generation = "G2"
        #expect(!watch.confirms(.ownerGone, generation: Self.generation, now: 61, journal: newer, owner: record,
                                status: Self.nobody))
    }

    @Test
    func `the helper acknowledges only a live owner whose record matches the journal`() {
        let watch = PauseHelperWatch(watching: Self.tokenBar)
        let alive = Self.only(Self.tokenBar)
        let ack = watch.acknowledgement(
            helper: Self.helper,
            journal: Self.untimed,
            owner: Self.owner(Self.tokenBar),
            status: alive)
        #expect(ack == PauseHelperAcknowledgement(helper: Self.helper, owner: Self.tokenBar, generation: "G1"))
        #expect(watch.acknowledgement(helper: Self.helper, journal: Self.untimed, owner: nil, status: alive) == nil)
        #expect(watch.acknowledgement(
            helper: Self.helper,
            journal: Self.untimed,
            owner: Self.owner(Self.tokenBar, generation: "G0"),
            status: alive) == nil)
        #expect(watch.acknowledgement(
            helper: Self.helper,
            journal: Self.untimed,
            owner: Self.owner(Self.tokenBar),
            status: Self.nobody) == nil)
        #expect(watch.acknowledgement(
            helper: Self.helper,
            journal: .absent,
            owner: Self.owner(Self.tokenBar),
            status: alive) == nil)
    }
}
