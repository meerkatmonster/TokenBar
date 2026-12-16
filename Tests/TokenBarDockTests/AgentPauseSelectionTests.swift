import Darwin
import Foundation
import Testing
@testable import TokenBarDock
import TokenBarPauseKit

struct AgentPauseSelectionTests {
    @Test
    func `only verified chat and terminal agents are selected`() {
        let fixture = OrcaFixture.make()
        let trees = fixture.trees()
        let ids = ["201-\(1_700_000_000_000_000 + 201)", "302-\(1_700_000_000_000_000 + 302)"]
        #expect(trees.map(\.id).sorted() == ids)

        let chat = try! #require(trees.first { $0.leader.leader.pid == 201 })
        #expect(chat.leader.kind == .claude)
        #expect(!chat.leader.isTerminal)
        #expect(chat.leader.shell == nil)
        // Orca's watcher (202) and another user's process (206, 207) are left out; the rest is breadth-first.
        #expect(chat.members.map(\.process.pid) == [201, 203, 204, 205])
        #expect(chat.members.map(\.role) == [.leader, .member, .member, .member])

        let terminal = try! #require(trees.first { $0.leader.leader.pid == 302 })
        #expect(terminal.leader.kind == .codex)
        #expect(terminal.leader.isTerminal)
        // The shell comes first, so it is stopped first and resumed last. Login is never included.
        #expect(terminal.members.map(\.process.pid) == [301, 302, 303])
        #expect(terminal.members.map(\.role) == [.shell, .leader, .member])
    }

    @Test
    func `processes that must never be paused are never selected`() {
        let fixture = OrcaFixture.make()
        let selected = Set(fixture.trees().flatMap(\.members).map(\.process.pid))
        // launchd, Orca and its helpers, caffeinate, the launcher and watcher, the idle terminal's login, zsh and
        // editor, the unsigned look-alike, the record mismatch, the non-Orca claude, and root-owned processes.
        for pid: Int32 in [1, 100, 101, 102, 200, 202, 206, 207, 300, 400, 401, 402, 500, 501, 600, 601, 700, 701] {
            #expect(!selected.contains(pid), "pid \(pid) must not be selected")
        }
    }

    @Test
    func `terminal agents can be left out`() {
        let fixture = OrcaFixture.make()
        let snapshot = AgentProcessSnapshot(fixture.table.processes() ?? [])
        let leaders = fixture.finder(includeTerminalAgents: false).leaders(in: snapshot, inspector: fixture.table)
        #expect(leaders.map(\.leader.pid) == [201])
    }

    @Test
    func `a chat leader needs a live record, an Orca parent and the record's owner above it`() {
        // The record is from another boot.
        var fixture = OrcaFixture.make()
        fixture.records = fixture.records.map { var record = $0; record.bootID = "other-boot"; return record }
        #expect(fixture.trees().map(\.leader.leader.pid) == [302])

        // The parent is not signed by Orca.
        fixture = OrcaFixture.make()
        fixture.trusted[200] = nil
        #expect(fixture.trees().map(\.leader.leader.pid) == [302])

        // The owner is not the Orca app (the terminal agent only needs an Orca-signed host).
        fixture = OrcaFixture.make()
        fixture.trusted[100] = [OrcaFixture.orcaTeamRequirement]
        #expect(fixture.trees().map(\.leader.leader.pid) == [302])

        // Without a boot ID nothing is trusted.
        fixture = OrcaFixture.make()
        let snapshot = AgentProcessSnapshot(fixture.table.processes() ?? [])
        var finder = fixture.finder()
        finder.bootID = { nil }
        #expect(finder.leaders(in: snapshot, inspector: fixture.table).isEmpty)

        // The runtime's signature is from the wrong team.
        fixture = OrcaFixture.make()
        fixture.trusted[201] = [OrcaFixture.codexRequirement]
        #expect(fixture.trees().map(\.leader.leader.pid) == [302])
    }

    @Test
    func `a terminal agent needs a system shell under login under Orca`() {
        var fixture = OrcaFixture.make()
        fixture.trusted[300] = nil
        #expect(fixture.trees().map(\.leader.leader.pid) == [201])

        fixture = OrcaFixture.make()
        fixture.table.add(301, parent: 300, path: "/opt/homebrew/bin/fish")
        #expect(fixture.trees().map(\.leader.leader.pid) == [201])
    }

