import AgentOSCore
import CryptoKit
import Foundation

/// Moves a repo's harness to another Mac (real-repo-mode.md, "Moving to another Mac"): the ledger, its evidence
/// files, the local tracker, the harness's own git refs and the leaves' working copies. Nothing else on the old
/// Mac has to be copied, and the new Mac's clone and storage folder may be anywhere.
///
/// - Export seals the ledger (`harnessMoveSealed`: nothing more is written there), copies what moves into a move
///   folder with a manifest of SHA-256s, and records the move on the repo's remote as
///   `refs/agentos/moves/<move>` (pending).
/// - Import checks the folder against its manifest and the remote, claims the move there (compare-and-swap, so
///   one Mac brings it in, once), installs it and records `harnessMoveImported`.
///
/// Both need the repo's storage lock: no app window or `agentos work` may have the repo open. Both can be run
/// again after an interruption and carry on where they stopped.
public enum HarnessMove {
    public static let folderExtension = "agentos-move"
    public static let refPrefix = "refs/agentos/moves/"
    static let manifestFile = "manifest.json"
    static let ledgerFile = "ledger.jsonl"
    static let trackerFile = "tracker.json"
    static let refsFile = "refs.bundle"
    static let artifactsFolder = "artifacts"
    /// The harness's refs that move: requirement and leaf branches, kept and unfinished work, and kept paths.
    /// Not the lease or the moves themselves, which live on the remote.
    static let movingRefs = ["refs/heads/agentos/", "refs/agentos/keeping/"]
    /// Names the bundle gives commits that detached working copies are on, so they travel too. Never installed.
    static let carriedPrefix = "refs/agentos/move-out/"
    /// In the destination's storage from just before the claim until the import is finished: the claim is this
    /// Mac's, and whatever the import left half done is its own.
    static let journalFile = "move-in.json"

    public struct Manifest: Codable, Sendable, Equatable {
        public var format = 1
        public var moveID: String
        /// The old clone's folder name, to tell moves apart.
        public var repository: String
        public var rootCommit: String
        /// The remote's URL, normalized so ssh and https forms of the same repo match.
        public var remote: String
        public var sourceHarnessID: String
        public var sourceStorageRoot: String
        public var sealedPosition: Int
        public var sealedHash: String
        public var files: [File]
        public var refs: [Ref]
        /// Commits of detached working copies, by the name the bundle has them under.
        public var carried: [Ref]
        /// Leaf branch → the commit it started from (git keeps that in the branch's reflog, which doesn't move).
        public var leafBases: [String: String]
        public var worktrees: [Worktree]
    }

    public struct File: Codable, Sendable, Equatable {
        public var path: String
        public var size: Int64
        public var sha256: String
    }

    public struct Ref: Codable, Sendable, Equatable {
        public var name: String
        public var object: String
    }

    /// A leaf's working copy in `<storage>/worktrees/<folder>`, on `branch` or detached at `commit`.
    public struct Worktree: Codable, Sendable, Equatable {
        public var folder: String
        public var branch: String?
        public var commit: String
    }

    public struct Refused: Error, CustomStringConvertible, Equatable {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    struct Journal: Codable, Equatable {
        var moveID: String
        var manifest: String
        var harnessID: String
        /// The working copies this clone already had, on the move's branch or commit, when the import began:
        /// the person's, never removed by a resumed import.
        var preexisting: [String]
    }

    /// Why agents can't start while a move into `storage` isn't finished.
    public static func importBlocker(storage: URL) -> String? {
        guard FileManager.default.fileExists(atPath: storage.appending(path: journalFile).path) else { return nil }
        let move = (try? JSONDecoder().decode(Journal.self, from: Data(contentsOf: storage.appending(path: journalFile))))
            .map { " (move \($0.moveID.prefix(8)))" } ?? ""
        return "A move from another Mac\(move) is being brought into this clone. Run `agentos move import` with "
            + "the move folder again to finish it."
    }

