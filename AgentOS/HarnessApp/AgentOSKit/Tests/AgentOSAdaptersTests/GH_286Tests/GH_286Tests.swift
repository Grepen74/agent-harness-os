// API: The repository and simulator use HarnessViewModel.connect(_:tracker:) for shared window
// actions. The model sends versioned requests through a handler-backed InProcessHarnessClientConnection,
// reads the ledger snapshot and current settings through that connection, and shows the chain reply.
// Ticket mutations use the separate tracker interface. Criterion 4 (README and phase 11a docs,
// including the #132 socket binding) is reviewed in the diff, not tested here.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import Testing

@Suite @MainActor struct GH_286Tests {
    enum Window: String, CaseIterable, Sendable { case repository, simulator }

    @Test(arguments: Window.allCases)
    func localActionsSendOneNamedRequestEachAndShowTheHarnessResult(_ window: Window) async throws {
        let fixture = try Fixture(window)
        try await fixture.seedRun()
        let view = try await fixture.open()
        try #require(view.canStopRun(node: Self.node, run: Self.run))
        #expect(view.settings?.maxAttempts == fixture.initialSettings.maxAttempts)

        try await fixture.act(.stopRun(node: Self.node, run: Self.run)) {
            await view.stopRun(node: Self.node, run: Self.run)
        }
        #expect(!view.canStopRun(node: Self.node, run: Self.run))
        #expect(view.state.nodes[Self.node]?.activeRun == nil)
        #expect(view.state.nodes[Self.node]?.latestRun?.outcome == Self.stopped)

        #expect(!view.isRunning)
        for running in [true, false, true] {
            try await fixture.act(.setRunning(running)) { await view.setRunning(running) }
            #expect(view.isRunning == running)
            #expect(await fixture.connection.snapshot().state.isRunning == running)
        }

        try await fixture.act(.rescan) { await view.rescan() }
        #expect(view.readiness?.findings == fixture.scan.findings)

        try await fixture.act(.baseline) { await view.runBaseline() }
        #expect(view.state.baseline == fixture.baseline)

        let verified = try await fixture.act(.verifyChain) { await view.verifyChain() }
        let report = try JSONDecoder().decode(ChainReport.self, from: verified.result)
        #expect(view.chain?.isIntact == true)
        #expect(view.chain?.checked == report.checked)

        let edits: [HarnessSettingEdit] = [
            .maxAttempts(from: fixture.initialSettings.maxAttempts, to: 7),
            .maxParallelAgents(from: fixture.initialSettings.maxParallelAgents, to: 4),
        ]
        let saved = try await fixture.act(.changeSettings(edits)) { await view.changeSettings(edits) }
        #expect(view.settings?.maxAttempts == 7)
        #expect(view.settings?.maxParallelAgents == 4)
        let records = await fixture.ledger.allRecords()
        #expect(records.contains {
            guard case .settingsChanged(let id, let changes) = $0.event.kind, id == saved.id else { return false }
            return changes.contains(.value(name: "maxAttempts", oldValue: "\(fixture.initialSettings.maxAttempts)",
                                           newValue: "7"))
                && changes.contains(.value(name: "maxParallelAgents",
                                           oldValue: "\(fixture.initialSettings.maxParallelAgents)", newValue: "4"))
        })

        let reopened = try await fixture.open()
        #expect(reopened.isRunning)
        #expect(reopened.state.nodes[Self.node]?.activeRun == nil)
        #expect(reopened.readiness == fixture.scan)
        #expect(reopened.state.baseline == fixture.baseline)
        #expect(reopened.settings?.maxAttempts == 7)
    }

    @Test(arguments: Window.allCases)
    func rejectedSettingsShowTheHandlerReasonWithoutReplacingAcceptedValues(_ window: Window) async throws {
        let fixture = try Fixture(window)
        let view = try await fixture.open()
        let accepted: [HarnessSettingEdit] = [.maxAttempts(from: fixture.initialSettings.maxAttempts, to: 6)]
        try await fixture.act(.changeSettings(accepted)) { await view.changeSettings(accepted) }
        try #require(view.settings?.maxAttempts == 6)

        let stale: [HarnessSettingEdit] = [
            .maxParallelAgents(from: fixture.initialSettings.maxParallelAgents, to: 4),
            .maxAttempts(from: fixture.initialSettings.maxAttempts, to: 8),
        ]
        let before = await fixture.ledger.allRecords()
        let count = await fixture.connection.exchanges.count
        try await withHangGuard("Submitting the stale edit from the local window") { @MainActor in
            await view.changeSettings(stale)
        }
        let sent = await fixture.connection.exchanges
        try #require(sent.count == count + 1)
        let exchange = try #require(sent.last)
        #expect(exchange.request.command == .changeSettings(stale))
        #expect(exchange.request.actor == .human(fixture.person))
        #expect(!sent.dropLast().contains { $0.request.id == exchange.request.id })
        #expect(exchange.reply.id == exchange.request.id)
        guard case .rejected(let reason) = exchange.reply.outcome else {
            Issue.record("Expected the stale edit to be rejected")
            return
        }
        #expect(!reason.isEmpty)
        #expect(view.activity.contains { $0.contains(reason) })
        #expect(view.settings?.maxAttempts == 6)
        #expect(view.settings?.maxParallelAgents == fixture.initialSettings.maxParallelAgents)
        #expect(await fixture.ledger.allRecords().count == before.count)
    }

    @Test(arguments: Window.allCases)
    func ticketMutationsUseTheTrackerIdentityAndPermissionWithoutSendingHarnessRequests(_ window: Window) async throws {
        let fixture = try Fixture(window)
        let view = try await fixture.open()
        let existing = try #require(await fixture.tracker.tickets().first)
        let identity = Participant.human(fixture.gitHub == nil ? fixture.person : GitHubFixture.login)

        try await withHangGuard("Using the tracker controls in the \(window.rawValue) window") { @MainActor in
            await view.addLabel("triaged", to: existing.key)
            #expect(await fixture.tracker.ticket(existing.key)?.labels.contains { $0.name == "triaged" } == true)
            await view.removeLabel("triaged", from: existing.key)
            #expect(await fixture.tracker.ticket(existing.key)?.labels.contains { $0.name == "triaged" } == false)

            await view.comment("I checked the scope.", on: existing.key)
            let commented = try #require(await fixture.tracker.ticket(existing.key))
            #expect(commented.comments.contains { $0.text == "I checked the scope." && $0.author == identity })

            await view.createTicket(title: "Follow-up ticket", description: "Check the export", criteria: ["Export opens"],
                                    blockedBy: [existing.key])
            let created = try #require(await fixture.tracker.tickets().first { $0.title == "Follow-up ticket" })
            #expect(created.createdBy == identity)
            #expect(created.blockedBy == [existing.key])

            await view.edit(created.key, title: "Updated follow-up", description: "Check both exports",
                            criteria: ["Both exports open"], blockedBy: [])
            #expect(await fixture.tracker.ticket(created.key)?.title == "Updated follow-up")
            #expect(await fixture.tracker.ticket(created.key)?.acceptanceCriteria == ["Both exports open"])

            if let gitHub = fixture.gitHub {
                await gitHub.revokeWritePermission()
                await view.edit(created.key, title: "Forbidden title", description: "", criteria: [], blockedBy: [])
                #expect(await fixture.tracker.ticket(created.key)?.title == "Updated follow-up")
                #expect(await gitHub.deniedLogin == GitHubFixture.login)
            }
        }
        #expect(await fixture.connection.exchanges.isEmpty)
        #expect(await fixture.ledger.allRecords().isEmpty)
    }

    private static let node: NodeID = "export-node"
    private static let run: RunID = "export-run"
    private nonisolated static let stopped = "Stopped by operator"

    @MainActor private struct Fixture {
        let ledger: Ledger
        let tracker: any TicketBoard
        let gitHub: GitHubFixture?
        let connection: ObservedConnection
        let person: String
        let initialSettings = HarnessSettings()
        let scan: ReadinessScan
        let baseline: Baseline

        init(_ window: Window) throws {
            let ledger = try Ledger()
            self.ledger = ledger
            person = window == .repository ? "Avery Repository" : "Jordan Simulator"
            if window == .repository {
                let gitHub = GitHubFixture()
                tracker = GitHubIssuesTracker(repo: "fixture/work", transport: gitHub, listInterval: .zero)
                self.gitHub = gitHub
            } else {
                tracker = LocalTracker(project: "SIM", store: nil)
                gitHub = nil
            }
            let scan = ReadinessScan(branch: "main", commit: "a1b2c3d", findings: [
                Finding(check: "fixture.tools", severity: .warning, title: "New \(window.rawValue) scan finding"),
            ])
            let baseline = Baseline(commit: "a1b2c3d", passed: false, summary: "Export check failed", seconds: 0, log: nil)
            self.scan = scan
            self.baseline = baseline
            let handler = HarnessRequestHandler(ledger: ledger, settings: initialSettings) { command, actor in
                do {
                    switch command {
                    case .stopRun(let node, let run):
                        try await ledger.append([LedgerEvent(node: node, by: actor,
                            kind: .runFinished(run: run, outcome: GH_286Tests.stopped))])
                    case .setRunning:
                        break
                    case .rescan:
                        _ = try await ledger.record(scan, by: actor)
                    case .baseline:
                        try await ledger.record(baseline, by: actor)
                    case .verifyChain:
                        let report = await ledger.verifyChain()
                        return .result(try JSONEncoder().encode(report))
                    default:
                        return .rejected("Unexpected window command: \(command)")
                    }
                    return .result(Data())
                } catch {
                    return .rejected("Fixture could not perform the operation: \(error)")
                }
            }
            let storage = FileManager.default.temporaryDirectory.appending(path: "GH-286-\(UUID())")
            connection = ObservedConnection(InProcessHarnessClientConnection(
                ledger: ledger, tracker: tracker.adapter, storage: storage, handler: handler))
        }

        func seedRun() async throws {
            let spec = NodeSpec(id: GH_286Tests.node, kind: .leaf, title: "Export report", intent: "Write a report",
                                acceptanceCriteria: ["The report can be opened"])
            try await ledger.append([
                LedgerEvent(node: spec.id, by: .reconciler, kind: .nodeCreated(spec: spec, ticket: "WORK-1")),
                LedgerEvent(node: spec.id, by: .reconciler, kind: .runStarted(run: GH_286Tests.run, role: .implementer)),
            ])
            try #require(await ledger.workingState().nodes[GH_286Tests.node]?.activeRun?.run == GH_286Tests.run,
                         "The fixture must expose the active run before the window connects.")
        }

        func open() async throws -> HarnessViewModel {
            if let local = tracker as? LocalTracker, await local.tickets().isEmpty {
                await local.createTicket(title: "Existing ticket", description: "An export", acceptanceCriteria: [],
                                         by: .human(person))
            }
            let view = HarnessViewModel()
            view.you = person
            try await withHangGuard("Connecting the shared window model") { @MainActor in
                await view.connect(connection, tracker: tracker)
            }
            return view
        }

        @discardableResult
        func act(_ command: HarnessRequest.Command, at location: Testing.SourceLocation = #_sourceLocation,
                 _ action: @escaping @MainActor @Sendable () async -> Void) async throws -> (id: UUID, result: Data) {
            let before = await connection.exchanges.count
            try await withHangGuard("Dispatching \(command) from the window", sourceLocation: location, action)
            let sent = await connection.exchanges
            try #require(sent.count == before + 1, "Expected exactly one request for \(command)", sourceLocation: location)
            let exchange = try #require(sent.last, sourceLocation: location)
            let request = exchange.request
            #expect(request.command == command, sourceLocation: location)
            #expect(request.version == HarnessRequest.currentVersion, sourceLocation: location)
            #expect(request.actor == .human(person), sourceLocation: location)
            #expect(!sent.dropLast().contains { $0.request.id == request.id }, sourceLocation: location)
            #expect(exchange.reply.id == request.id, sourceLocation: location)
            let result: Data? = switch exchange.reply.outcome {
            case .result(let bytes): bytes
            case .rejected: nil
            }
            let accepted = try #require(result, "Expected \(command) to be accepted, got \(exchange.reply.outcome)",
                                        sourceLocation: location)
            let audits = await ledger.allRecords().filter {
                switch $0.event.kind {
                case .requestRecorded(let id, _, _), .settingsChanged(let id, _): id == request.id
                default: false
                }
            }
            try #require(audits.count == 1, "Expected exactly one audit for \(command)", sourceLocation: location)
            let audit = try #require(audits.first, sourceLocation: location)
            #expect(audit.event.by == .human(person), sourceLocation: location)
            switch (command, audit.event.kind) {
            case (.changeSettings, .settingsChanged):
                break
            case (_, .requestRecorded(_, let recordedCommand, _)):
                #expect(recordedCommand == command, sourceLocation: location)
            default:
                Issue.record("Expected an audit of \(command), got \(audit.event.kind)", sourceLocation: location)
            }
            return (request.id, accepted)
        }
    }
}

