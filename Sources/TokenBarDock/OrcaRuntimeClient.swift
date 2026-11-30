import Darwin
import Foundation

// MARK: - Orca runtime client

/// Reads Orca's live state over its local runtime socket, the same JSON-lines protocol Orca's own CLI speaks.
///
/// Safety:
/// - It can call only `status.get` and `worktree.ps` (``Method``), both read-only.
/// - Before connecting it checks that `orca-runtime.json` is a regular file this user owns that nobody else can
///   write, that the process it names is alive and this user's, and that the socket and its folder are this user's
///   and writable by nobody else. A socket someone else planted never receives the token.
/// - The auth token lives only in memory for the length of a call. It is never logged, persisted, or printed:
///   ``Endpoint`` redacts it from `description`, `debugDescription` and reflection.
/// - Every call has a deadline (``Configuration/defaultTimeout`` by default, keepalives do not extend it) and a
///   response cap (4 MB).
///
/// Calls block, so run them off the main thread. The client holds no state between calls and is safe to share.
public final class OrcaRuntimeClient: Sendable {
    public enum Method: String, Sendable {
        case statusGet = "status.get"
        case worktreePS = "worktree.ps"
    }

    public struct Configuration: Sendable {
        /// 5 s. Orca answers `worktree.ps` in milliseconds, but its main process stalls for 2 to 3 s under heavy
        /// load; a 2 s deadline turned those stalls into "not responding". Calls run off the main thread and polls
        /// never overlap, so a slow answer only delays the next poll. Orca's own CLI waits longer still.
        public static let defaultTimeout: TimeInterval = 5

        public var runtimeFileURL: URL
        public var timeout: TimeInterval
        public var maximumResponseSize: Int

        public init(
            runtimeFileURL: URL = OrcaRuntimeClient.defaultRuntimeFileURL(),
            timeout: TimeInterval = Configuration.defaultTimeout,
            maximumResponseSize: Int = 4 * 1024 * 1024)
        {
            self.runtimeFileURL = runtimeFileURL
            self.timeout = timeout
            self.maximumResponseSize = maximumResponseSize
        }
    }

    /// What the process table says about the runtime's pid.
    public enum ProcessCheck: Sendable, Equatable {
        /// A live process, its owner, and when it started (nil when the table does not say).
        case alive(uid: uid_t, startedAt: Date?)
        case gone
    }

    public let configuration: Configuration
    private let checkProcess: @Sendable (pid_t) -> ProcessCheck

    public init(
        configuration: Configuration = Configuration(),
        checkProcess: @escaping @Sendable (pid_t) -> ProcessCheck = OrcaRuntimeClient.checkProcess)
    {
        self.configuration = configuration
        self.checkProcess = checkProcess
    }

