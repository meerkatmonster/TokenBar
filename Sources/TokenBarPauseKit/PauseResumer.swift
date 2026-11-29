import Darwin
import Foundation

// MARK: - Resume

/// What a resume did.
public struct PauseResumeReport: Sendable, Equatable {
    /// Processes sent SIGCONT.
    public var resumed: Int
    /// Processes that no longer exist, or whose pid now belongs to another process (never signalled).
    public var gone: Int
    /// Processes that exist but could not be signalled. They stay in the journal so Resume can try again.
    public var failed: [PausedProcess]

    public init(resumed: Int = 0, gone: Int = 0, failed: [PausedProcess] = []) {
        self.resumed = resumed
        self.gone = gone
        self.failed = failed
    }

    public var isComplete: Bool { self.failed.isEmpty }
}

public enum PauseResumer {
    /// Sends SIGCONT to exactly the processes `journal` recorded, last stopped first (bottom-up), after checking that
    /// each pid still has the recorded start time and owner. A journal from another boot resumes nothing: none of its
    /// processes can still exist.
    public static func resume(
        _ journal: PauseJournal,
        currentBootID: String?,
        uid: UInt32 = getuid(),
        lookup: some ProcessLookup,
        signals: some PauseSignalSending)
        -> PauseResumeReport
    {
        var report = PauseResumeReport()
        guard let currentBootID, journal.bootID == currentBootID else {
            report.gone = journal.processes.count
            return report
        }
        for entry in journal.processes.reversed() {
            guard entry.bootID == currentBootID, lookup.isAlive(entry.identity, uid: uid) else {
                report.gone += 1
                continue
            }
            switch signals.send(.resume, to: entry.pid) {
            case 0: report.resumed += 1
            case ESRCH: report.gone += 1
            default: report.failed.append(entry)
            }
        }
        // Keep the original (top-down) order for a retry.
        report.failed.reverse()
        return report
    }

    /// Resumes the journal in `store` and clears it when everything was handled. On partial failure the journal is
    /// rewritten with only the processes that could not be resumed.
    @discardableResult
    public static func resume(
        store: PauseJournalStore,
        currentBootID: String?,
        uid: UInt32 = getuid(),
        lookup: some ProcessLookup,
        signals: some PauseSignalSending)
        -> PauseResumeReport?
    {
        guard case let .journal(journal) = store.readJournal() else { return nil }
        let report = self.resume(journal, currentBootID: currentBootID, uid: uid, lookup: lookup, signals: signals)
        if report.isComplete {
            store.clear()
        } else {
            var remaining = journal
            remaining.processes = report.failed
            try? store.writeJournal(remaining)
        }
        return report
    }
}
