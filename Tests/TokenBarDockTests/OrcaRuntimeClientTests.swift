import Darwin
import Foundation
import Testing
@testable import TokenBarDock

/// An in-process stand-in for Orca's runtime: a Unix socket in a private temporary folder, a runtime file naming it,
/// and a script deciding what each connection hears back.
final class FakeOrcaRuntime: @unchecked Sendable {
    typealias Script = @Sendable (_ request: [String: Any], _ reply: (Data) -> Void) -> Void

    static let token = "test-token-0123456789"
    static let runtimeID = "rt-test-1"

    let directory: URL
    /// The socket's own folder, inside `directory`, which holds the runtime file.
    let socketDirectory: URL
    let socketPath: String
    let runtimeFile: URL
    private let listener: Int32
    private let lock = NSLock()
    private var stopped = false
    private var requests: [[String: Any]] = []
    private var connectionCount = 0
    private let finished = DispatchSemaphore(value: 0)

    init(script: @escaping Script) throws {
        // Short: a socket path must fit in 104 bytes.
        let name = "ot-" + UUID().uuidString.prefix(8).lowercased()
        self.directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        chmod(self.directory.path, 0o700)
        self.socketDirectory = self.directory.appendingPathComponent("s", isDirectory: true)
        try FileManager.default.createDirectory(at: self.socketDirectory, withIntermediateDirectories: true)
        chmod(self.socketDirectory.path, 0o700)
        self.socketPath = self.socketDirectory.appendingPathComponent("r.sock").path
        self.runtimeFile = self.directory.appendingPathComponent("orca-runtime.json")

        self.listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(self.socketPath.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(self.listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(self.listener, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
        _ = fcntl(self.listener, F_SETFL, fcntl(self.listener, F_GETFL) | O_NONBLOCK)
        try self.writeRuntimeFile()

        Thread.detachNewThread { [self] in
            self.serve(script)
        }
    }

    func writeRuntimeFile(
        pid: pid_t = getpid(),
        runtimeID: String = FakeOrcaRuntime.runtimeID,
        startedAt: Date = Date()) throws
    {
        let object: [String: Any] = [
            "runtimeId": runtimeID,
            "pid": pid,
            "transports": [
                ["kind": "unix", "endpoint": self.socketPath],
                ["kind": "websocket", "endpoint": "ws://127.0.0.1:1"],
            ],
            "authToken": Self.token,
            "startedAt": (startedAt.timeIntervalSince1970 * 1000).rounded(),
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        try? FileManager.default.removeItem(at: self.runtimeFile)
        FileManager.default.createFile(
            atPath: self.runtimeFile.path, contents: data, attributes: [.posixPermissions: 0o600])
    }

    var receivedRequests: [[String: Any]] {
        self.lock.withLock { self.requests }
    }

    var connections: Int {
        self.lock.withLock { self.connectionCount }
    }

    func stop() {
        self.lock.withLock { self.stopped = true }
        _ = self.finished.wait(timeout: .now() + 2)
        close(self.listener)
        try? FileManager.default.removeItem(at: self.directory)
    }

    private var isStopped: Bool {
        self.lock.withLock { self.stopped }
    }

    private func serve(_ script: Script) {
        defer { self.finished.signal() }
        while !self.isStopped {
            var entry = pollfd(fd: self.listener, events: Int16(POLLIN), revents: 0)
            guard poll(&entry, 1, 20) > 0 else { continue }
            let connection = accept(self.listener, nil, nil)
            guard connection >= 0 else { continue }
            self.lock.withLock { self.connectionCount += 1 }
            // Accepted sockets inherit the listener's non-blocking mode on macOS.
            _ = fcntl(connection, F_SETFL, fcntl(connection, F_GETFL) & ~O_NONBLOCK)
            var one: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var line = Data()
            var byte: UInt8 = 0
            while read(connection, &byte, 1) == 1, byte != 0x0A {
                line.append(byte)
            }
            let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
            self.lock.withLock { self.requests.append(request) }
            // A client that hung up without asking (one that refused this listener) gets nothing.
            guard request["id"] != nil else {
                close(connection)
                continue
            }
            script(request) { data in
                data.withUnsafeBytes { buffer in
                    var offset = 0
                    while offset < buffer.count {
                        let written = write(connection, buffer.baseAddress! + offset, buffer.count - offset)
                        guard written > 0 else { return }
                        offset += written
                    }
                }
            }
            close(connection)
        }
    }

    // MARK: Frames

    static func line(_ object: Any) -> Data {
        var data = try! JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        return data
    }

    static func success(_ request: [String: Any], result: Any, runtimeID: String = FakeOrcaRuntime.runtimeID)
        -> Data
    {
        self.line(["id": request["id"] ?? "", "ok": true, "result": result, "_meta": ["runtimeId": runtimeID]])
    }

    static let keepalive = FakeOrcaRuntime.line(["_keepalive": true])
}

struct OrcaRuntimeClientTests {
    private static func client(
        _ runtime: FakeOrcaRuntime,
        timeout: TimeInterval = 1,
        maximumResponseSize: Int = 4 * 1024 * 1024,
        process: OrcaRuntimeClient.ProcessCheck? = nil) -> OrcaRuntimeClient
    {
        OrcaRuntimeClient(
            configuration: .init(
                runtimeFileURL: runtime.runtimeFile, timeout: timeout, maximumResponseSize: maximumResponseSize),
            checkProcess: { pid in process ?? OrcaRuntimeClient.checkProcess(pid) })
    }

    private static func error(_ body: () throws(OrcaRuntimeError) -> some Any) -> OrcaRuntimeError? {
        do {
            _ = try body()
            return nil
        } catch {
            return error
        }
    }

    @Test
    func `reads the worktree list through keepalives`() throws {
        let runtime = try FakeOrcaRuntime { request, reply in
            reply(FakeOrcaRuntime.keepalive)
            reply(Data("\n".utf8))
            reply(FakeOrcaRuntime.keepalive)
            reply(FakeOrcaRuntime.success(request, result: OrcaFixtures.fullResult))
        }
        defer { runtime.stop() }
        let result = try Self.client(runtime).worktreePS()
        guard case let .agents(agents, complete) = OrcaPsParser.agents(from: result), complete else {
            Issue.record("expected agents")
            return
        }
        #expect(agents.count == 4)
        let request = try #require(runtime.receivedRequests.first)
        #expect(request["method"] as? String == "worktree.ps")
        #expect(request["authToken"] as? String == FakeOrcaRuntime.token)
        #expect(Set(request.keys) == ["id", "authToken", "method"])
    }

    @Test
    func `reads the runtime's status`() throws {
        let runtime = try FakeOrcaRuntime { request, reply in
            reply(FakeOrcaRuntime.success(request, result: [
                "runtimeId": FakeOrcaRuntime.runtimeID, "appVersion": "9.9.9", "runtimeProtocolVersion": 3,
                "capabilities": ["a.v1", "b.v1"], "machineName": "Example Mac",
            ]))
        }
        defer { runtime.stop() }
        let status = try Self.client(runtime).status()
        #expect(status == OrcaRuntimeStatus(
            runtimeID: FakeOrcaRuntime.runtimeID, appVersion: "9.9.9", protocolVersion: 3,
            capabilities: ["a.v1", "b.v1"]))
        #expect(status.isSupported)
        #expect(runtime.receivedRequests.first?["method"] as? String == "status.get")
        #expect(!OrcaRuntimeStatus(runtimeID: nil, appVersion: nil, protocolVersion: 2, capabilities: []).isSupported)
    }

    @Test
    func `an answer for another request is refused`() throws {
        let runtime = try FakeOrcaRuntime { _, reply in
            reply(FakeOrcaRuntime.success(["id": "someone-else"], result: OrcaFixtures.fullResult))
        }
        defer { runtime.stop() }
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(runtime).worktreePS() } == .mismatchedID)
    }