    /// Why agents can't start on a ledger sealed for a move.
    public static func blocker(_ state: WorkingState) -> String? {
        state.movedAway.map {
            "This repo's harness moved to another Mac (move \($0.prefix(8))). This Mac no longer runs it or writes its ledger."
        }
    }

    // MARK: The move folder

    /// The folder's manifest once every file in it is one the manifest lists, unchanged, and nothing else is there.
    public static func verifiedManifest(in folder: URL) throws -> (manifest: Manifest, sha256: String) {
        let files = FileManager.default
        guard (try? files.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType) == .typeDirectory else {
            throw Refused("\(folder.path) isn't a move folder.")
        }
        let manifestURL = folder.appending(path: manifestFile)
        guard (try? files.attributesOfItem(atPath: manifestURL.path)[.type] as? FileAttributeType) == .typeRegular,
              let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
            throw Refused("\(folder.lastPathComponent) has no readable \(manifestFile).")
        }
        guard manifest.format == 1 else { throw Refused("Move format \(manifest.format) is newer than this harness.") }
        var listed: [String: File] = [:]
        for file in manifest.files {
            guard isAllowed(file.path), listed.updateValue(file, forKey: file.path) == nil else {
                throw Refused("The manifest lists a file that can't be part of a move: \(file.path)")
            }
        }
        guard let walk = files.enumerator(atPath: folder.path) else { throw Refused("Couldn't read \(folder.path).") }
        var found: Set<String> = []
        while let relative = walk.nextObject() as? String {
            let type = walk.fileAttributes?[.type] as? FileAttributeType
            if type == .typeDirectory, relative == artifactsFolder || relative.hasPrefix(artifactsFolder + "/") { continue }
            guard type == .typeRegular else { throw Refused("The move folder holds something that isn't a file: \(relative)") }
            if relative == manifestFile { continue }
            if listed[relative] == nil, isFinderClutter(relative) { continue }
            guard listed[relative] != nil else { throw Refused("The move folder holds a file its manifest doesn't list: \(relative)") }
            found.insert(relative)
        }
        if let missing = Set(listed.keys).subtracting(found).sorted().first {
            throw Refused("The move folder is missing \(missing).")
        }
        for file in manifest.files {
            let url = folder.appending(path: file.path)
            let size = (try files.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
            guard size == file.size, try sha256(ofFile: url) == file.sha256 else {
                throw Refused("\(file.path) in the move folder isn't the file that was exported.")
            }
        }
        return (manifest, Hashing.sha256(data))
    }

    /// Files macOS adds on its own: Finder's `.DS_Store`, and `._*` (AppleDouble) when copying via a drive that
    /// isn't APFS or HFS+. Never part of a move, and not refused in a move folder.
    static func isFinderClutter(_ path: String) -> Bool {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return name == ".DS_Store" || name.hasPrefix("._")
    }

    /// Paths a move folder may hold: the ledger, the local tracker, the refs and evidence files.
    static func isAllowed(_ path: String) -> Bool {
        if [ledgerFile, trackerFile, refsFile].contains(path) { return true }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count > 1 && parts[0] == Substring(artifactsFolder)
            && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func sha256(ofFile url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Files under `folder`, relative, sorted; anything that isn't a plain file or folder is refused.
    static func regularFiles(under folder: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        guard let walk = FileManager.default.enumerator(atPath: folder.path) else {
            throw Refused("Couldn't read \(folder.path).")
        }
        var paths: [String] = []
        while let relative = walk.nextObject() as? String {
            switch walk.fileAttributes?[.type] as? FileAttributeType {
            case .typeDirectory?: continue
            case .typeRegular?: if !isFinderClutter(relative) { paths.append(relative) }
            default: throw Refused("\(folder.lastPathComponent)/\(relative) isn't a plain file; move it away first.")
            }
        }
        return paths.sorted()
    }

    // MARK: The repo

    /// `git` in `directory`, failing on a non-zero exit.
    @discardableResult
    static func git(_ arguments: [String], in directory: URL, environment: [String: String] = [:],
                    timeout: Duration = .seconds(600)) async throws -> String {
        let result = try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments, in: directory,
                                                 timeout: timeout, environmentPolicy: .harness, environment: environment)
        guard result.status == 0 else {
            throw Refused("git \(arguments.prefix(2).joined(separator: " ")) failed: "
                          + result.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))
        }
        return result.output
    }

