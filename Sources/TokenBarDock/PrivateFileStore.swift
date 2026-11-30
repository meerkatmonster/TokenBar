import Foundation

// MARK: - Owner-only files

/// The hardened file handling Token Bar's history files share: a read that trusts nothing about the file, permission
/// repair at launch, an atomic owner-only write, and deletion. Used by ``CapacityRecorder`` and
/// ``AgentActivityRecorder``.
enum PrivateFileStore {
    enum Item: String, Sendable {
        case folder
        case file
    }

    /// What ``protect(at:)`` did to one item.
    enum Protection: Equatable, Sendable {
        /// Narrowed to 0700 (folder) or 0600 (file) from `previousMode`.
        case narrowed(Item, previousMode: mode_t)
        case failed(Item, errno: Int32)
    }

    /// The file's bytes, or nil unless it is a regular file owned by this user and at most `maximumSize` bytes.
    static func read(from url: URL, maximumSize: Int) -> Data? {
        // O_NOFOLLOW: a symbolic link in place of the file is refused rather than followed. O_NONBLOCK: a named
        // pipe or device in its place opens at once instead of waiting for a writer, and is then refused below.
        // This runs at launch on the main actor, so it must never wait. Reading a regular file ignores the flag.
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == getuid(),
              status.st_size <= Int64(maximumSize),
              let data = try? handle.read(upToCount: maximumSize + 1),
              data.count <= maximumSize
        else { return nil }
        return data
    }

    static func itemExists(at url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0
    }

    /// Narrows an existing folder to 0700 and file to 0600, the modes every write leaves, so wider modes left by an
    /// earlier build do not survive until the next write. Only items owned by this user are changed; a symbolic
    /// link in the file's place is left alone (reading refuses it, and the next write replaces it).
    static func protect(at url: URL) -> [Protection] {
        var results: [Protection] = []
        let directory = url.deletingLastPathComponent()
        var folder = stat()
        if stat(directory.path, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR, folder.st_uid == getuid() {
            let mode = folder.st_mode & 0o7777
            if mode != 0o700 {
                results.append(chmod(directory.path, 0o700) == 0
                    ? .narrowed(.folder, previousMode: mode)
                    : .failed(.folder, errno: errno))
            }
        }

        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return results }
        defer { close(descriptor) }
        var file = stat()
        if fstat(descriptor, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_uid == getuid() {
            let mode = file.st_mode & 0o7777
            if mode != 0o600 {
                results.append(fchmod(descriptor, 0o600) == 0
                    ? .narrowed(.file, previousMode: mode)
                    : .failed(.file, errno: errno))
            }
        }
        return results
    }

    /// Writes `data` readable by its owner only: the folder is 0700 and the file 0600, including when either
    /// already existed with wider permissions. Returns the step that failed and its `errno`, or nil.
    static func write(_ data: Data, to url: URL) -> CapacitySaveFailure? {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            return CapacitySaveFailure(step: .createFolder, errno: self.posixCode(of: error))
        }
        guard chmod(directory.path, 0o700) == 0 else {
            return CapacitySaveFailure(step: .protectFolder, errno: errno)
        }

        // Write a new 0600 file beside the old one and rename it into place: the replacement is atomic and
        // the file is never readable by others, not even briefly.
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            return CapacitySaveFailure(step: .createTemporary, errno: errno)
        }
        var failure: CapacitySaveFailure? = data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    return CapacitySaveFailure(step: .writeTemporary, errno: code)
                }
                guard count > 0 else { return CapacitySaveFailure(step: .writeTemporary, errno: EIO) }
                offset += count
            }
            return nil
        }
        if failure == nil, fchmod(descriptor, 0o600) != 0 {
            failure = CapacitySaveFailure(step: .protectFile, errno: errno)
        }
        if failure == nil, fsync(descriptor) != 0 {
            failure = CapacitySaveFailure(step: .syncTemporary, errno: errno)
        }
        close(descriptor)
        if failure == nil, rename(temporary.path, url.path) != 0 {
            failure = CapacitySaveFailure(step: .replaceFile, errno: errno)
        }
        if failure != nil {
            unlink(temporary.path)
        }
        return failure
    }

    /// Deletes the file and any temporary file a failed write left beside it. A symbolic link in the file's place is
    /// removed, never followed. Returns nil when none of them is left (a file that was already missing counts),
    /// otherwise the `errno` of the first deletion or folder listing that failed; every other file is still
    /// attempted.
    static func remove(_ url: URL) -> Int32? {
        var failure: Int32?
        func note(_ code: Int32) {
            if failure == nil, code != ENOENT { failure = code }
        }
        if unlink(url.path) != 0 { note(errno) }
        let directory = url.deletingLastPathComponent()
        let prefix = ".\(url.lastPathComponent)."
        let leftovers: [String]
        do {
            leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            // No folder means no file either; any other listing failure may hide a temporary copy.
            let code = self.isMissingFile(error) ? ENOENT : self.posixCode(of: error)
            note(code == 0 ? EIO : code)
            return failure
        }
        for name in leftovers where name.hasPrefix(prefix) && name.hasSuffix(".tmp") {
            if unlink(directory.appendingPathComponent(name).path) != 0 { note(errno) }
        }
        return failure
    }

    private static func isMissingFile(_ error: any Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError)
            || self.posixCode(of: error) == ENOENT
    }

    static func posixCode(of error: any Error) -> Int32 {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain {
            return Int32(error.code)
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return Int32(underlying.code)
        }
        return 0
    }
}

