import AppKit
import Testing
@testable import TokenBarDock

private func signature(_ team: String, leaf: Character) -> DockSignatureFingerprint {
    DockSignatureFingerprint(teamID: team, leafSHA256: String(repeating: leaf, count: 64))!
}

private let first = signature("AAAA111111", leaf: "a")
private let second = signature("BBBB222222", leaf: "b")

struct DockAccessibilityPromptTests {
    /// Runs launches in order and returns which of them showed the system prompt.
    private static func prompts(
        _ launches: [(DockSignatureFingerprint?, isTrusted: Bool)],
        from record: DockAccessibilityRecord = DockAccessibilityRecord()) -> [Bool]
    {
        var record = record
        return launches.map { launch in
            let decision = record.atLaunch(isTrusted: launch.isTrusted, signature: launch.0)
            record = decision.record
            return decision.shouldAsk
        }
    }

    @Test
    func `a missing signature record asks an untrusted app and not a trusted one`() {
        #expect(Self.prompts([(first, false)]) == [true])
        #expect(Self.prompts([(first, true)]) == [false])
        // A build from before signatures were recorded had already asked once.
        let old = DockAccessibilityRecord(hasAsked: true)
        #expect(Self.prompts([(first, false)], from: old) == [true])
        #expect(Self.prompts([(first, true)], from: old) == [false])
    }

    @Test
    func `the same signature is never asked again`() {
        #expect(Self.prompts([(first, false), (first, false), (first, false)]) == [true, false, false])
        // Granted, then switched off by the user: that was their choice.
        #expect(Self.prompts([(first, true), (first, false)]) == [false, false])
    }

    @Test
    func `a changed signature asks an untrusted app once`() {
        #expect(Self.prompts([(first, true), (second, false), (second, false)]) == [false, true, false])
        #expect(Self.prompts([(first, true), (second, true), (second, false)]) == [false, false, false])
    }

    @Test
    func `going back and forth never asks twice for one signature`() {
        let launches = [first, second, first, second, first].map { ($0 as DockSignatureFingerprint?, false) }
        #expect(Self.prompts(launches) == [true, true, false, false, false])
    }

    @Test
    func `an unreadable signature asks only if nothing was ever asked`() {
        #expect(Self.prompts([(nil, false), (nil, false)]) == [true, false])
        #expect(Self.prompts([(nil, true)]) == [false])
        #expect(Self.prompts([(nil, false)], from: DockAccessibilityRecord(hasAsked: true)) == [false])
        // It does not forget the signature last read.
        let record = DockAccessibilityRecord(hasAsked: true, signature: first.storageValue)
        #expect(record.atLaunch(isTrusted: false, signature: nil).record.signature == first.storageValue)
    }

    @Test
    func `only a limited number of asked signatures is kept`() {
        var record = DockAccessibilityRecord()
        for index in 0..<20 {
            record = record.atLaunch(isTrusted: false, signature: signature("TEAM\(index)", leaf: "c")).record
        }
        #expect(record.askedSignatures.count == DockAccessibilityRecord.askedSignatureLimit)
        #expect(record.askedSignatures.last == signature("TEAM19", leaf: "c").storageValue)
    }

