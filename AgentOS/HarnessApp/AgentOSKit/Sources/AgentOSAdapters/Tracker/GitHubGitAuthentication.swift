import Foundation

/// How the harness's own git commands that reach GitHub (pushing a requirement branch, the lease and move refs) sign
/// in: through the GitHub CLI, as the same account as its API calls (`GhCLITransport`), rather than whatever credential
/// helper the Mac has (a keychain entry can be another account). With an account, that account's token is passed to
/// the one git command only; it never goes into the ledger, logs, error messages or agents' environments. Without
/// `gh`, git signs in as it otherwise would.
public struct GitHubGitAuthentication: Sendable {
    public typealias Git = @Sendable (_ arguments: [String], _ environment: [String: String]) async throws -> String

    let gh: GhCLITransport?

    /// Signs in through `gh`'s login (and its token cache) for `account`, or its active login without one.
    public init(gh: GhCLITransport?) {
        self.gh = gh
    }

    /// Signs in as `account` (nil: `gh`'s active login) through the `gh` installed on this Mac, if any.
    public init(account: String?) {
        self.init(gh: GhCLITransport.locate().map { GhCLITransport(executable: $0, account: account) })
    }

    /// Git's own credential helpers, as without the harness.
    public static let unchanged = GitHubGitAuthentication(gh: nil)

    /// Options for before git's subcommand: github.com's credential helpers are reset to `gh`'s alone.
    var options: [String] {
        guard let gh else { return [] }
        let key = "credential.https://github.com.helper"
        return ["-c", "\(key)=", "-c", "\(key)=!'\(gh.executable)' auth git-credential"]
    }

    /// Runs `git` with `arguments` signed in this way. A failure that would show the token shows it masked instead.
    public func run(_ arguments: [String], environment: [String: String] = [:], git: Git) async throws -> String {
        guard let gh else { return try await git(arguments, environment) }
        let token = try await gh.environment()
        do {
            return try await git(options + arguments, environment.merging(token) { _, new in new })
        } catch {
            guard let value = token["GH_TOKEN"], String(describing: error).contains(value) else { throw error }
            throw GitHubError(description: String(describing: error).replacingOccurrences(of: value, with: "***"))
        }
    }
}