// MARK: - Writes on SIGTERM

/// The latest unsaved state of every recorder that keeps a history file, written when the process is sent SIGTERM.
///
/// AppKit does not turn SIGTERM into a normal quit, so `applicationWillTerminate` and the recorders' `stop()` never
/// run when the app is killed that way (by `pkill`, `kill`, or a tool restarting the app). Each recorder registers its
/// newest state here; the handler writes them all, then lets SIGTERM end the process exactly as before.
final class TerminationSaves: @unchecked Sendable {
    struct Pending: Sendable {
        /// The file the write targets, so tests can drain one recorder's entry.
        var url: URL
        /// The recorder's write queue, so the termination write lands after any save already queued.
        var queue: DispatchQueue
        /// Writes the state captured when the entry was registered; returns the failure, or nil.
        var write: @Sendable () -> CapacitySaveFailure?
    }

    static let shared = TerminationSaves()

    private let lock = NSLock()
    private let drainLock = NSLock()
    private var entries: [ObjectIdentifier: Pending] = [:]
    private var signalSource: DispatchSourceSignal?

    func set(_ entry: Pending?, for id: ObjectIdentifier) {
        self.lock.withLock { self.entries[id] = entry }
    }

    private func take(_ id: ObjectIdentifier) -> Pending? {
        self.lock.withLock { self.entries.removeValue(forKey: id) }
    }

    /// Hands every pending entry to `write` once, on its recorder's write queue. Concurrent drains (the SIGTERM
    /// handler and an `exit()` racing it) run one after the other, so the second waits for the first to finish.
    ///
    /// Each entry is taken on that queue, not before: the queue orders it against the recorder's saves and its
    /// clear. A clear that ran first has withdrawn it, so the termination write cannot restore a deleted history; a
    /// save queued earlier has already landed, and the entry taken is at least as new as it.
    func drain(where include: (Pending) -> Bool = { _ in true }, _ write: (Pending) -> Void) {
        self.drainLock.withLock {
            let candidates = self.lock.withLock {
                self.entries.filter { include($0.value) }.map { (id: $0.key, queue: $0.value.queue) }
            }
            for candidate in candidates {
                candidate.queue.sync {
                    if let pending = self.take(candidate.id) {
                        write(pending)
                    }
                }
            }
        }
    }

    /// Writes every pending entry, each after its own queued saves. `url` limits it to one file, for tests.
    /// Returns the failures, for tests: the process is ending, so there is nobody else to tell.
    @discardableResult
    static func saveAll(url: URL? = nil) -> [CapacitySaveFailure] {
        var failures: [CapacitySaveFailure] = []
        self.shared.drain(where: { url == nil || $0.url == url }) { pending in
            if let failure = pending.write() {
                failures.append(failure)
            }
        }
        return failures
    }

    /// Installs the SIGTERM handler once per process; later calls do nothing.
    static func installSignalHandler() {
        self.shared.lock.withLock {
            guard self.shared.signalSource == nil else { return }
            let source = DispatchSource.makeSignalSource(
                signal: SIGTERM,
                queue: DispatchQueue(label: "TokenBarDock.TerminationSaves", qos: .userInitiated))
            source.setEventHandler {
                // Name the sender first: the resend below makes Token Bar the sender in launchd's log.
                TerminationSignalSender.logSender()
                self.saveAll()
                // Restore the default action and resend to the process (not this thread, whose signals
                // Dispatch blocks), so SIGTERM ends it as it would have without this handler.
                signal(SIGTERM, SIG_DFL)
                kill(getpid(), SIGTERM)
            }
            // The source only observes the signal; a handler that only records the sender's pid keeps the default
            // action from ending the process before the source's handler has written. Not SIG_IGN: an ignored
            // signal stays ignored in the CLI processes the app spawns, while a caught one is reset to the default
            // by exec.
            if !TerminationSignalSender.install(for: SIGTERM) {
                signal(SIGTERM) { _ in }
            }
            source.resume()
            // Some system framework may answer SIGTERM with its own `exit()`; this makes that wait for the write.
            atexit { TerminationSaves.saveAll() }
            self.shared.signalSource = source
        }
    }
}
