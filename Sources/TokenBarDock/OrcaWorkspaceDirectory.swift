import Foundation
import os

// MARK: - Workspace names for the pause menu

/// Maps a working directory on this Mac to the Orca workspace it belongs to, from the latest feed snapshot.
///
/// The pause engine finds agents by process, not by Orca session, so it knows only each agent's working directory.
/// The feed knows each workspace's folder. The controller updates this directory with every reading, and the engine
/// asks it, off the main thread, when it builds a pause plan. The longest matching folder wins, so a workspace nested
/// inside another (a worktree under a project folder) gets its own name.
public final class OrcaWorkspaceDirectory: Sendable {
    struct Entry: Equatable {
        var path: String
        var name: String
    }

    private let entries = OSAllocatedUnfairLock<[Entry]>(initialState: [])

    public init() {}

    /// Replaces what is known with the workspaces in `snapshot`. A reading without agents (Orca not running, not
    /// answering, or a changed format) keeps the last known folders, which only ever name workspaces in menus.
    public func update(from snapshot: OrcaAgentsSnapshot) {
        guard snapshot.status == .ready else { return }
        var seen = Set<String>()
        var entries: [Entry] = []
        for agent in snapshot.agents {
            guard let path = agent.workspace.path?.path, seen.insert(path).inserted else { continue }
            let name = agent.workspace.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            entries.append(Entry(path: path, name: name))
        }
        // Longest first, so the first match is the most specific.
        entries.sort { $0.path.utf8.count > $1.path.utf8.count }
        let sorted = entries
        self.entries.withLock { $0 = sorted }
    }

    /// The workspace name for `workingDirectory`, or nil when it lies in no known workspace.
    public func name(forWorkingDirectory workingDirectory: String) -> String? {
        let entries = self.entries.withLock { $0 }
        for candidate in Self.candidates(workingDirectory) {
            if let entry = entries.first(where: { Self.path(candidate, isInside: $0.path) }) {
                return entry.name
            }
        }
        return nil
    }

    /// The directory as given, and without the `/private` prefix the kernel reports for `/tmp`, `/var` and `/etc`.
    static func candidates(_ directory: String) -> [String] {
        var directory = directory
        while directory.count > 1, directory.hasSuffix("/") {
            directory.removeLast()
        }
        for prefix in ["/private/tmp", "/private/var", "/private/etc"]
            where directory == prefix || directory.hasPrefix(prefix + "/")
        {
            return [directory, String(directory.dropFirst("/private".count))]
        }
        return [directory]
    }

    /// True when `path` is `folder` or lies below it, compared by whole components.
    static func path(_ path: String, isInside folder: String) -> Bool {
        path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }
}
