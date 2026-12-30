// API contract: AgentOSCore.HarnessRequestHandler handles a versioned HarnessRequest with a UUID, a
// typed command and the adapter-verified Participant. HarnessReply echoes the ID with result bytes
// or a rejection reason. The handler dispatches built-ins via an injected executor, supports read-only
// registrations, and uses EventKind.requestRecorded(id:command:result:) for durable successful mutations.
import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_284Tests {
    @Test(arguments: [
        HarnessRequest.Command.setRunning(true),
        .setRunning(false),
        .stopRun(node: "build-node", run: "build-run"),
        .stopPreview(run: "preview-run"),
        .rescan,
        .baseline,
        .verifyChain,
    ])
    func builtInsReturnTheOperationResultForTheRequestID(_ command: HarnessRequest.Command) async throws {
        let ledger = try Ledger()
        let actions = ActionProbe()
        let handler = Self.handler(ledger, actions)
        let request = Self.request(command)

        let reply = try await Self.send(request, to: handler)

        #expect(reply.id == request.id)
        #expect(reply.outcome == .result(actions.result))
        #expect(await actions.calls == [.init(command: command, person: Self.person)])
    }

    @Test func unknownVersionAndCommandAreRejectedWithoutExecuting() async throws {
        let ledger = try Ledger()
        let actions = ActionProbe()
        let handler = Self.handler(ledger, actions)
        let future = Self.request(.rescan, version: HarnessRequest.currentVersion + 1)
        let unknown = Self.request(.named("unregistered-example", arguments: Data()))

        let versionReason = try Self.rejectionReason(try await Self.send(future, to: handler), for: future)
        let commandReason = try Self.rejectionReason(try await Self.send(unknown, to: handler), for: unknown)

        #expect(versionReason.localizedCaseInsensitiveContains("version"))
        #expect(commandReason.localizedCaseInsensitiveContains("command"))
        #expect(await actions.calls.isEmpty)
        #expect(await ledger.allRecords().isEmpty)
    }

    @Test(arguments: [
        Participant.human(""),
        .benchmark(onBehalfOf: "Avery Morgan"),
        .agent(run: "test-author-run", role: .testAuthor),
        .adapter("Desk"),
        .reconciler,
    ])
    func anonymousAndNonhumanActorsCannotExecuteBuiltIns(_ actor: Participant) async throws {
        let ledger = try Ledger()
        let actions = ActionProbe()
        let handler = Self.handler(ledger, actions)
        let request = Self.request(.baseline, actor: actor)

        let reason = try Self.rejectionReason(try await Self.send(request, to: handler), for: request)

        if actor.isHuman {
            #expect(reason.localizedCaseInsensitiveContains("name"))
        } else {
            #expect(reason.localizedCaseInsensitiveContains("human") || reason.localizedCaseInsensitiveContains("actor"))
        }
        #expect(await actions.calls.isEmpty)
        #expect(await ledger.allRecords().isEmpty)
    }

    @Test func anAnsweredIDDoesNotBypassVersionOrActorChecks() async throws {
        let ledger = try Ledger()
        let actions = ActionProbe()
        let handler = Self.handler(ledger, actions)
        let request = Self.request(.rescan)
        let original = try await Self.send(request, to: handler)
        try #require(original.outcome == .result(actions.result), "Establish a successful reply before testing its ID")
        let future = HarnessRequest(version: HarnessRequest.currentVersion + 1, id: request.id,
                                    command: request.command, actor: request.actor)
        let nonhuman = HarnessRequest(version: HarnessRequest.currentVersion, id: request.id,
                                      command: request.command, actor: .reconciler)

        let versionReason = try Self.rejectionReason(try await Self.send(future, to: handler), for: future)
        let actorReason = try Self.rejectionReason(try await Self.send(nonhuman, to: handler), for: nonhuman)

        #expect(versionReason.localizedCaseInsensitiveContains("version"))
        #expect(actorReason.localizedCaseInsensitiveContains("actor") || actorReason.localizedCaseInsensitiveContains("human"))
        #expect(try await Self.send(request, to: handler) == original)
        #expect(await actions.calls == [.init(command: .rescan, person: Self.person)])
    }

    @MainActor @Test func successfulMutationIsRecordedAndShownWithItsHumanAndCommand() async throws {
        let ledger = try Ledger()
        let actions = ActionProbe()
        let request = Self.request(.baseline)
        let handler = Self.handler(ledger, actions)

        let reply = try await Self.send(request, to: handler)
        #expect(reply.outcome == .result(actions.result))
        #expect(await actions.calls == [.init(command: .baseline, person: Self.person)])
        try await Self.expectSingleAudit(of: request, in: ledger)

        let text = try await Self.ledgerPaneText(ledger)
        #expect(RenderedUI.shows(Self.person, in: text))
        #expect(RenderedUI.shows("baseline", in: text.lowercased()))
    }

    @Test func retryOfAcceptedMutationReturnsTheOriginalReplyWithoutAnotherActionOrAudit() async throws {
        let ledger = try Ledger()
        let actions = ActionProbe()
        let handler = Self.handler(ledger, actions)
        let request = Self.request(.stopRun(node: "build-node", run: "build-run"))

        let original = try await Self.send(request, to: handler)
        let retry = try await Self.send(request, to: handler)

        #expect(original.outcome == .result(actions.result))
        #expect(retry == original)
        #expect(await actions.calls == [.init(command: request.command, person: Self.person)])
        try await Self.expectSingleAudit(of: request, in: ledger)
    }

    @Test func retryOfRejectedRequestKeepsItsReplyEvenAfterTheCommandBecomesAvailable() async throws {
        let ledger = try Ledger()
        let actions = ActionProbe()
        let status = StatusProbe()
        let handler = Self.handler(ledger, actions)
        let command = HarnessRequest.Command.named("status", arguments: Data("work".utf8))
        let request = Self.request(command)
        let original = try await Self.send(request, to: handler)
        _ = try Self.rejectionReason(original, for: request)

        try await Self.registerStatus(on: handler, probe: status)
        let retry = try await Self.send(request, to: handler)
        let fresh = try await Self.send(Self.request(command), to: handler)

        #expect(retry == original)
        #expect(fresh.outcome == .result(Data("status 1".utf8)))
        #expect(await status.calls == [.init(arguments: Data("work".utf8), person: Self.person)])
        #expect(await actions.calls.isEmpty)
        #expect(await ledger.allRecords().isEmpty)
    }

    @Test func retryOfAnOperationRejectionDoesNotExecuteTheOperationAgain() async throws {
        let ledger = try Ledger()
        let reason = "No active run matches the requested run"
        let actions = ActionProbe(firstRejection: reason)
        let handler = Self.handler(ledger, actions)
        let request = Self.request(.stopRun(node: "build-node", run: "build-run"))

        let original = try await Self.send(request, to: handler)
        let retry = try await Self.send(request, to: handler)

        #expect(original.id == request.id)
        #expect(original.outcome == .rejected(reason))
        #expect(retry == original)
        #expect(await actions.calls == [.init(command: request.command, person: Self.person)])
    }

    @Test func reopeningTheLedgerReplaysAnAcceptedMutationWithoutRepeatingIt() async throws {
        let file = try Self.LedgerFile()
        defer { try? FixtureFolder.remove(file.folder) }
        let actions = ActionProbe(result: Data("first launch result".utf8))
        let request = Self.request(.rescan)
        let original = try await Self.sendBeforeRestart(request, file: file, actions: actions)
        #expect(original.outcome == .result(actions.result))
        #expect(await actions.calls == [.init(command: .rescan, person: Self.person)])

        let onRestart = ActionProbe(result: Data("new launch result".utf8))
        let reopened = try Ledger(store: file.store)
        let handler = Self.handler(reopened, onRestart)
        let retry = try await Self.send(request, to: handler)

        #expect(retry == original)
        #expect(await onRestart.calls.isEmpty)
        try await Self.expectSingleAudit(of: request, in: reopened)
        #expect(await reopened.verifyChain().isIntact)
    }

    @Test func aHandlerCanReplayFromTheLedgerAlone() async throws {
        let file = try Self.LedgerFile()
        defer { try? FixtureFolder.remove(file.folder) }
        let request = Self.request(.rescan)
        let saved = Data("already scanned".utf8)
        do {
            let ledger = try Ledger(store: file.store)
            try await ledger.append([LedgerEvent(node: nil, by: request.actor,
                                                kind: .requestRecorded(id: request.id, command: .rescan, result: saved))])
        }
        let reopened = try Ledger(store: file.store)
        let actions = ActionProbe()
        let handler = Self.handler(reopened, actions)

        let reply = try await Self.send(request, to: handler)

        #expect(reply.id == request.id)
        #expect(reply.outcome == .result(saved))
        #expect(await actions.calls.isEmpty)
        try await Self.expectSingleAudit(of: request, in: reopened)
    }

    @Test func registeredReadOnlyCommandUsesSharedChecksAndReplayWithoutWritingTheLedger() async throws {
        let ledger = try Ledger()
        let actions = ActionProbe()
        let status = StatusProbe()
        let handler = Self.handler(ledger, actions)
        try await Self.registerStatus(on: handler, probe: status)
        let arguments = Data("active runs".utf8)
        let command = HarnessRequest.Command.named("status", arguments: arguments)
        let future = Self.request(command, version: HarnessRequest.currentVersion + 1)
        let anonymous = Self.request(command, actor: .human(""))
        let nonhuman = Self.request(command, actor: .adapter("Desk"))
        let valid = Self.request(command)

        for (request, problem) in [(future, "version"), (anonymous, "name"), (nonhuman, "human")] {
            let reason = try Self.rejectionReason(try await Self.send(request, to: handler), for: request)
            #expect(reason.localizedCaseInsensitiveContains(problem)
                    || (problem == "human" && reason.localizedCaseInsensitiveContains("actor")))
        }
        #expect(await status.calls.isEmpty)
        let original = try await Self.send(valid, to: handler)
        let replay = try await Self.send(valid, to: handler)
        let fresh = try await Self.send(Self.request(command), to: handler)

        #expect(original.id == valid.id)
        #expect(original.outcome == .result(Data("status 1".utf8)))
        #expect(replay == original)
        #expect(fresh.outcome == .result(Data("status 2".utf8)))
        #expect(await status.calls == Array(repeating: .init(arguments: arguments, person: Self.person), count: 2))
        #expect(await actions.calls.isEmpty)
        #expect(await ledger.allRecords().isEmpty)
    }

    @MainActor @Test func aPreRequestLedgerStillReadsVerifiesAndDisplaysItsRecords() async throws {
        let file = try Self.LedgerFile()
        defer { try? FixtureFolder.remove(file.folder) }
        try Data(Self.legacyLedger.utf8).write(to: file.store.fileURL)

        let ledger = try Ledger(store: file.store)
        let state = await ledger.workingState()
        #expect(state.nodes["old-parent"]?.gates.contains(.build) == true)
        #expect(await ledger.verifyChain().isIntact)
        let text = try await Self.ledgerPaneText(ledger)
        #expect(RenderedUI.shows("build gate opened", in: text))
        #expect(RenderedUI.shows("Legacy operator", in: text))
    }
}

