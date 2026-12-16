import CoreGraphics
import Foundation
import Testing
@testable import TokenBarDock

struct DockGeometryLogTests {
    @Test
    func `logging rejected frames safely handles values outside integer range`() {
        #expect(DockGeometryLog.describe(nil) == "none")
        #expect(DockGeometryLog.describe(CGRect(x: -4.8, y: 2, width: 80, height: 40)) == "(-5, 2, 80×40)")
        for width in [CGFloat.greatestFiniteMagnitude, .infinity, .nan] {
            #expect(DockGeometryLog.describe(CGRect(x: 0, y: 0, width: width, height: 40)) == "invalid frame")
        }
    }
}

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
        #expect(escalation.wantsHelperRead(now: 10))
    }

    @Test(arguments: [
        DockBarReadFailure.notTrusted, .noDock, .accessibilityError(-25204), .noDockList, .emptyFrame,
    ])
    func `failures a helper cannot fix keep reads here on every poll`(failure: DockBarReadFailure) {
        var moved: Bool
        var escalation = DockReadEscalation()
        _ = escalation.noteDock(pid: 698)
        for second in stride(from: 0, through: 300, by: 2) {
            moved = escalation.recordInProcess(.failed(failure), now: TimeInterval(second))
            #expect(!moved)
            #expect(escalation.wantsInProcessRead(now: TimeInterval(second + 2)))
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
    func `refused helpers are replaced after a doubling wait and then given up on`() {
        var escalation = DockReadEscalation()
        _ = escalation.noteDock(pid: 698)
        escalation.recordInProcess(.failed(.refused), now: 0)
        var waits: [TimeInterval] = []
        var advice: [Bool] = []
        var now: TimeInterval = 0
        for _ in 0..<DockReadEscalation.helperAttemptLimit {
            #expect(escalation.wantsHelperRead(now: now))
            #expect(escalation.recordHelper(.failed(.refused), now: now) == .replace)
            waits.append(escalation.helperNotBefore - now)
            advice.append(escalation.needsRelaunch)
            #expect(!escalation.wantsHelperRead(now: now + 1))
            now = escalation.helperNotBefore
        }
        #expect(waits == [2, 4, 8, 16, 32, 64, 128, 256, 512, 900, 900, 900])
        // The log asks for a relaunch after five in a row.
        #expect(advice == [false, false, false, false, true, true, true, true, true, true, true, true])
        // Then no more helpers, however long Token Bar runs; this process still retries every minute.
        #expect(escalation.mode == .gaveUp)
        #expect(!escalation.wantsHelperRead(now: now + 100_000))
        #expect(escalation.wantsInProcessRead(now: now + 100_000))
    }

    @Test
    func `a helper that answers resets the wait`() {
        var escalation = DockReadEscalation()
        _ = escalation.noteDock(pid: 698)
        escalation.recordInProcess(.failed(.refused), now: 0)
        #expect(escalation.recordHelper(nil, now: 0) == .replace)
        #expect(escalation.recordHelper(.failed(.notTrusted), now: 2) == .replace)
        #expect(escalation.recordHelper(Self.frame, now: 6) == .keep)
        #expect(escalation.replacedHelpers == 0)
        #expect(escalation.recordHelper(nil, now: 8) == .replace)
        #expect(escalation.helperNotBefore == 10)
    }

    @Test(arguments: [DockBarReadFailure.accessibilityError(-25204), .noDockList, .emptyFrame, .noDock])
    func `a passing error keeps a working helper`(failure: DockBarReadFailure) {
        var escalation = DockReadEscalation()
        _ = escalation.noteDock(pid: 698)
        escalation.recordInProcess(.failed(.refused), now: 0)
        #expect(escalation.recordHelper(Self.frame, now: 0) == .keep)
        #expect(escalation.recordHelper(.failed(failure), now: 2) == .keep)
        #expect(escalation.wantsHelperRead(now: 4))
        #expect(escalation.replacedHelpers == 0)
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
    func `losing trust ends helper mode`() {
        var moved: Bool
        var escalation = DockReadEscalation()
        _ = escalation.noteDock(pid: 698)
        escalation.recordInProcess(.failed(.refused), now: 0)
        moved = escalation.recordInProcess(.failed(.notTrusted), now: 2)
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
        for line in [
            "", "frame", "frame 1 2 3", "frame 1 2 3 nan", "frame 1 2 0 44", "frame 1 2 712 -44",
            "fail", "fail what", "fail ax x", "hello 1",
        ] {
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

    /// Runs the helper's loop over `requests` and returns its answers.
    private static func serve(
        _ requests: [String],
        trusted: Bool = true,
        dockPID: pid_t? = 698,
        read: DockBarRead = .frame(CGRect(x: 499, y: 1053, width: 712, height: 44)))
        -> (answers: [String], dockReads: [pid_t])
    {
        var input = requests[...]
        var answers: [String] = []
        var dockReads: [pid_t] = []
        DockBarHelper.serve(
            readLine: { input.popFirst() },
            write: { answers.append($0) },
            isTrusted: { trusted },
            dockPID: { dockPID },
            readDock: { pid in
                dockReads.append(pid)
                return read
            })
        return (answers, dockReads)
    }

    @Test
    func `the helper answers each request and stops when input ends`() {
        let result = Self.serve(["read 698", "nonsense", "read 698"])
        #expect(result.answers == ["frame 499.0 1053.0 712.0 44.0", "frame 499.0 1053.0 712.0 44.0"])
        #expect(result.dockReads == [698, 698])
    }

    @Test
    func `the helper reads only the Dock`() {
        let result = Self.serve(["read 1", "read 4242", "read 698"])
        #expect(result.answers == ["fail noDock", "fail noDock", "frame 499.0 1053.0 712.0 44.0"])
        #expect(result.dockReads == [698])
        #expect(Self.serve(["read 698"], dockPID: nil).answers == ["fail noDock"])
    }

    @Test
    func `an untrusted helper never touches the Dock`() {
        let result = Self.serve(["read 698", "read 698"], trusted: false)
        #expect(result.answers == ["fail notTrusted", "fail notTrusted"])
        #expect(result.dockReads.isEmpty)
    }

    @Test
    func `an executable started without the helper argument carries on`() {
        #expect(!DockBarHelper.runIfRequested(
            arguments: ["/Applications/Best Dock Energy.app/Contents/MacOS/CodexBar"]))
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
        let url = try Self.script("exec sleep 30")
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
        /// When set, every running helper answers this instead.
        var helperOverride: DockBarRead??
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
                        read: { _ in self.with { $0.helperOverride ?? answer } },
                        stop: { self.with { $0.helpersStopped += 1 } })
                },
                helperAvailable: { true },
                now: { self.with { $0.now } })
        }

        func advance(to time: TimeInterval) {
            self.with { $0.now = time }
        }

        /// Reads every two seconds, as the monitor's poll does, from `start` through `end`; returns the
        /// first time a frame came back.
        func poll(_ reader: DockBarReader, from start: TimeInterval, through end: TimeInterval,
                  change: (TimeInterval, FakeSystem) -> Void = { _, _ in }) -> TimeInterval?
        {
            var first: TimeInterval?
            for tick in stride(from: start, through: end, by: 2) {
                self.advance(to: tick)
                change(tick, self)
                if reader.read().read.frame != nil, first == nil { first = tick }
            }
            return first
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
    func `a slow helper timeout does not consume the replacement wait`() {
        let fake = FakeSystem()
        var system = fake.system
        let start = system.startHelper
        system.startHelper = {
            guard var helper = start() else { return nil }
            helper.read = { _ in
                fake.with { $0.now += DockBarHelperProcess.firstAnswerTimeout }
                return nil
            }
            return helper
        }
        let reader = DockBarReader(system: system)
        for (attempt, delay) in [2.0, 4.0].enumerated() {
            #expect(reader.read().read == .failed(.refused))
            #expect(fake.helpersStopped == attempt + 1)
            let retry = fake.now + delay
            // A pending refresh can run immediately after the slow read finishes.
            _ = reader.read()
            fake.advance(to: retry - 0.1)
            _ = reader.read()
            #expect(fake.helpersStarted == attempt + 1)
            fake.advance(to: retry)
        }
    }

    @Test
    func `the 2026-12-01 login converges once tccd recovers`() {
        let fake = FakeSystem()
        // tccd refused everything for four seconds: the first two helpers are refused too.
        fake.with { $0.helperAnswers = [.failed(.refused), .failed(.refused), DockReadEscalationTests.frame] }
        let reader = DockBarReader(system: fake.system)
        // Refused at 0 (wait 2) and at 2 (wait 4); the third helper answers at 6.
        #expect(fake.poll(reader, from: 0, through: 30) == 6)
        #expect(fake.helpersStarted == 3)
        #expect(fake.helpersStopped == 2)
    }

    @Test
    func `Accessibility granted at 45 s is followed by the next poll`() {
        let fake = FakeSystem()
        fake.with {
            $0.trusted = false
            $0.inProcess = DockReadEscalationTests.frame
        }
        let reader = DockBarReader(system: fake.system)
        let first = fake.poll(reader, from: 0, through: 120) { tick, fake in
            if tick == 46 { fake.trusted = true }
        }
        #expect(first == 46)
        // Untrusted, the Dock is never asked from this process and no helper starts.
        #expect(fake.helpersStarted == 0)
    }

    @Test
    func `a Dock busy until 70 s is followed by the next poll`() {
        let fake = FakeSystem()
        fake.with { $0.inProcess = .failed(.accessibilityError(-25204)) }
        let reader = DockBarReader(system: fake.system)
        let first = fake.poll(reader, from: 0, through: 120) { tick, fake in
            if tick == 70 { fake.inProcess = DockReadEscalationTests.frame }
        }
        #expect(first == 70)
        #expect(fake.helpersStarted == 0)
    }

    @Test(arguments: [DockBarReadFailure.noDockList, .emptyFrame])
    func `an error no helper can fix never starts one`(failure: DockBarReadFailure) {
        let fake = FakeSystem()
        fake.with { $0.inProcess = .failed(failure) }
        let reader = DockBarReader(system: fake.system)
        #expect(fake.poll(reader, from: 0, through: 3600) == nil)
        #expect(fake.helpersStarted == 0)
    }

    @Test
    func `a working helper survives a passing error`() {
        let fake = FakeSystem()
        let reader = DockBarReader(system: fake.system)
        _ = reader.read()
        fake.with { $0.helperOverride = .some(.failed(.accessibilityError(-25204))) }
        fake.advance(to: 2)
        #expect(reader.read().read == .failed(.accessibilityError(-25204)))
        fake.with { $0.helperOverride = nil }
        fake.advance(to: 4)
        #expect(reader.read().read == DockReadEscalationTests.frame)
        #expect(fake.helpersStarted == 1)
        #expect(fake.helpersStopped == 0)
    }

    @Test
    func `helpers that are always refused stop after the limit, with relaunch advice`() {
        let fake = FakeSystem()
        fake.with { $0.helperAnswers = [.failed(.refused)] }
        let reader = DockBarReader(system: fake.system)
        // A full day of polling.
        #expect(fake.poll(reader, from: 0, through: 86400) == nil)
        #expect(fake.helpersStarted == DockReadEscalation.helperAttemptLimit)
        #expect(reader.needsRelaunch)
        #expect(!reader.usesHelper)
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
    func `losing trust stops the helper`() {
        let fake = FakeSystem()
        let reader = DockBarReader(system: fake.system)
        _ = reader.read()
        fake.with { $0.trusted = false }
        fake.advance(to: 2)
        #expect(reader.read().read == .failed(.notTrusted))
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
}
