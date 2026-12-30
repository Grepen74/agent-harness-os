// API: MCPRequirementTool(config:remote:transport:).call(name:arguments:) handles
// create_requirement. Arguments are a JSON object with title, description,
// acceptanceCriteria and blockedBy. The MCP result has text content containing
// JSON {key, url} on success, or isError and explanatory text on failure.

import AgentOSAdapters
import AgentOSCore
import AgentOSSimulation
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_304Tests {
    @Test func filesOneIssueMatchingTheAppFormAndReturnsItsKeyAndURL() async throws {
        let input = Requirement(
            title: #"Export "ready" rows"#,
            description: "  Export **only** rows that are ready.\n\nKeep the `status` column.\n",
            acceptanceCriteria: ["Skip rows marked pending", "Preserve the original column order"],
            blockedBy: ["GH-17", "EXPORT-24"])
        let app = try FakeGh()
        defer { app.cleanUp() }
        let appTicket = await app.tracker.newTicket(
            title: input.title, description: input.description, acceptanceCriteria: input.acceptanceCriteria,
            blockedBy: input.blockedBy, by: .human(FakeGh.login))
        try #require(appTicket != nil, "The existing app filing path must work with fake gh.")
        let expected = try app.singleIssueCreation()

        let gh = try FakeGh()
        defer { gh.cleanUp() }
        let result = try await Self.file(input, on: gh).filedIssue()
        let submitted = try gh.singleIssueCreation()

        #expect(submitted.title == expected.title)
        #expect(submitted.body == expected.body)
        #expect(result.key == FakeGh.key)
        #expect(result.url == FakeGh.issueURL)
    }

    @Test func filesWithoutLabelsOrCommentsAndWaitsForHumanApproval() async throws {
        let gh = try FakeGh()
        defer { gh.cleanUp() }
        let input = Requirement(title: "Preserve row order", description: "Keep the original row order when exporting.",
                                acceptanceCriteria: ["Export rows in their original order"], blockedBy: [])
        let key = try await Self.file(input, on: gh).filedIssue().key
        let submitted = try gh.singleIssueCreation()
        #expect(submitted.labels?.isEmpty != false)
        let writes = try gh.requests().filter(\.isWrite)
        #expect(writes.map(\.path) == [FakeGh.collection],
                "Filing should only create the issue, not write any labels or comments.")

        let tracker = gh.tracker
        let ticket = try #require(await tracker.tickets().first { $0.key == key },
                                  "The MCP-filed issue must appear in the ordinary tracker listing.")
        #expect(ticket.title == input.title)
        #expect(ticket.createdBy == .human(FakeGh.login))
        #expect(ticket.labels.isEmpty)
        #expect(ticket.comments.isEmpty)

        let ledger = try Ledger()
        let workspace = SimulationWorkspace(root: gh.directory.appending(path: "simulation"))
        let checks = SwiftPMCheckRunner { _, _, _ in throw AgentFailure("Checks are not expected in this simulation.") }
        let reconciler = Reconciler(ledger: ledger, tracker: tracker, external: MockExternalSystem(fileURL: nil),
                                    workspace: workspace, artifacts: FileArtifactStore(directory: workspace.artifactsDirectory),
                                    checks: checks, team: .scripted)
        try await Self.runUntilIdle(reconciler)
        let waiting = await ledger.workingState()
        if let node = waiting.node(forTicket: ticket.key) {
            #expect(!waiting.hasGate(.breakdown, at: node.id))
            #expect(!waiting.hasGate(.build, at: node.id))
        }
        #expect(await ledger.allRecords().allSatisfy {
            if case .runStarted = $0.event.kind { return false }
            return true
        }, "Filing is not approval to start a breakdown or build.")

        try gh.applyBreakdownSignal()
        try await Self.runUntilIdle(reconciler)
        let approved = await ledger.workingState()
        let node = try #require(approved.node(forTicket: ticket.key),
                                "An ordinary human breakdown signal should pick up the MCP-filed issue.")
        #expect(approved.hasGate(.breakdown, at: node.id))
        #expect(!approved.hasGate(.build, at: node.id))
        #expect(await ledger.allRecords().contains {
            guard $0.event.node == node.id, case .runStarted(_, .decomposer) = $0.event.kind else { return false }
            return true
        }, "With the person's approval, the issue can start breakdown normally.")
    }

    @Test func localTrackerCreatesNothingAndExplainsWhyFilingNeedsTheApp() async throws {
        let gh = try FakeGh()
        defer { gh.cleanUp() }
        let input = Requirement(title: "Keep export settings", description: "Save the current export settings.",
                                acceptanceCriteria: ["Restore the saved settings"], blockedBy: [])

        let result = try await Self.file(input, on: gh, tracker: .init(type: RepoConfig.Tracker.local))

        #expect(try gh.requests().isEmpty, "Local filing must not fall back to GitHub.")
        try #require(result.isError == true, "A local repo must return an MCP tool error, not a filing result.")
        let message = result.text.lowercased()
        #expect(message.contains("local") && message.contains("tracker") && message.contains("app"))
        #expect(message.range(of: #"\b(?:use|open|requires?|needs?|only|must|available)\b"#, options: .regularExpression) != nil,
                "The error should direct the person to file in the app.")
        #expect(message.range(of: #"\b(?:storage|stores?|stored|kept|lives|owns|private)\b"#, options: .regularExpression) != nil,
                "The error should explain that the app stores the local tracker.")
    }

    private struct Requirement: Encodable, Sendable {
        let title: String
        let description: String
        let acceptanceCriteria: [String]
        let blockedBy: [String]
    }

    private struct ToolResult: Decodable {
        struct Content: Decodable {
            let type: String
            let text: String?
        }

        struct FiledIssue: Decodable {
            let key: String
            let url: String
        }

        let isError: Bool?
        let content: [Content]

        var text: String { content.filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n") }

        func filedIssue() throws -> FiledIssue {
            try #require(isError != true && !text.isEmpty, "Expected a filed issue's key and URL, got: \(text)")
            return try JSONDecoder().decode(FiledIssue.self, from: Data(text.utf8))
        }
    }

    private static func file(
        _ input: Requirement, on gh: FakeGh,
        tracker: RepoConfig.Tracker = .init(type: RepoConfig.Tracker.githubIssues, repo: FakeGh.repo)
    ) async throws -> ToolResult {
        let data = try await withHangGuard("Calling create_requirement") {
            let config = RepoConfig(test: .init(command: "swift test"), tracker: tracker)
            let tool = MCPRequirementTool(config: config, remote: nil, transport: gh.transport)
            return try await tool.call(name: "create_requirement", arguments: JSONEncoder().encode(input))
        }
        return try JSONDecoder().decode(ToolResult.self, from: data)
    }

    private static func runUntilIdle(_ reconciler: Reconciler) async throws {
        try await withHangGuard("Running the simulated reconciler to idle") {
            while true {
                try Task.checkCancellation()
                let round = await reconciler.runRound(waitForAgents: true)
                try #require(round.safeStop == nil, "The simulated reconciler stopped: \(round.safeStop ?? "")")
                if round.isIdle { return }
            }
        }
    }

    private struct FakeGh: Sendable {
        static let repo = "example-org/export-demo"
        static let collection = "repos/\(repo)/issues"
        static let number = 418
        static let key = "GH-\(number)"
        static let issueURL = "https://github.com/\(repo)/issues/\(number)"
        static let login = "app-user"

        struct Request: Decodable {
            let method: String
            let path: String
            let query: String?

            var isWrite: Bool {
                method != "GET" && !(path == "graphql" && query?.hasPrefix("query") == true)
            }
        }

        struct Submission: Decodable {
            let title: String
            let body: String
            let labels: [String]?
        }

        let directory: URL
        private var executable: URL { directory.appending(path: "gh") }
        private var log: URL { directory.appending(path: "requests.jsonl") }
        private var issue: URL { directory.appending(path: "issue.json") }
        var transport: GhCLITransport { GhCLITransport(executable: executable.path) }
        var tracker: GitHubIssuesTracker {
            GitHubIssuesTracker(repo: Self.repo, transport: transport, listInterval: .zero)
        }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "gh304-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                try Self.script.write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
                try Data().write(to: log)
            } catch {
                cleanUp()
                throw error
            }
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }

        func requests() throws -> [Request] {
            try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
                try JSONDecoder().decode(Request.self, from: Data($0.utf8))
            }
        }

        func singleIssueCreation() throws -> Submission {
            let creations = try requests().filter { $0.method == "POST" && $0.path == Self.collection }
            try #require(creations.count == 1, "Expected exactly one issue creation, got \(creations.count).")
            let data = try Data(contentsOf: directory.appending(path: "submission.json"))
            return try JSONDecoder().decode(Submission.self, from: data)
        }

        func applyBreakdownSignal() throws {
            let label = ["name": HarnessCommand.breakdown.label]
            let event: [String: Any] = ["event": "labeled", "label": label,
                                        "actor": ["login": Self.login, "type": "User"],
                                        "created_at": "2025-01-02T00:00:00Z"]
            let original = try JSONSerialization.jsonObject(with: Data(contentsOf: issue))
            var updated = try #require(original as? [String: Any])
            updated["labels"] = [label]
            updated["updated_at"] = event["created_at"]
            try JSONSerialization.data(withJSONObject: updated).write(to: issue)
            try JSONSerialization.data(withJSONObject: [event]).write(to: directory.appending(path: "events.json"))
        }

        private static let script = """
        #!/usr/bin/python3
        import json
        import sys
        from pathlib import Path

        root = Path(__file__).parent
        issue = root / "issue.json"
        args = sys.argv[1:]
        if args[:2] != ["api", "--method"]:
            sys.exit(f"Unexpected gh command: {args[:2]}")
        method, path = args[2], args[3].split("?", 1)[0]
        sent = json.loads(Path(args[args.index("--input") + 1]).read_text()) if "--input" in args else {}
        with (root / "requests.jsonl").open("a") as log:
            log.write(json.dumps({"method": method, "path": path, "query": sent.get("query")}) + "\\n")

        collection = "\(collection)"
        item = f"{collection}/\(number)"
        user = {"login": "\(login)", "type": "User"}
        if method == "POST" and path == collection:
            (root / "submission.json").write_text(json.dumps(sent))
            result = {"id": 10418, "number": \(number), "html_url": "\(issueURL)", "state": "open",
                      "title": sent["title"], "body": sent["body"], "user": user,
                      "updated_at": "2025-01-01T00:00:00Z", "labels": []}
            issue.write_text(json.dumps(result))
        elif method == "GET" and path == collection:
            result = [json.loads(issue.read_text())] if issue.exists() else []
        elif method == "GET" and path == item:
            result = json.loads(issue.read_text())
        elif method == "POST" and path == "graphql" and sent.get("query", "").startswith("query"):
            result = {"data": {"repository": {"issue": {"body": json.loads(issue.read_text())["body"]}}}}
        elif method == "GET" and path == f"{item}/events":
            events = root / "events.json"
            result = json.loads(events.read_text()) if events.exists() else []
        elif method == "GET" and path == f"{item}/comments":
            result = []
        elif method == "GET" and path == "repos/\(repo)/collaborators/\(login)/permission":
            result = {"permission": "write"}
        elif method == "DELETE" and path.startswith(f"{item}/labels/"):
            payload = json.loads(issue.read_text())
            payload["labels"] = []
            issue.write_text(json.dumps(payload))
            result = None
        elif method == "POST" and path in ["repos/\(repo)/labels", f"{item}/labels", f"{item}/comments"]:
            result = {}
        else:
            sys.exit(f"Unexpected gh API request: {method} {path}")
        print(json.dumps(result))
        """
    }
}
