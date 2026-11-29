import Darwin
import Foundation

// MARK: - Pause journal

// The pause journal is written before the first SIGSTOP and cleared after a full resume. While it exists, agents may be
// frozen: Token Bar shows PAUSED from it at launch, and the crash helper resumes from it if Token Bar dies.
//
// Files, all in `~/Library/Application Support/Token Bar` (folder 0700, files 0600):
// - `paused.json`: the journal.
// - `paused-owner.json`: which Token Bar process owns the journal, and whether it quit choosing "Keep Paused".
// - `pause-helper.lock`: held (flock) by the running crash helper, so at most one runs.

/// One process the pause stopped (or was about to stop).
public struct PausedProcess: Codable, Sendable, Equatable, Hashable {
    public enum Role: String, Codable, Sendable {
        /// A terminal agent's shell: stopped first and resumed last.
        case shell
        /// The agent process itself.
        case leader
        /// Anything below the leader.
        case member
    }

    public var pid: Int32
    /// Kernel start time in microseconds since 1970.
    public var startTime: Int64
    public var role: Role
    public var bootID: String

    public init(pid: Int32, startTime: Int64, role: Role, bootID: String) {
        self.pid = pid
        self.startTime = startTime
        self.role = role
        self.bootID = bootID
    }

    public var identity: ProcessIdentity {
        ProcessIdentity(pid: self.pid, startTime: self.startTime)
    }

    enum CodingKeys: String, CodingKey {
        case pid
        case startTime
        case role
        case bootID = "bootId"
    }
}

public struct PauseJournal: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    public var bootID: String
    public var since: Date
    /// Nil for an untimed pause.
    public var resumesAt: Date?
    /// The number of agent trees frozen.
    public var agentCount: Int
    /// In the order they were stopped (top-down). Resuming walks it backwards, so children resume before parents and a
    /// terminal agent's shell resumes last.
    public var processes: [PausedProcess]

    public init(
        bootID: String,
        since: Date,
        resumesAt: Date?,
        agentCount: Int,
        processes: [PausedProcess],
        version: Int = PauseJournal.currentVersion)
    {
        self.version = version
        self.bootID = bootID
        self.since = since
        self.resumesAt = resumesAt
        self.agentCount = agentCount
        self.processes = processes
    }

    enum CodingKeys: String, CodingKey {
        case version
        case bootID = "bootId"
        case since
        case resumesAt
        case agentCount
        case processes
    }
}

/// The Token Bar process that owns the journal. A new Token Bar takes over by rewriting it.
public struct PauseOwnerRecord: Codable, Sendable, Equatable {
    public var pid: Int32
    public var startTime: Int64
    /// Set by a deliberate quit that chose "Keep Paused": the helper stands down instead of resuming.
    public var keepPaused: Bool

    public init(pid: Int32, startTime: Int64, keepPaused: Bool) {
        self.pid = pid
        self.startTime = startTime
        self.keepPaused = keepPaused
    }

    public var identity: ProcessIdentity {
        ProcessIdentity(pid: self.pid, startTime: self.startTime)
    }
}

public enum PauseJournalReadResult: Sendable, Equatable {
    case absent
    case journal(PauseJournal)
    /// The file exists but cannot be read or decoded. It is never deleted silently.
    case unreadable
}

public enum PauseJournalError: Error, Equatable {
    case unsafeDirectory
    case writeFailed(Int32)
}

