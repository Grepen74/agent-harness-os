import AgentOSCore
import Foundation

struct MCPWorkTools: Sendable {
    let repo: URL
    let harnessSettings: HarnessSettings

    static var definitions: [[String: Any]] {
        let string = ["type": "string"]
        let strings: [String: Any] = ["type": "array", "items": string]
        return [
            definition("list_work", "List requirements and leaves with harness status and attention reasons."),
            definition("show_ticket", "Read a ticket's harness status, run outcomes, evidence and next steps, plus its tracker text.",
                       properties: ["ticket": string], required: ["ticket"]),
            definition("running_now", "List current harness runs from the ledger."),
            definition(MCPRequirementTool.name, "File a GitHub issue as a requirement without approving work.",
                       properties: ["title": string, "description": string, "acceptanceCriteria": strings, "blockedBy": strings],
                       required: ["title", "description", "acceptanceCriteria", "blockedBy"]),
        ]
    }

    private static func definition(_ name: String, _ description: String,
                                   properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        ["name": name, "description": description,
         "inputSchema": ["type": "object", "properties": properties, "required": required]]
    }

    func call(_ name: String, arguments: [String: Any]) async throws -> String {
        guard Self.definitions.contains(where: { $0["name"] as? String == name }) else {
            throw Failure("Unknown tool. Use tools/list to see available tools.")
        }
        let location: RepositoryLocation
        switch await ReadinessScanner().locate(repo) {
        case .repo(let found): location = found
        case .blocked(let blocked):
            throw Failure("Cannot locate this repository: \(blocked.scan.summary)")
        }
        let store = RepositoryStorage.ledgerStore(for: location.identity)
        switch name {
        case "list_work":
            let state = WorkingState(replaying: try Self.snapshot(store))
            let attention = Dictionary(grouping: state.attentionList, by: { $0.node.id })
            func row(_ node: NodeState, leaves: [WorkRow]? = nil) -> WorkRow {
                WorkRow(ticket: node.ticket, title: MCPTicketText.block(node.spec.title), phase: node.phase,
                        status: state.status(of: node), attentionReasons: (attention[node.id] ?? []).map {
                    WorkingState.attentionText(for: $0.node, reason: $0.reason)
                }, leaves: leaves)
            }
            return try MCPToolResult.text(WorkList(requirements: state.roots.map { root in
                row(root, leaves: state.requirementLeaves(for: root.id).map { row($0) })
            }))
        case "show_ticket":
            let key = try MCPReadTools.ticketKey((arguments["ticket"] ?? arguments["key"]) as? String)
            let records = try Self.snapshot(store)
            let state = WorkingState(replaying: records)
            let node = try MCPReadTools.node(for: key, in: state)
            let config = try await Self.config(at: location)
            let allowed = EffectivePolicy.resolve(harness: harnessSettings, repo: config,
                                                  defaultBranch: location.branch).policy.allowedSignals
            let choice = try await Self.tracker(at: location, config: config?.tracker)
            let ticket = try await Self.ticket(key, from: choice, storage: store.fileURL.deletingLastPathComponent())
            return try MCPToolResult.text(MCPReadTools.detail(of: node, in: state, records: records,
                                                             allowedSignals: allowed, ticket: ticket))
        case "running_now":
            let state = WorkingState(replaying: try Self.snapshot(store))
            return try MCPToolResult.text(MCPReadTools.running(in: state, now: Date()))
        case MCPRequirementTool.name:
            let config = try await Self.config(at: location)
            let remote = try await Self.trackerRemote(at: location, config: config?.tracker)
            let tool = MCPRequirementTool(tracker: config?.tracker, remote: remote, transport: nil)
            return try await tool.file(arguments: JSONSerialization.data(withJSONObject: arguments))
        default:
            throw Failure("Unknown tool. Use tools/list to see available tools.")
        }
    }

    private static func snapshot(_ store: FileLedgerStore) throws -> [RecordedEvent] {
        let records = try store.loadSnapshot()
        let intact = Ledger.intactPrefixCount(of: records)
        guard intact == records.count else {
            throw LedgerError.unreadable("chain broken at record \(intact)")
        }
        return records
    }

    private static func git(_ arguments: [String], at location: RepositoryLocation) async throws -> ProcessRunner.Result {
        try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments, in: location.root, timeout: .seconds(60))
    }

    private static func config(at location: RepositoryLocation) async throws -> RepoConfig? {
        let listed = try await git(["ls-tree", "--name-only", location.commit, "--", RepoConfig.path], at: location)
        guard listed.status == 0 else { throw Failure("Cannot check for \(RepoConfig.path) on the default branch.") }
        guard !listed.output.isEmpty else { return nil }
        let file = try await git(["show", "\(location.commit):\(RepoConfig.path)"], at: location)
        guard file.status == 0 else { throw Failure("Cannot read \(RepoConfig.path) on the default branch.") }
        return try RepoConfig.parse(file.output).config
    }

    private static func tracker(at location: RepositoryLocation, config: RepoConfig.Tracker?) async throws -> TrackerChoice {
        let remote = try await trackerRemote(at: location, config: config)
        let (choice, findings) = TrackerChoice.resolve(config, remote: remote, hasGitHubCLI: GhCLITransport.locate() != nil)
        if choice == .local, let blocker = findings.first(where: { $0.severity == .blocker }) {
            throw Failure(blocker.title)
        }
        return choice
    }

    private static func trackerRemote(at location: RepositoryLocation, config: RepoConfig.Tracker?) async throws -> String? {
        guard config?.type == RepoConfig.Tracker.githubIssues, config?.repo == nil else { return nil }
        let result = try await git(["remote", "get-url", "origin"], at: location)
        return result.status == 0 ? result.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    private static func ticket(_ key: String, from choice: TrackerChoice, storage: URL) async throws -> Ticket? {
        switch choice {
        case .local:
            let store = FileTicketStore(fileURL: storage.appending(path: "tracker.json"))
            return try store.load().first { $0.key == key }
        case .githubIssues(let repo, let project):
            guard let gh = GhCLITransport.locate() else { throw Failure("Install and sign in to gh to read GitHub tickets.") }
            let tracker = GitHubIssuesTracker(repo: repo, transport: GhCLITransport(executable: gh), project: project)
            let ticket = await tracker.ticket(key)
            if !(await tracker.takeProblems()).isEmpty {
                throw Failure("GitHub could not read all ticket data. Check gh authentication and try again.")
            }
            return ticket
        }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private struct WorkList: Encodable { let requirements: [WorkRow] }

    private struct WorkRow: Encodable {
        let ticket: String
        let title: String
        let phase: Phase
        let status: String
        let attentionReasons: [String]
        let leaves: [WorkRow]?
    }
}
