// Moving a repo's harness to another Mac: the old ledger is sealed, a move folder carries the ledger, evidence and
// harness refs, the remote records the move so only one Mac can bring it in. Real git, with a bare repo as the
// remote, a clone per Mac and a storage folder per Mac.
@testable import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct HarnessMoveTests {
    // MARK: The ledger

    @Test func aSealedLedgerTakesOnlyThePersonsImportOfThatMove() async throws {
        let ledger = try Ledger()
        let spec = NodeSpec(id: "wn-1", parent: nil, kind: .leaf, title: "One", intent: "I", acceptanceCriteria: ["a"])
        try await ledger.append([LedgerEvent(node: "wn-1", by: .human("Alice"), kind: .nodeCreated(spec: spec, ticket: "GH-1"))])
        await #expect(throws: (any Error).self) {
            try await ledger.append([LedgerEvent(node: nil, by: .reconciler, kind: .harnessMoveSealed(moveID: "m1", storageRoot: "/a"))])
        }
        try await ledger.append([LedgerEvent(node: nil, by: .human("Alice"), kind: .harnessMoveSealed(moveID: "m1", storageRoot: "/a"))])
        #expect(HarnessMove.blocker(await ledger.workingState()) != nil)

        await #expect(throws: (any Error).self) {
            try await ledger.append([LedgerEvent(node: "wn-1", by: .reconciler, kind: .phaseChanged(to: .building))])
        }
        await #expect(throws: (any Error).self) {
            try await ledger.append([LedgerEvent(node: nil, by: .human("Alice"),
                                                 kind: .harnessMoveImported(moveID: "m2", storageRoot: "/b", harnessID: "h"))])
        }
        await #expect(throws: (any Error).self) {
            try await ledger.append([LedgerEvent(node: nil, by: .reconciler,
                                                 kind: .harnessMoveImported(moveID: "m1", storageRoot: "/b", harnessID: "h"))])
        }
        try await ledger.append([LedgerEvent(node: nil, by: .human("Bob"),
                                             kind: .harnessMoveImported(moveID: "m1", storageRoot: "/b", harnessID: "h"))])
        #expect(HarnessMove.blocker(await ledger.workingState()) == nil)
        try await ledger.append([LedgerEvent(node: "wn-1", by: .reconciler, kind: .phaseChanged(to: .building))])
        await #expect(throws: (any Error).self) {
            try await ledger.append([LedgerEvent(node: nil, by: .human("Bob"),
                                                 kind: .harnessMoveImported(moveID: "m1", storageRoot: "/c", harnessID: "h"))])
        }
        #expect(await ledger.verifyChain().isIntact)
    }

    @Test func recordedPathsUnderEarlierMacsStorageResolveHereAndNothingElseDoes() async throws {
        let ledger = try Ledger()
        func move(_ id: String, from old: String, to new: String) async throws {
            try await ledger.append([LedgerEvent(node: nil, by: .human("A"), kind: .harnessMoveSealed(moveID: id, storageRoot: old))])
            try await ledger.append([LedgerEvent(node: nil, by: .human("A"),
                                                 kind: .harnessMoveImported(moveID: id, storageRoot: new, harnessID: id))])
        }
        #expect(await ledger.workingState().storagePaths.resolve("/a/repos/r-1/artifacts/x.log") == "/a/repos/r-1/artifacts/x.log")
        try await move("m1", from: "/a/repos/r-1/", to: "/b/repos/r-2")
        try await move("m2", from: "/b/repos/r-2", to: "/c/repos/r-3")
        let paths = await ledger.workingState().storagePaths
        #expect(paths.resolve("/a/repos/r-1/artifacts/x.log") == "/c/repos/r-3/artifacts/x.log")
        #expect(paths.resolve("/b/repos/r-2/baseline/check.log") == "/c/repos/r-3/baseline/check.log")
        #expect(paths.resolve("/a/repos/r-10/artifacts/x.log") == "/a/repos/r-10/artifacts/x.log")
        #expect(paths.resolve("/a/repos/r-1/../r-9/secret") == "/a/repos/r-1/../r-9/secret")
        #expect(paths.resolve("/elsewhere/x.log") == "/elsewhere/x.log")
    }

    @Test func oneRepoReachedOverSSHOrHTTPSIsOneRemote() {
        let forms = ["git@github.com:Owner/Repo.git", "ssh://git@github.com/Owner/Repo", "https://github.com/owner/repo.git",
                     "https://github.com/Owner/Repo/"]
        #expect(Set(forms.map(HarnessMove.normalizedRemote)) == ["github.com/owner/repo"])
        #expect(HarnessMove.normalizedRemote("/tmp/x/../origin.git") == "/tmp/origin.git")
        #expect(HarnessMove.normalizedRemote("git@github.com:Owner/Other.git") != "github.com/owner/repo")
    }

    // MARK: Moving

    @Test func aMoveBringsWorkEvidenceAndBranchesToAnotherCloneAndOnlyOnce() async throws {
        let world = try await World()
        defer { world.remove() }
        let old = try await world.mac("old")
        let leaf = try await old.startLeaf("wn-1")
        try await old.git(["update-ref", "refs/agentos/keeping/wn-1", leaf.tip])
        try await old.git(["branch", "agentos/drafts/wn-2", leaf.base])
        let artifact = try old.artifact("check-1.log", "passed\n")
        let spec = NodeSpec(id: "wn-1", parent: nil, kind: .leaf, title: "One", intent: "I", acceptanceCriteria: ["a"])
        try await old.ledger().append([LedgerEvent(node: "wn-1", by: .human("Alice"), kind: .nodeCreated(spec: spec, ticket: "GH-1"))])
        try "{\"tickets\":[]}".write(to: old.storage.appending(path: "tracker.json"), atomically: true, encoding: .utf8)
        try await old.ledger().record(Baseline(commit: leaf.base, passed: true, summary: "passed", seconds: 1,
                                               log: StoredArtifact(path: artifact.path, sha256: "x")))

        let first = try await HarnessMove.export(old.location, to: world.transfer, by: "Alice", storageRoot: old.root)
        #expect(!first.resumed)
        #expect(first.claimedBy == nil)
        #expect(HarnessMove.blocker(try await old.ledger().workingState()) != nil)
        await #expect(throws: (any Error).self) { try await old.ledger().record(Baseline(
            commit: leaf.base, passed: true, summary: "again", seconds: 1, log: nil)) }
        // Run again: the folder is reused; lost: it is written again for the same move.
        let again = try await HarnessMove.export(old.location, to: world.transfer, by: "Alice", storageRoot: old.root)
        #expect(again.resumed && again.moveID == first.moveID && again.folder == first.folder)
        try FileManager.default.removeItem(at: first.folder)
        let rebuilt = try await HarnessMove.export(old.location, to: world.transfer, by: "Alice", storageRoot: old.root)
        #expect(rebuilt.resumed && rebuilt.moveID == first.moveID)

        let new = try await world.mac("new")
        let imported = try await HarnessMove.importFolder(rebuilt.folder, into: new.location, by: "Alice", storageRoot: new.root)
        #expect(!imported.resumed)
        #expect(imported.storage.standardizedFileURL == new.storage.standardizedFileURL)
        for ref in ["refs/heads/agentos/leaf/wn-1", "refs/agentos/keeping/wn-1"] {
            #expect(try await new.revParse(ref) == leaf.tip)
        }
        #expect(try await new.revParse("refs/heads/agentos/drafts/wn-2") == leaf.base)
        let worktree = new.storage.appending(path: "worktrees/wn-1")
        #expect(try await World.git(["symbolic-ref", "HEAD"], in: worktree).trimmed == "refs/heads/agentos/leaf/wn-1")
        #expect(FileManager.default.fileExists(atPath: worktree.appending(path: "wn-1.txt").path))
        // Where the leaf started, as the workspace reads it from the branch's reflog.
        let reflog = try await new.git(["reflog", "show", "--format=%H%x09%gs", "refs/heads/agentos/leaf/wn-1"])
        #expect(reflog.split(separator: "\n").first { $0.contains("\tbranch: Created from ") }?.hasPrefix(leaf.base) == true)
        #expect(try await new.git(["for-each-ref", "refs/agentos/move-in/"]).trimmed.isEmpty)

        let ledger = try await new.ledger()
        let state = await ledger.workingState()
        #expect(await ledger.verifyChain().isIntact)
        #expect(state.nodes["wn-1"] != nil)
        #expect(state.baseline == nil)
        #expect(HarnessMove.blocker(state) == nil)
        guard case .harnessMoveImported(first.moveID, _, let harnessID)? = await ledger.allRecords().last?.event.kind else {
            Issue.record("The last record isn't the import")
            return
        }
        let resolved = state.storagePaths.resolve(artifact.path)
        #expect(resolved.hasPrefix(HarnessMove.realPath(new.storage.path)) || resolved.hasPrefix(new.storage.path))
        #expect(try String(contentsOfFile: resolved, encoding: .utf8) == "passed\n")
        #expect(FileManager.default.fileExists(atPath: new.storage.appending(path: "tracker.json").path))
        #expect(harnessID == RepositoryLease.Holder.stored(in: new.storage).id)
        let record = try #require(try await HarnessMove.readRecord(first.moveID, remote: "origin", in: new.clone))
        #expect(record.0.state == .claimed && record.0.claimedBy == harnessID)

        // Twice on the new Mac: already here. A third Mac, or the old one: refused or told.
        #expect(try await HarnessMove.importFolder(rebuilt.folder, into: new.location, by: "Alice", storageRoot: new.root).resumed)
        let third = try await world.mac("third")
        await #expect(throws: HarnessMove.Refused.self) {
            try await HarnessMove.importFolder(rebuilt.folder, into: third.location, by: "Alice", storageRoot: third.root)
        }
        #expect(!FileManager.default.fileExists(atPath: third.storage.appending(path: "ledger.jsonl").path))
        #expect(try await HarnessMove.export(old.location, to: world.transfer, by: "Alice", storageRoot: old.root)
            .claimedBy == harnessID)
    }

    @Test func uncommittedWorkInAWorkingCopyKeepsTheLedgerUnsealed() async throws {
        let world = try await World()
        defer { world.remove() }
        let old = try await world.mac("old")
        _ = try await old.startLeaf("wn-1")
        try "half done".write(to: old.storage.appending(path: "worktrees/wn-1/wn-1.txt"), atomically: true, encoding: .utf8)
        try await old.ledger().record(Baseline(commit: "c", passed: true, summary: "passed", seconds: 1, log: nil))

        await #expect(throws: HarnessMove.Refused.self) {
            try await HarnessMove.export(old.location, to: world.transfer, by: "Alice", storageRoot: old.root)
        }
        #expect(HarnessMove.blocker(try await old.ledger().workingState()) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: world.transfer.path).isEmpty)
    }

    @Test func aChangedOrAddedFileOrAnotherRepoOrAWorkingHarnessIsRefusedBeforeTheClaim() async throws {
        let world = try await World()
        defer { world.remove() }
        let old = try await world.mac("old")
        _ = try await old.startLeaf("wn-1")
        _ = try old.artifact("check-1.log", "passed\n")
        try "x".write(to: old.storage.appending(path: "artifacts/.DS_Store"), atomically: true, encoding: .utf8)
        try await old.ledger().record(Baseline(commit: "c", passed: true, summary: "passed", seconds: 1, log: nil))
        let exported = try await HarnessMove.export(old.location, to: world.transfer, by: "Alice", storageRoot: old.root)
        #expect(try #require(exported.manifest).files.allSatisfy { !$0.path.hasSuffix(".DS_Store") })
        let new = try await world.mac("new")
        func importRefused(into mac: World.Mac, _ change: () throws -> Void, undo: () throws -> Void) async throws {
            try change()
            await #expect(throws: HarnessMove.Refused.self) {
                try await HarnessMove.importFolder(exported.folder, into: mac.location, by: "Alice", storageRoot: mac.root)
            }
            try undo()
        }
        let artifact = exported.folder.appending(path: "artifacts/check-1.log")
        try await importRefused(into: new, { try "failed\n".write(to: artifact, atomically: true, encoding: .utf8) },
                                undo: { try "passed\n".write(to: artifact, atomically: true, encoding: .utf8) })
        let extra = exported.folder.appending(path: "artifacts/extra.log")
        try await importRefused(into: new, { try "x".write(to: extra, atomically: true, encoding: .utf8) },
                                undo: { try FileManager.default.removeItem(at: extra) })
        let link = exported.folder.appending(path: "artifacts/link.log")
        try await importRefused(into: new, { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: artifact) },
                                undo: { try FileManager.default.removeItem(at: link) })
        let spec = NodeSpec(id: "wn-9", parent: nil, kind: .leaf, title: "Here", intent: "I", acceptanceCriteria: ["a"])
        try await new.ledger().append([LedgerEvent(node: "wn-9", by: .human("Bob"), kind: .nodeCreated(spec: spec, ticket: "GH-9"))])
        try await importRefused(into: new, {}, undo: {})

        let other = try await World()
        defer { other.remove() }
        let stranger = try await other.mac("stranger")
        try await importRefused(into: stranger, {}, undo: {})

        let record = try #require(try await HarnessMove.readRecord(exported.moveID, remote: "origin", in: new.clone))
        #expect(record.0.state == .pending)
        // Files Finder or a FAT/exFAT drive add on their own are no reason to refuse, and aren't brought in.
        for clutter in [".DS_Store", "artifacts/.DS_Store", "._ledger.jsonl", "artifacts/._check-1.log"] {
            try "x".write(to: exported.folder.appending(path: clutter), atomically: true, encoding: .utf8)
        }
        let fresh = try await world.mac("fresh")
        #expect(try await !HarnessMove.importFolder(exported.folder, into: fresh.location, by: "Alice", storageRoot: fresh.root).resumed)
        #expect(!FileManager.default.fileExists(atPath: fresh.storage.appending(path: "artifacts/.DS_Store").path))
        #expect(!FileManager.default.fileExists(atPath: fresh.storage.appending(path: "artifacts/._check-1.log").path))
    }

    @Test func anImportInterruptedAfterTheClaimIsFinishedByRunningItAgain() async throws {
        let world = try await World()
        defer { world.remove() }
        let old = try await world.mac("old")
        let leaf = try await old.startLeaf("wn-1")
        try "{\"from\":\"old\"}".write(to: old.storage.appending(path: "tracker.json"), atomically: true, encoding: .utf8)
        try await old.ledger().record(Baseline(commit: "c", passed: true, summary: "passed", seconds: 1, log: nil))
        let exported = try await HarnessMove.export(old.location, to: world.transfer, by: "Alice", storageRoot: old.root)

        // What an import stopped after its claim leaves: the journal, the claim, a leaf branch still at its start,
        // a working copy git didn't finish, and this Mac's own tickets not yet set aside.
        let new = try await world.mac("new")
        let (_, manifestSHA) = try HarnessMove.verifiedManifest(in: exported.folder)
        try FileManager.default.createDirectory(at: new.storage.appending(path: "worktrees"), withIntermediateDirectories: true)
        try await new.git(["worktree", "add", "-q", "--detach", new.storage.appending(path: "worktrees/wn-1").path, leaf.base])
        try "half".write(to: new.storage.appending(path: "worktrees/wn-1/wn-1.txt"), atomically: true, encoding: .utf8)
        try "{\"from\":\"new\"}".write(to: new.storage.appending(path: "tracker.json"), atomically: true, encoding: .utf8)
        try "harness-new".write(to: new.storage.appending(path: "harness-id"), atomically: true, encoding: .utf8)
        try JSONEncoder().encode(HarnessMove.Journal(moveID: exported.moveID, manifest: manifestSHA, harnessID: "harness-new",
                                                     preexisting: []))
            .write(to: new.storage.appending(path: HarnessMove.journalFile))
        try await new.git(["update-ref", "-m", "branch: Created from \(leaf.base) (moved from another Mac)",
                           "refs/heads/agentos/leaf/wn-1", leaf.base, ""])
        let (pending, commit) = try #require(try await HarnessMove.readRecord(exported.moveID, remote: "origin", in: new.clone))
        var claimed = pending
        claimed.state = .claimed
        claimed.claimedBy = "harness-new"
        #expect(try await HarnessMove.write(claimed, replacing: commit, remote: "origin", in: new.clone) == .written)
        #expect(HarnessMove.importBlocker(storage: new.storage) != nil)

        let imported = try await HarnessMove.importFolder(exported.folder, into: new.location, by: "Alice", storageRoot: new.root)
        #expect(!imported.resumed)
        #expect(imported.setAside == ["tracker.before-move-\(exported.moveID.prefix(8)).json"])
        #expect(try String(contentsOf: new.storage.appending(path: "tracker.json"), encoding: .utf8) == "{\"from\":\"old\"}")
        #expect(try await new.revParse("refs/heads/agentos/leaf/wn-1") == leaf.tip)
        #expect(await HarnessMove.reflogBase(of: "refs/heads/agentos/leaf/wn-1", in: new.clone) == leaf.base)
        let worktree = new.storage.appending(path: "worktrees/wn-1")
        #expect(try String(contentsOf: worktree.appending(path: "wn-1.txt"), encoding: .utf8) == "wn-1\n")
        #expect(try await World.git(["status", "--porcelain"], in: worktree).trimmed.isEmpty)
        #expect(HarnessMove.importBlocker(storage: new.storage) == nil)
        guard case .harnessMoveImported(_, _, "harness-new")? = try await new.ledger().allRecords().last?.event.kind else {
            Issue.record("The import wasn't recorded for the claiming harness")
            return
        }
    }

    @Test func detachedWorkingCopiesAndBranchesAlreadyHereMoveWithTheirStart() async throws {
        let world = try await World()
        defer { world.remove() }
        let old = try await world.mac("old")
        let leaf = try await old.startLeaf("wn-1")
        // A commit only a stale remote-tracking branch holds: the remote no longer has it.
        let work = old.storage.appending(path: "worktrees/wn-2")
        try await old.git(["worktree", "add", "-q", "--detach", work.path, "main"])
        try "gone".write(to: work.appending(path: "gone.txt"), atomically: true, encoding: .utf8)
        try await World.git(["add", "."], in: work)
        try await World.git(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "gone"], in: work)
        let detached = try await World.git(["rev-parse", "HEAD"], in: work).trimmed
        try await old.git(["push", "-q", "origin", "\(detached):refs/heads/feature"])
        try await World.git(["--git-dir", world.origin.path, "update-ref", "-d", "refs/heads/feature"], in: world.directory)
        #expect(try await old.revParse("refs/remotes/origin/feature") == detached)
        try await old.ledger().record(Baseline(commit: "c", passed: true, summary: "passed", seconds: 1, log: nil))
        let exported = try await HarnessMove.export(old.location, to: world.transfer, by: "Alice", storageRoot: old.root)
        #expect(try await old.git(["for-each-ref", HarnessMove.carriedPrefix]).trimmed.isEmpty)

        let new = try await world.mac("new")
        // The leaf branch is here already, at its tip, in the person's own working copy, but its reflog doesn't
        // say where it started. And an import that never got to claim the move left its journal.
        try await new.git(["fetch", "-q", old.clone.path, "refs/heads/agentos/leaf/wn-1:refs/heads/agentos/leaf/wn-1"])
        let own = new.storage.appending(path: "worktrees/wn-1")
        try FileManager.default.createDirectory(at: own.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await new.git(["worktree", "add", "-q", own.path, "agentos/leaf/wn-1"])
        try "mine".write(to: own.appending(path: "mine.txt"), atomically: true, encoding: .utf8)
        try JSONEncoder().encode(HarnessMove.Journal(moveID: exported.moveID, manifest: "stale", harnessID: "someone",
                                                     preexisting: []))
            .write(to: new.storage.appending(path: HarnessMove.journalFile))
        _ = try await HarnessMove.importFolder(exported.folder, into: new.location, by: "Alice", storageRoot: new.root)
        #expect(try String(contentsOf: own.appending(path: "mine.txt"), encoding: .utf8) == "mine")
        #expect(try await World.git(["status", "--porcelain", "--untracked-files=no"], in: own).trimmed.isEmpty)
        #expect(HarnessMove.importBlocker(storage: new.storage) == nil)
        #expect(try await World.git(["rev-parse", "HEAD"], in: new.storage.appending(path: "worktrees/wn-2")).trimmed == detached)
        #expect(try await new.revParse("refs/heads/agentos/leaf/wn-1") == leaf.tip)
        #expect(await HarnessMove.reflogBase(of: "refs/heads/agentos/leaf/wn-1", in: new.clone) == leaf.base)
        #expect(try await new.git(["for-each-ref", "refs/agentos/"]).trimmed.split(separator: "\n")
            .allSatisfy { $0.contains("refs/agentos/moves-seen/") })
    }

    // MARK: Fixtures

    /// A bare remote with one commit, and a transfer folder between Macs.
    struct World {
        let directory = FileManager.default.temporaryDirectory.appending(path: "agentos-move-\(UUID().uuidString)")
        var origin: URL { directory.appending(path: "origin.git") }
        var transfer: URL { directory.appending(path: "transfer") }

        init() async throws {
            let seed = directory.appending(path: "seed")
            try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: transfer, withIntermediateDirectories: true)
            try await Self.git(["init", "-q", "-b", "main"], in: seed)
            try "hello".write(to: seed.appending(path: "README.md"), atomically: true, encoding: .utf8)
            try await Self.git(["add", "."], in: seed)
            try await Self.git(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", "seed"], in: seed)
            try await Self.git(["clone", "-q", "--bare", seed.path, origin.path], in: directory)
        }

        /// A clone and a storage folder of their own: a Mac.
        func mac(_ name: String) async throws -> Mac {
            let clone = directory.appending(path: "\(name)/clone")
            try FileManager.default.createDirectory(at: clone.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await Self.git(["clone", "-q", origin.path, clone.path], in: directory)
            guard case .repo(let location) = await ReadinessScanner().locate(clone) else {
                throw AgentFailure("Couldn't locate \(clone.path)")
            }
            return Mac(clone: clone, root: directory.appending(path: "\(name)/storage"), location: location)
        }

        func remove() { try? FixtureFolder.remove(directory) }

        struct Mac {
            let clone: URL
            let root: URL
            let location: RepositoryLocation
            var storage: URL { RepositoryStorage.directory(for: location.identity, in: root) }

            func ledger() async throws -> Ledger {
                try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
                return try Ledger(store: RepositoryStorage.ledgerStore(for: location.identity, in: root))
            }

            @discardableResult
            func git(_ arguments: [String]) async throws -> String { try await World.git(arguments, in: clone) }

            func revParse(_ ref: String) async throws -> String { try await git(["rev-parse", ref]).trimmed }

            /// A leaf branch in its working copy under storage, with one commit.
            func startLeaf(_ id: String) async throws -> (base: String, tip: String) {
                let base = try await revParse("main")
                let directory = storage.appending(path: "worktrees/\(id)")
                try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
                try await git(["worktree", "add", "-q", "-b", "agentos/leaf/\(id)", directory.path, "main"])
                try "\(id)\n".write(to: directory.appending(path: "\(id).txt"), atomically: true, encoding: .utf8)
                try await World.git(["add", "."], in: directory)
                try await World.git(["-c", "user.name=T", "-c", "user.email=t@t", "commit", "-q", "-m", id], in: directory)
                return (base, try await World.git(["rev-parse", "HEAD"], in: directory).trimmed)
            }

            func artifact(_ name: String, _ text: String) throws -> URL {
                let file = storage.appending(path: "artifacts/\(name)")
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: file, atomically: true, encoding: .utf8)
                return file
            }
        }

        @discardableResult
        static func git(_ arguments: [String], in directory: URL) async throws -> String {
            let result = try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments, in: directory, timeout: .seconds(60), environmentPolicy: .harness)
            guard result.status == 0 else { throw AgentFailure("git \(arguments.first ?? ""): \(result.output)") }
            return result.output
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
