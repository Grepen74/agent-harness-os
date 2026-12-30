import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_298Tests {
    enum Tool: String, CaseIterable, Sendable {
        case listWork = "list_work"
        case showTicket = "show_ticket"
        case runningNow = "running_now"
        case createRequirement = "create_requirement"

        var arguments: [String: Any] {
            switch self {
            case .listWork, .runningNow: [:]
            case .showTicket: ["ticket": "WORK-1"]
            case .createRequirement:
                [
                    "title": "An offline fixture requirement", "description": "Its description",
                    "acceptanceCriteria": ["A person can file it"], "blockedBy": [],
                ]
            }
        }
    }

    struct Reply: Decodable, Sendable {
        struct Initialization: Decodable, Sendable {
            struct ServerInfo: Decodable, Sendable { let name: String }
            struct Capabilities: Decodable, Sendable {
                struct Tools: Decodable, Sendable {}
                let tools: Tools?
            }
            let protocolVersion: String?
            let serverInfo: ServerInfo?
            let capabilities: Capabilities?
        }

        struct WorkRow: Decodable, Sendable {
            let ticket: String
            let title: String
            let phase: Phase
            let status: String
            let attentionReasons: [String]
            let leaves: [WorkRow]?
        }

        struct Result: Decodable, Sendable {
            struct Tool: Decodable, Sendable { let name: String }
            struct Content: Decodable, Sendable {
                let type: String
                let text: String?
            }
            struct Work: Decodable, Sendable { let requirements: [WorkRow]? }
            let tools: [Tool]?
            let content: [Content]?
            let structuredContent: Work?
            let isError: Bool?
        }

        struct RPCError: Decodable, Sendable { let message: String }
        let jsonrpc: String
        let id: Int
        let result: Result?
        let error: RPCError?
        var isError: Bool { error != nil || result?.isError == true }
        var errorText: String {
            ([error?.message].compactMap { $0 } + (result?.content ?? []).compactMap(\.text)).joined(separator: "\n")
        }

        func requirements() throws -> [WorkRow] {
            try #require(!isError, "list_work returned an error: \(errorText)")
            if let rows = result?.structuredContent?.requirements { return rows }
            let text = try #require(
                result?.content?.first { $0.type == "text" }?.text,
                "list_work must return requirements")
            return try #require(JSONDecoder().decode(Result.Work.self, from: Data(text.utf8)).requirements)
        }
    }

    struct Fixture: Sendable {
        private final class BundleMarker: NSObject {}

        struct Exchange: Sendable {
            let initialization: Reply.Initialization
            let reply: Reply
            let replyLine: String
            let before: Data
            let after: Data
            let stderr: String
        }

        static let rootTitle = "Show the dashboard"
        static let rootDescription = "The accepted description"
        static let rootComment = "Casey's comment about the chart legend"
        private static let commit = "6781b27a1100f554dc396bb61f2dd56cafeb031e"
        private let directory: URL
        private let repo: URL
        let ledgerURL: URL
        let state: WorkingState

        static func make() async throws -> Self {
            let parent =
                ProcessInfo.processInfo.environment["AGENTOS_GH298_SCRATCH"]
                .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? URL.temporaryDirectory
            let directory = parent.resolvingSymlinksInPath().appending(path: "GH-298-\(UUID().uuidString)")
            let repo = directory.appending(path: "repo under test")
            do {
                try Self.installReadOnlyGitFixture(in: repo)

                let name = repo.lastPathComponent.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
                let identity = "\(name)-\(Hashing.sha256(commit + "\n" + repo.path).prefix(12))"
                let storage = directory.appending(path: "Library/Application Support/AgentOS/repos")
                let store = RepositoryStorage.ledgerStore(for: identity, in: storage)
                let ledger = try Ledger(store: store)
                let root = Self.node("WORK-1", title: rootTitle)
                var ticket = Ticket(
                    key: "WORK-1", title: rootTitle, description: rootDescription,
                    acceptanceCriteria: [], createdBy: .human("Casey"))
                ticket.comments = [Comment(author: .human("Casey"), text: rootComment)]
                try FileTicketStore(fileURL: store.fileURL.deletingLastPathComponent().appending(path: "tracker.json"))
                    .save([ticket])
                let leaf = Self.node("WORK-2", title: "Draw the chart", parent: root.id, id: "\(root.id).1")
                let ready = Self.node("WORK-3", title: "Add a legend", parent: root.id, id: "\(root.id).2")
                let independent = Self.node("WORK-4", title: "Export the chart")
                let records = try await ledger.append([
                    .init(node: root.id, by: .reconciler, kind: .nodeCreated(spec: root, ticket: "WORK-1")),
                    .init(node: root.id, by: .reconciler, kind: .phaseChanged(to: .split)),
                    .init(
                        node: root.id, by: .reconciler,
                        kind: .ticketDescriptionObserved(
                            ticket: "WORK-1",
                            description: TicketDescription(
                                body: rootDescription, acceptedAt: nil, heldEditor: "Casey"))),
                    .init(node: leaf.id, by: .reconciler, kind: .nodeCreated(spec: leaf, ticket: "WORK-2")),
                    .init(node: leaf.id, by: .reconciler, kind: .phaseChanged(to: .checking)),
                    .init(
                        node: leaf.id, by: .reconciler,
                        kind: .flagSet(.escalated, reason: "The chart data is missing. Restore it and add harness:retry.")
                    ),
                    .init(
                        node: leaf.id, by: .reconciler,
                        kind: .flagSet(.needsInput, reason: "WORK-2: Confirm which chart should be shown.")),
                    .init(node: ready.id, by: .reconciler, kind: .nodeCreated(spec: ready, ticket: "WORK-3")),
                    .init(node: ready.id, by: .reconciler, kind: .phaseChanged(to: .ready)),
                    .init(node: independent.id, by: .reconciler, kind: .nodeCreated(spec: independent, ticket: "WORK-4")),
                ])
                return Self(
                    directory: directory, repo: repo, ledgerURL: store.fileURL, state: WorkingState(replaying: records))
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }

        private static func node(_ ticket: String, title: String, parent: NodeID? = nil, id: NodeID? = nil) -> NodeSpec {
            NodeSpec(
                id: id ?? "wn-\(ticket)", parent: parent, kind: parent == nil ? .composite : .leaf,
                title: title, intent: "Fixture specification", acceptanceCriteria: [])
        }

        // One offline commit with a local-tracker config. Loose Git objects let the CLI use real read-only Git.
        private static func installReadOnlyGitFixture(in repo: URL) throws {
            let git = repo.appending(path: ".git")
            let objects = [
                ("75987fe35f7de78bde37a784122dc64cee28904b", // .agentos/config.json
                 "eJxLyslPUjA1ZahWKilKTM5OLVKyAjIrC1KVrJRy8pMTc5RqdZRKUotLQOLJ+bm5iXkpQKmSotJUpdpaLgCW2xTg"),
                ("1d0374effc640318f15d768d06c43fa89614e9cb", // .agentos tree
                 "eJwrKUpNVTC2ZDA0MDAzMVFIzs9Ly0zXyyrOz2MonVH/OL72efc98+UtQrrHfN5pTPAGAHvyEik="),
                ("8974f2659ed837e672f389ecffa00f9e88f78afe", // root tree
                 "eJwrKUpNVTA2ZTAxAAIFvcT01LyS/GIGWeaS939SmCU+xpb1sh2xXzFN5OVpACX9D8o="),
                (commit, "eJyVjcEKwjAQBT3nK/YuSGxtk4CIJ69+Q0jf4kLalLiV+veK+gPOaS7DpDKOorR33UYrQD64Azd9FzD41qF3Dbc"
                    + "+IDFHaznAe3Y+Mkxc9FYqXWTVpYKO/JUz1jjOGTuZHjHLcCJLW/vGpM9J8U9jrsxZJlDFXO6ipT7pF5kX76c9/Q=="),
            ]
            for (oid, compressed) in objects {
                let fanout = git.appending(path: "objects").appending(path: String(oid.prefix(2)))
                try FileManager.default.createDirectory(at: fanout, withIntermediateDirectories: true)
                try #require(Data(base64Encoded: compressed)).write(to: fanout.appending(path: String(oid.dropFirst(2))))
            }
            try FileManager.default.createDirectory(at: git.appending(path: "refs/heads"), withIntermediateDirectories: true)
            try Data("ref: refs/heads/main\n".utf8).write(to: git.appending(path: "HEAD"))
            try Data("\(commit)\n".utf8).write(to: git.appending(path: "refs/heads/main"))
        }

        func exchange(_ tool: Tool) async throws -> Exchange {
            try await exchange(method: "tools/call", tool: tool)
        }

        func exchange(method: String, tool: Tool? = nil) async throws -> Exchange {
            let products = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()
            let executable = products.appending(path: "agentos")
            try #require(
                FileManager.default.isExecutableFile(atPath: executable.path),
                "Expected SwiftPM's agentos executable next to the test bundle")
            let input = Pipe()
            let output = Pipe()
            let stderr = directory.appending(path: "stderr")
            try Data().write(to: stderr)
            let stderrHandle = try FileHandle(forWritingTo: stderr)
            defer { try? stderrHandle.close() }

            let finished = TestGate()
            let startupBytes = try Data(contentsOf: ledgerURL)
            let process = Process()
            process.executableURL = executable
            process.arguments = ["mcp", repo.path]
            process.currentDirectoryURL = directory
            process.environment = [
                "HOME": directory.path, "CFFIXED_USER_HOME": directory.path, "TMPDIR": directory.path,
                "PATH": "/usr/bin:/bin", "GIT_ALLOW_PROTOCOL": "file", "GIT_CONFIG_NOSYSTEM": "1",
            ]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = stderrHandle
            process.terminationHandler = { _ in finished.open() }
            try process.run()
            defer {
                try? input.fileHandleForWriting.close()
                if process.isRunning { process.terminate() }
            }

            return try await withHangGuard("agentos mcp stdio exchange (\(tool?.rawValue ?? method))") {
                let writer = input.fileHandleForWriting
                var lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
                try Self.send(
                    [
                        "jsonrpc": "2.0", "id": 1, "method": "initialize",
                        "params": [
                            "protocolVersion": "2024-11-05", "capabilities": [:],
                            "clientInfo": ["name": "GH-298 acceptance client", "version": "1"],
                        ],
                    ], to: writer)
                let line = try Self.requireLine(try await lines.next(), stderr: stderr, method: "initialize")
                struct InitReply: Decodable {
                    let jsonrpc: String
                    let id: Int
                    let result: Reply.Initialization
                }
                let initReply = try JSONDecoder().decode(InitReply.self, from: Data(line.utf8))
                try #require(initReply.jsonrpc == "2.0" && initReply.id == 1)
                try Self.send(["jsonrpc": "2.0", "method": "notifications/initialized"], to: writer)

                let before = try Data(contentsOf: ledgerURL)
                #expect(before == startupBytes, "Opening the ledger and initializing MCP must not change it")
                var request: [String: Any] = ["jsonrpc": "2.0", "method": method, "id": 2]
                if let tool { request["params"] = ["name": tool.rawValue, "arguments": tool.arguments] }
                try Self.send(request, to: writer)
                let replyLine = try Self.requireLine(
                    try await lines.next(), stderr: stderr, method: tool?.rawValue ?? method)
                let reply = try JSONDecoder().decode(Reply.self, from: Data(replyLine.utf8))
                try #require(reply.jsonrpc == "2.0" && reply.id == 2)
                let after = try Data(contentsOf: ledgerURL)
                try writer.close()
                try await finished.wait()
                #expect(try Data(contentsOf: ledgerURL) == after, "The server changed the ledger while shutting down")
                return Exchange(
                    initialization: initReply.result, reply: reply, replyLine: replyLine, before: before, after: after,
                    stderr: try String(contentsOf: stderr, encoding: .utf8))
            }
        }

        private static func send(_ object: [String: Any], to writer: FileHandle) throws {
            var bytes = try JSONSerialization.data(withJSONObject: object)
            bytes.append(0x0A)
            try writer.write(contentsOf: bytes)
        }

        private static func requireLine(_ line: String?, stderr: URL, method: String) throws -> String {
            let diagnostic = try String(contentsOf: stderr, encoding: .utf8)
            return try #require(line, "agentos mcp closed stdout without answering \(method). Stderr: \(diagnostic)")
        }
    }
}
