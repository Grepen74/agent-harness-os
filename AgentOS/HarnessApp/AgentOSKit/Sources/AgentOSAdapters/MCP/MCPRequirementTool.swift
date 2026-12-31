import AgentOSCore
import Foundation

/// Files a GitHub issue with the active `gh` login, without approving work.
public struct MCPRequirementTool: Sendable {
    static let name = "create_requirement"

    private let tracker: RepoConfig.Tracker?
    private let remote: String?
    private let transport: (any GitHubTransport)?

    public init(config: RepoConfig, remote: String?, transport: (any GitHubTransport)?) {
        self.init(tracker: config.tracker, remote: remote, transport: transport)
    }

    init(tracker: RepoConfig.Tracker?, remote: String?, transport: (any GitHubTransport)?) {
        self.tracker = tracker
        self.remote = remote
        self.transport = transport
    }

    public func call(name: String, arguments: Data) async throws -> Data {
        let result: [String: Any]
        do {
            guard name == Self.name else { throw Failure("Unknown tool. Use tools/list to see available tools.") }
            result = try await MCPToolResult.response(file(arguments: arguments))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            result = MCPToolResult.response(String(describing: error), isError: true)
        }
        return try JSONSerialization.data(withJSONObject: result)
    }

    func file(arguments: Data) async throws -> String {
        let github = transport ?? (tracker?.type == RepoConfig.Tracker.githubIssues
            ? GhCLITransport.locate().map { GhCLITransport(executable: $0) } : nil)
        let (choice, findings) = TrackerChoice.resolve(tracker, remote: remote, hasGitHubCLI: github != nil)
        if let blocker = findings.first(where: { $0.severity == .blocker }) {
            throw Failure([blocker.title, blocker.suggestion].compactMap { $0 }.joined(separator: " "))
        }
        guard case .githubIssues(let repo, _) = choice, let github else {
            throw Failure("Use the harness app to file this requirement: the local tracker lives in the app's storage.")
        }

        let input: Requirement
        do {
            input = try JSONDecoder().decode(Requirement.self, from: arguments)
        } catch let error as DecodingError {
            throw Failure("Expected title and description strings and acceptanceCriteria and blockedBy arrays of strings: \(error)")
        }
        guard !input.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("Enter a non-empty title for the requirement.")
        }
        let issue = try await GitHubIssuesTracker(repo: repo, transport: github).createTicket(
            title: input.title, description: input.description, acceptanceCriteria: input.acceptanceCriteria,
            blockedBy: input.blockedBy, byHarness: false)
        let key = GitHubIssuesTracker.key(issue.number)
        guard let url = issue.htmlUrl, !url.isEmpty else {
            throw Failure("GitHub created \(key) but did not return its URL. Look up the issue in \(repo).")
        }
        return try MCPToolResult.text(FiledIssue(key: key, url: url))
    }

    private struct Requirement: Decodable {
        let title: String
        let description: String
        let acceptanceCriteria: [String]
        let blockedBy: [String]
    }

    private struct FiledIssue: Encodable {
        let key: String
        let url: String
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