    @Test
    func `the launch log names a loss after a signature change with prefixes only`() throws {
        let trusted = DockAccessibilityRecord(signature: first.storageValue, wasTrusted: true)
        let event = try #require(trusted.launchEvent(isTrusted: false, signature: second))
        #expect(event == .untrustedAfterSignatureChange(
            old: "team AAAA…, leaf aaaaaaaa…",
            new: "team BBBB…, leaf bbbbbbbb…",
            wasTrusted: true))
        #expect(event.description == "Best Dock Energy lost its Accessibility trust after a signature change "
            + "(team AAAA…, leaf aaaaaaaa… -> team BBBB…, leaf bbbbbbbb…)")
        #expect(!event.description.contains("AAAA111111"))

        #expect(trusted.launchEvent(isTrusted: false, signature: first) == .lost)
        #expect(trusted.launchEvent(isTrusted: true, signature: first) == nil)
        #expect(DockAccessibilityRecord().launchEvent(isTrusted: false, signature: first) == .notGranted)
        #expect(DockAccessibilityRecord().launchEvent(isTrusted: true, signature: first) == nil)
        let untrusted = DockAccessibilityRecord(signature: first.storageValue)
        #expect(untrusted.launchEvent(isTrusted: true, signature: first) == .granted)
    }

    @Test
    func `the record survives user defaults and keeps the old asked flag`() throws {
        let suite = "DockAccessibilityTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(DockAccessibilityRecord.load(from: defaults) == DockAccessibilityRecord())

        let record = DockAccessibilityRecord().atLaunch(isTrusted: false, signature: first).record
        record.save(to: defaults)
        #expect(DockAccessibilityRecord.load(from: defaults) == record)
        #expect(defaults.bool(forKey: "tokenBarDockHasRequestedAccessibility"))
    }
}

struct DockSignatureFingerprintTests {
    @Test
    func `a fingerprint round-trips through its stored form`() {
        let adHoc = DockSignatureFingerprint(codeHash: "0123456789abcdef")
        let selfSigned = DockSignatureFingerprint(leafSHA256: String(repeating: "d", count: 64))
        for fingerprint in [first, adHoc, selfSigned] {
            #expect(fingerprint.map { DockSignatureFingerprint(storageValue: $0.storageValue) } == fingerprint)
        }
        #expect(adHoc?.logDescription == "cdhash 01234567…")
        #expect(DockSignatureFingerprint() == nil)
        #expect(DockSignatureFingerprint(storageValue: "") == nil)
        #expect(DockSignatureFingerprint(storageValue: "name=someone") == nil)
    }

    @Test
    func `a certificate signature is read as its leaf hash`() throws {
        // Apple's own binaries carry certificates and no Team ID.
        let fingerprint = try #require(DockSignatureFingerprint.read(at: URL(fileURLWithPath: "/bin/ls")))
        #expect(fingerprint.leafSHA256?.count == 64)
        #expect(fingerprint.teamID == nil)
        #expect(fingerprint.codeHash == nil)
    }

    @Test
    func `the running process has a readable signature`() {
        #expect(DockSignatureFingerprint.current() != nil)
    }
}

/// Trust, signature, notification and timers under the test's control.
@MainActor
private final class FakeAccessibility {
    struct Scheduled {
        var interval: TimeInterval
        var repeats: Bool
        var handler: @MainActor () -> Void
        var isCancelled = false
    }

    var isTrusted = false
    var signature: DockSignatureFingerprint? = first
    var requests = 0
    var changeHandler: (@MainActor () -> Void)?
    var timers: [Scheduled] = []
    var events: [DockAccessibilityEvent] = []

    let suite = "DockAccessibilityMonitorTests-\(UUID().uuidString)"
    let defaults: UserDefaults

    init() {
        self.defaults = UserDefaults(suiteName: self.suite)!
    }

    func cleanUp() {
        self.defaults.removePersistentDomain(forName: self.suite)
    }

    func makeMonitor() -> DockAccessibilityMonitor {
        DockAccessibilityMonitor(
            system: DockAccessibilityMonitor.System(
                isTrusted: { self.isTrusted },
                signature: { self.signature },
                requestAccess: { self.requests += 1 },
                observeChanges: { handler in
                    self.changeHandler = handler
                    return { self.changeHandler = nil }
                },
                schedule: { interval, repeats, handler in
                    let index = self.timers.count
                    self.timers.append(Scheduled(interval: interval, repeats: repeats, handler: handler))
                    return { self.timers[index].isCancelled = true }
                },
                log: { self.events.append($0) }),
            defaults: self.defaults)
    }

