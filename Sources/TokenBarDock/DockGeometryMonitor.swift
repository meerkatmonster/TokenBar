import AppKit

/// Reads the Dock for every panel, so two panels cost one read rather than two.
///
/// The Accessibility read is a blocking round trip to the Dock process, so it runs on a background
/// queue and the result is delivered on the main actor. Reads follow notifications where macOS sends
/// one (app launch and quit, screen and Space changes, Dock preference changes); a slow poll catches
/// the rest (minimised windows, dragged Dock items, recents), which have no notification.
@MainActor
public final class DockGeometryMonitor {
    public static let shared = DockGeometryMonitor()

    /// What a background read returns: the Dock bar as Accessibility reports it (top-left origin,
    /// nil without access) and the Dock's preferences.
    struct Reading: Sendable {
        var topLeftBar: CGRect?
        var preferences: DockPreferences
    }

    /// The Dock as last read; nil until the first read finishes.
    public private(set) var geometry: DockGeometry?

    private let read: @Sendable () -> Reading
    private let resolve: @MainActor (Reading) -> DockGeometry?
    private let queue = DispatchQueue(label: "dev.tokenbar.dock-geometry", qos: .utility)

    private struct Observer {
        var token: Int
        /// When set, the observer goes away with this object even if nobody removes it.
        weak var owner: AnyObject?
        var hasOwner: Bool
        var handler: @MainActor () -> Void

        var isAlive: Bool {
            !self.hasOwner || self.owner != nil
        }
    }

    private var observers: [Observer] = []
    private var nextToken = 0
    /// Changes whenever watching starts or stops, so a read from an earlier watching session is dropped.
    private var session = 0
    private var notificationTokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var pollTimer: Timer?
    private var isReading = false
    private var needsAnotherRead = false
    private var burstGeneration = 0

    /// Delays that follow the Dock's own resize animation after an app launches or quits.
    private static let burstDelays: [Duration] = [
        .milliseconds(0), .milliseconds(120), .milliseconds(350), .milliseconds(700), .milliseconds(1300),
    ]
    static let pollInterval: TimeInterval = 2

    public convenience init() {
        let tracker = DockGeometryTracker()
        self.init(
            read: { Reading(topLeftBar: DockAccessibility.dockBarTopLeftFrame(), preferences: .current()) },
            resolve: { tracker.geometry(observedTopLeftBar: $0.topLeftBar, preferences: $0.preferences) })
    }

    /// - Parameters:
    ///   - read: Runs on a background queue.
    ///   - resolve: Turns a reading into screen geometry on the main actor.
    init(read: @escaping @Sendable () -> Reading, resolve: @escaping @MainActor (Reading) -> DockGeometry?) {
        self.read = read
        self.resolve = resolve
    }

    /// Calls `handler` on the main actor whenever the Dock's geometry changes. Watching starts with the
    /// first observer and stops with the last. Returns a token for ``removeObserver(_:)``.
    ///
    /// - Parameter owner: When given, the observer is also dropped once `owner` is released, so a
    ///   forgotten ``removeObserver(_:)`` cannot keep the monitor watching forever.
    public func addObserver(owner: AnyObject? = nil, _ handler: @escaping @MainActor () -> Void) -> Int {
        self.nextToken += 1
        let token = self.nextToken
        self.observers.append(Observer(token: token, owner: owner, hasOwner: owner != nil, handler: handler))
        self.startWatching()
        self.refresh()
        return token
    }

    public func removeObserver(_ token: Int) {
        self.observers.removeAll { $0.token == token }
        self.stopWatchingIfUnobserved()
    }

    /// Drops observers whose owner is gone, and stops watching once none are left.
    private func stopWatchingIfUnobserved() {
        self.observers.removeAll { !$0.isAlive }
        if self.observers.isEmpty {
            self.stopWatching()
        }
    }

    var isWatching: Bool {
        self.pollTimer != nil
    }

    /// Reads the Dock again. A request made while a read is running is folded into one more read
    /// after it, so reads never pile up behind a slow Dock.
    public func refresh() {
        guard !self.isReading else {
            self.needsAnotherRead = true
            return
        }
        self.isReading = true
        let read = self.read
        let session = self.session
        self.queue.async { [weak self] in
            let reading = read()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finish(reading, session: session)
                }
            }
        }
    }

    private func finish(_ reading: Reading, session: Int) {
        self.isReading = false
        guard session == self.session else {
            // Watching stopped while this read was running. Its result belongs to observers that
            // are gone; a session that started since then gets a read of its own.
            self.needsAnotherRead = false
            if self.isWatching {
                self.refresh()
            }
            return
        }
        self.stopWatchingIfUnobserved()
        let updated = self.resolve(reading)
        if updated != self.geometry {
            self.geometry = updated
            for observer in self.observers {
                observer.handler()
            }
        }
        if self.needsAnotherRead {
            self.needsAnotherRead = false
            self.refresh()
        }
    }

    // MARK: - Watching

    private func startWatching() {
        guard self.pollTimer == nil else { return }
        func observe(_ center: NotificationCenter, _ name: Notification.Name) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleBurst()
                }
            }
            self.notificationTokens.append((center, token))
        }
        observe(.default, NSApplication.didChangeScreenParametersNotification)
        let workspace = NSWorkspace.shared.notificationCenter
        // Launching or quitting an app changes the Dock's length.
        observe(workspace, NSWorkspace.didLaunchApplicationNotification)
        observe(workspace, NSWorkspace.didTerminateApplicationNotification)
        observe(workspace, NSWorkspace.activeSpaceDidChangeNotification)
        observe(DistributedNotificationCenter.default(), DockPreferences.changedNotification)
        self.session &+= 1

        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] timer in
            guard self != nil else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stopWatchingIfUnobserved()
                if self.isWatching {
                    self.refresh()
                }
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.pollTimer = timer
    }

    private func stopWatching() {
        for observer in self.notificationTokens {
            observer.center.removeObserver(observer.token)
        }
        self.notificationTokens.removeAll()
        self.pollTimer?.invalidate()
        self.pollTimer = nil
        self.burstGeneration &+= 1
        self.session &+= 1
        self.needsAnotherRead = false
    }

    isolated deinit {
        self.stopWatching()
    }

    /// Reads several times over the next second and a half, following the Dock's resize animation.
    private func scheduleBurst() {
        self.burstGeneration &+= 1
        let generation = self.burstGeneration
        Task { @MainActor [weak self] in
            var elapsed: Duration = .zero
            for delay in Self.burstDelays {
                if delay > elapsed {
                    try? await Task.sleep(for: delay - elapsed)
                    elapsed = delay
                }
                guard let self, self.burstGeneration == generation else { return }
                self.refresh()
            }
        }
    }
}
