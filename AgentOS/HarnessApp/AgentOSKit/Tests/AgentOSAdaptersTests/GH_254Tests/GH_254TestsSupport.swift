import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_254Tests {
    static let markedDay = Date(timeIntervalSince1970: 1_739_145_600) // 2025-02-10T00:00:00Z

    static func recurrence(_ name: String, marker: String, at date: Date = markedDay) -> [Hit] {
        [21, 31, 21].enumerated().map { offset, ticket in
            Hit(name, "\(marker) \(offset + 101)", ticket: ticket, at: date.addingTimeInterval(Double(offset)))
        }
    }

    static func hasMarkdownStructure(_ report: String) -> Bool {
        report.range(of: #"(?m)^(?:#{1,6} +\S|[^\n]+\n[=-]+ *| *[-*+] +\S| *\|.+\|)"#,
                     options: .regularExpression) != nil
    }

    static func hasLedgerReference(to example: StoredHit, in report: String) -> Bool {
        let lines = report.components(separatedBy: .newlines)
        let positionPattern = #"(?:#|(?:ledger |record |position |event )+)\s*[\x60*]*\#(example.position)\b"#
        return lines.indices.filter { lines[$0].contains(example.text) }.contains { index in
            let candidate = lines[max(0, index - 1)...min(index + 1, lines.count - 1)].joined(separator: "\n")
            return candidate.localizedCaseInsensitiveContains(example.id.uuidString)
                || candidate.range(of: positionPattern, options: [.caseInsensitive, .regularExpression]) != nil
        }
    }

    struct Hit: Sendable {
        let name: String
        let text: String
        let ticket: Int
        let date: Date

        var node: NodeID { "fixture-node-\(ticket)" }

        init(_ name: String, _ text: String, ticket: Int, at date: Date = GH_254Tests.markedDay) {
            self.name = name
            self.text = text
            self.ticket = ticket
            self.date = date
        }
    }

    struct StoredHit {
        let text: String
        let position: Int
        let id: UUID
    }

    actor Runtime: AgentRuntime {
        static let rule = "Wait for an explicit test signal instead of a delay."
        static let logLine = "Fixture lesson writer started."
        private let failure: String?
        private(set) var requests: [AgentRuntimeRequest] = []
        private(set) var groupKeys: Set<String> = []

        init(failure: String? = nil) {
            self.failure = failure
        }

        func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
            requests.append(request)
            AgentLog.append(Self.logLine, to: request.log)
            if let failure {
                return AgentRuntimeResult(outcome: .failed(failure), output: "", usage: nil, model: nil, effort: nil,
                                          runtimeName: "fixture", runtimeVersion: "1")
            }
            return AgentRuntimeResult(output: Self.rule)
        }

        func decodeSuggestions(_ output: String, for keys: [String]) -> [String: (rule: String, placement: String)] {
            let keys = Set(keys)
            groupKeys.formUnion(keys)
            return Dictionary(uniqueKeysWithValues: keys.map { ($0, (rule: output, placement: "AGENTS.md")) })
        }
    }

    struct Fixture: Sendable {
        enum Entry: Equatable { case directory, file(Data) }

        static let reportName = "lessons report.md"
        let root: URL
        let repo: URL
        var storage: URL { root.appending(path: "harness storage", directoryHint: .isDirectory) }

        init() throws {
            let parent = ProcessInfo.processInfo.environment["AGENTOS_GH254_SCRATCH"]
                .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
            let root = parent.appending(path: "gh254-\(UUID().uuidString)", directoryHint: .isDirectory)
            self.root = root
            self.repo = root.appending(path: "primary checkout", directoryHint: .isDirectory)
            try Self.createRepo(at: repo)
        }

        func remove() {
            do { try FixtureFolder.remove(root) }
            catch { Issue.record("Could not remove the lesson fixture: \(error)") }
        }

        func makeRepo(named name: String) throws -> URL {
            let directory = root.appending(path: name, directoryHint: .isDirectory)
            try Self.createRepo(at: directory)
            return directory
        }

        private static func createRepo(at directory: URL) throws {
            // Minimal Git repo with one commit and an empty tree. Materialize the two loose objects so
            // fixture setup never has to run a Git command that changes an index, branch or commit.
            let commit = "aab0f350007d493684b0c6c02b9d14b2d844d81f"
            let files = [
                ".git/HEAD": Data("ref: refs/heads/main\n".utf8),
                ".git/refs/heads/main": Data("\(commit)\n".utf8),
                "local-notes.txt": Data("Untracked checkout note exclusive to the fixture".utf8),
                ".git/objects/4b/825dc642cb6eb9a060e54bf8d69288fbee4904":
                    try #require(Data(base64Encoded: "eJwrKUpNVTBgAAAKLAIB")),
                ".git/objects/aa/b0f350007d493684b0c6c02b9d14b2d844d81f": try #require(Data(base64Encoded:
                    "eJydjUsKwjAQQF3nFLMXZBonMQERN3qPfCYYaGwJU6m3V9QT+FZv83hpaq0KDA430pmBotMmJ0s6RcvRB7TIhmJx2XrtXInM5JFUWOQ2dbjWVZbOcCxfOfMa2jzyrt4fYaz5BMNh7wcyFhG2+Ealz1L4r1hd2ixP+AXqBZIMPEI=")),
            ]
            for (path, data) in files {
                let file = directory.appending(path: path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try data.write(to: file)
            }
        }

        @discardableResult
        func record(_ hits: [Hit], in checkout: URL? = nil) async throws -> [StoredHit] {
            let ledger = try await ledger(in: checkout ?? repo)
            let state = await ledger.workingState()
            var created = Set(state.nodes.keys)
            for hit in hits where created.insert(hit.node).inserted {
                let spec = NodeSpec(id: hit.node, parent: nil, kind: .leaf, title: "Fixture \(hit.ticket)",
                                    intent: "Exercise lessons", acceptanceCriteria: [])
                try await ledger.append([LedgerEvent(node: hit.node, by: .reconciler,
                    kind: .nodeCreated(spec: spec, ticket: "GH-\(hit.ticket)"),
                    at: GH_254Tests.markedDay.addingTimeInterval(-864_000))])
            }
            let records = try await ledger.append(hits.map { hit in
                LedgerEvent(node: hit.node, by: .reconciler,
                            kind: .brokenTestReported(.init(testName: hit.name, reason: hit.text)), at: hit.date)
            })
            return zip(hits, records).map { hit, record in
                StoredHit(text: hit.text, position: record.position, id: record.event.id)
            }
        }

        func onlyLessonKey() async throws -> String {
            let events = try await ledger(in: repo).allRecords().map(\.event)
            let groups = LessonFinder.groups(in: events)
            try #require(groups.count == 1, "Expected exactly one fixture lesson to mark as known")
            return groups[0].key
        }

        private func ledger(in checkout: URL) async throws -> AgentOSCore.Ledger {
            let located = await ReadinessScanner().locate(checkout)
            guard case .repo(let location) = located else {
                throw FixtureError.cannotLocateCheckout(checkout.path)
            }
            let store = RepositoryStorage.ledgerStore(for: location.identity, in: storage)
            return try AgentOSCore.Ledger(store: store)
        }

        func run(_ arguments: [String], from directory: URL? = nil,
                 runtime: Runtime) async throws -> (status: Int32, output: String) {
            try await withHangGuard("agentos lessons \(arguments)") {
                await LessonsCommand.run(arguments: arguments, workingDirectory: directory ?? repo,
                                         storageRoot: storage, runtime: runtime) { output, keys in
                    await runtime.decodeSuggestions(output, for: keys)
                }
            }
        }

        func report(_ name: String = Self.reportName, in directory: URL? = nil) throws -> String {
            let file = (directory ?? repo).appending(path: name)
            try #require(FileManager.default.fileExists(atPath: file.path), "Expected the Markdown report at \(file.path)")
            return try String(contentsOf: file, encoding: .utf8)
        }

        func expectClaimedLessonRun(runtime: Runtime) async throws {
            let records = try await ledger(in: repo).allRecords()
            let runs = records.compactMap { record -> (job: AgentOSCore.Job, claim: JobClaim)? in
                guard case .jobIssued(let job, let claim) = record.event.kind,
                      job.kind == .lessonWriter else { return nil }
                return (job, claim)
            }
            let run = try #require(runs.first, "The command must persist the lesson writer's job and claim")
            #expect(records.contains {
                guard case .runStarted(let runID, _) = $0.event.kind else { return false }
                return runID == run.job.run
            })
            #expect(records.contains {
                guard case .jobResultAccepted(let job, let result) = $0.event.kind else { return false }
                return job.id == run.job.id && result.claimID == run.claim.id
            })
            #expect(records.contains {
                guard case .runFinished(let runID, _) = $0.event.kind else { return false }
                return runID == run.job.run
            })
            let log = try #require(await runtime.requests.first?.log, "The lesson writer must have a live log")
            let storagePath = storage.resolvingSymlinksInPath().pathComponents
            #expect(log.resolvingSymlinksInPath().pathComponents.starts(with: storagePath))
            #expect(try String(contentsOf: log, encoding: .utf8).contains(Runtime.logLine))
        }

        func snapshot(excludingReportIn directory: URL? = nil, excludingHarnessStorage: Bool = false) throws -> [String: Entry] {
            let report = try directory.map { directory in
                let rootComponents = root.pathComponents
                let components = directory.pathComponents
                try #require(components.starts(with: rootComponents), "The report must be inside the fixture")
                return (Array(components.dropFirst(rootComponents.count)) + [Self.reportName]).joined(separator: "/")
            }
            var excluded = Set([report].compactMap { $0 })
            if excludingHarnessStorage { excluded.insert(storage.lastPathComponent) }
            return try Self.tree(root, relativePath: "", excluding: excluded)
        }

        private static func tree(_ directory: URL, relativePath: String, excluding excluded: Set<String>) throws -> [String: Entry] {
            var entries: [String: Entry] = [relativePath: .directory]
            for file in try FileManager.default.contentsOfDirectory(at: directory,
                                                                    includingPropertiesForKeys: [.isDirectoryKey]) {
                let path = relativePath.isEmpty ? file.lastPathComponent : "\(relativePath)/\(file.lastPathComponent)"
                guard !excluded.contains(path) else { continue }
                if try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    entries.merge(try tree(file, relativePath: path, excluding: excluded), uniquingKeysWith: { first, _ in first })
                } else {
                    entries[path] = .file(try Data(contentsOf: file))
                }
            }
            return entries
        }

        private enum FixtureError: Error {
            case cannotLocateCheckout(String)
        }
    }
}
