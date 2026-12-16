import Darwin
import Foundation
import os
import TokenBarPauseKit

// MARK: - Who sent SIGTERM

/// Records which process sent SIGTERM, so an unexpected quit names its sender in the log.
///
/// ``TerminationSaves`` re-sends SIGTERM to the app itself after saving, so launchd's own log names Token Bar as the
/// sender and hides the real one (Orca's session watcher, a `pkill`, an installer). The handler installed here keeps
/// `si_pid` from the signal's info; the Dispatch handler that does the saving then logs that process at error level,
/// which the unified log keeps.
enum TerminationSignalSender {
    /// The sender's pid plus one, so zero means "nothing recorded" and the kernel (pid 0) stays distinguishable.
    /// Written only by the signal handler, as one aligned `sig_atomic_t`: the storage POSIX lets a handler write, and a
    /// single store, so no reader can see half of it.
    private nonisolated(unsafe) static let slot: UnsafeMutablePointer<sig_atomic_t> = {
        let slot = UnsafeMutablePointer<sig_atomic_t>.allocate(capacity: 1)
        slot.initialize(to: 0)
        return slot
    }()

    private static let logger = Logger(subsystem: TokenBarProduct.logSubsystem, category: "termination")

    /// Installs the recording handler for `signalNumber`: SIGTERM in the app, another signal in tests. Like the
    /// do-nothing handler it replaces, it keeps the default action from ending the process, and a caught signal is
    /// reset to the default by `exec` in the CLI processes the app spawns. `SA_RESTART` keeps `signal()`'s behaviour
    /// of restarting interrupted system calls. Returns false if `sigaction` failed.
    @discardableResult
    static func install(for signalNumber: Int32) -> Bool {
        // Lazy static initialisation is not async-signal-safe; make sure it has happened before any signal arrives.
        _ = self.slot
        var action = sigaction()
        action.__sigaction_u.__sa_sigaction = { _, info, _ in
            // Async-signal-safe: one store, no allocation, no locks.
            TerminationSignalSender.slot.pointee = (info?.pointee.si_pid ?? 0) &+ 1
        }
        action.sa_flags = SA_SIGINFO | SA_RESTART
        sigemptyset(&action.sa_mask)
        return sigaction(signalNumber, &action, nil) == 0
    }

    /// The recorded sender, or nil if no signal has been recorded.
    static func recordedSender() -> pid_t? {
        let stored = self.slot.pointee
        return stored == 0 ? nil : stored &- 1
    }

    /// The recorded sender, waiting up to `timeout` for the signal handler: Dispatch learns of the signal from the
    /// kernel and can run its handler before the signal handler has run on the thread the signal was delivered to.
    static func waitForSender(timeout: TimeInterval = 0.2) -> pid_t? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let sender = self.recordedSender() { return sender }
            if Date() >= deadline { return nil }
            usleep(5000)
        }
    }

    /// Forgets the recorded sender. For tests.
    static func reset() {
        self.slot.pointee = 0
    }

    /// "pid 123 (orca-provider-exec, /Applications/…)", "pid 123 (exited)", "the kernel", or "an unknown process".
    static func describe(_ pid: pid_t?) -> String {
        guard let pid else { return "an unknown process" }
        guard pid > 0 else { return "the kernel" }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pathLength = proc_pidpath(pid, &path, UInt32(path.count))
        var name = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        let nameLength = proc_name(pid, &name, UInt32(name.count))
        let decode: ([CChar], Int32) -> String = { buffer, length in
            String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        switch (nameLength > 0, pathLength > 0) {
        case (true, true): return "pid \(pid) (\(decode(name, nameLength)), \(decode(path, pathLength)))"
        case (true, false): return "pid \(pid) (\(decode(name, nameLength)))"
        case (false, true): return "pid \(pid) (\(decode(path, pathLength)))"
        case (false, false): return "pid \(pid) (exited)"
        }
    }

    /// Logs the sender at error level. Called from the Dispatch handler, never from the signal handler.
    static func logSender() {
        let sender = self.describe(self.waitForSender())
        self.logger.error("SIGTERM from \(sender, privacy: .public); saving history and exiting")
    }
}
