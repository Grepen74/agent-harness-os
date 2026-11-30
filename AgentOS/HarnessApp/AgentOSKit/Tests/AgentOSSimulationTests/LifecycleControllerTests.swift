import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Testing

@MainActor
@Suite("Harness lifecycle")
struct LifecycleControllerTests {
    @Test("Pause ends Run but lets the round under way finish uncancelled; shutdown cancels it; the Mac stays awake until the round is over")
    func pauseLeavesTheRoundUnderWayAlone() async throws {
        let sim = try makeSimulation()
        let paused = HarnessLifecycleController(reconciler: sim.reconciler, interval: .milliseconds(10))
        let round = RoundProbe()
        paused.runStep = { await round.run() }
        paused.setRunning(true)
        try await until { await round.started }
        #expect(paused.isKeepingMacAwake, "Run keeps the Mac from sleeping when idle")
        paused.setRunning(false)
        #expect(paused.isKeepingMacAwake, "The round Pause leaves running still needs the Mac awake")
        await round.release()
        try await until { await round.cancelled != nil }
        #expect(await round.cancelled == false)
        try await until { !paused.isKeepingMacAwake }

        let shutDown = HarnessLifecycleController(reconciler: sim.reconciler, interval: .milliseconds(10))
        let stopped = RoundProbe()
        shutDown.runStep = { await stopped.run() }
        shutDown.setRunning(true)
        try await until { await stopped.started }
        #expect(shutDown.isKeepingMacAwake)
        await shutDown.shutdown(reason: "window closed")
        #expect(!shutDown.isKeepingMacAwake)
        try await until { await stopped.cancelled != nil }
        #expect(await stopped.cancelled == true)
    }

    private actor RoundProbe {
        private(set) var started = false
        private(set) var cancelled: Bool?
        private var released = false
        func run() async {
            started = true
            while !released, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            cancelled = Task.isCancelled
        }
        func release() { released = true }
    }

    private func until(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("The round getting there", sourceLocation: sourceLocation) { await condition() }
    }
}
