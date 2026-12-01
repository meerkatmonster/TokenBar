import CoreGraphics
import Foundation
import Testing
@testable import TokenBarDock

/// The Dock refusing this process (its one trust check failed at login) and the helper that reads it
/// instead. `#expect` cannot wrap a mutating call, so each `record…` result lands in `moved` first.
struct DockReadEscalationTests {
    static let frame = DockBarRead.frame(CGRect(x: 499, y: 1053, width: 712, height: 44))

    @Test
    func `a refusal while trusted moves reads to the helper at once`() {
        var moved: Bool
        var escalation = DockReadEscalation()
        _ = escalation.noteDock(pid: 698)
        moved = escalation.recordInProcess(.failed(.refused), now: 10)
        #expect(moved)
        #expect(escalation.mode == .helper)
        #expect(escalation.reason == .refused)
        #expect(escalation.wantsHelperRead(now: 10))
    }

    @Test
    func `a busy Dock is given a few seconds before the helper takes over`() {
        var moved: Bool
        var escalation = DockReadEscalation()
        _ = escalation.noteDock(pid: 698)
        let busy = DockBarRead.failed(.accessibilityError(-25204))
        moved = escalation.recordInProcess(busy, now: 0)
        #expect(!moved)
        moved = escalation.recordInProcess(busy, now: 2)
        #expect(!moved)
        // One good read starts the count over.
        moved = escalation.recordInProcess(Self.frame, now: 4)
        #expect(!moved)
        moved = escalation.recordInProcess(busy, now: 6)
        #expect(!moved)
        moved = escalation.recordInProcess(busy, now: 10)
        #expect(!moved)
        moved = escalation.recordInProcess(busy, now: 12)
        #expect(moved)
        #expect(escalation.mode == .helper)
    }

    @Test
    func `no Dock process never starts a helper`() {
        var moved: Bool
        var escalation = DockReadEscalation()
        for second in 0..<60 {
            moved = escalation.recordInProcess(.failed(.noDock), now: TimeInterval(second))
            #expect(!moved)
        }
        #expect(escalation.mode == .inProcess)
    }

    @Test
    func `without a helper executable reads stay in this process`() {
        var moved: Bool
        var escalation = DockReadEscalation()
        escalation.helperAvailable = false
        moved = escalation.recordInProcess(.failed(.refused), now: 0)
        #expect(!moved)
        #expect(escalation.mode == .inProcess)
    }

    @Test
    func `a failing helper is replaced after a doubling wait`() {
        var moved: Bool
        var escalation = DockReadEscalation()
        _ = escalation.noteDock(pid: 698)
        escalation.recordInProcess(.failed(.refused), now: 0)
        var waits: [TimeInterval] = []
        var now: TimeInterval = 0
        for _ in 0..<8 {
            #expect(escalation.wantsHelperRead(now: now))
            moved = escalation.recordHelper(.failed(.refused), now: now)
            #expect(moved)
            waits.append(escalation.helperNotBefore - now)
            #expect(!escalation.wantsHelperRead(now: now + 1))
            now = escalation.helperNotBefore
        }
        #expect(waits == [2, 4, 8, 16, 32, 60, 60, 60])
        // A helper that answers resets the wait and is kept.
        moved = escalation.recordHelper(Self.frame, now: now)
        #expect(!moved)
        moved = escalation.recordHelper(nil, now: now + 2)
        #expect(moved)
        #expect(escalation.helperNotBefore == now + 4)
    }

    @Test
    func `this process tries again every minute and takes over when the Dock answers it`() {
        var moved: Bool
        var escalation = DockReadEscalation()
        _ = escalation.noteDock(pid: 698)
        escalation.recordInProcess(.failed(.refused), now: 0)
        #expect(!escalation.wantsInProcessRead(now: 30))
        #expect(escalation.wantsInProcessRead(now: 60))
        moved = escalation.recordInProcess(.failed(.refused), now: 60)
        #expect(!moved)
        #expect(escalation.mode == .helper)
        moved = escalation.recordInProcess(Self.frame, now: 120)
        #expect(moved)
        #expect(escalation.mode == .inProcess)
    }

    @Test
    func `a restarted Dock is read in this process again`() {
        var moved: Bool
        var escalation = DockReadEscalation()
        moved = escalation.noteDock(pid: 698)
        #expect(!moved)
        escalation.recordInProcess(.failed(.refused), now: 0)
        moved = escalation.noteDock(pid: 698)
        #expect(!moved)
        moved = escalation.noteDock(pid: 4242)
        #expect(moved)
        #expect(escalation.mode == .inProcess)
    }

