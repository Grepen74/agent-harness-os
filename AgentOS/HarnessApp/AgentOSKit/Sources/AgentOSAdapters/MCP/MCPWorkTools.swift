import AgentOSCore
import Foundation

struct MCPWorkTools: Sendable {
    let repo: URL

    static var definitions: [[String: Any]] {
        let string = ["type": "string"]
        let strings: [String: Any] = ["type": "array", "items": string]
        return [
            definition("list_work", "List requirements and leaves with harness status and attention reasons."),
            definition("show_ticket", "Read a ticket's title, description, comments and harness status.",
                       properties: ["ticket": string], required: ["ticket"]),
            definition("running_now", "List current harness runs from the ledger."),
            definition("create_requirement", "File a requirement without approving work. Filing is not yet available from this server.",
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
            let state = try Self.snapshot(store)
            let attention = Dictionary(grouping: state.attentionList, by: { $0.node.id })
            func row(_ node: NodeState, leaves: [WorkRow]? = nil) -> WorkRow {
                WorkRow(ticket: node.ticket, title: MCPTicketText.block(node.spec.title), phase: node.phase,
                        status: state.status(of: node), attentionReasons: (attention[node.id] ?? []).map {
                    WorkingState.attentionText(for: $0.node, reason: $0.reason)
                }, leaves: leaves)
            }
            return try Self.text(WorkList(requirements: state.roots.map { root in
                row(root, leaves: state.requirementLeaves(for: root.id).map { row($0) })
            }))
        case "show_ticket":
            guard let key = arguments["ticket"] as? String, !key.isEmpty else {
                throw Failure("Provide a nonempty ticket key (see list_work).")
            }
            let state = try Self.snapshot(store)
            let choice = try await Self.tracker(at: location)
            let ticket = try await Self.ticket(key, from: choice, storage: store.fileURL.deletingLastPathComponent())
            let node = state.node(forTicket: key)
            guard let title = ticket?.title ?? node?.spec.title else {
                throw Failure("Unknown ticket. Use list_work to see tickets in the ledger.")
            }
            return try Self.text(TicketDetails(
                ticket: key, title: MCPTicketText.block(title),
                description: (ticket?.description ?? state.ticketDescriptions[key]?.body).map(MCPTicketText.block),
                comments: (ticket?.comments ?? []).map { MCPTicketText.block($0.text) },
                phase: node?.phase, status: node.map { state.status(of: $0) }))
        case "running_now":
            let state = try Self.snapshot(store)
            let now = Date()
            let nodeRuns = state.running.compactMap { node in node.activeRun.map { run in
                RunningRun(run: run.run, ticket: node.ticket, role: run.role, since: run.since, now: now)
            } }
            let previews = state.runningPreviews.values.map {
                RunningRun(run: $0.run, ticket: $0.ticket, role: .decomposer, since: $0.since, now: now)
            }
            let runs = (nodeRuns + previews).sorted {
                $0.elapsedSeconds == $1.elapsedSeconds ? $0.run < $1.run : $0.elapsedSeconds > $1.elapsedSeconds
            }
            return try Self.text(RunningList(runs: runs))
        case "create_requirement":
            switch try await Self.tracker(at: location) {
            case .local:
                throw Failure("Create this requirement in the harness app. The app is the sole writer of the local tracker.")
            case .githubIssues:
                throw Failure("MCP filing is not yet available. Create the requirement in GitHub Issues or the harness app.")
            }
        default:
            throw Failure("Unknown tool. Use tools/list to see available tools.")
        }
    }

    private static func snapshot(_ store: FileLedgerStore) throws -> WorkingState {
        let records = try store.loadSnapshot()
        let intact = Ledger.intactPrefixCount(of: records)
        guard intact == records.count else {
            throw LedgerError.unreadable("chain broken at record \(intact)")
        }
        return WorkingState(replaying: records)
    }

    private static func tracker(at location: RepositoryLocation) async throws -> TrackerChoice {
        func git(_ arguments: [String]) async throws -> ProcessRunner.Result {
            try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments, in: location.root, timeout: .seconds(60))
        }
        let listed = try await git(["ls-tree", "--name-only", location.commit, "--", RepoConfig.path])
        guard listed.status == 0 else { throw Failure("Cannot check for \(RepoConfig.path) on the default branch.") }
        guard !listed.output.isEmpty else { return .local }
        let file = try await git(["show", "\(location.commit):\(RepoConfig.path)"])
        guard file.status == 0 else { throw Failure("Cannot read \(RepoConfig.path) on the default branch.") }
        let config = try RepoConfig.parse(file.output).config.tracker
        let remote: String?
        if config?.type == RepoConfig.Tracker.githubIssues, config?.repo == nil {
            let result = try await git(["remote", "get-url", "origin"])
            remote = result.status == 0 ? result.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        } else {
            remote = nil
        }
        let (choice, findings) = TrackerChoice.resolve(config, remote: remote, hasGitHubCLI: GhCLITransport.locate() != nil)
        if choice == .local, let blocker = findings.first(where: { $0.severity == .blocker }) {
            throw Failure(blocker.title)
        }
        return choice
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

    private static func text(_ payload: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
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

    private struct TicketDetails: Encodable {
        let ticket: String
        let title: String
        let description: String?
        let comments: [String]
        let phase: Phase?
        let status: String?
    }

    private struct RunningList: Encodable { let runs: [RunningRun] }

    private struct RunningRun: Encodable {
        let run: RunID
        let ticket: String
        let role: AgentRole
        let elapsedSeconds: TimeInterval

        init(run: RunID, ticket: String, role: AgentRole, since: Date, now: Date) {
            self.run = run
            self.ticket = ticket
            self.role = role
            elapsedSeconds = max(0, now.timeIntervalSince(since))
        }
    }
}