    /// The same first commit the repo's identity is made from.
    static func rootCommit(of location: RepositoryLocation) async throws -> String {
        let roots = try await git(["rev-list", "--max-parents=0", location.branch], in: location.root)
            .split(whereSeparator: \.isNewline).map(String.init).filter(isObjectID).sorted()
        guard let first = roots.first else { throw Refused("Couldn't read the first commit of \(location.branch).") }
        return first
    }

    static func remoteURL(_ remote: String, in root: URL) async throws -> String {
        guard let url = try? await git(["remote", "get-url", remote], in: root)
            .trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else {
            throw Refused("The clone has no remote '\(remote)': the move is recorded there, so both Macs need it.")
        }
        return url
    }

    /// `git@github.com:Owner/Repo.git`, `ssh://git@github.com/Owner/Repo` and `https://github.com/Owner/Repo.git`
    /// are one repo.
    static func normalizedRemote(_ url: String) -> String {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = text.range(of: "://") {
            text = String(text[scheme.upperBound...])
        } else if !text.hasPrefix("/"), let colon = text.firstIndex(of: ":") {
            text.replaceSubrange(colon...colon, with: "/")
        } else {
            return URL(filePath: text).standardizedFileURL.path
        }
        if let at = text.firstIndex(of: "@"), text[..<at].allSatisfy({ $0 != "/" }) {
            text = String(text[text.index(after: at)...])
        }
        while text.hasSuffix("/") { text.removeLast() }
        if text.hasSuffix(".git") { text.removeLast(4) }
        return text.lowercased()
    }

    /// The harness's refs that move, by name.
    static func harnessRefs(in root: URL) async throws -> [Ref] {
        let listing = try await git(["for-each-ref", "--format=%(objectname) %(refname)"] + movingRefs, in: root)
        return listing.split(whereSeparator: \.isNewline).compactMap { line -> Ref? in
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, isObjectID(parts[0]), movingRefs.contains(where: parts[1].hasPrefix) else { return nil }
            return Ref(name: parts[1], object: parts[0])
        }.sorted { $0.name < $1.name }
    }

    struct RegisteredWorktree {
        let path: String
        let branch: String?
        let commit: String
        let prunable: Bool
    }

    static func registeredWorktrees(in root: URL) async throws -> [RegisteredWorktree] {
        let listing = try await git(["worktree", "list", "--porcelain"], in: root)
        var result: [RegisteredWorktree] = []
        for block in listing.components(separatedBy: "\n\n") {
            var path: String?, branch: String?, commit = "", prunable = false
            for line in block.split(whereSeparator: \.isNewline) {
                if line.hasPrefix("worktree ") { path = String(line.dropFirst(9)) }
                if line.hasPrefix("HEAD ") { commit = String(line.dropFirst(5)) }
                if line.hasPrefix("branch ") { branch = String(line.dropFirst(7)) }
                if line.hasPrefix("prunable") { prunable = true }
            }
            if let path { result.append(RegisteredWorktree(path: path, branch: branch, commit: commit, prunable: prunable)) }
        }
        return result
    }

