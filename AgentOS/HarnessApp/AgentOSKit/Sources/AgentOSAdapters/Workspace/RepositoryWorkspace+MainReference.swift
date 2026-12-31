import AgentOSCore
import Foundation
import Synchronization

extension RepositoryWorkspace {
    private var originDefaultBranch: String {
        defaultBranch.hasPrefix("origin/") ? String(defaultBranch.dropFirst("origin/".count)) : defaultBranch
    }

    /// Selects one fetched commit for all main consumers, without touching any local branch or checkout.
    public func refreshMain(publishing: Bool) async throws -> String? {
        try await mainReferenceLock.withPermit {
            guard publishing else {
                mainReference.select(nil)
                return nil
            }
            let branch = originDefaultBranch
            let ref = "refs/remotes/origin/\(branch)"
            var failure: String?
            do {
                let result = try await ProcessRunner.run("/usr/bin/env", [
                    "git", "fetch", "--no-tags", "--no-write-fetch-head", "--no-auto-maintenance",
                    "--recurse-submodules=no", "origin", "+refs/heads/\(branch):\(ref)",
                ], in: root, timeout: .seconds(120), environmentPolicy: .harness)
                if result.status != 0 { failure = result.output.trimmingCharacters(in: .whitespacesAndNewlines) }
            } catch {
                failure = String(describing: error)
            }
            guard let commit = try await remoteMainTip(ref) else {
                throw AgentFailure("Could not fetch origin/\(branch): \(failure ?? "remote ref is missing"). " +
                    "No last fetched commit is available. Restore origin access, then run again.")
            }
            mainReference.select(commit)
            if let failure {
                return "Could not fetch origin/\(branch): \(failure). " +
                    "Using the last fetched commit \(commit.prefix(8)). Check origin access; the next round retries automatically."
            }
            return nil
        }
    }

    public func mainTip() async throws -> String { try await localMainTip() }

    public func committedWorkflowFile(at path: String) async throws -> CommittedWorkflowFile? {
        try await Self.committedWorkflowFile(at: path, in: root) { relative in
            let commit = try await localMainTip()
            return try await git(["--literal-pathspecs", "ls-tree", "-z", "-l", commit, "--", relative], in: root)
        }
    }

    public static func committedWorkflowFile(at path: String, commit: String, in root: URL) async throws -> CommittedWorkflowFile? {
        try await committedWorkflowFile(at: path, in: root) { relative in
            let tree = try await ProcessRunner.run(
                "/usr/bin/env", ["git", "--literal-pathspecs", "ls-tree", "-z", "-l", commit, "--", relative],
                in: root, timeout: .seconds(120), environmentPolicy: .harness)
            guard tree.status == 0 else {
                throw AgentFailure("Could not look up review instructions \(path): \(tree.output)")
            }
            return tree.output
        }
    }

    private static func committedWorkflowFile(at path: String, in root: URL,
                                               readTree: (String) async throws -> String) async throws -> CommittedWorkflowFile? {
        let parts = path.split(separator: "/")
        guard !path.hasPrefix("/"), !path.contains("\0"), !parts.contains("..") else {
            throw AgentFailure("Review instructions must name a repository-relative file.")
        }
        let relative = parts.filter { $0 != "." }.joined(separator: "/")
        guard !relative.isEmpty else { throw AgentFailure("Review instructions must name a file.") }
        let tree = try await readTree(relative)
        guard !tree.isEmpty else { return nil }
        let entry = tree.prefix { $0 != "\t" }.split(separator: " ")
        guard entry.count == 4, entry[1] == "blob", ["100644", "100755"].contains(entry[0]),
              let size = Int(entry[3]) else {
            throw AgentFailure("Review instructions \(path) must be a regular file on the selected default branch.")
        }
        let blobID = String(entry[2])
        let result = try await ProcessRunner.run(
            "/usr/bin/env", ["git", "cat-file", "blob", blobID], in: root, timeout: .seconds(120), environmentPolicy: .harness)
        guard result.status == 0, result.outputBytes.count == size else {
            throw AgentFailure("Could not read committed review instructions \(path) (blob \(blobID)).")
        }
        return CommittedWorkflowFile(blobID: blobID, contents: result.outputBytes)
    }

    private func remoteMainTip(_ ref: String) async throws -> String? {
        let result = try await ProcessRunner.run(
            "/usr/bin/env", ["git", "rev-parse", "--verify", "--quiet", ref + "^{commit}"], in: root, environmentPolicy: .harness)
        if result.status == 1 { return nil }
        guard result.status == 0 else { throw AgentFailure("Could not read \(ref): \(result.output)") }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

final class MainReferenceSelection: Sendable {
    private let state = Mutex<String?>(nil)

    var commit: String? { state.withLock { $0 } }

    func select(_ commit: String?) { state.withLock { $0 = commit } }
}