    @Test
    func `an answer from another runtime is refused`() throws {
        let runtime = try FakeOrcaRuntime { request, reply in
            reply(FakeOrcaRuntime.success(request, result: OrcaFixtures.fullResult, runtimeID: "rt-other"))
        }
        defer { runtime.stop() }
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(runtime).worktreePS() }
            == .runtimeChanged)
    }

    @Test
    func `a response over the size limit is cut off`() throws {
        let runtime = try FakeOrcaRuntime { _, reply in
            // No newline, so the client would wait for more forever without the cap.
            reply(Data(repeating: 0x61, count: 200 * 1024))
        }
        defer { runtime.stop() }
        let client = Self.client(runtime, maximumResponseSize: 64 * 1024)
        #expect(Self.error { () throws(OrcaRuntimeError) in try client.worktreePS() } == .responseTooLarge)
    }

    @Test
    func `a runtime that never answers times out on schedule`() throws {
        let release = DispatchSemaphore(value: 0)
        let runtime = try FakeOrcaRuntime { _, reply in
            // Keepalives do not extend the deadline.
            for _ in 0..<10 {
                reply(FakeOrcaRuntime.keepalive)
                if release.wait(timeout: .now() + 0.1) == .success { return }
            }
        }
        defer {
            release.signal()
            runtime.stop()
        }
        // A loaded Orca stalls for 2 to 3 s; the default deadline outlasts that, so a stall reads as slow, not gone.
        #expect(OrcaRuntimeClient.Configuration().timeout == 5)
        let started = Date()
        let client = Self.client(runtime, timeout: 0.3)
        #expect(Self.error { () throws(OrcaRuntimeError) in try client.worktreePS() } == .timedOut)
        #expect(Date().timeIntervalSince(started) < 1)
    }

    @Test
    func `a socket in a folder others can write to never receives the token`() throws {
        let runtime = try FakeOrcaRuntime { request, reply in
            reply(FakeOrcaRuntime.success(request, result: OrcaFixtures.fullResult))
        }
        defer { runtime.stop() }
        #expect(chmod(runtime.socketDirectory.path, 0o777) == 0)
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(runtime).worktreePS() }
            == .untrustedSocket)
        #expect(chmod(runtime.socketDirectory.path, 0o700) == 0)
        // The runtime file's folder is held to the same rule.
        #expect(chmod(runtime.directory.path, 0o777) == 0)
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(runtime).worktreePS() }
            == .untrustedRuntimeFile)
        #expect(chmod(runtime.directory.path, 0o700) == 0)
        #expect(runtime.connections == 0)
    }

    @Test
    func `a folder above the socket that others can write is trusted only when sticky`() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("oc-" + UUID().uuidString.prefix(8), isDirectory: true)
        let shared = root.appendingPathComponent("shared", isDirectory: true)
        let mine = shared.appendingPathComponent("mine", isDirectory: true)
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        defer {
            chmod(shared.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }
        #expect(chmod(mine.path, 0o700) == 0)
        #expect(chmod(shared.path, 0o777) == 0)
        #expect(throws: OrcaRuntimeError.untrustedSocket) { try OrcaRuntimeClient.verifyFolderChain(of: mine.path) }
        // Like /private/tmp: others may add entries but not rename or remove this user's.
        #expect(chmod(shared.path, 0o1777) == 0)
        try OrcaRuntimeClient.verifyFolderChain(of: mine.path)
        // A link in place of the folder itself is refused.
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: mine)
        #expect(throws: OrcaRuntimeError.untrustedSocket) { try OrcaRuntimeClient.verifyFolderChain(of: link.path) }
    }

    @Test
    func `the token goes only to the process the runtime file names`() throws {
        let runtime = try FakeOrcaRuntime { request, reply in
            reply(FakeOrcaRuntime.success(request, result: OrcaFixtures.fullResult))
        }
        defer { runtime.stop() }
        // Another live process of this user's: a child this test starts and ends.
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["30"]
        try other.run()
        defer {
            other.terminate()
            other.waitUntilExit()
        }
        try runtime.writeRuntimeFile(pid: other.processIdentifier)
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(runtime).worktreePS() } == .untrustedPeer)
        // The listener (this process) was connected to but never sent a request, so never saw the token.
        #expect(runtime.receivedRequests.allSatisfy { $0["authToken"] == nil })
    }

    @Test
    func `a pid reused after the runtime started is not Orca`() throws {
        let runtime = try FakeOrcaRuntime { request, reply in
            reply(FakeOrcaRuntime.success(request, result: OrcaFixtures.fullResult))
        }
        defer { runtime.stop() }
        // A runtime that started at 1_764_400_000 s cannot have been published by a process started a day later.
        try runtime.writeRuntimeFile(startedAt: Date(timeIntervalSince1970: 1_764_400_000))
        let later = Date(timeIntervalSince1970: 1_764_400_000 + 86400)
        #expect(Self.error { () throws(OrcaRuntimeError) in
            try Self.client(runtime, process: .alive(uid: getuid(), startedAt: later)).worktreePS()
        } == .notRunning)
        #expect(runtime.connections == 0)
        let earlier = Date(timeIntervalSince1970: 1_764_400_000 - 16)
        #expect(throws: Never.self) {
            try Self.client(runtime, process: .alive(uid: getuid(), startedAt: earlier)).worktreePS()
        }
        #expect(OrcaRuntimeClient.isRuntimeProcess(startedAt: later, runtimeStartedAt: nil))
        #expect(OrcaRuntimeClient.isRuntimeProcess(startedAt: nil, runtimeStartedAt: 1_764_400_000_000))
        #expect(OrcaRuntimeClient.isRuntimeProcess(
            startedAt: Date(timeIntervalSince1970: 1_764_400_004), runtimeStartedAt: 1_764_400_000_000))
    }

    @Test
    func `a socket path that is not a socket is refused`() throws {
        let runtime = try FakeOrcaRuntime { _, _ in }
        defer { runtime.stop() }
        let decoy = runtime.directory.appendingPathComponent("decoy.sock")
        FileManager.default.createFile(atPath: decoy.path, contents: Data())
        let object: [String: Any] = [
            "runtimeId": FakeOrcaRuntime.runtimeID, "pid": getpid(), "authToken": FakeOrcaRuntime.token,
            "transports": [["kind": "unix", "endpoint": decoy.path]],
        ]
        try JSONSerialization.data(withJSONObject: object).write(to: runtime.runtimeFile)
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(runtime).worktreePS() }
            == .untrustedSocket)
        #expect(throws: OrcaRuntimeError.untrustedSocket) {
            try OrcaRuntimeClient.verifySocket(at: "relative/r.sock")
        }
    }

    @Test
    func `a stale runtime file means Orca is not running`() throws {
        let runtime = try FakeOrcaRuntime { request, reply in
            reply(FakeOrcaRuntime.success(request, result: OrcaFixtures.fullResult))
        }
        defer { runtime.stop() }
        #expect(Self.error { () throws(OrcaRuntimeError) in
            try Self.client(runtime, process: .gone).worktreePS()
        } == .notRunning)
        // A pid now used by someone else's process is not Orca either.
        #expect(Self.error { () throws(OrcaRuntimeError) in
            try Self.client(runtime, process: .alive(uid: getuid() + 1, startedAt: nil)).worktreePS()
        } == .notRunning)
        #expect(runtime.connections == 0)

        try FileManager.default.removeItem(at: runtime.runtimeFile)
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(runtime).worktreePS() } == .notRunning)
    }

    @Test
    func `the process check reads the process table`() throws {
        guard case let .alive(uid, startedAt) = OrcaRuntimeClient.checkProcess(getpid()) else {
            Issue.record("this process is alive")
            return
        }
        #expect(uid == getuid())
        #expect(startedAt.map { $0 <= Date() && $0 > Date(timeIntervalSince1970: 1_600_000_000) } == true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        #expect(OrcaRuntimeClient.checkProcess(process.processIdentifier) == .gone)
    }

    @Test
    func `a runtime file others can write, or a link in its place, is refused`() throws {
        let runtime = try FakeOrcaRuntime { _, _ in }
        defer { runtime.stop() }
        #expect(chmod(runtime.runtimeFile.path, 0o622) == 0)
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(runtime).worktreePS() }
            == .untrustedRuntimeFile)

        let real = runtime.directory.appendingPathComponent("real.json")
        try FileManager.default.moveItem(at: runtime.runtimeFile, to: real)
        #expect(chmod(real.path, 0o600) == 0)
        try FileManager.default.createSymbolicLink(at: runtime.runtimeFile, withDestinationURL: real)
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(runtime).worktreePS() }
            == .untrustedRuntimeFile)

        try FileManager.default.removeItem(at: runtime.runtimeFile)
        try Data("{\"pid\": \"one\"}".utf8).write(to: runtime.runtimeFile)
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(runtime).worktreePS() }
            == .unexpectedFormat)
    }

    @Test
    func `broken frames, refusals and early closes are told apart`() throws {
        let runtime = try FakeOrcaRuntime { request, reply in
            switch request["method"] as? String {
            case "status.get":
                reply(FakeOrcaRuntime.line([
                    "id": request["id"] ?? "", "ok": false,
                    "error": ["code": "method_not_found", "message": OrcaFixtures.marker],
                    "_meta": ["runtimeId": FakeOrcaRuntime.runtimeID],
                ]))
            default:
                reply(Data("this is not json\n".utf8))
            }
        }
        defer { runtime.stop() }
        let client = Self.client(runtime)
        let refused = Self.error { () throws(OrcaRuntimeError) in try client.status() }
        #expect(refused == .rpcFailed(code: "method_not_found"))
        #expect(refused?.isFormatChange == true)
        #expect(!String(describing: refused).contains(OrcaFixtures.marker))
        #expect(Self.error { () throws(OrcaRuntimeError) in try client.worktreePS() } == .invalidFrame)

        let closing = try FakeOrcaRuntime { _, reply in reply(Data("{\"id\":".utf8)) }
        defer { closing.stop() }
        #expect(Self.error { () throws(OrcaRuntimeError) in try Self.client(closing).worktreePS() }
            == .connectionClosed)
    }

    @Test
    func `a success frame must name its runtime and carry a readable result`() throws {
        let runtime = try FakeOrcaRuntime { request, reply in
            switch request["method"] as? String {
            case "status.get":
                reply(FakeOrcaRuntime.line(["id": request["id"] ?? "", "ok": true, "result": [:]]))
            default:
                reply(FakeOrcaRuntime.success(request, result: ["rows": []]))
            }
        }
        defer { runtime.stop() }
        let client = Self.client(runtime)
        #expect(Self.error { () throws(OrcaRuntimeError) in try client.status() } == .invalidFrame)
        #expect(Self.error { () throws(OrcaRuntimeError) in try client.worktreePS() } == .unexpectedFormat)
    }

    @Test
    func `the token never appears in the endpoint's text`() throws {
        let runtime = try FakeOrcaRuntime { _, _ in }
        defer { runtime.stop() }
        let endpoint = try Self.client(runtime).endpoint()
        #expect(endpoint.authToken == FakeOrcaRuntime.token)
        var dumped = ""
        dump(endpoint, to: &dumped)
        for text in [String(describing: endpoint), String(reflecting: endpoint), dumped, "\(endpoint)"] {
            #expect(!text.contains(FakeOrcaRuntime.token))
        }
    }

    @Test
    func `the runtime's error codes are reduced to safe text`() {
        #expect(OrcaRuntimeError.sanitizedCode("runtime_unavailable") == "runtime_unavailable")
        #expect(OrcaRuntimeError.sanitizedCode("Bad Code!") == "other")
        #expect(OrcaRuntimeError.sanitizedCode(nil) == "other")
        #expect(OrcaRuntimeError.sanitizedCode(String(repeating: "a", count: 65)) == "other")
    }
}