    /// `path` with links resolved, so two spellings of one folder compare equal (`/var` is `/private/var`).
    static func realPath(_ path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func isObjectID(_ text: String) -> Bool {
        (text.count == 40 || text.count == 64) && text.allSatisfy(\.isHexDigit)
    }

    static let gitIdentity = ["GIT_AUTHOR_NAME": "AgentOS harness", "GIT_AUTHOR_EMAIL": "agentos@localhost",
                              "GIT_COMMITTER_NAME": "AgentOS harness", "GIT_COMMITTER_EMAIL": "agentos@localhost"]

    // MARK: The move on the remote

    /// What the remote says about a move: `refs/agentos/moves/<move>`, a commit whose message carries these.
    struct Record: Equatable {
        enum State: String { case pending, claimed }
        var moveID: String
        var state: State
        var source: String
        var sealedHash: String
        var manifest: String
        var claimedBy: String?
        var machine: String?

        var message: String {
            var lines = ["AgentOS harness move", "", "move: \(moveID)", "state: \(state.rawValue)", "source: \(source)",
                         "sealed: \(sealedHash)", "manifest: \(manifest)"]
            if let claimedBy { lines.append("claimed-by: \(claimedBy)") }
            if let machine { lines.append("machine: \(machine)") }
            return lines.joined(separator: "\n")
        }

        static func parse(_ message: String) -> Record? {
            var fields: [String: String] = [:]
            for line in message.split(separator: "\n") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                fields[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard let move = fields["move"], let state = fields["state"].flatMap(State.init(rawValue:)),
                  let source = fields["source"], let sealed = fields["sealed"], let manifest = fields["manifest"]
            else { return nil }
            return Record(moveID: move, state: state, source: source, sealedHash: sealed, manifest: manifest,
                          claimedBy: fields["claimed-by"], machine: fields["machine"])
        }
    }

    static func ref(for moveID: String) -> String { refPrefix + moveID }

    /// The move as the remote has it now, and its commit; nil when the remote has none. Throws when the remote
    /// can't be read: a move is never decided without it.
    static func readRecord(_ moveID: String, remote: String, in root: URL,
                           github: GitHubGitAuthentication = .unchanged) async throws -> (Record, commit: String)? {
        let ref = ref(for: moveID)
        let listing: String
        do {
            listing = try await github.run(["ls-remote", remote, ref]) {
                try await git($0, in: root, environment: $1, timeout: .seconds(120))
            }
        } catch {
            throw Refused("Couldn't reach the remote '\(remote)', where the move is recorded: \(error)")
        }
        guard RepositoryLease.objectID(in: listing, ref: ref) != nil else { return nil }
        let seen = "refs/agentos/moves-seen/\(moveID)"
        _ = try await github.run(["fetch", "--quiet", "--no-write-fetch-head", "--no-tags", remote, "+\(ref):\(seen)"]) {
            try await git($0, in: root, environment: $1, timeout: .seconds(120))
        }
        // What was fetched, which may be newer than what was listed: the compare-and-swap expects this one.
        let commit = try await git(["rev-parse", "--verify", "--quiet", seen + "^{commit}"], in: root)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let message = try await git(["log", "-1", "--format=%B", commit], in: root)
        guard let record = Record.parse(message), record.moveID == moveID else {
            throw Refused("The remote's record of move \(moveID.prefix(8)) can't be read.")
        }
        return (record, commit)
    }

    enum Written { case written, rejected }

    /// Writes `record` as the move's ref if the remote still has `expected` (nil: no ref yet).
    static func write(_ record: Record, replacing expected: String?, remote: String, in root: URL,
                      github: GitHubGitAuthentication = .unchanged) async throws -> Written {
        let emptyTree = try RepositoryLease.objectID(in: await git(["hash-object", "-t", "tree", "-w", "/dev/null"], in: root))
        let commit = try RepositoryLease.objectID(in: await git(["commit-tree", emptyTree, "-m", record.message], in: root,
                                                                environment: gitIdentity))
        let ref = ref(for: record.moveID)
        let output: String
        do {
            _ = try await github.run(["push", "--quiet", "--no-verify", "--force-with-lease=\(ref):\(expected ?? "")",
                                      remote, "\(commit):\(ref)"]) { arguments, environment in
                let result = try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments, in: root,
                                                         timeout: .seconds(120), environmentPolicy: .harness, environment: environment)
                guard result.status == 0 else { throw Refused(result.output) }
                return result.output
            }
            return .written
        } catch {
            output = String(describing: error)
        }
        if output.contains("stale info") || output.contains("rejected") { return .rejected }
        throw Refused("Couldn't record the move on the remote '\(remote)': "
                      + output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))
    }
}
