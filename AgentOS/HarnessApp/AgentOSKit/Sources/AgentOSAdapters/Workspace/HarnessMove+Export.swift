import AgentOSCore
import Foundation

extension HarnessMove {
    public struct Exported: Sendable {
        public let folder: URL
        public let moveID: String
        /// The ledger was already sealed for this move: an earlier export was interrupted or its folder was lost.
        public let resumed: Bool
        /// Nil when the move had been brought in already.
        public let manifest: Manifest?
        /// The harness that brought the move in already, if any: the folder isn't needed any more.
        public let claimedBy: String?
    }

    /// Seals this Mac's ledger for the repo at `location` and writes a move folder into `parent`. Run again on a
    /// sealed ledger, it writes the folder again for the same move (until another Mac brought it in).
    public static func export(_ location: RepositoryLocation, to parent: URL, by person: String,
                              storageRoot: URL = RepositoryStorage.root, remote: String = "origin",
                              githubAccount: String? = nil) async throws -> Exported {
        let github = GitHubGitAuthentication(account: githubAccount)
        let storage = RepositoryStorage.directory(for: location.identity, in: storageRoot)
        let store = RepositoryStorage.ledgerStore(for: location.identity, in: storageRoot)
        guard FileManager.default.fileExists(atPath: store.fileURL.path) else {
            throw Refused("This Mac has no harness ledger for the clone at \(location.root.path): nothing to move.")
        }
        let lock = try RepositoryStorage.lock(for: location.identity, in: storageRoot)
        defer { lock.release() }
        if let unfinished = importBlocker(storage: storage) { throw Refused(unfinished) }
        let ledger = try Ledger(store: store)
        if let problem = await ledger.verifyChain().problem {
            throw Refused("The ledger's chain is broken at #\(problem.position) (\(problem.reason)). Repair it in the app first.")
        }
        let root = location.root
        let source = RepositoryLease.Holder.stored(in: storage)
        let remoteURL = normalizedRemote(try await remoteURL(remote, in: root))
        let rootCommit = try await rootCommit(of: location)

        var resumed = true
        let moveID: String
        if let sealed = await ledger.workingState().movedAway {
            moveID = sealed
            // Brought in already: nothing to write again.
            if let (record, _) = try await readRecord(moveID, remote: remote, in: root, github: github), record.state == .claimed {
                return Exported(folder: parent.appending(path: "\(root.lastPathComponent)-\(moveID.prefix(8)).\(folderExtension)"),
                                moveID: moveID, resumed: true, manifest: nil, claimedBy: record.claimedBy ?? "?")
            }
        } else {
            resumed = false
            moveID = UUID().uuidString.lowercased()
            // Read before sealing: a Mac that can't reach the remote isn't left sealed with nothing to show for it.
            _ = try await readRecord(moveID, remote: remote, in: root, github: github)
            // Nothing runs while the lock is held: runs the ledger has as running were interrupted.
            _ = try await RepositorySession.recoverInterruptedRuns(in: ledger)
            let refs = try await harnessRefs(in: root)
            _ = try await movableWorktrees(in: root, storage: storage, refs: refs)
            try await ledger.append([LedgerEvent(node: nil, by: .human(person),
                                                 kind: .harnessMoveSealed(moveID: moveID, storageRoot: storage.path))])
            try await ledger.synchronize()
        }
        guard let sealed = await ledger.allRecords().last,
              case .harnessMoveSealed(moveID, let sealedRoot) = sealed.event.kind else {
            throw Refused("The ledger's last record isn't the seal of move \(moveID.prefix(8)).")
        }

        let refs = try await harnessRefs(in: root)
        let worktrees = try await movableWorktrees(in: root, storage: storage, refs: refs)
        let bases = try await leafBases(in: root, refs: refs)
        let name = "\(root.lastPathComponent)-\(moveID.prefix(8)).\(folderExtension)"
        let folder = parent.appending(path: name, directoryHint: .isDirectory)
        let manifestSHA: String
        let manifest: Manifest
        if FileManager.default.fileExists(atPath: folder.path) {
            // Written before the remote was told: the same folder will do.
            let existing = try verifiedManifest(in: folder)
            guard existing.manifest.moveID == moveID, existing.manifest.sealedHash == sealed.hash else {
                throw Refused("\(folder.path) is in the way; move it elsewhere or choose another folder.")
            }
            (manifest, manifestSHA) = existing
        } else {
            let partial = parent.appending(path: name + ".partial", directoryHint: .isDirectory)
            if FileManager.default.fileExists(atPath: partial.path) { try FileManager.default.removeItem(at: partial) }
            try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
            var files: [String] = [ledgerFile]
            try FileManager.default.copyItem(at: store.fileURL, to: partial.appending(path: ledgerFile))
            let tracker = storage.appending(path: trackerFile)
            if FileManager.default.fileExists(atPath: tracker.path) {
                try FileManager.default.copyItem(at: tracker, to: partial.appending(path: trackerFile))
                files.append(trackerFile)
            }
            let artifacts = storage.appending(path: artifactsFolder, directoryHint: .isDirectory)
            for relative in try regularFiles(under: artifacts) {
                let target = partial.appending(path: artifactsFolder + "/" + relative)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: artifacts.appending(path: relative), to: target)
                files.append(artifactsFolder + "/" + relative)
            }
            // Detached working copies' commits travel under names of their own, there only while the bundle is made.
            let carried = Set(worktrees.filter { $0.branch == nil }.map(\.commit)).sorted()
                .map { Ref(name: carriedPrefix + "\(moveID.prefix(8))/" + $0, object: $0) }
            if !refs.isEmpty || !carried.isEmpty {
                for ref in carried { try await git(["update-ref", ref.name, ref.object], in: root) }
                // Everything the refs need, so the new clone doesn't depend on what the remote still has.
                let bundled: Result<Void, any Error>
                do {
                    try await git(["bundle", "create", "--quiet", partial.appending(path: refsFile).path]
                                  + (refs + carried).map(\.name), in: root, timeout: .seconds(1800))
                    bundled = .success(())
                } catch { bundled = .failure(error) }
                for ref in carried { _ = try? await git(["update-ref", "-d", ref.name], in: root) }
                try bundled.get()
                files.append(refsFile)
            }
            let listed = try files.sorted().map { path in
                let url = partial.appending(path: path)
                let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                return File(path: path, size: size, sha256: try sha256(ofFile: url))
            }
            manifest = Manifest(moveID: moveID, repository: root.lastPathComponent, rootCommit: rootCommit,
                                remote: remoteURL, sourceHarnessID: source.id, sourceStorageRoot: sealedRoot,
                                sealedPosition: sealed.position, sealedHash: sealed.hash, files: listed, refs: refs,
                                carried: carried, leafBases: bases, worktrees: worktrees)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            let data = try encoder.encode(manifest)
            try data.write(to: partial.appending(path: manifestFile), options: .atomic)
            manifestSHA = Hashing.sha256(data)
            try FileManager.default.moveItem(at: partial, to: folder)
        }

