import Darwin
import Foundation
import TokenBarPauseKit

// MARK: - Token Bar pause helper

// Guarantees that agents Token Bar paused are not left frozen if Token Bar dies.
//
// Token Bar starts it in its own session, with a minimal environment, before it stops anything:
//
//   TokenBarPauseHelper --watch <pid> --owner-start <microseconds> --generation <id>
//
// The helper checks that these match the owner record in the pause folder and the live owner process, takes the helper
// lock, and writes its acknowledgement. Token Bar does not stop any process until it has read that acknowledgement.
// If Token Bar then exits while paused and no new Token Bar takes the pause over within about a minute, the helper
// resumes every recorded process (deepest first, by pid and start time) and clears the journal. It stands down when
// Token Bar quits choosing "Keep Paused", and exits once the journal is cleared. See `PauseHelperWatch`.
//
// Manual fallback, if agents ever stay frozen:
//
//   "/Applications/Best Dock Energy.app/Contents/Helpers/TokenBarPauseHelper" --resume-now
//
// resumes everything in `~/Library/Application Support/Best Dock Energy/paused.json` and clears it. Exit status: 0 when
// everything was resumed or there was nothing to resume, 65 when the record cannot be read, 75 when another resume is
// in progress or something could not be resumed yet (run it again), 64 for bad arguments.
//
// `--journal-dir` selects another folder; it is honoured only when TOKENBAR_PAUSE_TEST_DIRECTORY=1 is set (tests).

private enum ExitCode {
    static let usage: Int32 = 64
    static let unreadable: Int32 = 65
    static let unavailable: Int32 = 69
    static let retry: Int32 = 75
}

private func log(_ message: String) {
    fputs("TokenBarPauseHelper: \(message)\n", stderr)
}

private func usage() -> Never {
    fputs(
        """
        Usage: TokenBarPauseHelper --resume-now
               TokenBarPauseHelper --watch <pid> --owner-start <microseconds> --generation <id>

        --resume-now resumes every agent process Best Dock Energy recorded as paused, then clears the record.

        """,
        stderr)
    exit(ExitCode.usage)
}

struct Options {
    var watchPID: Int32?
    var ownerStart: Int64?
    var generation: String?
    var resumeNow = false
    var directory = PauseJournalStore.defaultDirectory()
}

private func parse(_ arguments: [String]) -> Options {
    var options = Options()
    var index = 0
    func value() -> String {
        index += 1
        guard index < arguments.count, !arguments[index].isEmpty else { usage() }
        return arguments[index]
    }
    while index < arguments.count {
        switch arguments[index] {
        case "--resume-now":
            options.resumeNow = true
        case "--watch":
            guard let pid = Int32(value()), pid > 1 else { usage() }
            options.watchPID = pid
        case "--owner-start":
            guard let start = Int64(value()), start > 0 else { usage() }
            options.ownerStart = start
        case "--generation":
            let generation = value()
            guard generation.count <= 64 else { usage() }
            options.generation = generation
        case "--journal-dir":
            let path = value()
            guard ProcessInfo.processInfo.environment["TOKENBAR_PAUSE_TEST_DIRECTORY"] == "1" else {
                log("--journal-dir is only for tests")
                exit(ExitCode.usage)
            }
            options.directory = URL(fileURLWithPath: path, isDirectory: true)
        default:
            usage()
        }
        index += 1
    }
    let watching = options.watchPID != nil && options.ownerStart != nil && options.generation != nil
    guard options.resumeNow != watching else { usage() }
    return options
}

// MARK: Manual resume

private func resumeNow(_ store: PauseJournalStore) -> Int32 {
    let result = PauseRecovery.resume(
        store: store,
        boot: KernelProcessTable.bootSession(),
        lookup: LiveProcessLookup(),
        signals: KillSignalSender())
    switch result {
    case .noJournal:
        print("Nothing to resume: Best Dock Energy has no record of paused agents.")
        return 0
    case let .resumed(report):
        print("Resumed \(report.resumed) processes; \(report.gone) were already gone or not paused by "
            + "Best Dock Energy.")
        guard report.isComplete else {
            let reason = report.bootUnavailable ? "the current boot could not be determined" :
                "\(report.kept.count) processes could not be resumed yet"
            print("Not finished: \(reason). Run this again.")
            return ExitCode.retry
        }
        return 0
    case .busy:
        print("Best Dock Energy or its helper is changing the pause right now. Run this again in a moment.")
        return ExitCode.retry
    case .unreadable:
        print("Best Dock Energy's record of paused agents cannot be read, so nothing was resumed. "
            + "Restarting the Mac resumes every process.")
        return ExitCode.unreadable
    case .superseded, .unavailable:
        print("The pause folder cannot be used safely, so nothing was resumed.")
        return ExitCode.unavailable
    }
}

// MARK: Watching

/// Resolves owner identities against the live process table, trusting only the same executable as the original owner.
private struct OwnerTrust {
    let uid = getuid()
    let executable: String
    let lookup = LiveProcessLookup()

