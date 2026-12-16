import Darwin
import Foundation

// MARK: - Pause journal

// The pause journal is written before the first SIGSTOP and cleared after a full resume. While it exists, agents may be
// frozen: Token Bar shows PAUSED from it at launch, and the crash helper resumes from it if Token Bar dies.
//
// Files, all in `~/Library/Application Support/Best Dock Energy` (folder 0700, files 0600, owned by the user, never followed
// through symlinks):
// - `paused.json`, `paused.backup.json`: the journal and a copy used only when the journal itself cannot be read.
// - `paused-owner.json`: which Token Bar process owns the pause generation, and whether it quit choosing Keep Paused.
// - `pause-helper.json`: the crash helper's acknowledgement that it is armed for a generation and owner.
// - `pause.lock`: the transaction lock. Every change to the pause (start, stop batches, resume, takeover, Keep Paused,
//   the helper's and the manual recovery) holds it and re-reads the journal's generation before acting.
// - `pause-helper.lock`: held by the running crash helper, so at most one runs.

/// One process the pause stopped, or was about to stop.
public struct PausedProcess: Codable, Sendable, Equatable, Hashable {
    public enum Role: String, Codable, Sendable {
        /// A terminal agent's shell: stopped first and resumed last.
        case shell
        /// The agent process itself.
        case leader
        /// Anything below the leader.
        case member
    }

    public enum State: String, Codable, Sendable {
        /// Recorded before its SIGSTOP was sent; whether it arrived is unknown (a crash mid-batch). Recovery resumes it
        /// only if it is stopped now.
        case pending
        /// SIGSTOP was delivered to exactly this process. Recovery resumes it.
        case stopped
    }

    public var pid: Int32
    /// Kernel start time in microseconds since 1970.
    public var startTime: Int64
    public var role: Role
    public var bootID: String
    public var state: State
    /// Ancestors above it in the process table when recorded. Resuming goes deepest first, so children resume before
    /// their parents and a terminal agent's shell resumes last.
    public var depth: Int

    public init(pid: Int32, startTime: Int64, role: Role, bootID: String, state: State = .stopped, depth: Int = 0) {
        self.pid = pid
        self.startTime = startTime
        self.role = role
        self.bootID = bootID
        self.state = state
        self.depth = depth
    }

    public var identity: ProcessIdentity {
        ProcessIdentity(pid: self.pid, startTime: self.startTime)
    }

    enum CodingKeys: String, CodingKey {
        case pid
        case startTime
        case role
        case bootID = "bootId"
        case state
        case depth
    }
}

public struct PauseJournal: Codable, Sendable, Equatable {
    public static let currentVersion = 2
    public static let maximumProcesses = 20000

    public var version: Int
    /// Identifies this pause. Every owner record, helper acknowledgement and conditional clear names it.
    public var generation: String
    public var bootID: String
    /// Wall-clock start, for display.
    public var since: Date
    /// Wall-clock end of a timed pause, for display only. The deadline itself is `deadlineBootSeconds`.
    public var resumesAt: Date?
    /// `BootClock.seconds()` when the pause began.
    public var startedBootSeconds: Double
    /// Nil for an untimed pause.
    public var durationSeconds: Double?
    /// The number of agent trees frozen.
    public var agentCount: Int
    public var processes: [PausedProcess]

    public init(
        generation: String = UUID().uuidString,
        bootID: String,
        since: Date,
        resumesAt: Date?,
        startedBootSeconds: Double = 0,
        durationSeconds: Double? = nil,
        agentCount: Int,
        processes: [PausedProcess],
        version: Int = PauseJournal.currentVersion)
    {
        self.version = version
        self.generation = generation
        self.bootID = bootID
        self.since = since
        self.resumesAt = resumesAt
        self.startedBootSeconds = startedBootSeconds
        self.durationSeconds = durationSeconds
        self.agentCount = agentCount
        self.processes = processes
    }

    /// When a timed pause ends, on the boot clock. Immune to wall-clock changes.
    public var deadlineBootSeconds: Double? {
        self.durationSeconds.map { self.startedBootSeconds + $0 }
    }