        let pending = Record(moveID: moveID, state: .pending, source: source.id, sealedHash: sealed.hash,
                             manifest: manifestSHA, machine: source.machine)
        for _ in 0..<3 {
            let current = try await readRecord(moveID, remote: remote, in: root, github: github)
            if let (record, _) = current {
                if record.state == .claimed {
                    return Exported(folder: folder, moveID: moveID, resumed: resumed, manifest: manifest,
                                    claimedBy: record.claimedBy)
                }
                guard record.source == source.id else {
                    throw Refused("The remote records move \(moveID.prefix(8)) for another harness (\(record.source)).")
                }
                if record == pending {
                    return Exported(folder: folder, moveID: moveID, resumed: resumed, manifest: manifest, claimedBy: nil)
                }
            }
            if case .written = try await write(pending, replacing: current?.commit, remote: remote, in: root, github: github) {
                return Exported(folder: folder, moveID: moveID, resumed: resumed, manifest: manifest, claimedBy: nil)
            }
        }
        throw Refused("The move's record on the remote kept changing; export again.")
    }

    /// The leaves' working copies, once none holds anything that wouldn't move: changes that aren't committed,
    /// a merge or rebase under way, or commits no harness branch holds.
    static func movableWorktrees(in root: URL, storage: URL, refs: [Ref]) async throws -> [Worktree] {
        let folder = realPath(storage.appending(path: "worktrees").path) + "/"
        let exclude = storage.appending(path: "exclude")
        // The build output the harness itself ignores in working copies.
        let options = FileManager.default.fileExists(atPath: exclude.path) ? ["-c", "core.excludesFile=\(exclude.path)"] : []
        let branches = Set(refs.map(\.name))
        var worktrees: [Worktree] = []
        var problems: [String] = []
        for registered in try await registeredWorktrees(in: root) where !registered.prunable {
            let real = realPath(registered.path)
            guard real.hasPrefix(folder), FileManager.default.fileExists(atPath: registered.path) else { continue }
            let name = String(real.dropFirst(folder.count))
            let directory = URL(filePath: registered.path, directoryHint: .isDirectory)
            let changes = try await git(options + ["status", "--porcelain=v1", "--untracked-files=all"], in: directory)
                .split(whereSeparator: \.isNewline)
            if !changes.isEmpty {
                problems.append("\(name) has changes that aren't committed: "
                                + changes.prefix(3).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", ")
                                + (changes.count > 3 ? " …" : ""))
            }
            for marker in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "BISECT_LOG"] {
                let path = try await git(["rev-parse", "--git-path", marker], in: directory)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let url = path.hasPrefix("/") ? URL(filePath: path) : directory.appending(path: path)
                if FileManager.default.fileExists(atPath: url.path) {
                    problems.append("\(name) is in the middle of a git operation (\(marker))")
                }
            }
            if let branch = registered.branch {
                guard branches.contains(branch) else {
                    problems.append("\(name) is on \(branch), which isn't a harness branch")
                    continue
                }
                worktrees.append(Worktree(folder: name, branch: branch, commit: registered.commit))
            } else {
                let holders = try await git(["for-each-ref", "--contains", registered.commit, "--count=1",
                                             "--format=%(refname)"] + movingRefs + ["refs/remotes/"], in: root)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !holders.isEmpty else {
                    problems.append("\(name) is detached at \(registered.commit.prefix(8)), which no branch holds")
                    continue
                }
                worktrees.append(Worktree(folder: name, branch: nil, commit: registered.commit))
            }
        }
        guard problems.isEmpty else {
            throw Refused("These working copies hold work that wouldn't move. Commit or discard it, then export "
                          + "again:\n" + problems.map { "  • " + $0 }.joined(separator: "\n"))
        }
        return worktrees.sorted { $0.folder < $1.folder }
    }

    /// Where each leaf branch started, read from its reflog as `RepositoryWorkspace.leafBase` does.
    static func leafBases(in root: URL, refs: [Ref]) async throws -> [String: String] {
        var bases: [String: String] = [:]
        for ref in refs where ref.name.hasPrefix("refs/heads/" + RepositoryWorkspace.branchPrefix) {
            if let base = await reflogBase(of: ref.name, in: root), isObjectID(base) {
                bases[ref.name] = base
            }
        }
        return bases
    }
}