private extension GH_284Tests {
    static let person = "Avery Morgan"

    static func request(_ command: HarnessRequest.Command, version: Int = HarnessRequest.currentVersion,
                        actor: Participant = .human(Self.person)) -> HarnessRequest {
        HarnessRequest(version: version, id: UUID(), command: command, actor: actor)
    }

    static func handler(_ ledger: Ledger, _ actions: ActionProbe) -> HarnessRequestHandler {
        HarnessRequestHandler(ledger: ledger) { command, person in
            await actions.perform(command, by: person)
        }
    }

    static func send(_ request: HarnessRequest, to handler: HarnessRequestHandler) async throws -> HarnessReply {
        try await withHangGuard("Answering harness request \(request.id)") {
            await handler.handle(request)
        }
    }

    static func sendBeforeRestart(_ request: HarnessRequest, file: LedgerFile,
                                  actions: ActionProbe) async throws -> HarnessReply {
        let ledger = try Ledger(store: file.store)
        return try await Self.send(request, to: Self.handler(ledger, actions))
    }

    static func registerStatus(on handler: HarnessRequestHandler, probe: StatusProbe) async throws {
        try await withHangGuard("Registering the read-only status command") {
            await handler.registerReadOnly("status") { arguments, person in
                await probe.status(arguments, by: person)
            }
        }
    }

