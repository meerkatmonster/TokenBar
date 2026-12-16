import AppKit
import CodexBarCore
import os
import TokenBarPauseKit

/// Token Bar: hands a copy started from an agent's shell over to a clean copy.
///
/// `open` and LaunchServices pass the caller's environment on, so a Token Bar an agent opened carries the agent
/// session's markers (``AgentSessionEnvironment``). Orca sends SIGTERM to every process carrying its
/// `ORCA_PROVIDER_TREE` marker when it evicts the idle session, about 30 minutes after its last turn. Before any
/// AppKit setup, such a copy starts a clean copy through LaunchServices and exits; the clean copy then starts as if
/// opened from the Dock. Nothing has run yet in the copy that exits: no status item, no Dock panels, no pause
/// journal take-over, so the clean copy restores a pause as it would after any restart, well within the crash
/// helper's 60-second window.
///
/// LaunchServices hands the new app the caller's *current* `environ` (`NSWorkspace.OpenConfiguration.environment`
/// only adds to it), so the relaunch empties `environ` to ``cleanEnvironment(from:)`` first; launchd adds its usual
/// variables (`SHELL`, `TMPDIR`, `SSH_AUTH_SOCK`, `XPC_*`) as for a Dock launch. The relaunched copy gets
/// ``relaunchedArgument`` and never relaunches again.
enum TokenBarCleanLaunch {
    static let relaunchedArgument = "--tokenbar-clean-relaunch"
    /// What `env -i HOME="$HOME" USER="$USER" LOGNAME="$LOGNAME" PATH=… open` passes, plus Token Bar's own switch.
    static let preservedKeys = ["HOME", "USER", "LOGNAME", TokenBarFeatures.environmentKey]
    static let cleanPATH = "/usr/bin:/bin:/usr/sbin:/sbin"
    /// How long to wait for LaunchServices; a launched app usually checks in within half a second.
    static let launchTimeout: TimeInterval = 15

    enum Decision: Equatable {
        /// Start normally.
        case proceed
        /// Start a clean copy and exit. `markers` names the inherited variables (names only).
        case relaunch(markers: [String])
        /// Inherited markers, but relaunching cannot help or was already tried: start normally and log it.
        case giveUp(markers: [String], reason: GiveUpReason)
    }

    enum GiveUpReason: Equatable {
        /// This is the relaunched copy and it still carries markers: never relaunch twice.
        case alreadyRelaunched
        /// Not running from an app bundle (`swift run`), so there is nothing to relaunch.
        case notAnAppBundle
    }

    static func decide(
        featuresEnabled: Bool,
        bundleURL: URL,
        arguments: [String],
        environment: [String: String]) -> Decision
    {
        guard featuresEnabled else { return .proceed }
        let markers = AgentSessionEnvironment.markerKeys(in: environment)
        guard !markers.isEmpty else { return .proceed }
        if arguments.dropFirst().contains(self.relaunchedArgument) {
            return .giveUp(markers: markers, reason: .alreadyRelaunched)
        }
        guard bundleURL.pathExtension == "app" else {
            return .giveUp(markers: markers, reason: .notAnAppBundle)
        }
        return .relaunch(markers: markers)
    }

    /// The environment the clean copy starts from.
    static func cleanEnvironment(from environment: [String: String]) -> [String: String] {
        var clean: [String: String] = [:]
        for key in self.preservedKeys {
            if let value = environment[key] { clean[key] = value }
        }
        clean["PATH"] = self.cleanPATH
        return clean
    }

    /// This copy's arguments, without the executable path, followed by the loop guard once.
    static func relaunchArguments(from arguments: [String]) -> [String] {
        Array(arguments.dropFirst()).filter { $0 != self.relaunchedArgument } + [self.relaunchedArgument]
    }

    /// One line for the log: how many markers, and whether Orca's tree marker is among them. Names only.
    static func describe(_ markers: [String]) -> String {
        let tree = markers.contains("ORCA_PROVIDER_TREE") ? ", including ORCA_PROVIDER_TREE" : ""
        return "\(markers.count) agent-session variable\(markers.count == 1 ? "" : "s")\(tree)"
    }

