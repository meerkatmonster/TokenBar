import Foundation

// MARK: - Crash helper hand-off

// The crash helper's decisions, kept free of I/O so tests can drive them with injected time. All time here is the boot
// clock (`BootClock`, seconds since boot including sleep), so changing the wall clock never shortens or extends a grace
// period or a timed pause.
//
// Hand-off protocol:
// - A pause is a generation. Token Bar writes the journal and the owner record for it (under the transaction lock),
//   starts the helper with the owner's pid, start time and generation, and waits for the helper's acknowledgement for
//   that generation and owner before any SIGSTOP. Without it, nothing is stopped.
// - The helper checks that its arguments match the owner record on disk and the live owner, holds
//   `pause-helper.lock` (one helper at a time), and watches the owner's pid (kqueue NOTE_EXIT, with a short tick as a
//   backstop).
// - A Token Bar that launches while a journal exists takes over by rewriting the owner record with its own identity
//   for the same generation. The helper follows any owner record for the journal's generation that names a live,
//   trusted process, or one marked Keep Paused, and acknowledges it.
// - When the owner exits:
//   - if its record says Keep Paused (a deliberate quit), the helper stands down: it exits at once for an untimed
//     pause, or waits for the deadline of a timed one;
//   - otherwise it waits `takeoverGrace` (60 s) for a new owner, then resumes everything.
// - A timed pause still in place `deadlineGrace` after its deadline is resumed by the helper as a backstop.
// - Every resume runs as a transaction that re-checks this decision against the journal and owner record under the
//   lock, so a takeover or a new pause that lands in between is never resumed by mistake.
// - Once the journal is gone the helper exits. An unreadable journal is retried; it is never deleted.

public struct PauseHelperWatch: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// Nothing to do yet; check again on the next tick or exit event.
        case wait
        /// Start watching this process instead (a new Token Bar took over).
        case watch(ProcessIdentity)
        /// Resume everything in the journal, clear it, then exit.
        case resumeAll(Reason)
        /// Leave everything as it is and exit.
        case exit(ExitReason)
    }

    public enum Reason: String, Sendable, Equatable {
        case ownerGone = "Best Dock Energy exited and no new Best Dock Energy took over"
        case deadlinePassed = "the timed pause ended"
    }

    public enum ExitReason: String, Sendable, Equatable {
        case journalCleared = "the pause journal is gone"
        case journalUnreadable = "the pause journal cannot be read"
        case keptPaused = "Best Dock Energy quit choosing Keep Paused"
    }

    public enum JournalStatus: Sendable, Equatable {
        case absent
        case unreadable
        case present(generation: String, deadline: Double?)
    }

    public enum OwnerStatus: Sendable, Equatable {
        /// Running, and the same app as the original owner.
        case alive
        /// Positively gone (or no longer the same process).
        case gone
        /// Could not be determined; nothing is concluded.
        case unknown
    }

    public static let takeoverGrace: TimeInterval = 60
    public static let deadlineGrace: TimeInterval = 60
    /// How many consecutive unreadable ticks to tolerate (a transient error) before giving up.
    public static let unreadableTicks = 30

    /// The Token Bar process being watched.
    public private(set) var watched: ProcessIdentity
    /// When (boot clock) the watched process was first seen gone.
    public private(set) var ownerGoneSince: Double?
    private var unreadableCount = 0

    public init(watching owner: ProcessIdentity) {
        self.watched = owner
    }

    /// Decides what to do now.
    /// - Parameters:
    ///   - now: the boot clock.
    ///   - owner: the owner record as currently on disk.
    ///   - status: whether a process identity is still running (and trusted as a Token Bar).
    public mutating func step(
        now: Double,
        journal: JournalStatus,
        owner: PauseOwnerRecord?,
        status: (ProcessIdentity) -> OwnerStatus)
        -> Action
    {
        let generation: String
        let deadline: Double?
        switch journal {
        case .absent:
            return .exit(.journalCleared)
        case .unreadable:
            self.unreadableCount += 1
            return self.unreadableCount >= Self.unreadableTicks ? .exit(.journalUnreadable) : .wait
        case let .present(current, currentDeadline):
            self.unreadableCount = 0
            generation = current
            deadline = currentDeadline
        }
        // Only an owner record for this journal's generation counts.
        let owner = owner.flatMap { $0.generation == generation ? $0 : nil }

        // A new Token Bar took over (or a short-lived one already chose Keep Paused): follow it.
        if let owner, owner.identity != self.watched {
            let ownerStatus = status(owner.identity)
            if ownerStatus == .alive || owner.keepPaused {
                self.watched = owner.identity
                self.ownerGoneSince = nil
                return .watch(owner.identity)
            }
        }

        switch status(self.watched) {
        case .unknown:
            return .wait
        case .alive:
            self.ownerGoneSince = nil
            if let deadline, now >= deadline + Self.deadlineGrace {
                return .resumeAll(.deadlinePassed)
            }
            return .wait
        case .gone:
            break
        }

        // The owner is gone. A timed pause whose deadline has passed resumes now, whatever the quit chose.
        if let deadline, now >= deadline {
            return .resumeAll(.deadlinePassed)
        }
        if let owner, owner.identity == self.watched, owner.keepPaused {
            return deadline == nil ? .exit(.keptPaused) : .wait
        }
        let since = self.ownerGoneSince ?? now
        self.ownerGoneSince = since
        if now - since >= Self.takeoverGrace {
            return .resumeAll(.ownerGone)
        }
        return .wait
    }

    /// Whether a resume decided earlier still holds for the state found under the transaction lock: the same
    /// generation, and a fresh decision from the same watch state still says resume.
    public func confirms(
        _ decision: Reason,
        generation: String,
        now: Double,
        journal: PauseJournal,
        owner: PauseOwnerRecord?,
        status: (ProcessIdentity) -> OwnerStatus)
        -> Bool
    {
        guard journal.generation == generation else { return false }
        var copy = self
        let action = copy.step(
            now: now,
            journal: .present(generation: journal.generation, deadline: journal.deadlineBootSeconds),
            owner: owner,
            status: status)
        return action == .resumeAll(decision)
    }

    /// The acknowledgement the helper should have on disk now: for the journal's generation and the owner it watches,
    /// when the owner record agrees and that owner is alive.
    public func acknowledgement(
        helper: ProcessIdentity,
        journal: JournalStatus,
        owner: PauseOwnerRecord?,
        status: (ProcessIdentity) -> OwnerStatus)
        -> PauseHelperAcknowledgement?
    {
        guard case let .present(generation, _) = journal, let owner, owner.generation == generation,
              owner.identity == self.watched, !owner.keepPaused, status(owner.identity) == .alive
        else { return nil }
        return PauseHelperAcknowledgement(helper: helper, owner: owner.identity, generation: generation)
    }
}
