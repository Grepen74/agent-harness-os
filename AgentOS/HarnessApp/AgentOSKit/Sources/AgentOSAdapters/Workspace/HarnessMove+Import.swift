import AgentOSCore
import Foundation

extension HarnessMove {
    public struct Imported: Sendable {
        public let moveID: String
        public let storage: URL
        /// The move had been brought in here already.
        public let resumed: Bool
        public let refs: Int
        public let worktrees: Int
        public let files: Int
        /// This Mac's earlier ledger and tickets for the clone (with no work in them), kept beside the moved ones.
        public let setAside: [String]
    }

    /// Brings the move in `folder` into the clone at `location`: checks the folder against its manifest and the
    /// remote, claims the move there, then installs the evidence, tracker, refs, working copies and ledger and
    /// records `harnessMoveImported`. Nothing in this Mac's storage or clone changes before the claim except the
    /// journal (`move-in.json`), which keeps the harness from running here until the import is finished and lets
    /// a rerun finish what an interrupted one started.
    public static func importFolder(_ folder: URL, into location: RepositoryLocation, by person: String,
                                    storageRoot: URL = RepositoryStorage.root, remote: String = "origin",
                                    githubAccount: String? = nil) async throws -> Imported {
        let github = GitHubGitAuthentication(account: githubAccount)
        let (manifest, manifestSHA) = try verifiedManifest(in: folder)
        let tag = String(manifest.moveID.prefix(8))
        let moved = try Ledger(store: FileLedgerStore(fileURL: folder.appending(path: ledgerFile)))
        if let problem = await moved.verifyChain().problem {
            throw Refused("The moved ledger's chain is broken at #\(problem.position): \(problem.reason)")
        }
        guard let last = await moved.allRecords().last, last.position == manifest.sealedPosition,
              last.hash == manifest.sealedHash,
              case .harnessMoveSealed(manifest.moveID, manifest.sourceStorageRoot) = last.event.kind else {
            throw Refused("The moved ledger doesn't end with the seal of move \(tag).")
        }
        let root = location.root
        guard try await rootCommit(of: location) == manifest.rootCommit else {
            throw Refused("\(root.path) is a clone of another repo than the move's (\(manifest.repository)).")
        }
        guard normalizedRemote(try await remoteURL(remote, in: root)) == manifest.remote else {
            throw Refused("This clone's remote '\(remote)' isn't the one the move came from (\(manifest.remote)).")
        }

        let storage = RepositoryStorage.directory(for: location.identity, in: storageRoot)
        let lock = try RepositoryStorage.lock(for: location.identity, in: storageRoot)
        defer { lock.release() }
        let journalURL = storage.appending(path: journalFile)
        var journal: Journal?
        if FileManager.default.fileExists(atPath: journalURL.path) {
            guard let kept = try? JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL)) else {
                throw Refused("\(journalURL.path) can't be read, so it isn't clear what an earlier import left here.")
            }
            if kept.moveID == manifest.moveID, kept.manifest == manifestSHA {
                journal = kept
            } else if let (record, _) = try await readRecord(kept.moveID, remote: remote, in: root, github: github),
                      record.state == .claimed, record.claimedBy == kept.harnessID {
                guard kept.moveID == manifest.moveID else {
                    throw Refused("Move \(kept.moveID.prefix(8)) is being brought into this clone: finish it with its own "
                                  + "folder first.")
                }
                throw Refused("Move \(tag) is being brought in here from another copy of its folder: use that one.")
            } else {
                // That import never claimed its move, so nothing of it was installed: start over with this folder.
                try FileManager.default.removeItem(at: journalURL)
            }
        }
        let resuming = journal != nil
        let store = RepositoryStorage.ledgerStore(for: location.identity, in: storageRoot)
        var ownLedger = false
        if FileManager.default.fileExists(atPath: store.fileURL.path) {
            let here = try Ledger(store: store)
            let records = await here.allRecords()
            if records.count > manifest.sealedPosition, records[manifest.sealedPosition].hash == manifest.sealedHash {
                if await here.workingState().movedAway == nil {
                    try? FileManager.default.removeItem(at: journalURL)
                    return Imported(moveID: manifest.moveID, storage: storage, resumed: true, refs: manifest.refs.count,
                                    worktrees: manifest.worktrees.count, files: manifest.files.count, setAside: [])
                }
            } else {
                let state = await here.workingState()
                guard state.nodes.isEmpty, state.previews.isEmpty, state.runningPreviews.isEmpty else {
                    throw Refused("The harness on this Mac already has work for this clone (\(state.nodes.count) work "
                                  + "nodes). Bring the move into another clone of the repo.")
                }
                ownLedger = true
            }
        }

        // Everything that could stop the install is checked before the claim. Resuming, what this import left
        // half done is its own: a leaf branch still at its start, a working copy git didn't finish.
        var conflicts: [String] = []
        let present = Dictionary(try await harnessRefs(in: root).map { ($0.name, $0.object) }, uniquingKeysWith: { a, _ in a })
        for ref in manifest.refs {
            guard movingRefs.contains(where: ref.name.hasPrefix), isObjectID(ref.object),
                  !ref.name.split(separator: "/").contains(where: { $0 == ".." || $0.isEmpty }) else {
                throw Refused("The manifest lists a ref that can't be part of a move: \(ref.name)")
            }
            if let here = present[ref.name], here != ref.object, !(resuming && manifest.leafBases[ref.name] == here) {
                conflicts.append("\(ref.name) is at another commit in this clone")
            }
        }
        for ref in manifest.carried where ref.name != carriedPrefix + "\(tag)/" + ref.object || !isObjectID(ref.object) {
            throw Refused("The manifest lists a ref that can't be part of a move: \(ref.name)")
        }
        let worktreesFolder = storage.appending(path: "worktrees", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: worktreesFolder, withIntermediateDirectories: true)
        let worktreesRoot = realPath(worktreesFolder.path) + "/"
        let registered = Dictionary(try await registeredWorktrees(in: root).filter { !$0.prunable }
            .map { (realPath($0.path), $0) }, uniquingKeysWith: { a, _ in a })
        var redo: [URL] = []
        var accepted: [String] = []
        let preexisting = Set(journal?.preexisting ?? [])
        func isClean(_ directory: URL) async -> Bool {
            (try? await git(["status", "--porcelain=v1", "--untracked-files=no"], in: directory))?.isEmpty == true
        }
        for worktree in manifest.worktrees {
            guard !worktree.folder.isEmpty, !worktree.folder.contains("/"), worktree.folder != ".", worktree.folder != "..",
                  worktree.branch.map({ branch in manifest.refs.contains { $0.name == branch } })
                    ?? manifest.carried.contains(where: { $0.object == worktree.commit })
            else { throw Refused("The manifest lists a working copy that can't be part of a move: \(worktree.folder)") }
            let directory = worktreesFolder.appending(path: worktree.folder, directoryHint: .isDirectory)
            let here = registered[worktreesRoot + worktree.folder]
            let matches = here.map { $0.branch == worktree.branch && (worktree.branch != nil || $0.commit == worktree.commit) }
            if resuming, !preexisting.contains(worktree.folder) {
                // Not here when this import began, so whatever is here now is its own, finished or not (git may
                // have stopped before checking the files out or even writing HEAD).
                if matches == true, await isClean(directory) { continue }
                if here != nil || FileManager.default.fileExists(atPath: directory.path) { redo.append(directory) }
                continue
            }
            if here != nil {
                if matches != true {
                    conflicts.append("the working copy \(worktree.folder) is on something else here")
                } else if !resuming, !(await isClean(directory)) {
                    conflicts.append("the working copy \(worktree.folder) has changes here")
                }
                // Resuming, its branch may still be at its start until the refs are in: checked after that.
                accepted.append(worktree.folder)
            } else if FileManager.default.fileExists(atPath: directory.path) {
                conflicts.append("a folder is in the way: \(directory.path)")
            }
        }
        for file in manifest.files where file.path.hasPrefix(artifactsFolder + "/") {
            let target = storage.appending(path: file.path)
            if FileManager.default.fileExists(atPath: target.path), try sha256(ofFile: target) != file.sha256 {
                conflicts.append("another file is already at \(file.path)")
            }
        }
        guard conflicts.isEmpty else {
            throw Refused("Not bringing the move in:\n" + conflicts.map { "  • " + $0 }.joined(separator: "\n"))
        }

        // The refs, staged where neither branches nor the person's git state are, until the claim.
        let staging = "refs/agentos/move-in/\(tag)/"
        func staged(_ name: String) -> String { staging + name.dropFirst("refs/".count) }
        let bundled = manifest.refs + manifest.carried
        if !bundled.isEmpty {
            try await git(["fetch", "--quiet", "--no-write-fetch-head", "--no-tags", folder.appending(path: refsFile).path]
                          + bundled.map { "+\($0.name):\(staged($0.name))" }, in: root, timeout: .seconds(1800))
            let fetched = Dictionary(try await git(["for-each-ref", "--format=%(objectname) %(refname)", staging], in: root)
                .split(whereSeparator: \.isNewline).compactMap { line -> (String, String)? in
                    let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                    return parts.count == 2 ? (parts[1], parts[0]) : nil
                }, uniquingKeysWith: { a, _ in a })
            guard bundled.allSatisfy({ fetched[staged($0.name)] == $0.object }) else {
                throw Refused("The refs in the move folder aren't the ones its manifest lists.")
            }
        }
        for worktree in manifest.worktrees where !(await hasCommit(worktree.commit, in: root)) {
            throw Refused("Commit \(worktree.commit.prefix(8)) of the working copy \(worktree.folder) isn't in this clone.")
        }

        // The claim: from here on this Mac runs the repo, and no other can bring the move in. The journal is
        // written first, so an import interrupted after the claim is always finished by running it again.
        let holder = try persistedHolder(in: storage, id: journal?.harnessID)
        if journal == nil {
            let started = Journal(moveID: manifest.moveID, manifest: manifestSHA, harnessID: holder.id, preexisting: accepted)
            try durablyWrite(try JSONEncoder().encode(started), to: journalURL)
            journal = started
        }
        do {
            try await claim(manifest, manifestSHA: manifestSHA, for: holder, remote: remote, in: root, github: github)
        } catch let refused as NotClaimed {
            // The remote says this Mac doesn't have the move, so nothing of it was installed here.
            try? FileManager.default.removeItem(at: journalURL)
            throw refused.reason
        }

        for name in (try? FileManager.default.contentsOfDirectory(atPath: storage.path)) ?? []
        where name.hasPrefix(".move-incoming-") {
            try? FileManager.default.removeItem(at: storage.appending(path: name))
        }
        var keptAside: [String] = []
        func setAside(_ file: String, stem: String, ext: String) throws {
            var name = "\(stem).before-move-\(tag).\(ext)"
            var number = 2
            while FileManager.default.fileExists(atPath: storage.appending(path: name).path) {
                name = "\(stem).before-move-\(tag)-\(number).\(ext)"
                number += 1
            }
            try FileManager.default.moveItem(at: storage.appending(path: file), to: storage.appending(path: name))
            keptAside.append(name)
        }
        if ownLedger { try setAside(ledgerFile, stem: "ledger", ext: "jsonl") }
        let trackerHere = storage.appending(path: trackerFile)
        if FileManager.default.fileExists(atPath: trackerHere.path),
           try sha256(ofFile: trackerHere) != manifest.files.first(where: { $0.path == trackerFile })?.sha256 {
            try setAside(trackerFile, stem: "tracker", ext: "json")
        }
        var placedIn = Set<String>()
        for file in manifest.files where file.path.hasPrefix(artifactsFolder + "/") || file.path == trackerFile {
            // The folders it goes into and the ones they were created in, also when an interrupted run placed it.
            var parent = file.path.split(separator: "/").dropLast()
            while !parent.isEmpty {
                placedIn.insert(parent.joined(separator: "/"))
                parent = parent.dropLast()
            }
            let target = storage.appending(path: file.path)
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            try place(folder.appending(path: file.path), at: target, in: storage)
        }
        for path in placedIn.sorted(by: >) { try synchronizeFolder(storage.appending(path: path)) }
        for ref in manifest.refs { try await install(ref, base: manifest.leafBases[ref.name], in: root) }
        for ref in bundled { _ = try? await git(["update-ref", "-d", staged(ref.name)], in: root) }
        // Never removed: if a working copy that was here before has changes now, the person decides.
        for folder in accepted where !(await isClean(worktreesFolder.appending(path: folder, directoryHint: .isDirectory))) {
            throw Refused("The working copy \(folder) has changes now. Commit or discard them, then import again.")
        }
        for directory in redo where FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        _ = try? await git(["worktree", "prune"], in: root)
        let now = Set(try await registeredWorktrees(in: root).filter { !$0.prunable }.map { realPath($0.path) })
        for worktree in manifest.worktrees where !now.contains(worktreesRoot + worktree.folder) {
            let directory = worktreesFolder.appending(path: worktree.folder).path
            guard !FileManager.default.fileExists(atPath: directory) else {
                throw Refused("A folder is in the way of the working copy \(worktree.folder): \(directory)")
            }
            // On the branch as it is: `-B` would move it.
            if let branch = worktree.branch {
                try await git(["worktree", "add", "-q", directory, String(branch.dropFirst("refs/heads/".count))], in: root)
            } else {
                try await git(["worktree", "add", "-q", "--detach", directory, worktree.commit], in: root)
            }
        }
        // The ledger last: once it is here, the rest is too.
        if !FileManager.default.fileExists(atPath: store.fileURL.path) {
            try place(folder.appending(path: ledgerFile), at: store.fileURL, in: storage)
        }
        let ledger = try Ledger(store: store)
        guard let placed = await ledger.allRecords().dropFirst(manifest.sealedPosition).first,
              placed.hash == manifest.sealedHash else {
            throw Refused("\(store.fileURL.path) isn't the moved ledger.")
        }
        if await ledger.workingState().movedAway == manifest.moveID {
            try await ledger.append([LedgerEvent(node: nil, by: .human(person), kind: .harnessMoveImported(
                moveID: manifest.moveID, storageRoot: storage.path, harnessID: holder.id))])
            try await ledger.synchronize()
        }
        try synchronizeFolder(storage)
        try FileManager.default.removeItem(at: journalURL)
        return Imported(moveID: manifest.moveID, storage: storage, resumed: false, refs: manifest.refs.count,
                        worktrees: manifest.worktrees.count, files: manifest.files.count, setAside: keptAside)
    }

    /// The remote's answer that the move isn't this Mac's.
    private struct NotClaimed: Error { let reason: Refused }

    /// Records on the remote that `holder` brought the move in, unless another harness did.
    private static func claim(_ manifest: Manifest, manifestSHA: String, for holder: RepositoryLease.Holder,
                              remote: String, in root: URL, github: GitHubGitAuthentication) async throws {
        let tag = manifest.moveID.prefix(8)
        for _ in 0..<3 {
            guard let (record, commit) = try await readRecord(manifest.moveID, remote: remote, in: root, github: github) else {
                throw NotClaimed(reason: Refused("The remote '\(remote)' has no record of move \(tag). Export again on "
                                                 + "the old Mac while it can reach the remote."))
            }
            guard record.sealedHash == manifest.sealedHash, record.source == manifest.sourceHarnessID,
                  record.manifest == manifestSHA else {
                throw NotClaimed(reason: Refused("This isn't the move folder the remote records for move \(tag): use "
                                                 + "the folder the old Mac's last export wrote."))
            }
            if record.state == .claimed {
                guard record.claimedBy == holder.id else {
                    throw NotClaimed(reason: Refused("Move \(tag) was already brought to another Mac "
                                                     + "(\(record.machine ?? "harness \(record.claimedBy ?? "?")"))."))
                }
                return
            }
            var claim = record
            claim.state = .claimed
            claim.claimedBy = holder.id
            claim.machine = holder.machine
            if try await write(claim, replacing: commit, remote: remote, in: root, github: github) == .written { return }
        }
        throw NotClaimed(reason: Refused("The move's record on the remote kept changing; import again."))
    }

    /// Puts `ref` where the move had it. A leaf branch starts at its recorded starting commit first, as when the
    /// harness created it, since landing reads that start from the branch's reflog.
    private static func install(_ ref: Ref, base: String?, in root: URL) async throws {
        let moved = "agentos: moved from another Mac"
        var here = try? await git(["rev-parse", "--verify", "--quiet", ref.name], in: root)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let base, isObjectID(base), ref.name.hasPrefix("refs/heads/" + RepositoryWorkspace.branchPrefix),
              await hasCommit(base, in: root) else {
            if here == nil { try await git(["update-ref", "-m", moved, ref.name, ref.object, ""], in: root) }
            else if here != ref.object { throw Refused("\(ref.name) changed while the move was brought in.") }
            return
        }
        if here == nil {
            try await git(["update-ref", "-m", "branch: Created from \(base) (moved from another Mac)", ref.name, base, ""],
                          in: root)
            here = base
        } else if here == ref.object, base != ref.object, await reflogBase(of: ref.name, in: root) != base {
            try await git(["update-ref", "-m", "branch: Reset to \(base) (moved from another Mac)", ref.name, base,
                           ref.object], in: root)
            here = base
        }
        if here == base, base != ref.object {
            try await git(["update-ref", "-m", moved, ref.name, ref.object, base], in: root)
        } else if here != ref.object {
            throw Refused("\(ref.name) changed while the move was brought in.")
        }
    }

    /// This Mac's harness id for `storage`, written durably before a claim names it: `expected` when resuming.
    private static func persistedHolder(in storage: URL, id expected: String?) throws -> RepositoryLease.Holder {
        let file = storage.appending(path: "harness-id")
        let kept = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = expected ?? (kept?.isEmpty == false ? kept! : UUID().uuidString.lowercased())
        if kept != id { try durablyWrite(Data(id.utf8), to: file) }
        return RepositoryLease.Holder(id: id, machine: Host.current().localizedName ?? ProcessInfo.processInfo.hostName)
    }

    private static func durablyWrite(_ data: Data, to target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = target.deletingLastPathComponent().appending(path: ".move-incoming-\(UUID().uuidString)")
        try data.write(to: temporary)
        let handle = try FileHandle(forUpdating: temporary)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, target.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: temporary)
            throw Refused("Couldn't write \(target.path): \(reason)")
        }
        try synchronizeFolder(target.deletingLastPathComponent())
    }

    /// Makes the names last written in `folder` (renames, removals) survive a crash, not only the files' contents.
    private static func synchronizeFolder(_ folder: URL) throws {
        let descriptor = open(folder.path, O_RDONLY)
        guard descriptor >= 0 else { throw Refused("Couldn't open \(folder.path): \(String(cString: strerror(errno)))") }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else {
            throw Refused("Couldn't write \(folder.path) to disk: \(String(cString: strerror(errno)))")
        }
    }

    /// Copies `source` to `target` whole or not at all: written beside it on the same volume, made durable, renamed.
    private static func place(_ source: URL, at target: URL, in storage: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = storage.appending(path: ".move-incoming-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: source, to: temporary)
        let handle = try FileHandle(forUpdating: temporary)
        try handle.synchronize()
        try handle.close()
        try FileManager.default.moveItem(at: temporary, to: target)
    }

    static func hasCommit(_ commit: String, in root: URL) async -> Bool {
        (try? await git(["cat-file", "-e", commit + "^{commit}"], in: root)) != nil
    }

    /// The newest commit the branch's reflog says it was created at or reset to, as `RepositoryWorkspace.leafBase`
    /// reads it.
    static func reflogBase(of ref: String, in root: URL) async -> String? {
        guard let log = try? await git(["reflog", "show", "--format=%H%x09%gs", ref], in: root) else { return nil }
        return log.split(separator: "\n").first {
            $0.contains("\tbranch: Created from ") || $0.contains("\tbranch: Reset to ")
        }?.split(separator: "\t", maxSplits: 1).first.map(String.init)
    }
}
