import Foundation
import Testing
@testable import AgentOSCore

@Suite("Publication retry status")
struct PublicationRetryStatusTests {
    @Test func aPublicationFailureNoLongerNeedsInputOnceAPersonAsksForARetry() async throws {
        let spec = NodeSpec(id: "wn-GH-7", parent: nil, kind: .composite, title: "Requirement",
                            intent: "Accepted requirement", acceptanceCriteria: ["The requirement works"])
        let failure = "Pull request publication failed: git push failed. Fix it, then add harness:retry."
        let ledger = try Ledger()
        try await ledger.append([
            LedgerEvent(node: spec.id, by: .human("maintainer"), kind: .nodeCreated(spec: spec, ticket: "GH-7")),
            LedgerEvent(node: spec.id, by: .adapter("Pull request publication"),
                        kind: .requirementPublicationFailed(error: failure)),
        ])
        var state = await ledger.workingState()
        var node = try #require(state.node(forTicket: "GH-7"))
        #expect(state.status(of: node) == "Needs input")
        #expect(state.attentionList.contains { $0.reason == failure })

        try await ledger.append([
            LedgerEvent(node: spec.id, by: .human("maintainer"), kind: .requirementPublicationRetryRequested),
            LedgerEvent(node: spec.id, by: .reconciler, kind: .requirementVerificationStarted),
            LedgerEvent(node: spec.id, by: .reconciler, kind: .runStarted(run: "run-1", role: .verifier)),
        ])
        state = await ledger.workingState()
        node = try #require(state.node(forTicket: "GH-7"))
        #expect(state.status(of: node) == "In progress")
        #expect(!state.attentionList.contains { $0.reason == failure })
    }
}