    var polls: [Scheduled] {
        self.timers.filter { $0.repeats && !$0.isCancelled }
    }

    var rechecks: [Scheduled] {
        self.timers.filter { !$0.repeats && !$0.isCancelled }
    }
}

@MainActor
struct DockAccessibilityMonitorTests {
    @Test
    func `launching untrusted asks once per signature and reports it`() {
        let fake = FakeAccessibility()
        defer { fake.cleanUp() }
        var reported: [Bool] = []
        let monitor = fake.makeMonitor()
        monitor.onChange = { reported.append($0) }
        monitor.start()
        monitor.start()
        #expect(fake.requests == 1)
        #expect(reported == [false])
        #expect(!monitor.isTrusted)
        #expect(fake.events == [.notGranted])

        // The next launch of the same build says nothing new to the user.
        monitor.stop()
        fake.makeMonitor().start()
        #expect(fake.requests == 1)

        // A build signed differently asks again.
        fake.signature = second
        fake.makeMonitor().start()
        #expect(fake.requests == 2)
        #expect(fake.events.last == .untrustedAfterSignatureChange(
            old: first.logDescription,
            new: second.logDescription,
            wasTrusted: false))
    }

    @Test
    func `a change notification re-checks now and again within a second`() {
        let fake = FakeAccessibility()
        defer { fake.cleanUp() }
        var reported: [Bool] = []
        let monitor = fake.makeMonitor()
        monitor.onChange = { reported.append($0) }
        monitor.start()

        // The notification can arrive before the new answer does.
        fake.changeHandler?()
        #expect(reported == [false])
        #expect(fake.rechecks.map(\.interval) == [0.25, 1])
        fake.isTrusted = true
        fake.rechecks[0].handler()
        #expect(reported == [false, true])
        fake.rechecks[1].handler()
        #expect(reported == [false, true])
        #expect(fake.events == [.notGranted, .granted])
        #expect(DockAccessibilityRecord.load(from: fake.defaults).wasTrusted)

        // Taken away again while running: reported, and not asked for.
        fake.isTrusted = false
        fake.changeHandler?()
        #expect(reported == [false, true, false])
        #expect(fake.events == [.notGranted, .granted, .lost])
        #expect(fake.requests == 1)
        #expect(fake.rechecks.count == 2)
    }

    @Test
    func `it polls only while untrusted with a panel showing`() {
        let fake = FakeAccessibility()
        defer { fake.cleanUp() }
        let monitor = fake.makeMonitor()
        monitor.start()
        #expect(fake.polls.isEmpty)

        monitor.panelsShowing = true
        #expect(fake.polls.map(\.interval) == [2])
        monitor.panelsShowing = false
        #expect(fake.polls.isEmpty)
        monitor.panelsShowing = true
        #expect(fake.polls.count == 1)

        // Granted without a notification: the poll finds it, then stops.
        fake.isTrusted = true
        fake.polls[0].handler()
        #expect(monitor.isTrusted)
        #expect(fake.polls.isEmpty)

        fake.isTrusted = false
        monitor.check()
        #expect(fake.polls.count == 1)
        monitor.stop()
        #expect(fake.polls.isEmpty)
        #expect(fake.changeHandler == nil)
        #expect(monitor.isTrusted)
    }

    @Test
    func `a trusted launch neither asks, polls nor logs`() {
        let fake = FakeAccessibility()
        defer { fake.cleanUp() }
        fake.isTrusted = true
        let monitor = fake.makeMonitor()
        monitor.panelsShowing = true
        monitor.start()
        #expect(fake.requests == 0)
        #expect(fake.timers.isEmpty)
        #expect(fake.events.isEmpty)
    }

    @Test
    func `checking before start does nothing`() {
        let fake = FakeAccessibility()
        defer { fake.cleanUp() }
        let monitor = fake.makeMonitor()
        monitor.check()
        #expect(monitor.isTrusted)
        #expect(fake.events.isEmpty)
    }
}