    static func rejectionReason(_ reply: HarnessReply, for request: HarnessRequest,
                                sourceLocation: Testing.SourceLocation = #_sourceLocation) throws -> String {
        #expect(reply.id == request.id, sourceLocation: sourceLocation)
        let reason: String? = switch reply.outcome {
        case .rejected(let reason): reason
        case .result: nil
        }
        return try #require(reason, "Expected a rejection rather than a result", sourceLocation: sourceLocation)
    }

    static func expectSingleAudit(of request: HarnessRequest, in ledger: Ledger,
                                  sourceLocation: Testing.SourceLocation = #_sourceLocation) async throws {
        let audits = await ledger.allRecords().filter {
            if case .requestRecorded = $0.event.kind { return true }
            return false
        }
        try #require(audits.count == 1, "Expected one request audit, found \(audits.count)", sourceLocation: sourceLocation)
        let audit = try #require(audits.first, sourceLocation: sourceLocation)
        if case .requestRecorded(let id, let command, _) = audit.event.kind {
            #expect(id == request.id, sourceLocation: sourceLocation)
            #expect(command == request.command, sourceLocation: sourceLocation)
        }
        #expect(audit.event.by == request.actor, sourceLocation: sourceLocation)
    }

    @MainActor static func ledgerPaneText(_ ledger: Ledger) async throws -> String {
        let model = HarnessViewModel()
        await model.refreshLedger(from: ledger)
        return try RenderedUI.text(of: LedgerPane().environment(model), size: CGSize(width: 1100, height: 650))
    }