    public static func defaultRuntimeFileURL(fileManager: FileManager = .default) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("orca", isDirectory: true).appendingPathComponent("orca-runtime.json")
    }

    // MARK: Calls

    /// The runtime's version and capabilities.
    public func status() throws(OrcaRuntimeError) -> OrcaRuntimeStatus {
        try self.call(.statusGet, as: OrcaRuntimeStatus.self)
    }

    /// Every workspace on this host with its agents, decoded by whitelist (see ``OrcaPsParser``).
    public func worktreePS() throws(OrcaRuntimeError) -> OrcaPsParser.WorktreePS {
        try self.call(.worktreePS, as: OrcaPsParser.WorktreePS.self)
    }

    func call<Result: Decodable>(_ method: Method, as type: Result.Type) throws(OrcaRuntimeError) -> Result {
        let endpoint = try self.endpoint()
        try Self.verifySocket(at: endpoint.socketPath)
        let deadline = Deadline(seconds: self.configuration.timeout)
        let descriptor = try Self.connect(to: endpoint.socketPath, deadline: deadline)
        defer { close(descriptor) }
        // The path checks say who could have bound the socket; this says who is actually listening. The token goes
        // only to the process the runtime file names, running as this user.
        try Self.verifyPeer(of: descriptor, expectedPID: endpoint.pid)

        let requestID = UUID().uuidString.lowercased()
        var request = try Self.request(id: requestID, method: method, token: endpoint.authToken)
        defer { request.resetBytes(in: 0..<request.count) }
        try Self.send(request, to: descriptor, deadline: deadline)

        var reader = LineReader(maximumSize: self.configuration.maximumResponseSize)
        while true {
            for line in try reader.read(from: descriptor, deadline: deadline) {
                guard let frame = try? JSONDecoder().decode(Frame<Result>.self, from: line) else {
                    throw .invalidFrame
                }
                if frame.isKeepalive { continue }
                guard frame.id == requestID else { throw .mismatchedID }
                if let runtimeID = frame.runtimeID, runtimeID != endpoint.runtimeID { throw .runtimeChanged }
                guard frame.ok == true else {
                    guard frame.ok == false else { throw .invalidFrame }
                    throw .rpcFailed(code: OrcaRuntimeError.sanitizedCode(frame.errorCode))
                }
                // Success frames always name their runtime; a frame that does not is not from the runtime we read.
                guard frame.runtimeID != nil else { throw .invalidFrame }
                guard let result = frame.result else { throw .unexpectedFormat }
                return result
            }
        }
    }

    // MARK: Runtime file

    /// Where the runtime is and how to reach it. The token is redacted from every textual form.
    struct Endpoint: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let runtimeID: String
        let pid: pid_t
        let socketPath: String
        let authToken: String

        var description: String {
            "Orca runtime (pid \(self.pid))"
        }

        var debugDescription: String {
            self.description
        }

        var customMirror: Mirror {
            Mirror(self, children: ["pid": self.pid], displayStyle: .struct)
        }
    }

    /// A runtime file larger than this was not written by Orca (it is a few hundred bytes).
    static let maximumRuntimeFileSize = 64 * 1024

    func endpoint() throws(OrcaRuntimeError) -> Endpoint {
        let path = self.configuration.runtimeFileURL.path
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw errno == ENOENT || errno == ENOTDIR ? .notRunning : .untrustedRuntimeFile
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == getuid(),
              status.st_mode & 0o022 == 0,
              status.st_size <= Int64(Self.maximumRuntimeFileSize)
        else { throw .untrustedRuntimeFile }
        guard let data = try? handle.read(upToCount: Self.maximumRuntimeFileSize + 1),
              data.count <= Self.maximumRuntimeFileSize
        else { throw .untrustedRuntimeFile }
        // Its folder must be as private as the socket's: whoever can replace the file chooses the socket.
        do throws(OrcaRuntimeError) {
            try Self.verifyFolderChain(of: (path as NSString).deletingLastPathComponent)
        } catch {
            throw .untrustedRuntimeFile
        }
        guard let file = try? JSONDecoder().decode(RuntimeFile.self, from: data) else { throw .unexpectedFormat }
        // The file outlives a crashed Orca: a pid that is gone, someone else's, or reused by a process started after
        // the runtime was published means Orca is not running.
        guard file.pid > 1, case let .alive(uid, processStart) = self.checkProcess(file.pid), uid == getuid(),
              Self.isRuntimeProcess(startedAt: processStart, runtimeStartedAt: file.startedAt)
        else { throw .notRunning }
        guard let socket = file.transports.first(where: { $0.kind == "unix" })?.endpoint else {
            throw .unexpectedFormat
        }
        return Endpoint(runtimeID: file.runtimeId, pid: file.pid, socketPath: socket, authToken: file.authToken)
    }

    private struct RuntimeFile: Decodable {
        struct Transport: Decodable {
            var kind: String
            var endpoint: String
        }

        var runtimeId: String
        var pid: pid_t
        var transports: [Transport]
        var authToken: String
        /// When the runtime was published, in epoch milliseconds.
        var startedAt: Double?
    }

    /// How much later than the runtime's own start time its process may appear to have started (clock granularity).
    static let processStartTolerance: TimeInterval = 5

    /// Whether a process that started at `startedAt` can be the one that published a runtime at `runtimeStartedAt`:
    /// a process started after the runtime came up is a later process that reused the pid.
    static func isRuntimeProcess(startedAt: Date?, runtimeStartedAt: Double?) -> Bool {
        guard let startedAt, let runtimeStartedAt, runtimeStartedAt.isFinite, runtimeStartedAt > 0 else {
            return true
        }
        let runtime = Date(timeIntervalSince1970: runtimeStartedAt / 1000)
        return startedAt <= runtime.addingTimeInterval(self.processStartTolerance)
    }

    /// Whether `pid` is a live process and whose it is, from the process table. No signal is sent.
    public static func checkProcess(_ pid: pid_t) -> ProcessCheck {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0,
              info.kp_proc.p_pid == pid, info.kp_proc.p_stat != SZOMB
        else { return .gone }
        let start = info.kp_proc.p_un.__p_starttime
        let startedAt = start.tv_sec > 0
            ? Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
            : nil
        return .alive(uid: info.kp_eproc.e_ucred.cr_uid, startedAt: startedAt)
    }

    // MARK: Socket trust

    /// The socket must be a socket this user owns that nobody else can write, in a folder chain only this user and
    /// root control (see ``verifyFolderChain(of:)``). That rules out a listener planted by another user, including in
    /// a shared folder such as `/tmp`. The connected peer is checked as well (``verifyPeer(of:expectedPID:)``).
    static func verifySocket(at path: String) throws(OrcaRuntimeError) {
        guard path.hasPrefix("/"), path.utf8.count < Self.maximumSocketPathLength else { throw .untrustedSocket }
        let uid = getuid()
        var socket = stat()
        guard lstat(path, &socket) == 0 else {
            throw errno == ENOENT ? .connectFailed(errno: ENOENT) : .untrustedSocket
        }
        guard socket.st_mode & S_IFMT == S_IFSOCK, socket.st_uid == uid, socket.st_mode & 0o022 == 0 else {
            throw .untrustedSocket
        }
        try self.verifyFolderChain(of: (path as NSString).deletingLastPathComponent)
    }

    /// The folder must be a real folder (not a link) this user owns that nobody else can write. Every folder above
    /// it, after resolving links such as `/tmp`, must belong to this user or root and be writable by nobody else
    /// unless it is sticky (as `/private/tmp` is), so nobody else can rename or replace anything along the way.
    static func verifyFolderChain(of directory: String) throws(OrcaRuntimeError) {
        let uid = getuid()
        var folder = stat()
        guard directory.hasPrefix("/"), lstat(directory, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR,
              folder.st_uid == uid, folder.st_mode & 0o022 == 0
        else { throw .untrustedSocket }
        guard let resolved = realpath((directory as NSString).deletingLastPathComponent, nil) else {
            throw .untrustedSocket
        }
        var ancestor = String(cString: resolved)
        free(resolved)
        while true {
            var status = stat()
            guard lstat(ancestor, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
                  status.st_uid == uid || status.st_uid == 0,
                  status.st_mode & 0o022 == 0 || status.st_mode & S_ISVTX != 0
            else { throw .untrustedSocket }
            if ancestor == "/" { return }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
    }

    /// The process at the other end must be `expectedPID`, running as this user, before the token is sent.
    static func verifyPeer(of descriptor: Int32, expectedPID: pid_t) throws(OrcaRuntimeError) {
        var credentials = xucred()
        var length = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERCRED, &credentials, &length) == 0,
              credentials.cr_version == XUCRED_VERSION, credentials.cr_uid == getuid()
        else { throw .untrustedPeer }
        var pid: pid_t = 0
        length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid == expectedPID else {
            throw .untrustedPeer
        }
    }

    /// `sockaddr_un.sun_path` holds 104 bytes including the terminating NUL.
    static let maximumSocketPathLength = MemoryLayout.size(ofValue: sockaddr_un().sun_path)

    // MARK: Transport

    struct Deadline {
        let uptimeNanoseconds: UInt64

        init(seconds: TimeInterval) {
            let nanoseconds = UInt64(max(0, min(seconds, 3600)) * 1_000_000_000)
            self.uptimeNanoseconds = DispatchTime.now().uptimeNanoseconds + nanoseconds
        }

        /// Milliseconds left for `poll`, at least 0.
        var remainingMilliseconds: Int32 {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < self.uptimeNanoseconds else { return 0 }
            return Int32(clamping: (self.uptimeNanoseconds - now + 999_999) / 1_000_000)
        }
    }

    private static func connect(to path: String, deadline: Deadline) throws(OrcaRuntimeError) -> Int32 {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw .connectFailed(errno: errno) }
        var keep = false
        defer { if !keep { close(descriptor) } }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        var one: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < Self.maximumSocketPathLength else { throw .untrustedSocket }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS || errno == EINTR else { throw .connectFailed(errno: errno) }
            try self.wait(for: Int16(POLLOUT), on: descriptor, deadline: deadline)
            var failure: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &length) == 0, failure == 0 else {
                throw .connectFailed(errno: failure == 0 ? errno : failure)
            }
        }
        keep = true
        return descriptor
    }

    private static func request(id: String, method: Method, token: String) throws(OrcaRuntimeError) -> Data {
        // Orca's CLI omits `params` for these calls; so does this.
        let object: [String: String] = ["id": id, "authToken": token, "method": method.rawValue]
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            throw .invalidFrame
        }
        data.append(0x0A)
        return data
    }

    private static func send(_ data: Data, to descriptor: Int32, deadline: Deadline) throws(OrcaRuntimeError) {
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { buffer in
                Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EAGAIN || errno == EINTR {
                try self.wait(for: Int16(POLLOUT), on: descriptor, deadline: deadline)
            } else {
                throw .connectionClosed
            }
        }
    }

    fileprivate static func wait(
        for events: Int16,
        on descriptor: Int32,
        deadline: Deadline) throws(OrcaRuntimeError)
    {
        while true {
            let remaining = deadline.remainingMilliseconds
            guard remaining > 0 else { throw .timedOut }
            var entry = pollfd(fd: descriptor, events: events, revents: 0)
            let ready = poll(&entry, 1, remaining)
            if ready > 0 { return }
            if ready == 0 { throw .timedOut }
            guard errno == EINTR else { throw .connectionClosed }
        }
    }

    /// Splits the stream into lines, refusing more than `maximumSize` bytes in total.
    struct LineReader {
        let maximumSize: Int
        private var buffer = Data()
        private var total = 0

        init(maximumSize: Int) {
            self.maximumSize = maximumSize
        }

        /// Blocks until at least one complete, non-blank line has arrived, then returns every complete line.
        mutating func read(from descriptor: Int32, deadline: Deadline) throws(OrcaRuntimeError) -> [Data] {
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let lines = self.takeLines()
                if !lines.isEmpty { return lines }
                try OrcaRuntimeClient.wait(for: Int16(POLLIN), on: descriptor, deadline: deadline)
                let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress!, $0.count) }
                if count < 0 {
                    if errno == EAGAIN || errno == EINTR { continue }
                    throw .connectionClosed
                }
                // Closed before a complete answer.
                guard count > 0 else { throw .connectionClosed }
                self.total += count
                guard self.total <= self.maximumSize else { throw .responseTooLarge }
                self.buffer.append(contentsOf: chunk[0..<count])
            }
        }

        private mutating func takeLines() -> [Data] {
            var lines: [Data] = []
            while let newline = self.buffer.firstIndex(of: 0x0A) {
                let line = self.buffer[self.buffer.startIndex..<newline]
                if line.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) {
                    lines.append(Data(line))
                }
                self.buffer.removeSubrange(self.buffer.startIndex...newline)
            }
            return lines
        }
    }

    /// One frame of the protocol: a keepalive, a success (`ok`, `result`, `_meta.runtimeId`) or a failure (`ok:
    /// false`, `error.code`). The failure's `message` is not read: it can quote request text.
    struct Frame<Result: Decodable>: Decodable {
        var isKeepalive: Bool
        var id: String?
        var ok: Bool?
        var result: Result?
        var runtimeID: String?
        var errorCode: String?

        private enum CodingKeys: String, CodingKey {
            case keepalive = "_keepalive"
            case meta = "_meta"
            case id, ok, result, error
        }

        private enum MetaKeys: String, CodingKey {
            case runtimeId
        }

        private enum ErrorKeys: String, CodingKey {
            case code
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.isKeepalive = (try? container.decodeIfPresent(Bool.self, forKey: .keepalive)) == true
            self.id = try? container.decodeIfPresent(String.self, forKey: .id)
            self.ok = try? container.decodeIfPresent(Bool.self, forKey: .ok)
            self.result = try? container.decodeIfPresent(Result.self, forKey: .result)
            let meta = try? container.nestedContainer(keyedBy: MetaKeys.self, forKey: .meta)
            self.runtimeID = (try? meta?.decodeIfPresent(String.self, forKey: .runtimeId)) ?? nil
            let error = try? container.nestedContainer(keyedBy: ErrorKeys.self, forKey: .error)
            self.errorCode = (try? error?.decodeIfPresent(String.self, forKey: .code)) ?? nil
        }
    }
}