private actor ObservedConnection: HarnessClientConnection {
    struct Exchange {
        let request: HarnessRequest
        let reply: HarnessReply
    }

    private let adapter: InProcessHarnessClientConnection
    private(set) var exchanges: [Exchange] = []

    init(_ adapter: InProcessHarnessClientConnection) { self.adapter = adapter }

    func send(_ request: HarnessRequest) async -> HarnessReply {
        let reply = await adapter.send(request)
        exchanges.append(Exchange(request: request, reply: reply))
        return reply
    }

    nonisolated var ledgerID: UUID { adapter.ledgerID }
    func records(after position: Int, limit: Int) async -> [RecordedEvent] {
        await adapter.records(after: position, limit: limit)
    }
    func pageSnapshot(node: NodeID?, kind: LedgerEventKind?, limit: Int) async -> LedgerPageSnapshot {
        await adapter.pageSnapshot(node: node, kind: kind, limit: limit)
    }
    func historySnapshot() async -> LedgerHistorySnapshot { await adapter.historySnapshot() }
    func workingState() async -> WorkingState { await adapter.workingState() }
    func snapshot() async -> HarnessClientSnapshot { await adapter.snapshot() }
    func currentSettings() async -> HarnessSettings? { await adapter.currentSettings() }
    func liveOutput(node: NodeID, run: RunID, from offset: UInt64) async throws -> HarnessClientLiveOutput {
        try await adapter.liveOutput(node: node, run: run, from: offset)
    }
    func evidenceContents(_ reference: HarnessClientEvidenceReference) async throws -> Data {
        try await adapter.evidenceContents(reference)
    }
}

