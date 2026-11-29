import Foundation

/// Optional, timestamped trace of a panel click: mouse down and up, the click callback, the host's
/// menu lookup, and the pop-up. It exists to diagnose a first click that opens no menu.
///
/// Off unless the host installs a ``sink``. Steps carry only event names, timings, counts and sizes,
/// never usage figures, account names, or calendar text.
@MainActor
public enum DockClickTrace {
    /// Receives each step as a lazily built message; the host decides whether to evaluate and record
    /// it. Nil (the default) means tracing is off and messages are never built.
    public static var sink: ((() -> String) -> Void)?

    public static func log(_ message: @autoclosure @escaping () -> String) {
        self.sink?(message)
    }

    /// Milliseconds between an event's timestamp and now: how long it waited before being handled.
    nonisolated static func ageMilliseconds(ofEventAt timestamp: TimeInterval) -> String {
        self.milliseconds(ProcessInfo.processInfo.systemUptime - timestamp)
    }

    public nonisolated static func milliseconds(_ seconds: TimeInterval) -> String {
        String(format: "%.1f", seconds * 1000)
    }

    /// The functions on the call stack above the caller, innermost first, for trace lines that need
    /// to say which code did something. Symbol names only; no addresses or arguments.
    public nonisolated static func callers(
        skipping: Int = 2,
        count: Int = 4,
        stack: [String] = Thread.callStackSymbols) -> String
    {
        stack.dropFirst(skipping).prefix(count).map(self.symbolName(fromStackLine:)).joined(separator: " < ")
    }

    /// The symbol in one `Thread.callStackSymbols` line: `index  image  address  symbol + offset`.
    nonisolated static func symbolName(fromStackLine line: String) -> String {
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count > 3 else { return line }
        var symbol = fields.dropFirst(3)
        if let plus = symbol.lastIndex(of: "+") {
            symbol = symbol[..<plus]
        }
        return symbol.joined(separator: " ")
    }
}

/// A small plain-text log that keeps only its most recent lines. Writes happen on a background queue.
public final class DockTraceLog: @unchecked Sendable {
    public static let defaultMaximumLines = 300

    /// `~/Library/Logs/Token Bar/dock-click-trace.log`.
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Token Bar", isDirectory: true)
            .appendingPathComponent("dock-click-trace.log")
    }

    public let url: URL
    private let maximumLines: Int
    private let queue = DispatchQueue(label: "dev.tokenbar.dock-click-trace", qos: .utility)
    // Touched only on `queue`.
    private var lines: [String]?
    private var lastUptime: TimeInterval?

    public init(url: URL = DockTraceLog.defaultURL, maximumLines: Int = DockTraceLog.defaultMaximumLines) {
        self.url = url
        self.maximumLines = max(1, maximumLines)
    }

    /// Appends one line stamped with the local wall-clock time, its UTC offset (so the line lines up with
    /// `log show`, which prints local time), and the milliseconds since the previous line.
    public func append(
        _ message: String,
        date: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        timeZone: TimeZone = .current)
    {
        let stamp = Self.timestamp(date, timeZone: timeZone)
        self.queue.async {
            let delta = self.lastUptime.map { "+" + DockClickTrace.milliseconds(uptime - $0) + "ms" } ?? "+0ms"
            self.lastUptime = uptime
            var lines = self.lines ?? self.loadLines()
            lines.append("\(stamp) \(delta) \(message)")
            if lines.count > self.maximumLines {
                lines.removeFirst(lines.count - self.maximumLines)
            }
            self.lines = lines
            self.write(lines)
        }
    }

    /// `2026-11-29T10:44:26.928-05:00`: local time with its offset; UTC reads `…Z`.
    static func timestamp(_ date: Date, timeZone: TimeZone) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: timeZone)
            .year().month().day()
            .time(includingFractionalSeconds: true)
            .timeZone(separator: .colon))
    }

    /// Blocks until queued lines are written.
    public func flush() {
        self.queue.sync {}
    }

    private func loadLines() -> [String] {
        guard let text = try? String(contentsOf: self.url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private func write(_ lines: [String]) {
        let manager = FileManager.default
        try? manager.createDirectory(at: self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        guard (try? data.write(to: self.url, options: .atomic)) != nil else { return }
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.url.path)
    }
}