    @Test
    func `a tree that contains Token Bar itself is skipped whole`() {
        let fixture = OrcaFixture.make()
        fixture.table.add(800, parent: 204, path: "/Applications/Best Dock Energy.app/Contents/MacOS/CodexBar")
        let trees = fixture.trees(selfPID: 800)
        #expect(trees.map(\.leader.leader.pid) == [302])
    }

    @Test
    func `an agent started inside another agent's tree belongs to the outer tree`() {
        var fixture = OrcaFixture.make()
        // A verified chat leader whose launcher sits inside the first agent's tool shell.
        fixture.table.add(211, parent: 203, path: "/usr/libexec/fixture-launcher")
        let nested = fixture.table.add(212, parent: 211, path: "\(OrcaFixture.runtimes)/claude/9.9.9/claude")
        fixture.trust(211, [OrcaFixture.orcaTeamRequirement])
        fixture.trust(212, [OrcaFixture.claudeRequirement])
        let owner = try! #require(fixture.table.process(100))
        fixture.records.append(OrcaProviderRecord(
            bootID: OrcaFixture.bootID,
            owner: owner.identity,
            leader: nested.identity,
            leaderParent: 211))
        let snapshot = AgentProcessSnapshot(fixture.table.processes() ?? [])
        #expect(fixture.finder().leaders(in: snapshot, inspector: fixture.table).map(\.leader.pid).contains(212))
        let trees = fixture.trees()
        #expect(trees.map(\.leader.leader.pid).sorted() == [201, 302])
        #expect(trees.first { $0.leader.leader.pid == 201 }?.members.map(\.process.pid).contains(212) == true)
    }

    @Test
    func `runtime paths must sit inside the runtime folder`() {
        let allowlist = OrcaFixture.allowlist
        #expect(allowlist.runtime(forExecutable: "\(OrcaFixture.runtimes)/claude/1/claude")?.kind == .claude)
        #expect(allowlist.runtime(forExecutable: "\(OrcaFixture.runtimes)/codex/1/bin/codex")?.kind == .codex)
        #expect(allowlist.runtime(forExecutable: "\(OrcaFixture.runtimes)/agy/1/agy") == nil)
        #expect(allowlist.runtime(forExecutable: "\(OrcaFixture.runtimes)/claude/../../evil/claude") == nil)
        #expect(allowlist.runtime(forExecutable: "/usr/local/bin/claude") == nil)
        #expect(allowlist.runtime(forExecutable: "\(OrcaFixture.runtimes)claude/1/claude") == nil)
    }

    @Test
    func `provider records decode only the fields the allowlist needs`() throws {
        let json = """
        {"version":1,"nonce":"n","hostname":"h","statePath":"/x","bootId":"boot-a",
         "owner":{"pid":672,"ppid":1,"pgid":672,"startedAt":"microsecond:1795893368:299020"},
         "leader":{"pid":98581,"ppid":98580,"pgid":98581,"startedAt":"microsecond:1795974839:000549"},
         "watcher":{"pid":98582,"ppid":98581,"pgid":98582,"startedAt":"microsecond:1795974839:961705"},
         "pgid":98581}
        """
        let record = try #require(OrcaProviderRecord.decode(Data(json.utf8)))
        #expect(record.bootID == "boot-a")
        #expect(record.owner == ProcessIdentity(pid: 672, startTime: 1_795_893_368_299_020))
        #expect(record.leader == ProcessIdentity(pid: 98581, startTime: 1_795_974_839_000_549))
        #expect(record.leaderParent == 98580)

        #expect(OrcaProviderRecord.startTime("second:1795893368") == nil)
        #expect(OrcaProviderRecord.startTime("microsecond:1795893368:1000000") == nil)
        #expect(OrcaProviderRecord.startTime("microsecond:-5:1") == nil)
        #expect(OrcaProviderRecord.decode(Data(#"{"bootId":"b","owner":{"pid":1}}"#.utf8)) == nil)
        #expect(OrcaProviderRecord.decode(Data("not json".utf8)) == nil)
    }