    @Test
    func `missing trust is rechecked through a helper, rarely`() {
        var moved: Bool
        var escalation = DockReadEscalation()
        _ = escalation.noteDock(pid: 698)
        moved = escalation.recordInProcess(.failed(.notTrusted), now: 0)
        #expect(moved)
        #expect(!escalation.wantsHelperRead(now: 5))
        #expect(escalation.wantsHelperRead(now: 10))
        var waits: [TimeInterval] = []
        var now: TimeInterval = 10
        for _ in 0..<8 {
            moved = escalation.recordHelper(.failed(.notTrusted), now: now)
            #expect(moved)
            waits.append(escalation.helperNotBefore - now)
            now = escalation.helperNotBefore
        }
        #expect(waits == [10, 20, 40, 80, 160, 320, 600, 600])
    }
}

struct DockBarHelperProtocolTests {
    @Test
    func `answers survive the round trip`() {
        let reads: [DockBarRead] = [
            .frame(CGRect(x: 499, y: 1053, width: 712, height: 44)),
            .frame(CGRect(x: -1920.5, y: 10, width: 66, height: 900.25)),
            .failed(.notTrusted), .failed(.noDock), .failed(.refused),
            .failed(.accessibilityError(-25204)), .failed(.noDockList), .failed(.emptyFrame),
        ]
        for read in reads {
            #expect(DockBarHelperProtocol.decode(DockBarHelperProtocol.encode(read)) == read)
        }
    }

    @Test
    func `garbage is no answer`() {
        for line in ["", "frame", "frame 1 2 3", "frame 1 2 3 nan", "fail", "fail what", "fail ax x", "hello 1"] {
            #expect(DockBarHelperProtocol.decode(line) == nil)
        }
    }

    @Test
    func `requests carry the Dock's pid`() {
        #expect(DockBarHelperProtocol.dockPID(fromRequest: "read 698") == 698)
        #expect(DockBarHelperProtocol.request(dockPID: 698) == "read 698\n")
        #expect(DockBarHelperProtocol.dockPID(fromRequest: "read") == nil)
        #expect(DockBarHelperProtocol.dockPID(fromRequest: "read -1") == nil)
        #expect(DockBarHelperProtocol.dockPID(fromRequest: "write 698") == nil)
    }

    @Test
    func `an executable started without the helper argument carries on`() {
        #expect(!DockBarHelper.runIfRequested(arguments: ["/Applications/Token Bar.app/Contents/MacOS/CodexBar"]))
    }
}

/// A real helper process, played by a shell script that speaks the protocol.
struct DockBarHelperProcessTests {
    private static func script(_ body: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dock-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("helper.sh")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test
    func `the helper's answers come back line by line`() throws {
        let url = try Self.script("while read request; do echo \"frame 499 1053 712 44\"; done")
        let helper = try DockBarHelperProcess(executable: url)
        defer { helper.terminate() }
        #expect(helper.read(dockPID: 698) == .frame(CGRect(x: 499, y: 1053, width: 712, height: 44)))
        #expect(helper.read(dockPID: 698) == .frame(CGRect(x: 499, y: 1053, width: 712, height: 44)))
    }

    @Test
    func `a helper that does not answer is given up on quickly`() throws {
        let url = try Self.script("sleep 30")
        let helper = try DockBarHelperProcess(executable: url, firstAnswerTimeout: 0.3, answerTimeout: 0.1)
        let start = Date()
        #expect(helper.read(dockPID: 698) == nil)
        #expect(Date().timeIntervalSince(start) < 1.3)
        helper.terminate()
    }

    @Test
    func `a helper that is slow to start gets longer for its first answer only`() throws {
        // Starts after 0.4 s, then answers each request after 0.3 s.
        let url = try Self.script("sleep 0.4; while read request; do sleep 0.3; echo \"fail noList\"; done")
        let helper = try DockBarHelperProcess(executable: url, firstAnswerTimeout: 2, answerTimeout: 0.1)
        defer { helper.terminate() }
        #expect(helper.read(dockPID: 698) == .failed(.noDockList))
        #expect(helper.read(dockPID: 698) == nil)
    }

    @Test
    func `a helper that died is no answer, not a crash`() throws {
        let url = try Self.script("exit 0")
        let helper = try DockBarHelperProcess(executable: url)
        Thread.sleep(forTimeInterval: 0.2)
        #expect(helper.read(dockPID: 698) == nil)
    }
}

/// The reader as the monitor's queue drives it, with a fake Dock, trust and helper.
struct DockBarReaderTests {
    /// Scripted answers; a test changes them as time passes.
    final class FakeSystem: @unchecked Sendable {
        private let lock = NSLock()
        var trusted = true
        var dockPID: pid_t? = 698
        var inProcess: DockBarRead = .failed(.refused)
        /// What each new helper answers, in start order; the last repeats.
        var helperAnswers: [DockBarRead?] = [DockReadEscalationTests.frame]
        var now: TimeInterval = 0
        private(set) var helpersStarted = 0
        private(set) var helpersStopped = 0
        private(set) var inProcessReads = 0

