import Foundation
import Testing
@testable import TokenBarDock

struct DockClickTraceTests {
    /// Under the checkout's `.build` folder, so the tests write nothing outside the repository.
    private static func temporaryLogURL(filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/DockClickTraceTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("trace.log")
    }

    @MainActor
    @Test
    func `without a sink no trace message is built`() {
        let saved = DockClickTrace.sink
        defer { DockClickTrace.sink = saved }

        DockClickTrace.sink = nil
        var built = 0
        DockClickTrace.log({ built += 1; return "step" }())
        #expect(built == 0)

        var received: [String] = []
        DockClickTrace.sink = { received.append($0()) }
        DockClickTrace.log("mouseDown")
        #expect(received == ["mouseDown"])
    }

    @Test
    func `the trace log keeps only its most recent lines`() throws {
        let url = Self.temporaryLogURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = DockTraceLog(url: url, maximumLines: 5)
        for index in 0..<12 {
            log.append("step \(index)", uptime: Double(index) / 10)
        }
        log.flush()

        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.count == 5)
        #expect(lines.first?.hasSuffix("+100.0ms step 7") == true)
        #expect(lines.last?.hasSuffix("+100.0ms step 11") == true)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test
    func `a new log picks up where the file left off`() throws {
        let url = Self.temporaryLogURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = DockTraceLog(url: url, maximumLines: 3)
        first.append("a")
        first.append("b")
        first.flush()

        let second = DockTraceLog(url: url, maximumLines: 3)
        second.append("c")
        second.append("d")
        second.flush()

        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.map { $0.split(separator: " ").last.map(String.init) } == ["b", "c", "d"])
    }

    @Test
    func `trace lines carry local time with its offset`() throws {
        let url = Self.temporaryLogURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        // 2026-11-29 15:44:26.5 UTC.
        let date = Date(timeIntervalSince1970: 1_795_967_066.5)
        let log = DockTraceLog(url: url)
        log.append("eastern", date: date, uptime: 1, timeZone: try #require(TimeZone(identifier: "America/New_York")))
        log.append("utc", date: date, uptime: 2, timeZone: try #require(TimeZone(identifier: "UTC")))
        log.flush()

        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.first?.hasPrefix("2026-11-29T10:44:26.500-05:00 ") == true)
        #expect(lines.last?.hasPrefix("2026-11-29T15:44:26.500Z ") == true)
    }

    @Test
    func `the default log lives in the user's Logs folder`() {
        #expect(DockTraceLog.defaultURL.path.hasSuffix("Library/Logs/Best Dock Energy/dock-click-trace.log"))
    }
}
