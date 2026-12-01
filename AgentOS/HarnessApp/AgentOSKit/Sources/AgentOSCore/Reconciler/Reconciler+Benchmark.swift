extension Reconciler {
    /// Call at idle: only offer gates the benchmark is authorized to open, never a request for input.
    public func nextBenchmarkGate() async -> (ticket: String, command: HarnessCommand)? {
        let state = await ledger.workingState()
        guard let person = benchmarkPerson, state.benchmarkSession?.startedBy == person,
              !creditBudgetReached(in: state), state.safeStop == nil else { return nil }
        for root in state.roots where !root.ticketClosed {
            let reviews = benchmarkReviews(under: root.id, in: state, onBehalfOf: person)
            let needsBuildGate = !root.gates.contains(.build) && root.phase != .specified &&
                root.flags[.needsInput] == nil && root.flags[.escalated] == nil
            if policy.allowedSignals.contains(.build),
               needsBuildGate || reviews.contains(where: { !$0.awaitingHumanReview }) {
                return (root.ticket, .build)
            }
            if policy.allowedSignals.contains(.go), let review = reviews.first(where: \.awaitingHumanReview) {
                return (review.ticket, .go)
            }
        }
        return nil
    }

    func benchmarkReviews(under id: NodeID, in state: WorkingState, onBehalfOf person: String) -> [NodeState] {
        waitingForReview(under: id, in: state, for: .benchmark(onBehalfOf: person)).filter {
            $0.flags[.escalated] == nil && !$0.ticketClosed &&
                (!$0.awaitingHumanReview || $0.flags[.needsInput] == nil)
        }
    }

    public func benchmarkBudgetReached() async -> Bool {
        creditBudgetReached(in: await ledger.workingState())
    }
}
