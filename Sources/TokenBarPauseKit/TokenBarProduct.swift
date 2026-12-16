import Darwin
import Foundation

// MARK: - Product identity

/// The fork's public name and the identifiers that follow from it, in one place for the app, the Dock module and the
/// pause helper. The fork was called Token Bar during development; module, type and test names keep that prefix.
/// `Scripts/package_tokenbar.sh` sets the same display name and bundle identifier in the bundle it builds.
public enum TokenBarProduct {
    public static let displayName = "Best Dock Energy"
    public static let bundleIdentifier = "io.github.meerkatmonster.BestDockEnergy"
    /// The `Logger` subsystem and the prefix of dispatch queue labels:
    /// `log show --predicate 'subsystem == "io.github.meerkatmonster.BestDockEnergy"'`.
    public static let logSubsystem = bundleIdentifier
    /// `~/Library/Application Support/<name>` and `~/Library/Logs/<name>`.
    public static let folderName = displayName

    /// The development name's bundle identifier and folder, read once by the rename migration.
    public static let previousBundleIdentifier = "dev.tokenbar.TokenBar"
    public static let previousFolderName = "Token Bar"

    public static func queueLabel(_ suffix: String) -> String {
        "\(self.bundleIdentifier).\(suffix)"
    }

    /// `~/Library/Application Support/Best Dock Energy`: the histories and the pause journal.
    public static func applicationSupportDirectory(
        home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL
    {
        home.appendingPathComponent("Library/Application Support/\(self.folderName)", isDirectory: true)
    }

    /// `~/Library/Logs/Best Dock Energy`.
    public static func logsDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Logs/\(self.folderName)", isDirectory: true)
    }

    static func previousApplicationSupportDirectory(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/\(self.previousFolderName)", isDirectory: true)
    }
}

// MARK: - Application Support migration

/// Moves `~/Library/Application Support/Token Bar` to `~/Library/Application Support/Best Dock Energy` once, so the
/// owner's histories survive the rename.
///
/// It moves the folder only when the new one does not exist (an atomic, exclusive rename, so a folder that appears in
/// between is never overwritten) and refuses while a pause journal (`paused.json`) is present: the old build's crash
/// helper would look for it in the old folder. The old folder must be a real directory owned by this user, never a
/// symbolic link; after the move the folder is narrowed to 0700 and its regular files to 0600, as every write leaves
/// them. Nothing is deleted.
public enum ApplicationSupportRenameMigration {
    public enum Outcome: Equatable, Sendable {
        /// The old folder is now the new one.
        case moved
        /// No old folder: nothing to move.
        case nothingToMove
        /// The new folder already exists; the old one, if any, is left alone.
        case newFolderExists
        /// Agents paused by the old build may still be frozen. Try again at the next launch.
        case pausedJournalPresent
        /// The old path is a symbolic link, not a folder, or not owned by this user.
        case oldFolderUntrusted
        /// The rename failed with this `errno`. Try again at the next launch.
        case failed(errno: Int32)

        /// Whether the migration is settled for good and its marker may be recorded. A refusal that can clear (a
        /// pause journal, a failed rename) is tried again at the next launch.
        public var isFinal: Bool {
            switch self {
            case .moved, .nothingToMove, .newFolderExists, .oldFolderUntrusted: true
            case .pausedJournalPresent, .failed: false
            }
        }
    }

    public static func run(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Outcome {
        let old = TokenBarProduct.previousApplicationSupportDirectory(home: home)
        let new = TokenBarProduct.applicationSupportDirectory(home: home)

        var newStatus = stat()
        if lstat(new.path, &newStatus) == 0 { return .newFolderExists }

        var oldStatus = stat()
        guard lstat(old.path, &oldStatus) == 0 else { return .nothingToMove }
        guard oldStatus.st_mode & S_IFMT == S_IFDIR, oldStatus.st_uid == getuid() else { return .oldFolderUntrusted }

        var journalStatus = stat()
        let journal = old.appendingPathComponent(PauseJournalStore.journalName)
        if lstat(journal.path, &journalStatus) == 0 { return .pausedJournalPresent }

        guard renamex_np(old.path, new.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            return code == EEXIST ? .newFolderExists : .failed(errno: code)
        }
        self.protectContents(of: new)
        return .moved
    }

    /// Narrows the moved folder to 0700 and each regular file directly in it to 0600, without following links.
    static func protectContents(of directory: URL) {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == getuid() else { return }
        if info.st_mode & 0o7777 != 0o700 { _ = fchmod(folder, 0o700) }

        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names {
            let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { continue }
            var fileInfo = stat()
            if fstat(file, &fileInfo) == 0, fileInfo.st_mode & S_IFMT == S_IFREG, fileInfo.st_uid == getuid(),
               fileInfo.st_mode & 0o7777 != 0o600
            {
                _ = fchmod(file, 0o600)
            }
            close(file)
        }
    }
}
