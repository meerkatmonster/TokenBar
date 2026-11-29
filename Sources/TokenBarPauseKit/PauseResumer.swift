import Darwin
import Foundation

// MARK: - Resume

/// What a resume did.
public struct PauseResumeReport: Sendable, Equatable {
    /// Processes sent SIGCONT.
    public var resumed: Int
    /// Processes positively gone, reused, or never actually stopped by the pause (never signalled).
    public var gone: Int
    /// Processes that could not be resumed or whose state could not be determined. They stay in the journal so a
    /// retry can finish the job.
    public var kept: [PausedProcess]
    /// True when the current boot could not be determined, so nothing was signalled or discarded.
    public var bootUnavailable: Bool

    public init(resumed: Int = 0, gone: Int = 0, kept: [PausedProcess] = [], bootUnavailable: Bool = false) {
        self.resumed = resumed
        self.gone = gone
        self.kept = kept
        self.bootUnavailable = bootUnavailable
    }

    public var isComplete: Bool { self.kept.isEmpty && !self.bootUnavailable }
}

public enum PauseResumer {
    /// Resumes what `journal` recorded, deepest first, signalling each process by identity.
    ///
    /// - A `stopped` entry (SIGSTOP was delivered to exactly that process) is resumed if it still exists.
    /// - A `pending` entry (recorded, but a crash may have come before its SIGSTOP) is resumed only if it is stopped
    ///   now. If someone else stopped it in that window it is resumed too: that ambiguity cannot be resolved.
    /// - Processes the pause found already stopped are never recorded, so they are never resumed.
    /// - A journal from a positively different boot resumes nothing: none of its processes can exist.
    /// - When the boot or a process cannot be looked up, nothing is concluded: the entry is kept for a retry.
    public static func resume(
        _ journal: PauseJournal,
        boot: BootSession,
        uid: UInt32 = getuid(),
        lookup: some ProcessLookup,
        signals: some PauseSignalSending)
        -> PauseResumeReport
    {
        var report = PauseResumeReport()
        switch boot.matches(journal.bootID) {
        case nil:
            report.kept = journal.processes
            report.bootUnavailable = true
            return report
        case false?:
            report.gone = journal.processes.count
            return report
        case true?:
            break
        }
        let ordered = journal.processes.enumerated()
            .sorted { lhs, rhs in
                lhs.element.depth != rhs.element.depth ? lhs.element.depth > rhs.element.depth : lhs.offset > rhs.offset
            }
            .map(\.element)
        var kept: [PausedProcess] = []
        for entry in ordered {
            let outcome = GuardedSignal.send(
                .resume,
                to: entry.identity,
                parent: nil,
                uid: uid,
                lookup: lookup,
                signals: signals,
                accept: { process in entry.state == .stopped || process.isStopped })
            switch outcome {
            case .sent: report.resumed += 1
            case .gone, .mismatch: report.gone += 1
            case .unavailable, .failed: kept.append(entry)
            }
        }
        // Keep the journal's own order for a retry.
        let keptSet = Set(kept.map(\.identity))
        report.kept = journal.processes.filter { keptSet.contains($0.identity) }
        return report
    }
}

// MARK: - Recovery transaction

public enum PauseRecoveryResult: Sendable, Equatable {
    /// Resumed; the journal was cleared when the report is complete, otherwise it keeps only what is left.
    case resumed(PauseResumeReport)
    case noJournal
    /// Another resume, pause or takeover holds the transaction lock; try again later.
    case busy
    /// The journal cannot be read. Nothing was signalled or removed.
    case unreadable
    /// The journal no longer describes the pause the caller decided about (`shouldProceed` declined it).
    case superseded
    /// The pause files or lock cannot be used safely.
    case unavailable
}

public enum PauseRecovery {
    /// Resumes the journal in `store` as one transaction: under the transaction lock it re-reads the journal and the
    /// owner record, asks `shouldProceed` whether to go ahead with exactly that state, resumes, then clears the
    /// journal (when complete) or rewrites it with what is left.
    public static func resume(
        store: PauseJournalStore,
        lockTimeout: TimeInterval = 10,
        boot: BootSession,
        uid: UInt32 = getuid(),
        lookup: some ProcessLookup,
        signals: some PauseSignalSending,
        shouldProceed: (PauseJournal, PauseOwnerRecord?) -> Bool = { _, _ in true })
        -> PauseRecoveryResult
    {
        let lock: PauseLock
        switch store.lockTransaction(timeout: lockTimeout) {
        case let .acquired(held): lock = held
        case .busy: return .busy
        case .unavailable: return .unavailable
        }
        defer { lock.release() }
        let journal: PauseJournal
        switch store.readJournal() {
        case .absent: return .noJournal
        case .unreadable: return .unreadable
        case let .journal(read): journal = read
        }
        guard shouldProceed(journal, store.readOwner()) else { return .superseded }
        let report = PauseResumer.resume(journal, boot: boot, uid: uid, lookup: lookup, signals: signals)
        if report.isComplete {
            store.clear()
        } else if report.kept != journal.processes {
            var remaining = journal
            remaining.processes = report.kept
            try? store.writeJournal(remaining)
        }
        return .resumed(report)
    }
}