private actor GitHubFixture: GitHubTransport {
    static let login = "tracker-operator"
    private let user = ["login": GitHubFixture.login, "type": "User"]
    private var issues: [Int: IssueData] = [1: IssueData(title: "Existing ticket", body: "An export")]
    private var mayWrite = true
    private(set) var deniedLogin: String?

    private struct IssueData {
        var title: String
        var body: String
        var labels: [String] = []
        var comments: [String] = []
        var revision = 0
    }

    func revokeWritePermission() { mayWrite = false }

    func request(_ method: String, _ path: String, body: Data?) throws -> Data {
        let route = String(path.prefix { $0 != "?" })
        let parts = route.split(separator: "/")
        let fields = try body.map { try JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? nil
        let number = parts.dropFirst(4).first.flatMap { Int($0) } ?? 0
        if method != "GET", route != "graphql", !mayWrite {
            deniedLogin = Self.login
            throw GitHubError(description: "HTTP 403: \(Self.login) has read-only tracker access")
        }
        let response: Any
        switch (method, route) {
        case ("GET", "user"):
            response = user
        case ("GET", "repos/fixture/work/issues"):
            response = issues.keys.sorted().map { issue($0) }
        case ("POST", "repos/fixture/work/issues"):
            let newNumber = issues.count + 1
            issues[newNumber] = IssueData(title: try #require(fields?["title"] as? String),
                                          body: try #require(fields?["body"] as? String))
            response = issue(newNumber)
        case ("POST", "graphql"):
            let variables = try #require(fields?["variables"] as? [String: Any])
            let target = try #require(variables["number"] as? Int)
            let body = try #require(issues[target]?.body)
            response = ["data": ["repository": ["issue": ["body": body, "editor": NSNull(), "lastEditedAt": NSNull()]]]]
        case ("GET", "repos/fixture/work/issues/\(number)/events"):
            response = []
        case ("GET", "repos/fixture/work/collaborators/\(Self.login)/permission"):
            response = ["permission": mayWrite ? "write" : "read"]
        case ("GET", "repos/fixture/work/issues/\(number)/comments"):
            let comments = try #require(issues[number]?.comments)
            response = comments.enumerated().map { index, text in
                ["id": index + 100, "body": text, "user": user, "created_at": "2025-01-01T00:00:00Z"] as [String: Any]
            }
        case ("POST", "repos/fixture/work/issues/\(number)/comments"):
            issues[number]?.comments.append(try #require(fields?["body"] as? String))
            response = [:]
        case ("POST", "repos/fixture/work/issues/\(number)/labels"):
            issues[number]?.labels += try #require(fields?["labels"] as? [String])
            response = []
        case ("DELETE", "repos/fixture/work/issues/\(number)/labels/triaged"):
            issues[number]?.labels.removeAll { $0 == "triaged" }
            response = []
        case ("PATCH", "repos/fixture/work/issues/\(number)"):
            issues[number]?.title = try #require(fields?["title"] as? String)
            issues[number]?.body = try #require(fields?["body"] as? String)
            issues[number]?.revision += 1
            response = issue(number)
        default:
            throw GitHubError(description: "Fixture received unexpected \(method) \(path)")
        }
        return try JSONSerialization.data(withJSONObject: response)
    }

    private func issue(_ number: Int) -> [String: Any] {
        guard let stored = issues[number] else { return [:] }
        return ["id": 1000 + number, "number": number, "title": stored.title, "body": stored.body,
                "state": "open", "labels": stored.labels.map { ["name": $0] }, "user": user,
                "updated_at": "2025-01-01T00:00:0\(stored.revision)Z"]
    }
}
