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

    @Test("The session hears when nothing runs any more: after a step, after Pause, and at shutdown")
    func theSessionHearsWhenItBecomesIdle() async throws {
        let session = IdleProbe(reconciler: try makeSimulation().reconciler)
        let lifecycle = HarnessLifecycleController(session: session, interval: .milliseconds(10))
        await lifecycle.step()
        try await until { await session.idles == 1 }

        lifecycle.setRunning(true)
        try await until { await session.steps > 2 }
        lifecycle.setRunning(false)
        try await until { await session.idles == 2 }
        await lifecycle.shutdown(reason: "window closed")
        #expect(await session.idles == 3)
    }

    private final class IdleProbe: HarnessSession {
        let reconciler: Reconciler
        private let counts = Counts()
        init(reconciler: Reconciler) { self.reconciler = reconciler }
        var steps: Int { get async { await counts.steps } }
        var idles: Int { get async { await counts.idles } }
        func step() async -> RoundReport {
            await counts.step()
            return RoundReport()
        }
        func becameIdle() async { await counts.idle() }

        private actor Counts {
            private(set) var steps = 0
            private(set) var idles = 0
            func step() { steps += 1 }
            func idle() { idles += 1 }
        }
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