// MARK: - Status

/// What `status.get` reports, by whitelist.
public struct OrcaRuntimeStatus: Decodable, Sendable, Equatable {
    public var runtimeID: String?
    public var appVersion: String?
    public var protocolVersion: Int?
    public var capabilities: Set<String>

    public init(runtimeID: String?, appVersion: String?, protocolVersion: Int?, capabilities: Set<String>) {
        self.runtimeID = runtimeID
        self.appVersion = appVersion
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
    }

    private enum CodingKeys: String, CodingKey {
        case runtimeId, appVersion, runtimeProtocolVersion, capabilities
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.runtimeID = (try? container.decodeIfPresent(String.self, forKey: .runtimeId)) ?? nil
        self.appVersion = (try? container.decodeIfPresent(String.self, forKey: .appVersion)) ?? nil
        self.protocolVersion = (try? container.decodeIfPresent(Int.self, forKey: .runtimeProtocolVersion)) ?? nil
        let capabilities = (try? container.decodeIfPresent([String].self, forKey: .capabilities)) ?? nil
        self.capabilities = Set(capabilities ?? [])
    }

    /// The runtime protocol `worktree.ps` was verified against (Orca 1.4.281 speaks 3). Older runtimes may not have
    /// the call; newer ones are tried, and the parser reports a changed format if they answer differently.
    public static let minimumProtocolVersion = 3