    actor ActionProbe {
        struct Call: Equatable {
            let command: HarnessRequest.Command
            let person: String
        }

        let result: Data
        private let firstRejection: String?
        private(set) var calls: [Call] = []

        init(result: Data = Data("operation completed".utf8), firstRejection: String? = nil) {
            self.result = result
            self.firstRejection = firstRejection
        }

        func perform(_ command: HarnessRequest.Command, by person: String) -> HarnessReply.Outcome {
            calls.append(Call(command: command, person: person))
            if calls.count == 1, let firstRejection { return .rejected(firstRejection) }
            return .result(result)
        }
    }

    actor StatusProbe {
        struct Call: Equatable {
            let arguments: Data
            let person: String
        }

        private(set) var calls: [Call] = []

        func status(_ arguments: Data, by person: String) -> HarnessReply.Outcome {
            calls.append(Call(arguments: arguments, person: person))
            return .result(Data("status \(calls.count)".utf8))
        }
    }

    struct LedgerFile {
        let folder: URL
        var store: FileLedgerStore { FileLedgerStore(fileURL: folder.appendingPathComponent("ledger.jsonl")) }

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("GH-284-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    // The first three records of the existing pre-guard fixture in GH_202TestsLegacyLedger.
    static let legacyLedger = #"""
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000001","kind":{"nodeCreated":{"spec":{"acceptanceCriteria":["Legacy acceptance"],"dependsOn":[],"id":"old-parent","intent":"Legacy work","kind":"composite","profile":"simple-app","title":"old-parent","touches":["Engine"]},"ticket":"OLD-1"}},"node":"old-parent"},"hash":"1ebd08a8ec7a56ceccf802376d0ceb8d1142e5c89e9c115a62608d167d264ae1","position":0,"previousHash":"0000000000000000000000000000000000000000000000000000000000000000"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"reconciler":{}},"id":"00000000-0000-0000-0000-000000000002","kind":{"nodeCreated":{"spec":{"acceptanceCriteria":["Legacy acceptance"],"dependsOn":[],"id":"old-leaf","intent":"Legacy work","kind":"leaf","parent":"old-parent","profile":"simple-app","title":"old-leaf","touches":["Engine"]},"ticket":"OLD-2"}},"node":"old-leaf"},"hash":"a7fd05e8b9fcd83fe3131c75c9aec38a6262982b863bc6edeccdce0989b36835","position":1,"previousHash":"1ebd08a8ec7a56ceccf802376d0ceb8d1142e5c89e9c115a62608d167d264ae1"}
    {"event":{"at":"2025-01-01T00:00:00Z","by":{"human":{"_0":"Legacy operator"}},"id":"00000000-0000-0000-0000-000000000003","kind":{"gateOpened":{"_0":"build"}},"node":"old-parent"},"hash":"790091975821bb65ca9b1b6079ace45a1f417ba5f0f8a4db469bf436c1b0d467","position":2,"previousHash":"a7fd05e8b9fcd83fe3131c75c9aec38a6262982b863bc6edeccdce0989b36835"}
    """#
}
