import Foundation

// MARK: - Crash helper hand-off

// The crash helper's decisions, kept free of I/O so tests can drive them with injected time.
//
// Hand-off protocol:
// - Token Bar writes the journal, then the owner record (its pid and start time), then makes sure a helper runs. The
//   helper holds `pause-helper.lock`, so at most one runs.
// - The helper watches the owner's pid (kqueue NOTE_EXIT, with a one-second tick as a backstop).
// - A Token Bar that launches while a journal exists takes over by rewriting the owner record with its own identity.
//   The helper notices on its next tick and watches the new owner instead.
// - When the owner exits:
//   - if it marked the owner record "keep paused" (a deliberate quit that chose Keep Paused), the helper stands down:
//     it exits at once for an untimed pause, or waits for `resumesAt` for a timed one;
//   - otherwise it waits `takeoverGrace` (60 s) for a new owner, then resumes everything and clears the journal.
// - A timed pause the owner has not resumed `deadlineGrace` after `resumesAt` is resumed by the helper as a backstop.
// - Once the journal is gone the helper exits.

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
        case ownerGone = "Token Bar exited and no new Token Bar took over"
        case deadlinePassed = "the timed pause ended"
    }

    public enum ExitReason: String, Sendable, Equatable {
        case journalCleared = "the pause journal is gone"
        case journalUnreadable = "the pause journal cannot be read"
        case keptPaused = "Token Bar quit choosing Keep Paused"
    }

    public enum JournalStatus: Sendable, Equatable {
        case absent
        case unreadable
        case present(resumesAt: Date?)
    }

    public static let takeoverGrace: TimeInterval = 60
    public static let deadlineGrace: TimeInterval = 60

    /// The Token Bar process being watched.
    public private(set) var watched: ProcessIdentity
    /// When the watched process was first seen gone.
    public private(set) var ownerGoneSince: Date?

    public init(watching owner: ProcessIdentity) {
        self.watched = owner
    }

    /// Decides what to do now.
    /// - Parameters:
    ///   - owner: the owner record as currently on disk.
    ///   - isAlive: whether a process identity is still running.
    public mutating func step(
        now: Date,
        journal: JournalStatus,
        owner: PauseOwnerRecord?,
        isAlive: (ProcessIdentity) -> Bool)
        -> Action
    {
        let resumesAt: Date?
        switch journal {
        case .absent: return .exit(.journalCleared)
        case .unreadable: return .exit(.journalUnreadable)
        case let .present(deadline): resumesAt = deadline
        }

        // A new Token Bar took over: follow it.
        if let owner, owner.identity != self.watched, !owner.keepPaused, isAlive(owner.identity) {
            self.watched = owner.identity
            self.ownerGoneSince = nil
            return .watch(owner.identity)
        }

        if isAlive(self.watched) {
            self.ownerGoneSince = nil
            if let resumesAt, now >= resumesAt.addingTimeInterval(Self.deadlineGrace) {
                return .resumeAll(.deadlinePassed)
            }
            return .wait
        }

        // The owner is gone. A timed pause whose deadline has passed resumes now, whatever the quit chose.
        if let resumesAt, now >= resumesAt {
            return .resumeAll(.deadlinePassed)
        }
        if let owner, owner.identity == self.watched, owner.keepPaused {
            return resumesAt == nil ? .exit(.keptPaused) : .wait
        }
        let since = self.ownerGoneSince ?? now
        self.ownerGoneSince = since
        if now.timeIntervalSince(since) >= Self.takeoverGrace {
            return .resumeAll(.ownerGone)
        }
        return .wait
    }
}