    /// Whether the runtime looks like one this reader understands.
    public var isSupported: Bool {
        guard let version = self.protocolVersion else { return false }
        return version >= Self.minimumProtocolVersion
    }
}

// MARK: - Errors

/// Why a runtime call failed. Carries no token, path, payload or message text, so it is safe to log.
public enum OrcaRuntimeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// No runtime file, or the process it names is gone: Orca is not running.
    case notRunning
    /// The runtime file is not a regular file this user owns that nobody else can write.
    case untrustedRuntimeFile
    /// The socket or its folder is not this user's, or others can write to it.
    case untrustedSocket
    /// The process listening on the socket is not the runtime the file names, or not this user's.
    case untrustedPeer
    case connectFailed(errno: Int32)
    case timedOut
    case responseTooLarge
    /// Orca closed the connection before a complete answer.
    case connectionClosed
    /// A line that is not a protocol frame, or a success frame without its runtime.
    case invalidFrame
    case mismatchedID
    /// The answer came from a different runtime than the file names (Orca restarted mid-call).
    case runtimeChanged
    /// Orca refused the call; `code` is Orca's error code, reduced to safe characters.
    case rpcFailed(code: String)
    /// The runtime file or the result does not have the shape Token Bar knows.
    case unexpectedFormat

    /// Errors that mean Orca's interface changed rather than that it is busy or away.
    public var isFormatChange: Bool {
        switch self {
        case .invalidFrame, .unexpectedFormat: true
        case let .rpcFailed(code): code.contains("method") || code.contains("unknown") || code.contains("invalid")
        default: false
        }
    }

    static func sanitizedCode(_ code: String?) -> String {
        guard let code, !code.isEmpty, code.utf8.count <= 64,
              code.utf8.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F
                  || $0 == 0x2D || $0 == 0x2E })
        else { return "other" }
        return code
    }

    public var description: String {
        switch self {
        case .notRunning: "Orca is not running"
        case .untrustedRuntimeFile: "Orca's runtime file is not private to this user"
        case .untrustedSocket: "Orca's runtime socket is not private to this user"
        case .untrustedPeer: "Orca's runtime socket is held by another process"
        case let .connectFailed(code): "could not connect to Orca: errno \(code)"
        case .timedOut: "Orca did not answer in time"
        case .responseTooLarge: "Orca's answer was larger than the limit"
        case .connectionClosed: "Orca closed the connection before answering"
        case .invalidFrame: "Orca's answer was not a protocol frame"
        case .mismatchedID: "Orca's answer was for another request"
        case .runtimeChanged: "Orca restarted during the call"
        case let .rpcFailed(code): "Orca refused the call: \(code)"
        case .unexpectedFormat: "Orca's answer had an unexpected shape"
        }
    }
}