    /// Semantic checks applied to every journal read, on top of decoding.
    public var isValid: Bool {
        guard self.version == Self.currentVersion, !self.generation.isEmpty, self.generation.count <= 64,
              !self.bootID.isEmpty, self.bootID.count <= 64, self.agentCount >= 0,
              self.startedBootSeconds.isFinite, self.startedBootSeconds >= 0,
              self.processes.count <= Self.maximumProcesses
        else { return false }
        if let duration = self.durationSeconds, !(duration.isFinite && duration > 0) { return false }
        var seen = Set<ProcessIdentity>()
        for process in self.processes {
            guard process.pid > 1, process.startTime > 0, process.bootID == self.bootID, process.depth >= 0,
                  seen.insert(process.identity).inserted
            else { return false }
        }
        return true
    }

    enum CodingKeys: String, CodingKey {
        case version
        case generation
        case bootID = "bootId"
        case since
        case resumesAt
        case startedBootSeconds
        case durationSeconds
        case agentCount
        case processes
    }
}

/// The Token Bar process that owns a pause generation. A new Token Bar takes over by rewriting it.
public struct PauseOwnerRecord: Codable, Sendable, Equatable {
    public var pid: Int32
    public var startTime: Int64
    public var generation: String
    /// Set by a deliberate quit that chose "Keep Paused": the helper stands down instead of resuming.
    public var keepPaused: Bool

    public init(pid: Int32, startTime: Int64, generation: String, keepPaused: Bool) {
        self.pid = pid
        self.startTime = startTime
        self.generation = generation
        self.keepPaused = keepPaused
    }

    public var identity: ProcessIdentity {
        ProcessIdentity(pid: self.pid, startTime: self.startTime)
    }
}

/// Written by the crash helper once it watches `owner` for `generation`. Pausing waits for it before any SIGSTOP.
public struct PauseHelperAcknowledgement: Codable, Sendable, Equatable {
    public var helperPID: Int32
    public var helperStartTime: Int64
    public var ownerPID: Int32
    public var ownerStartTime: Int64
    public var generation: String

    public init(helper: ProcessIdentity, owner: ProcessIdentity, generation: String) {
        self.helperPID = helper.pid
        self.helperStartTime = helper.startTime
        self.ownerPID = owner.pid
        self.ownerStartTime = owner.startTime
        self.generation = generation
    }

    public var helper: ProcessIdentity { ProcessIdentity(pid: self.helperPID, startTime: self.helperStartTime) }
    public var owner: ProcessIdentity { ProcessIdentity(pid: self.ownerPID, startTime: self.ownerStartTime) }
}

public enum PauseJournalReadResult: Sendable, Equatable {
    case absent
    case journal(PauseJournal)
    /// The journal exists but neither it nor its backup can be read and validated. It is never deleted silently.
    case unreadable
}

public enum PauseJournalError: Error, Equatable {
    case unsafeDirectory
    case writeFailed(Int32)
}

/// A held flock. Released when released explicitly or deallocated.
public final class PauseLock: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    init(fd: Int32) {
        self.fd = fd
    }

    public func release() {
        self.lock.withLock {
            guard self.fd >= 0 else { return }
            flock(self.fd, LOCK_UN)
            close(self.fd)
            self.fd = -1
        }
    }

    deinit {
        self.release()
    }
}

public enum PauseLockResult: Sendable {
    case acquired(PauseLock)
    /// Another process (or another descriptor in this one) holds it.
    case busy
    /// The lock file could not be opened or is not trustworthy.
    case unavailable

    public var lock: PauseLock? {
        if case let .acquired(lock) = self { return lock }
        return nil
    }
}