    func status(_ identity: ProcessIdentity) -> PauseHelperWatch.OwnerStatus {
        switch self.lookup.liveness(identity, uid: self.uid) {
        case .gone: return .gone
        case .unknown: return .unknown
        case .alive:
            guard let path = executablePath(identity.pid) else { return .unknown }
            return path == self.executable ? .alive : .gone
        }
    }
}

private func executablePath(_ pid: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    guard length > 0 else { return nil }
    return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private func journalStatus(_ store: PauseJournalStore) -> PauseHelperWatch.JournalStatus {
    switch store.readJournal() {
    case .absent: .absent
    case .unreadable: .unreadable
    case let .journal(journal): .present(generation: journal.generation, deadline: journal.deadlineBootSeconds)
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

private func watch(_ options: Options, store: PauseJournalStore) -> Int32 {
    guard let pid = options.watchPID, let start = options.ownerStart, let generation = options.generation else {
        usage()
    }
    guard let lock = store.lockHelper().lock else {
        log("another helper is already watching, or the pause folder cannot be used")
        return ExitCode.unavailable
    }
    defer { lock.release() }

    // The trusted handshake: the arguments, the owner record on disk and the live process must all agree.
    let owner = ProcessIdentity(pid: pid, startTime: start)
    guard let record = store.readOwner(), record.identity == owner, record.generation == generation,
          LiveProcessLookup().isAlive(owner, uid: getuid()), let executable = executablePath(pid),
          case let .journal(journal) = store.readJournal(), journal.generation == generation,
          let me = KernelProcessTable.process(getpid())
    else {
        log("the owner, its record and the journal do not agree; not arming")
        return ExitCode.unavailable
    }
    let trust = OwnerTrust(executable: executable)
    var state = PauseHelperWatch(watching: owner)
    let queue = kqueue()
    guard queue >= 0 else {
        log("cannot watch the owner")
        return ExitCode.unavailable
    }
    defer { close(queue) }
    watchExit(of: pid, queue: queue)
    return run(&state, store: store, queue: queue, trust: trust, me: me.identity)
}

private func run(
    _ state: inout PauseHelperWatch,
    store: PauseJournalStore,
    queue: Int32,
    trust: OwnerTrust,
    me: ProcessIdentity) -> Int32
{
    var failedResumes = 0
    var acknowledged: PauseHelperAcknowledgement?
    while true {
        let journal = journalStatus(store)
        let owner = store.readOwner()
        let now = BootClock.seconds()
        let action = state.step(now: now, journal: journal, owner: owner, status: trust.status)
        switch action {
        case .wait:
            break
        case let .watch(identity):
            log("following the Best Dock Energy process \(identity.pid)")
            watchExit(of: identity.pid, queue: queue)
        case let .resumeAll(reason):
            guard case let .present(generation, _) = journal else { break }
            let decided = state
            let result = PauseRecovery.resume(
                store: store,
                lockTimeout: 2,
                boot: KernelProcessTable.bootSession(),
                lookup: LiveProcessLookup(),
                signals: KillSignalSender(),
                shouldProceed: { lockedJournal, lockedOwner in
                    decided.confirms(
                        reason,
                        generation: generation,
                        now: BootClock.seconds(),
                        journal: lockedJournal,
                        owner: lockedOwner,
                        status: trust.status)
                })
            switch result {
            case let .resumed(report):
                log("resumed \(report.resumed) processes, \(report.gone) gone, \(report.kept.count) kept "
                    + "(\(reason.rawValue))")
                if report.isComplete { return 0 }
                failedResumes += 1
                if failedResumes >= 30 { return ExitCode.retry }
            case .noJournal:
                return 0
            case .busy, .superseded:
                // Someone else is changing the pause; decide again next tick.
                break
            case .unreadable, .unavailable:
                failedResumes += 1
                if failedResumes >= 30 { return ExitCode.unreadable }
            }
        case let .exit(reason):
            log("exiting: \(reason.rawValue)")
            return reason == .journalUnreadable ? ExitCode.unreadable : 0
        }
        let current = state.acknowledgement(helper: me, journal: journal, owner: owner, status: trust.status)
        if let current, current != acknowledged || store.readAcknowledgement() != current {
            if (try? store.writeAcknowledgement(current)) != nil { acknowledged = current }
        }
        // Wake on the owner's exit, or after a quarter second.
        var event = kevent()
        var timeout = timespec(tv_sec: 0, tv_nsec: 250_000_000)
        _ = kevent(queue, nil, 0, &event, 1, &timeout)
    }
}

signal(SIGHUP, SIG_IGN)
signal(SIGPIPE, SIG_IGN)
let options = parse(Array(CommandLine.arguments.dropFirst()))
let store = PauseJournalStore(directory: options.directory)
if options.resumeNow {
    exit(resumeNow(store))
}
exit(watch(options, store: store))