    private static let logger = Logger(subsystem: TokenBarProduct.logSubsystem, category: "launch")

    /// Runs from `main()` before AppKit starts. Returns true when a clean copy is running and this one must exit.
    @MainActor
    static func relaunchIfNeeded() -> Bool {
        let environment = ProcessInfo.processInfo.environment
        let decision = self.decide(
            featuresEnabled: TokenBarFeatures.isEnabled,
            bundleURL: Bundle.main.bundleURL,
            arguments: CommandLine.arguments,
            environment: environment)
        switch decision {
        case .proceed:
            return false
        case let .giveUp(markers, .alreadyRelaunched):
            self.logger.error("""
            Best Dock Energy was relaunched with a clean environment but still carries \
            \(self.describe(markers), privacy: .public); not relaunching again. Orca may end Best Dock Energy when the \
            agent session that started it closes.
            """)
            return false
        case let .giveUp(markers, .notAnAppBundle):
            self.logger.error("""
            Best Dock Energy was started from an agent session's shell (\(self.describe(markers), privacy: .public)) \
            outside an app bundle, so it cannot relaunch cleanly. Orca may end it when that session closes.
            """)
            return false
        case let .relaunch(markers):
            return self.relaunch(markers: markers, environment: environment)
        }
    }

    @MainActor
    private static func relaunch(markers: [String], environment: [String: String]) -> Bool {
        let clean = self.cleanEnvironment(from: environment)
        self.replaceEnvironment(with: clean, current: environment)

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.arguments = self.relaunchArguments(from: CommandLine.arguments)

        let outcome = LaunchOutcome()
        let done = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { app, error in
            outcome.set(pid: app?.processIdentifier, error: error)
            done.signal()
        }
        let timedOut = done.wait(timeout: .now() + self.launchTimeout) == .timedOut
        let (pid, error) = outcome.get()

        if !timedOut, error == nil {
            self.logger.error("""
            Best Dock Energy was started from an agent session's shell (\(self.describe(markers), privacy: .public)), \
            so Orca would end it when that session closes. Started a clean copy (pid \(pid ?? -1)) and quitting \
            this one.
            """)
            return true
        }
        // A copy may have started even though LaunchServices did not say so in time; never run two.
        if let other = self.otherInstance() {
            self.logger.error("""
            Best Dock Energy was started from an agent session's shell (\(self.describe(markers), privacy: .public)). \
            LaunchServices did not confirm the clean copy, but one is running (pid \(other)); quitting this one.
            """)
            return true
        }
        self.replaceEnvironment(with: environment, current: clean)
        let reason = timedOut ? "timed out" : (error as NSError?).map { "\($0.domain) \($0.code)" } ?? "unknown"
        self.logger.error("""
        Best Dock Energy was started from an agent session's shell (\(self.describe(markers), privacy: .public)) and \
        could not relaunch cleanly (\(reason, privacy: .public)); continuing in this copy. Orca may end it when \
        that session closes.
        """)
        return false
    }

    /// Makes `environ` equal `target`: LaunchServices passes `environ`, not a copy taken at launch.
    private static func replaceEnvironment(with target: [String: String], current: [String: String]) {
        for key in current.keys where target[key] == nil {
            unsetenv(key)
        }
        for (key, value) in target {
            setenv(key, value, 1)
        }
    }

    @MainActor
    private static func otherInstance() -> pid_t? {
        let me = ProcessInfo.processInfo.processIdentifier
        let bundle = Bundle.main.bundleURL.standardizedFileURL
        return NSWorkspace.shared.runningApplications.first {
            $0.processIdentifier != me && $0.bundleURL?.standardizedFileURL == bundle
        }?.processIdentifier
    }

    /// The completion handler runs on a LaunchServices queue while `main()` waits.
    private final class LaunchOutcome: @unchecked Sendable {
        private let lock = NSLock()
        private var pid: pid_t?
        private var error: Error?

        func set(pid: pid_t?, error: Error?) {
            self.lock.withLock {
                self.pid = pid
                self.error = error
            }
        }

        func get() -> (pid_t?, Error?) {
            self.lock.withLock { (self.pid, self.error) }
        }
    }
}
