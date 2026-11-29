import Darwin
import Foundation
import TokenBarPauseKit

// MARK: - Token Bar pause helper

// Guarantees that agents Token Bar paused are not left frozen if Token Bar dies.
//
// Token Bar starts it in its own session when a pause begins:
//
//   TokenBarPauseHelper --watch <pid> [--journal-dir <dir>]
//
// It watches that Token Bar process and the pause journal. If Token Bar exits while paused and no new Token Bar takes
// over the journal within about a minute, it resumes every recorded process (bottom-up, checking each pid's start
// time) and clears the journal. It stands down when Token Bar quits choosing "Keep Paused", and exits once the journal
// is cleared. See `PauseHelperWatch` for the hand-off rules.
//
// Manual fallback, if agents ever stay frozen:
//
//   "/Applications/Token Bar.app/Contents/Helpers/TokenBarPauseHelper" --resume-now
//
// resumes everything in `~/Library/Application Support/Token Bar/paused.json` at once and clears it.

private enum ExitCode {
    static let usage: Int32 = 64
    static let partial: Int32 = 75
}

private func log(_ message: String) {
    fputs("TokenBarPauseHelper: \(message)\n", stderr)
}

private func usage() -> Never {
    fputs(
        """
        Usage: TokenBarPauseHelper --watch <pid> [--journal-dir <dir>]
               TokenBarPauseHelper --resume-now [--journal-dir <dir>]

        --resume-now resumes every agent process Token Bar recorded as paused, then clears the record.

        """,
        stderr)
    exit(ExitCode.usage)
}

struct Options {
    var watchPID: Int32?
    var resumeNow = false
    var directory = PauseJournalStore.defaultDirectory()
}

private func parse(_ arguments: [String]) -> Options {
    var options = Options()
    var index = 0
    while index < arguments.count {
        switch arguments[index] {
        case "--resume-now":
            options.resumeNow = true
        case "--watch":
            index += 1
            guard index < arguments.count, let pid = Int32(arguments[index]), pid > 1 else { usage() }
            options.watchPID = pid
        case "--journal-dir":
            index += 1
            guard index < arguments.count, !arguments[index].isEmpty else { usage() }
            options.directory = URL(fileURLWithPath: arguments[index], isDirectory: true)
        case "-h", "--help":
            usage()
        default:
            usage()
        }
        index += 1
    }
    guard options.resumeNow != (options.watchPID != nil) else { usage() }
    return options
}

private func resumeAll(_ store: PauseJournalStore, reason: String) -> Int32 {
    let report = PauseResumer.resume(
        store: store,
        currentBootID: KernelProcessTable.bootSessionID(),
        lookup: LiveProcessLookup(),
        signals: KillSignalSender())
    guard let report else {
        log("nothing to resume (\(reason))")
        return 0
    }
    log("resumed \(report.resumed) processes, \(report.gone) already gone, \(report.failed.count) failed (\(reason))")
    return report.isComplete ? 0 : ExitCode.partial
}

private func journalStatus(_ store: PauseJournalStore) -> PauseHelperWatch.JournalStatus {
    switch store.readJournal() {
    case .absent: .absent
    case .unreadable: .unreadable
    case let .journal(journal): .present(resumesAt: journal.resumesAt)
    }
}

private func watchExit(of pid: Int32, queue: Int32) {
    var change = kevent(
        ident: UInt(pid),
        filter: Int16(EVFILT_PROC),
        flags: UInt16(EV_ADD | EV_ONESHOT),
        fflags: NOTE_EXIT,
        data: 0,
        udata: nil)
    // ESRCH means it has already exited; the next tick notices.
    _ = kevent(queue, &change, 1, nil, 0, nil)
}

private func watch(_ ownerPID: Int32, store: PauseJournalStore) -> Int32 {
    guard case let .acquired(lock) = store.lockHelper() else {
        log("another helper is already watching")
        return 0
    }
    defer { close(lock) }

    let lookup = LiveProcessLookup()
    let uid = getuid()
    guard let owner = lookup.process(ownerPID), owner.uid == uid else {
        // Token Bar is already gone: treat it as a crash right away.
        var state = PauseHelperWatch(watching: ProcessIdentity(pid: ownerPID, startTime: -1))
        return run(&state, store: store, queue: -1)
    }
    var state = PauseHelperWatch(watching: owner.identity)
    let queue = kqueue()
    if queue >= 0 { watchExit(of: ownerPID, queue: queue) }
    defer { if queue >= 0 { close(queue) } }
    return run(&state, store: store, queue: queue)
}

private func run(_ state: inout PauseHelperWatch, store: PauseJournalStore, queue: Int32) -> Int32 {
    let lookup = LiveProcessLookup()
    let uid = getuid()
    var failedResumes = 0
    while true {
        let action = state.step(
            now: Date(),
            journal: journalStatus(store),
            owner: store.readOwner(),
            isAlive: { lookup.isAlive($0, uid: uid) })
        switch action {
        case .wait:
            break
        case let .watch(identity):
            log("following the new Token Bar process \(identity.pid)")
            if queue >= 0 { watchExit(of: identity.pid, queue: queue) }
        case let .resumeAll(reason):
            let code = resumeAll(store, reason: reason.rawValue)
            if code == 0 { return 0 }
            failedResumes += 1
            // The journal now lists only what failed; try a few more times, then leave it for Token Bar to show.
            if failedResumes >= 5 { return code }
        case let .exit(reason):
            log("exiting: \(reason.rawValue)")
            return 0
        }
        // Wake on the owner's exit, or after a second.
        if queue >= 0 {
            var event = kevent()
            var timeout = timespec(tv_sec: 1, tv_nsec: 0)
            _ = kevent(queue, nil, 0, &event, 1, &timeout)
        } else {
            sleep(1)
        }
    }
}

signal(SIGHUP, SIG_IGN)
signal(SIGPIPE, SIG_IGN)
let options = parse(Array(CommandLine.arguments.dropFirst()))
let store = PauseJournalStore(directory: options.directory)
if options.resumeNow {
    exit(resumeAll(store, reason: "--resume-now"))
}
exit(watch(options.watchPID ?? 0, store: store))