/// Reads and writes the journal files atomically with owner-only permissions.
public struct PauseJournalStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `~/Library/Application Support/Token Bar`.
    public static func defaultDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/Token Bar", isDirectory: true)
    }

    public var journalURL: URL { self.directory.appendingPathComponent("paused.json") }
    public var ownerURL: URL { self.directory.appendingPathComponent("paused-owner.json") }
    public var helperLockURL: URL { self.directory.appendingPathComponent("pause-helper.lock") }

    static let maximumFileSize = 4 * 1024 * 1024

    // MARK: Journal

    public func readJournal() -> PauseJournalReadResult {
        switch Self.readFile(self.journalURL) {
        case .absent: return .absent
        case .unreadable: return .unreadable
        case let .data(data):
            guard let journal = try? Self.decoder.decode(PauseJournal.self, from: data),
                  journal.version == PauseJournal.currentVersion
            else { return .unreadable }
            return .journal(journal)
        }
    }

    public func writeJournal(_ journal: PauseJournal) throws {
        try self.prepareDirectory()
        try Self.writeAtomically(Self.encoder.encode(journal), to: self.journalURL)
    }

    /// Removes the journal and the owner record. Missing files are fine.
    public func clear() {
        unlink(self.journalURL.path)
        unlink(self.ownerURL.path)
    }

    /// Moves an unreadable journal aside so a fresh pause can start, keeping it for inspection.
    public func setAsideUnreadableJournal(now: Date = Date()) {
        let aside = self.directory.appendingPathComponent("paused.unreadable-\(Int(now.timeIntervalSince1970)).json")
        rename(self.journalURL.path, aside.path)
        unlink(self.ownerURL.path)
    }

    // MARK: Owner

    public func readOwner() -> PauseOwnerRecord? {
        guard case let .data(data) = Self.readFile(self.ownerURL) else { return nil }
        return try? Self.decoder.decode(PauseOwnerRecord.self, from: data)
    }

    public func writeOwner(_ owner: PauseOwnerRecord) throws {
        try self.prepareDirectory()
        try Self.writeAtomically(Self.encoder.encode(owner), to: self.ownerURL)
    }

    // MARK: Helper lock

    public enum HelperLock: Sendable, Equatable {
        /// This process now holds the lock through the open descriptor; it lasts until the descriptor closes.
        case acquired(Int32)
        /// Another process holds it: a helper is running.
        case heldElsewhere
        /// The lock file could not be opened.
        case unavailable
    }

    /// Opens (creating if needed) the helper lock file and tries to take an exclusive lock without waiting.
    public func lockHelper() -> HelperLock {
        guard (try? self.prepareDirectory()) != nil else { return .unavailable }
        let fd = open(self.helperLockURL.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return .unavailable }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let error = errno
            close(fd)
            return error == EWOULDBLOCK ? .heldElsewhere : .unavailable
        }
        return .acquired(fd)
    }

    /// True when a crash helper currently holds the lock.
    public func isHelperRunning() -> Bool {
        switch self.lockHelper() {
        case let .acquired(fd):
            flock(fd, LOCK_UN)
            close(fd)
            return false
        case .heldElsewhere:
            return true
        case .unavailable:
            return false
        }
    }

    // MARK: Files

    /// Creates the folder with 0700, or tightens an existing one to 0700. Refuses a symlink or a folder owned by
    /// someone else.
    public func prepareDirectory() throws {
        let path = self.directory.path
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            let parent = self.directory.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw PauseJournalError.writeFailed(errno) }
        }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw PauseJournalError.unsafeDirectory
        }
        if info.st_mode & 0o777 != 0o700 {
            guard chmod(path, 0o700) == 0 else { throw PauseJournalError.writeFailed(errno) }
        }
    }

    enum FileRead {
        case absent
        case unreadable
        case data(Data)
    }

    static func readFile(_ url: URL) -> FileRead {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return errno == ENOENT || errno == ENOTDIR ? .absent : .unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= Self.maximumFileSize
        else { return .unreadable }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                return .unreadable
            }
            if count == 0 { break }
            data.append(buffer, count: count)
            if data.count > Self.maximumFileSize { return .unreadable }
        }
        return .data(data)
    }

    /// Writes to a temporary file (0600) in the same folder, flushes it, then renames it over the target.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw PauseJournalError.writeFailed(errno) }
        var failure: Int32 = 0
        if fchmod(fd, 0o600) != 0 { failure = errno }
        if failure == 0 {
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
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
        if failure == 0, rename(temporary.path, url.path) != 0 { failure = errno }
        if failure != 0 {
            unlink(temporary.path)
            throw PauseJournalError.writeFailed(failure)
        }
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
