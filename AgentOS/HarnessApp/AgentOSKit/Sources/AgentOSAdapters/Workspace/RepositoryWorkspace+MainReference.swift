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
                ], in: root, timeout: .seconds(120))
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

    private func remoteMainTip(_ ref: String) async throws -> String? {
        let result = try await ProcessRunner.run(
            "/usr/bin/env", ["git", "rev-parse", "--verify", "--quiet", ref + "^{commit}"], in: root)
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
