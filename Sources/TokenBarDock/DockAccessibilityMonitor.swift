import AppKit
import os
import TokenBarPauseKit

// MARK: - What is remembered

/// What Token Bar remembers about Accessibility between launches.
struct DockAccessibilityRecord: Equatable, Sendable {
    /// The system prompt has been shown at least once. The only thing builds before this record kept.
    var hasAsked = false
    /// The signature of the build that last ran.
    var signature: String?
    /// Whether it was trusted when last checked.
    var wasTrusted = false
    /// Signatures the system prompt has been shown for, newest last.
    var askedSignatures: [String] = []

    static let hasAskedKey = "tokenBarDockHasRequestedAccessibility"
    static let signatureKey = "tokenBarDockAccessibilitySignature"
    static let wasTrustedKey = "tokenBarDockAccessibilityWasTrusted"
    static let askedSignaturesKey = "tokenBarDockAccessibilityAskedSignatures"
    static let askedSignatureLimit = 16

    static func load(from defaults: UserDefaults) -> DockAccessibilityRecord {
        DockAccessibilityRecord(
            hasAsked: defaults.bool(forKey: self.hasAskedKey),
            signature: defaults.string(forKey: self.signatureKey),
            wasTrusted: defaults.bool(forKey: self.wasTrustedKey),
            askedSignatures: defaults.stringArray(forKey: self.askedSignaturesKey) ?? [])
    }

    func save(to defaults: UserDefaults) {
        defaults.set(self.hasAsked, forKey: Self.hasAskedKey)
        defaults.set(self.signature, forKey: Self.signatureKey)
        defaults.set(self.wasTrusted, forKey: Self.wasTrustedKey)
        defaults.set(self.askedSignatures, forKey: Self.askedSignaturesKey)
    }

    /// Whether to show the system prompt at this launch, and what to remember afterwards.
    ///
    /// It is shown to an untrusted app whose signature differs from the last build's (or was never recorded), and
    /// at most once for each signature, so an app the user declined, or switched off later, is not asked again.
    /// When the signature cannot be read, it is shown only if it never was.
    func atLaunch(isTrusted: Bool, signature: DockSignatureFingerprint?)
        -> (shouldAsk: Bool, record: DockAccessibilityRecord)
    {
        var record = self
        record.wasTrusted = isTrusted
        let shouldAsk: Bool
        if let current = signature?.storageValue {
            shouldAsk = !isTrusted && current != self.signature && !self.askedSignatures.contains(current)
            record.signature = current
            if shouldAsk {
                record.askedSignatures = Array((self.askedSignatures + [current]).suffix(Self.askedSignatureLimit))
            }
        } else {
            shouldAsk = !isTrusted && !self.hasAsked
        }
        if shouldAsk { record.hasAsked = true }
        return (shouldAsk, record)
    }

    /// What this launch changed, for the log; nil when there is nothing to report.
    func launchEvent(isTrusted: Bool, signature: DockSignatureFingerprint?) -> DockAccessibilityEvent? {
        if isTrusted {
            return self.signature != nil && !self.wasTrusted ? .granted : nil
        }
        if let current = signature, let stored = self.signature, stored != current.storageValue,
           let previous = DockSignatureFingerprint(storageValue: stored)
        {
            return .untrustedAfterSignatureChange(
                old: previous.logDescription,
                new: current.logDescription,
                wasTrusted: self.wasTrusted)
        }
        return self.wasTrusted ? .lost : .notGranted
    }
}

// MARK: - Log events

/// A change in whether this app may use Accessibility. Each is logged once.
///
/// `log show --last 1d --predicate 'subsystem == "io.github.meerkatmonster.BestDockEnergy" AND category == "accessibility"'`
enum DockAccessibilityEvent: Equatable, Sendable, CustomStringConvertible {
    case notGranted
    case lost
    case granted
    /// Untrusted, and signed differently from the last build. The strings are ``DockSignatureFingerprint``'s
    /// prefixes.
    case untrustedAfterSignatureChange(old: String, new: String, wasTrusted: Bool)

    var description: String {
        switch self {
        case .notGranted:
            "Best Dock Energy is not trusted for Accessibility"
        case .lost:
            "Best Dock Energy lost its Accessibility trust"
        case .granted:
            "Best Dock Energy is now trusted for Accessibility"
        case let .untrustedAfterSignatureChange(old, new, wasTrusted):
            (wasTrusted
                ? "Best Dock Energy lost its Accessibility trust after a signature change"
                : "Best Dock Energy is not trusted for Accessibility, and its signature changed")
                + " (\(old) -> \(new))"
        }
    }
}

// MARK: - Monitor

/// Follows whether this app may use Accessibility, which the panels need to follow the Dock.
///
/// At launch it asks (the system prompt) once for each new signature, see ``DockAccessibilityRecord``. Afterwards
/// it re-checks when the system says Accessibility settings changed, and every two seconds while untrusted with a
/// panel showing, in case that notification does not arrive; a grant is then followed within a second or two.
@MainActor
public final class DockAccessibilityMonitor {
    /// What the monitor can call on, injectable for tests.
    struct System {
        var isTrusted: @MainActor () -> Bool
        var signature: @MainActor () -> DockSignatureFingerprint?
        var requestAccess: @MainActor () -> Void
        /// Calls the handler when Accessibility settings change, until the returned closure is called.
        var observeChanges: @MainActor (@escaping @MainActor () -> Void) -> @MainActor () -> Void
        /// Runs the handler after (or every) `interval` seconds, until the returned closure is called.
        var schedule: @MainActor (
            _ interval: TimeInterval,
            _ repeats: Bool,
            _ handler: @escaping @MainActor () -> Void) -> @MainActor () -> Void
        var log: @MainActor (DockAccessibilityEvent) -> Void

