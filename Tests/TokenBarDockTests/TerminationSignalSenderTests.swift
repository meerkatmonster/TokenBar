import Darwin
import Foundation
import Testing
@testable import TokenBarDock

/// The SIGTERM handler's record of who sent the signal. SIGTERM itself would end the test process, so these install
/// the same recording handler for SIGUSR2 and send that.
@Suite(.serialized)
struct TerminationSignalSenderTests {
    @Test
    func `the handler records the sending process`() {
        TerminationSignalSender.reset()
        defer {
            signal(SIGUSR2, SIG_DFL)
            TerminationSignalSender.reset()
        }
        #expect(TerminationSignalSender.recordedSender() == nil)
        #expect(TerminationSignalSender.install(for: SIGUSR2))
        #expect(kill(getpid(), SIGUSR2) == 0)
        #expect(TerminationSignalSender.waitForSender(timeout: 2) == getpid())
    }

    @Test
    func `the sender is named by its process name and path`() throws {
        let description = TerminationSignalSender.describe(getpid())
        #expect(description.hasPrefix("pid \(getpid()) ("))
        let executable = try #require(ProcessInfo.processInfo.arguments.first)
        #expect(description.contains((executable as NSString).lastPathComponent.prefix(15)))
    }

    @Test
    func `the kernel, an unknown sender and an exited one are told apart`() {
        #expect(TerminationSignalSender.describe(nil) == "an unknown process")
        #expect(TerminationSignalSender.describe(0) == "the kernel")
        #expect(TerminationSignalSender.describe(99_999_999) == "pid 99999999 (exited)")
    }

    @Test
    func `waiting gives up when nothing was recorded`() {
        TerminationSignalSender.reset()
        #expect(TerminationSignalSender.waitForSender(timeout: 0.02) == nil)
    }
}