    @Test
    func `provider records from disk are filtered by boot`() throws {
        let directory = pauseTestDirectory("records")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func record(_ boot: String, pid: Int) -> Data {
            Data("""
            {"bootId":"\(boot)","owner":{"pid":10,"startedAt":"microsecond:1:2"},
             "leader":{"pid":\(pid),"ppid":11,"startedAt":"microsecond:3:4"}}
            """.utf8)
        }
        try record("now", pid: 20).write(to: directory.appendingPathComponent("a.json"))
        try record("before", pid: 21).write(to: directory.appendingPathComponent("b.json"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("c.json"))
        try record("now", pid: 22).write(to: directory.appendingPathComponent("d.txt"))
        let records = OrcaProviderRecord.load(from: directory, bootID: "now")
        #expect(records.map(\.leader.pid) == [20])
        #expect(OrcaProviderRecord.load(from: directory, bootID: nil).isEmpty)
    }

    @Test
    func `the app bundle prefix comes from the executable path`() {
        #expect(OrcaAgentLeaderFinder.appBundlePrefix(OrcaFixture.orcaApp) == "/Applications/Orca.app/")
        #expect(OrcaAgentLeaderFinder.appBundlePrefix(OrcaFixture.orcaHelper) == "/Applications/Orca.app/")
        #expect(OrcaAgentLeaderFinder.appBundlePrefix("/usr/bin/login") == nil)
        #expect(OrcaAgentLeaderFinder.appBundlePrefix(nil) == nil)
    }

    @Test
    func `the developer ID requirement pins the team`() {
        let text = AgentCodeRequirement.developerID(team: "ABCDE12345", identifier: "com.example.app").text
        #expect(text.hasPrefix("identifier \"com.example.app\" and anchor apple generic"))
        #expect(text.hasSuffix("certificate leaf[subject.OU] = \"ABCDE12345\""))
        #expect(AgentCodeRequirement.apple.text == "anchor apple")
    }

    @Test
    func `the pause guard protects launchd, Token Bar and its ancestors`() {
        let snapshot = AgentProcessSnapshot([
            KernelProcess(pid: 50, ppid: 1, uid: getuid(), startTime: 1, name: "a"),
            KernelProcess(pid: 60, ppid: 50, uid: getuid(), startTime: 1, name: "b"),
            KernelProcess(pid: 70, ppid: 60, uid: getuid(), startTime: 1, name: "me"),
            KernelProcess(pid: 80, ppid: 1, uid: getuid(), startTime: 1, name: "other"),
        ])
        let limits = AgentPauseGuard.current(snapshot: snapshot, selfPID: 70)
        #expect(limits.protected.isSuperset(of: [0, 1, 50, 60, 70]))
        #expect(limits.allows(KernelProcess(pid: 80, ppid: 1, uid: getuid(), startTime: 1, name: "other")))
        #expect(!limits.allows(KernelProcess(pid: 80, ppid: 1, uid: getuid() &+ 1, startTime: 1, name: "other")))
        #expect(!limits.allows(KernelProcess(pid: 81, ppid: 1, uid: getuid(), realUID: 0, startTime: 1, name: "x")))
    }
}

struct AgentPauseSelectionStateTests {
    @Test
    func `a terminal agent's shell is selected only while the agent is in the foreground`() {
        let fixture = OrcaFixture.make()
        #expect(fixture.trees().first { $0.leader.isTerminal }?.leader.shell?.pid == 301)
        // The user moved the agent to the background: its shell now runs other work.
        fixture.table.add(301, parent: 300, path: "/bin/zsh", foregroundGroup: 999)
        fixture.table.add(
            302,
            parent: 301,
            path: "\(OrcaFixture.runtimes)/codex/1.0.0/bin/codex",
            foregroundGroup: 999)
        let terminal = fixture.trees().first { $0.leader.isTerminal }
        #expect(terminal?.leader.shell == nil)
        #expect(terminal?.members.map(\.process.pid) == [302, 303])
        #expect(terminal?.members.first?.parent == fixture.table.process(301)?.identity)
    }

    @Test
    func `already-stopped agents and processes are never selected`() {
        let fixture = OrcaFixture.make()
        fixture.table.setStopped(302, true)
        fixture.table.setStopped(204, true)
        let trees = fixture.trees()
        #expect(trees.map(\.leader.leader.pid) == [201])
        // The stopped build is left out, but its running child is still part of the tree.
        #expect(trees.first?.members.map(\.process.pid) == [201, 203, 205])
    }

    @Test
    func `members carry their parent and depth for the stop-time checks`() throws {
        let fixture = OrcaFixture.make()
        let chat = try #require(fixture.trees().first { $0.leader.leader.pid == 201 })
        #expect(chat.members.map(\.depth) == [2, 3, 4, 5])
        #expect(chat.members.map { $0.parent?.pid } == [200, 201, 203, 204])
    }
}