/// Reads and writes the pause files atomically, relative to a validated directory descriptor, with owner-only
/// permissions. Every read checks type, owner and mode, never follows a symlink and never blocks on a FIFO.
public struct PauseJournalStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `~/Library/Application Support/Best Dock Energy` (``TokenBarProduct/applicationSupportDirectory(home:)``).
    public static func defaultDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        TokenBarProduct.applicationSupportDirectory(home: home)
    }

    static let journalName = "paused.json"
    static let backupName = "paused.backup.json"
    static let ownerName = "paused-owner.json"
    static let acknowledgementName = "pause-helper.json"
    static let transactionLockName = "pause.lock"
    static let helperLockName = "pause-helper.lock"

    public var journalURL: URL { self.directory.appendingPathComponent(Self.journalName) }
    public var backupURL: URL { self.directory.appendingPathComponent(Self.backupName) }
    public var ownerURL: URL { self.directory.appendingPathComponent(Self.ownerName) }
    public var acknowledgementURL: URL { self.directory.appendingPathComponent(Self.acknowledgementName) }
    public var transactionLockURL: URL { self.directory.appendingPathComponent(Self.transactionLockName) }
    public var helperLockURL: URL { self.directory.appendingPathComponent(Self.helperLockName) }

    static let maximumFileSize = 8 * 1024 * 1024

    // MARK: Journal

    /// The journal, its backup when the journal itself is damaged, or `.unreadable`. A missing journal is absent even
    /// if a backup remains (clearing removes the backup first).
    public func readJournal() -> PauseJournalReadResult {
        guard let directory = self.openDirectory(create: false) else {
            return self.directoryExists() ? .unreadable : .absent
        }
        defer { close(directory) }
        switch Self.readFile(Self.journalName, in: directory) {
        case .absent:
            return .absent
        case let .data(data):
            if let journal = Self.decodeJournal(data) { return .journal(journal) }
        case .untrusted, .failed:
            break
        }
        if case let .data(data) = Self.readFile(Self.backupName, in: directory),
           let journal = Self.decodeJournal(data)
        {
            return .journal(journal)
        }
        return .unreadable
    }

    /// Writes the journal, then its backup. Call while holding the transaction lock.
    public func writeJournal(_ journal: PauseJournal) throws {
        let directory = try self.openDirectoryOrThrow()
        defer { close(directory) }
        let data = try Self.encoder.encode(journal)
        try Self.writeAtomically(data, name: Self.journalName, in: directory)
        try Self.writeAtomically(data, name: Self.backupName, in: directory)
    }

    /// Removes the journal and everything bound to it: backup first, so a crash part-way leaves the journal itself.
    /// Call while holding the transaction lock, after checking the generation.
    public func clear() {
        guard let directory = self.openDirectory(create: false) else { return }
        defer { close(directory) }
        for name in [Self.backupName, Self.journalName, Self.ownerName, Self.acknowledgementName] {
            unlinkat(directory, name, 0)
        }
        fsync(directory)
    }

    // MARK: Owner and acknowledgement

    public func readOwner() -> PauseOwnerRecord? {
        self.read(PauseOwnerRecord.self, name: Self.ownerName)
    }

    public func writeOwner(_ owner: PauseOwnerRecord) throws {
        try self.write(owner, name: Self.ownerName)
    }

    public func readAcknowledgement() -> PauseHelperAcknowledgement? {
        self.read(PauseHelperAcknowledgement.self, name: Self.acknowledgementName)
    }

    public func writeAcknowledgement(_ acknowledgement: PauseHelperAcknowledgement) throws {
        try self.write(acknowledgement, name: Self.acknowledgementName)
    }

    private func read<Value: Decodable>(_ type: Value.Type, name: String) -> Value? {
        guard let directory = self.openDirectory(create: false) else { return nil }
        defer { close(directory) }
        guard case let .data(data) = Self.readFile(name, in: directory) else { return nil }
        return try? Self.decoder.decode(type, from: data)
    }

    private func write(_ value: some Encodable, name: String) throws {
        let directory = try self.openDirectoryOrThrow()
        defer { close(directory) }
        try Self.writeAtomically(Self.encoder.encode(value), name: name, in: directory)
    }

    // MARK: Locks

    /// Takes the transaction lock, waiting up to `timeout` seconds.
    public func lockTransaction(timeout: TimeInterval) -> PauseLockResult {
        self.lock(Self.transactionLockName, timeout: timeout)
    }

    /// Takes the helper lock without waiting.
    public func lockHelper() -> PauseLockResult {
        self.lock(Self.helperLockName, timeout: 0)
    }

    /// True when a crash helper currently holds the helper lock; nil when that cannot be determined.
    public func isHelperRunning() -> Bool? {
        switch self.lockHelper() {
        case let .acquired(lock):
            lock.release()
            return false
        case .busy:
            return true
        case .unavailable:
            return nil
        }
    }

    private func lock(_ name: String, timeout: TimeInterval) -> PauseLockResult {
        guard let directory = self.openDirectory(create: true) else { return .unavailable }
        defer { close(directory) }
        let fd = openat(directory, name, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return .unavailable }
        guard Self.isTrustedFile(fd) else {
            close(fd)
            return .unavailable
        }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return .acquired(PauseLock(fd: fd)) }
            guard errno == EWOULDBLOCK || errno == EINTR else {
                close(fd)
                return .unavailable
            }
            guard Date() < deadline else {
                close(fd)
                return .busy
            }
            usleep(20000)
        }
    }

    // MARK: Directory

    /// Creates the folder (0700) if needed and checks it is a real folder owned by this user, tightening its mode.
    public func prepareDirectory() throws {
        let fd = try self.openDirectoryOrThrow()
        close(fd)
    }

    private func directoryExists() -> Bool {
        var info = stat()
        return lstat(self.directory.path, &info) == 0
    }

    private func openDirectoryOrThrow() throws -> Int32 {
        guard let fd = self.openDirectory(create: true) else { throw PauseJournalError.unsafeDirectory }
        return fd
    }

    /// A descriptor for the folder, or nil when it is missing (and `create` is false) or not trustworthy.
    private func openDirectory(create: Bool) -> Int32? {
        let path = self.directory.path
        if create {
            if mkdir(path, 0o700) != 0, errno == ENOENT {
                try? FileManager.default.createDirectory(
                    at: self.directory.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                mkdir(path, 0o700)
            }
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            close(fd)
            return nil
        }
        if info.st_mode & 0o077 != 0, fchmod(fd, 0o700) != 0 {
            close(fd)
            return nil
        }
        return fd
    }

    // MARK: Files

    enum FileRead: Equatable {
        case absent
        /// Not a regular file owned by this user with owner-only permissions.
        case untrusted
        case failed
        case data(Data)
    }

    static func isTrustedFile(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == getuid()
            && info.st_mode & 0o077 == 0 && info.st_nlink == 1
    }

    static func readFile(_ name: String, in directory: Int32) -> FileRead {
        let fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            switch errno {
            case ENOENT: return .absent
            case ELOOP: return .untrusted
            default: return .failed
            }
        }
        defer { close(fd) }
        var info = stat()
        guard Self.isTrustedFile(fd), fstat(fd, &info) == 0, info.st_size <= Self.maximumFileSize else {
            return .untrusted
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                return .failed
            }
            if count == 0 { break }
            data.append(buffer, count: count)
            if data.count > Self.maximumFileSize { return .untrusted }
        }
        return .data(data)
    }

    static func decodeJournal(_ data: Data) -> PauseJournal? {
        guard let journal = try? Self.decoder.decode(PauseJournal.self, from: data), journal.isValid else {
            return nil
        }
        return journal
    }

    /// Writes to a temporary file (0600) in the folder, flushes it, renames it over the target and flushes the folder.
    static func writeAtomically(_ data: Data, name: String, in directory: Int32) throws {
        let temporary = ".\(name).\(getpid()).\(UUID().uuidString)"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw PauseJournalError.writeFailed(errno) }
        var failure: Int32 = 0
        if fchmod(fd, 0o600) != 0 { failure = errno }
        if failure == 0 {
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        failure = errno
                        return
                    }
                    offset += written
                }
            }
        }
        if failure == 0, fsync(fd) != 0 { failure = errno }
        close(fd)
        if failure == 0, renameat(directory, temporary, directory, name) != 0 { failure = errno }
        if failure != 0 {
            unlinkat(directory, temporary, 0)
            throw PauseJournalError.writeFailed(failure)
        }
        fsync(directory)
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
