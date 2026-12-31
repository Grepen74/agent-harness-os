// API: MCPReadTools(ledger:allowedSignals:now:).call(name:arguments:) dispatches MCP read
// tools and returns a JSON MCP tool result. show_ticket takes "key" and returns an object;
// running_now returns an array with elapsedSeconds. Success data is JSON in a text block.
// Criterion 1 diff review: verify the app and show_ticket use one next-step text builder.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_301Tests {
    @Test func showTicketReturnsTheRequestedNodesLedgerDetails() async throws {
        let fixture = try Fixture()
        let node = try await fixture.adopt("GH-681")
        _ = try await fixture.adopt("GH-682")
        let oldQuestion = "Should the import run without a header?"
        let question = "Which time zone should imported dates use?"
        let escalation = "The import contract needs a decision from its owner."
        let evidenceSummary = "Three CSV import cases passed."
        let evidence = Evidence(check: "Import acceptance tests", passed: true, summary: evidenceSummary,
                                specHash: node.specHash, builtBy: "build-import", checkedBy: "verify-import",
                                artifactPath: "checks/import.log", artifactSHA256: String(repeating: "a", count: 64),
                                commit: String(repeating: "b", count: 40))
        let author: Participant = .agent(run: "author-import", role: .testAuthor)
        try await fixture.record([
            fixture.event(node.id, .gateOpened(.build), by: .human("Owner")),
            fixture.event(node.id, .runStarted(run: "author-first-attempt", role: .testAuthor), offset: 5),
            fixture.event(node.id, .agentConfigured(run: "author-first-attempt",
                                                   settings: .init(model: "model-old", effort: "medium")), offset: 5),
            fixture.event(node.id, .runFinished(run: "author-first-attempt", outcome: "failed"), offset: 10),
            fixture.event(node.id, .runStarted(run: "author-import", role: .testAuthor), offset: 15),
            fixture.event(node.id, .agentConfigured(run: "author-import",
                                                   settings: .init(model: "model-author", effort: "medium")), offset: 15),
            fixture.event(node.id, .questionsRaised(role: .testAuthor, questions: [AgentQuestion(question: oldQuestion)]), by: author),
            fixture.event(node.id, .questionsAnswered(.init(questions: [oldQuestion], answer: "No.")), by: .human("Owner")),
            fixture.event(node.id, .runFinished(run: "author-import", outcome: "tests recorded"), offset: 20),
            fixture.event(node.id, .phaseChanged(to: .building)),
            fixture.event(node.id, .runStarted(run: "build-import", role: .implementer), offset: 25),
            fixture.event(node.id, .agentConfigured(run: "build-import",
                                                   settings: .init(model: "model-builder", effort: "high")), offset: 25),
            fixture.event(node.id, .runFinished(run: "build-import", outcome: "candidate submitted"), offset: 30),
            fixture.event(node.id, .evidenceRecorded(evidence), by: .agent(run: "verify-import", role: .verifier)),
            fixture.event(node.id, .phaseChanged(to: .ready)),
            fixture.event(node.id, .flagSet(.escalated, reason: escalation)),
            fixture.event(node.id, .questionsRaised(role: .implementer, questions: [AgentQuestion(question: question)]),
                          by: .agent(run: "build-import", role: .implementer)),
            fixture.event(node.id, .flagSet(.needsInput, reason: "The implementer asked a question.")),
        ])

        let result = try await fixture.call("show_ticket", arguments: ["key": "GH-681"])
        let detail = try result.payload(TicketDetailPayload.self)
        #expect(detail.phase == .ready)
        #expect(Set(detail.gates) == [.build])
        #expect(detail.latestRuns.contains(.init(role: .testAuthor, model: "model-author", outcome: "tests recorded")))
        #expect(detail.latestRuns.contains(.init(role: .implementer, model: "model-builder", outcome: "candidate submitted")))
        #expect(detail.latestRuns.filter { $0.role == .testAuthor }.count == 1,
                "Only the newest attempt for a role belongs in latest runs.")
        #expect(detail.openQuestions.map(\.question) == [question])
        #expect(detail.escalationReason == escalation)
        #expect(detail.evidenceSummary.contains { $0.contains(evidenceSummary) })
    }

    @MainActor
    @Test func showTicketUsesTheAppsNextStepsForTheSameTicket() async throws {
        let fixture = try Fixture()
        let spec = try await fixture.adopt("GH-683")
        let owner: Participant = .human("Owner")
        try await fixture.record([
            fixture.event(spec.id, .gateOpened(.build), by: owner),
            fixture.event(spec.id, .phaseChanged(to: .checking)),
            fixture.event(spec.id, .humanReviewRequested(commit: String(repeating: "c", count: 40))),
        ])
        let model = HarnessViewModel()
        model.state = await fixture.ledger.workingState()
        let node = try #require(model.state.node(forTicket: "GH-683"))
        let workDetail = NodeDetail(node: node).environment(model)
        let appText = try RenderedUI.text(of: workDetail, size: CGSize(width: 1000, height: 470))
        try #require(RenderedUI.shows(HarnessCommand.build.label, in: appText),
                     "Work detail should show its existing approval guidance: \(appText)")

        let result = try await fixture.call("show_ticket", arguments: ["key": node.ticket])
        let detail = try result.payload(TicketDetailPayload.self)
        #expect(detail.nextSteps.contains { $0.contains(HarnessCommand.build.label) },
                "A candidate awaiting human review needs an actionable approval step.")
        for step in detail.nextSteps {
            #expect(RenderedUI.shows(step, in: appText),
                    "MCP step '\(step)' is not shown in this ticket's Work detail: \(appText)")
        }
    }

    @Test func showTicketReturnsAToolErrorNamingAnUnknownTicketAndThisRepo() async throws {
        let fixture = try Fixture()
        _ = try await fixture.adopt("GH-684")
        let unknownKey = "GH-6840"

        let result = try await fixture.call("show_ticket", arguments: ["key": unknownKey])
        #expect(result.isError == true, "\(unknownKey) is not a ticket key in this ledger.")
        let message = result.text
        #expect(message.contains(unknownKey))
        let lower = message.lowercased()
        #expect(lower.contains("ticket"))
        #expect(lower.contains("repo") && lower.contains("harness"))
        #expect(lower.range(of: #"\b(not|no|unknown|cannot|unrecognized|unrecognised)\b|isn't|doesn't"#,
                            options: .regularExpression) != nil,
                "The error must explain the key isn't a ticket in this repo's harness: \(message)")
    }

    @Test func runningNowListsEveryActiveRunWithElapsedTimeAndEmptiesWhenTheyFinish() async throws {
        let fixture = try Fixture()
        let builder = try await fixture.adopt("GH-685")
        let checker = try await fixture.adopt("GH-686")
        let finished = try await fixture.adopt("GH-687")
        let previewKey = "GH-688"
        try await fixture.record([
            fixture.event(finished.id, .runStarted(run: "old-author", role: .testAuthor), offset: 10),
            fixture.event(finished.id, .runFinished(run: "old-author", outcome: "done"), offset: 20),
            fixture.event(builder.id, .runStarted(run: "current-builder", role: .implementer), offset: 35),
            fixture.event(checker.id, .runStarted(run: "current-checker", role: .verifier), offset: 71),
            fixture.event(nil, .previewStarted(ticket: previewKey, node: "preview-node", run: "current-preview"), offset: 96),
        ])

        let result = try await fixture.call("running_now")
        let running = try result.payload([RunningRunPayload].self)
        let expected: Set<RunningRunPayload> = [
            .init(role: .implementer, key: "GH-685", elapsedSeconds: 65),
            .init(role: .verifier, key: "GH-686", elapsedSeconds: 29),
            .init(role: .decomposer, key: previewKey, elapsedSeconds: 4),
        ]
        #expect(Set(running) == expected)
        #expect(running.count == expected.count, "Each in-progress run should appear exactly once.")

        try await fixture.record([
            fixture.event(builder.id, .runFinished(run: "current-builder", outcome: "done"), offset: 97),
            fixture.event(checker.id, .runFinished(run: "current-checker", outcome: "passed"), offset: 98),
            fixture.event(nil, .previewFinished(ticket: previewKey, run: "current-preview", outcome: "posted"), offset: 99),
        ])
        let idle = try await fixture.call("running_now")
        #expect(try idle.payload([RunningRunPayload].self).isEmpty, "Finished runs must leave an empty list.")
    }

    private struct TicketDetailPayload: Decodable {
        struct Run: Decodable, Equatable {
            let role: AgentRole
            let model: String?
            let outcome: String?
        }

        struct Question: Decodable {
            let question: String
        }

        let phase: Phase
        let gates: [Gate]
        let latestRuns: [Run]
        let openQuestions: [Question]
        let escalationReason: String?
        let evidenceSummary: [String]
        let nextSteps: [String]
    }

    private struct RunningRunPayload: Decodable, Hashable {
        let role: AgentRole
        let key: String
        let elapsedSeconds: Double
    }

    private struct ToolResult: Decodable {
        struct Block: Decodable {
            let type: String
            let text: String?
        }

        let isError: Bool?
        let content: [Block]

        var text: String {
            content.filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n")
        }

        func payload<T: Decodable>(_ type: T.Type) throws -> T {
            try #require(isError != true, "Expected a successful tool result, got: \(text)")
            try #require(!text.isEmpty, "Expected JSON data in the MCP text result.")
            return try JSONDecoder().decode(type, from: Data(text.utf8))
        }
    }

    private struct Fixture {
        let ledger: Ledger
        let tools: MCPReadTools
        private static let start = Date(timeIntervalSince1970: 1_750_000_000)

        init() throws {
            let ledger = try Ledger()
            self.ledger = ledger
            self.tools = MCPReadTools(ledger: ledger, allowedSignals: Set(HarnessCommand.allCases),
                                      now: { Self.start.addingTimeInterval(100) })
        }

        func adopt(_ key: String) async throws -> NodeSpec {
            let spec = NodeSpec(id: "fixture-\(key)", parent: nil, kind: .leaf, title: "Import for \(key)",
                                intent: "Import CSV records", acceptanceCriteria: ["Import valid rows"])
            try await record([event(spec.id, .nodeCreated(spec: spec, ticket: key))])
            return spec
        }

        func event(_ node: NodeID?, _ kind: EventKind, by: Participant = .reconciler,
                   offset: TimeInterval = 0) -> LedgerEvent {
            LedgerEvent(node: node, by: by, kind: kind, at: Self.start.addingTimeInterval(offset))
        }

        func record(_ events: [LedgerEvent]) async throws {
            try await ledger.append(events)
        }

        func call(_ name: String, arguments: [String: String] = [:]) async throws -> ToolResult {
            let bytes = try await tools.call(name: name, arguments: arguments)
            return try JSONDecoder().decode(ToolResult.self, from: bytes)
        }
    }
}
