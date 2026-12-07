import AgentOSCore
import AgentOSSimulation
import Foundation
import Testing

@Suite("Live check logs")
struct CheckLiveLogTests {
    /// Writes a line to the live log it's given, then checks like `FakeCheckRunner`.
    struct StreamingChecks: CheckRunner {
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            await FakeCheckRunner().runChecks(in: directory, only: testTarget)
        }

        func runChecks(in directory: URL, only testTarget: String?, log: URL?) async -> CheckOutput {
            AgentLog.append("checking \(testTarget ?? "everything")", to: log)
            return await runChecks(in: directory, only: testTarget)
        }
    }

    @Test func aVerifierRunsChecksIntoTheRunsLiveLog() async throws {
        let sim = try Simulation(directory: temporaryDirectory(), team: .scripted, checks: StreamingChecks())
        await sim.tracker.createTicket(title: "Greeting", description: "Say hi", acceptanceCriteria: ["Says hello"], by: alice)
        await sim.signal(.go, "APP-1")

        let verifierRuns = await sim.ledger.allRecords().compactMap { record -> (NodeID, RunID)? in
            if case .runStarted(let run, .verifier) = record.event.kind, let node = record.event.node { return (node, run) }
            return nil
        }
        try #require(!verifierRuns.isEmpty)
        let logs = verifierRuns.map { node, run in
            (try? String(contentsOf: sim.workspace.artifactsDirectory
                .appending(path: AgentLog.fileName(node: node, run: run)), encoding: .utf8)) ?? ""
        }
        #expect(logs.contains { $0.contains("checking ") }, "No verifier run's live log has the check output: \(logs)")
    }
}