        func with<T>(_ body: (FakeSystem) -> T) -> T {
            self.lock.withLock { body(self) }
        }

        var system: DockBarReader.System {
            DockBarReader.System(
                isTrusted: { self.with { $0.trusted } },
                dockPID: { self.with { $0.dockPID } },
                readInProcess: { _ in
                    self.with {
                        $0.inProcessReads += 1
                        return $0.inProcess
                    }
                },
                startHelper: {
                    let answer: DockBarRead? = self.with {
                        let index = min($0.helpersStarted, $0.helperAnswers.count - 1)
                        $0.helpersStarted += 1
                        return $0.helperAnswers[index]
                    }
                    return DockBarHelperHandle(
                        pid: 9000,
                        read: { _ in answer },
                        stop: { self.with { $0.helpersStopped += 1 } })
                },
                helperAvailable: { true },
                now: { self.with { $0.now } })
        }

        func advance(to time: TimeInterval) {
            self.with { $0.now = time }
        }
    }

    @Test
    func `a Dock that refuses this process is read through the helper on the first read`() {
        let fake = FakeSystem()
        let reader = DockBarReader(system: fake.system)
        let first = reader.read()
        #expect(first.read == DockReadEscalationTests.frame)
        #expect(first.source == .helper)
        #expect(fake.helpersStarted == 1)
        // Later reads reuse the running helper and leave this process alone for a minute.
        fake.advance(to: 2)
        #expect(reader.read().read == DockReadEscalationTests.frame)
        #expect(fake.helpersStarted == 1)
        #expect(fake.inProcessReads == 1)
    }

    @Test
    func `the 2026-12-01 login converges once tccd recovers`() {
        let fake = FakeSystem()
        // tccd refused everything for four seconds: the first two helpers are refused too.
        fake.with { $0.helperAnswers = [.failed(.refused), .failed(.refused), DockReadEscalationTests.frame] }
        let reader = DockBarReader(system: fake.system)
        var firstFrameAt: TimeInterval?
        for tick in stride(from: 0.0, through: 30, by: 2) {
            fake.advance(to: tick)
            if reader.read().read.frame != nil, firstFrameAt == nil { firstFrameAt = tick }
        }
        // Refused at 0 (wait 2) and at 2 (wait 4); the third helper answers at 6.
        #expect(firstFrameAt == 6)
        #expect(fake.helpersStarted == 3)
        #expect(fake.helpersStopped == 2)
    }

    @Test
    func `the helper stops once this process is answered again`() {
        let fake = FakeSystem()
        let reader = DockBarReader(system: fake.system)
        _ = reader.read()
        fake.with { $0.inProcess = DockReadEscalationTests.frame }
        fake.advance(to: 60)
        let read = reader.read()
        #expect(read.source == .inProcess)
        #expect(fake.helpersStopped == 1)
        #expect(!reader.usesHelper)
    }

    @Test
    func `a restarted Dock stops the helper and is read here first`() {
        let fake = FakeSystem()
        let reader = DockBarReader(system: fake.system)
        _ = reader.read()
        #expect(reader.usesHelper)
        fake.with {
            $0.dockPID = 4242
            $0.inProcess = DockReadEscalationTests.frame
        }
        fake.advance(to: 2)
        #expect(reader.read().source == .inProcess)
        #expect(fake.helpersStopped == 1)
    }

    @Test
    func `no Dock process reads as no Dock, without a helper`() {
        let fake = FakeSystem()
        fake.with { $0.dockPID = nil }
        let reader = DockBarReader(system: fake.system)
        #expect(reader.read().read == .failed(.noDock))
        #expect(fake.helpersStarted == 0)
    }

    @Test
    func `stopping watching stops the helper`() {
        let fake = FakeSystem()
        let reader = DockBarReader(system: fake.system)
        _ = reader.read()
        reader.stop()
        #expect(fake.helpersStopped == 1)
        #expect(!reader.usesHelper)
    }

    @Test
    func `a stale untrusted answer here is overruled by a helper that is trusted`() {
        let fake = FakeSystem()
        fake.with {
            $0.trusted = false
            $0.inProcess = DockReadEscalationTests.frame
        }
        let reader = DockBarReader(system: fake.system)
        #expect(reader.read().read == .failed(.notTrusted))
        // Untrusted here means the Dock is never asked from this process.
        #expect(fake.inProcessReads == 0)
        fake.advance(to: 10)
        #expect(reader.read().read == DockReadEscalationTests.frame)
        #expect(fake.helpersStarted == 1)
    }
}