        static var live: System {
            let logger = Logger(subsystem: TokenBarProduct.logSubsystem, category: "accessibility")
            return System(
                isTrusted: { DockAccessibility.isTrusted },
                signature: { DockSignatureFingerprint.current() },
                requestAccess: { DockAccessibility.requestAccess() },
                observeChanges: { handler in
                    let observer = DockAccessibilityChangeObserver(handler)
                    return { observer.cancel() }
                },
                schedule: { interval, repeats, handler in
                    let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
                        MainActor.assumeIsolated { handler() }
                    }
                    timer.tolerance = repeats ? 0.5 : 0.05
                    RunLoop.main.add(timer, forMode: .common)
                    return { timer.invalidate() }
                },
                log: { event in logger.notice("\(event.description, privacy: .public)") })
        }
    }

    /// While untrusted with a panel showing.
    static let pollInterval: TimeInterval = 2
    /// Re-checks after a change notification, which can arrive before the new answer does.
    static let recheckDelays: [TimeInterval] = [0.25, 1]

    /// Called at ``start()`` and then whenever trust changes.
    public var onChange: (@MainActor (_ isTrusted: Bool) -> Void)?

    /// Whether a panel is on screen; polling is only worth it then.
    public var panelsShowing = false {
        didSet { if self.panelsShowing != oldValue { self.updatePolling() } }
    }

    /// The last answer. True until ``start()``, so nothing claims a missing permission before it was checked.
    public private(set) var isTrusted = true

    private let system: System
    private let defaults: UserDefaults
    private var isStarted = false
    private var stopObserving: (@MainActor () -> Void)?
    private var stopPolling: (@MainActor () -> Void)?
    private var cancelRechecks: [@MainActor () -> Void] = []

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(system: .live, defaults: defaults)
    }

    init(system: System, defaults: UserDefaults) {
        self.system = system
        self.defaults = defaults
    }

    public func start() {
        guard !self.isStarted else { return }
        self.isStarted = true
        let trusted = self.system.isTrusted()
        let signature = self.system.signature()
        let record = DockAccessibilityRecord.load(from: self.defaults)
        let decision = record.atLaunch(isTrusted: trusted, signature: signature)
        if let event = record.launchEvent(isTrusted: trusted, signature: signature) {
            self.system.log(event)
        }
        // Saved before asking, so a launch that dies at the prompt does not ask again.
        decision.record.save(to: self.defaults)
        self.isTrusted = trusted
        self.stopObserving = self.system.observeChanges { [weak self] in
            self?.settingsChanged()
        }
        self.updatePolling()
        self.onChange?(trusted)
        if decision.shouldAsk {
            self.system.requestAccess()
        }
    }

    public func stop() {
        guard self.isStarted else { return }
        self.isStarted = false
        self.stopObserving?()
        self.stopObserving = nil
        self.dropRechecks()
        self.updatePolling()
        self.isTrusted = true
    }

    /// Asks the system again and reports a change. Does nothing unless started.
    public func check() {
        guard self.isStarted else { return }
        let trusted = self.system.isTrusted()
        guard trusted != self.isTrusted else { return }
        self.isTrusted = trusted
        var record = DockAccessibilityRecord.load(from: self.defaults)
        record.wasTrusted = trusted
        record.save(to: self.defaults)
        self.system.log(trusted ? .granted : .lost)
        self.updatePolling()
        self.onChange?(trusted)
    }

    private func settingsChanged() {
        self.dropRechecks()
        self.check()
        self.cancelRechecks = Self.recheckDelays.map { delay in
            self.system.schedule(delay, false) { [weak self] in
                self?.check()
            }
        }
    }

    private func dropRechecks() {
        self.cancelRechecks.forEach { $0() }
        self.cancelRechecks = []
    }

    private func updatePolling() {
        let polls = self.isStarted && !self.isTrusted && self.panelsShowing
        guard polls != (self.stopPolling != nil) else { return }
        guard polls else {
            self.stopPolling?()
            self.stopPolling = nil
            return
        }
        self.stopPolling = self.system.schedule(Self.pollInterval, true) { [weak self] in
            self?.check()
        }
    }

    isolated deinit {
        self.stop()
    }
}

/// The notification macOS posts when Accessibility settings change; HIServices drops its cached trust answer on it.
///
/// Delivered at once: an app that is never active (a menu bar app) would otherwise have distributed notifications
/// held back until it becomes active.
private final class DockAccessibilityChangeObserver: NSObject {
    static let name = Notification.Name("com.apple.accessibility.api")

    private let handler: @MainActor @Sendable () -> Void

    init(_ handler: @escaping @MainActor () -> Void) {
        self.handler = { handler() }
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(self.changed),
            name: Self.name,
            object: nil,
            suspensionBehavior: .deliverImmediately)
    }

    @objc private func changed(_: Notification) {
        let handler = self.handler
        DispatchQueue.main.async {
            MainActor.assumeIsolated { handler() }
        }
    }

    func cancel() {
        DistributedNotificationCenter.default().removeObserver(self)
    }
}
