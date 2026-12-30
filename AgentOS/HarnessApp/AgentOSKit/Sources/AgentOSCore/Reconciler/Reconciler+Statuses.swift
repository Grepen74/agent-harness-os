import Foundation

extension Reconciler {
    func workLink(_ node: NodeState) -> String {
        if node.ticket.hasPrefix("GH-"), let number = Int(node.ticket.dropFirst(3)),
           !tracker.contextRepository.isEmpty {
            return "[\(node.displayName)](https://github.com/\(tracker.contextRepository)/issues/\(number))"
        }
        return "[\(node.displayName)](\(workspace.worktree(for: node.id).absoluteString))"
    }

    func escalateIfNeeded(_ id: NodeID) async throws -> String? {
        guard let node = await ledger.workingState().nodes[id], let reason = policy.escalationReason(for: node) else { return nil }
        try await write(id, by: .reconciler, [.flagSet(.escalated, reason: reason)])
        await tracker.comment(on: node.ticket, "⚠️ Needs a human: \(reason)\nWhen fixed, add label harness:retry.")
        return "\(node.displayName) escalated: \(reason)"
    }

    func projectStatuses() async {
        let state = await ledger.workingState()
        for node in state.nodes.values where !node.ticketClosed || node.pullRequestState == .merged {
            await projectStatus(of: node, in: state)
        }
    }

    /// One node's status and its children's (theirs depends on the parent's phase), as soon as it changes:
    /// a round can take as long as its slowest agent or landing check, so waiting for its end left tickets
    /// showing a status from half an hour ago.
    func projectStatus(of id: NodeID) async {
        let state = await ledger.workingState()
        guard let node = state.nodes[id] else { return }
        for affected in [node] + node.children.compactMap({ state.nodes[$0] })
            where !affected.ticketClosed || affected.pullRequestState == .merged {
            await projectStatus(of: affected, in: state)
        }
    }

    private func projectStatus(of node: NodeState, in state: WorkingState) async {
        if node.spec.parent == nil, node.pullRequestNumber != nil {
            await tracker.setPullRequestStatus(of: node.ticket, to: state.status(of: node))
        } else {
            await tracker.setStatus(of: node.ticket, to: state.status(of: node))
        }
    }

    func write(_ node: NodeID?, by who: Participant, _ kinds: [EventKind], expecting version: Int? = nil,
               continuingRun: Bool = false, issuing job: AgentJobClaim? = nil) async throws {
        try Task.checkCancellation()
        let at = now()
        var checkConfiguration: [EventKind] = []
        if let verifier = kinds.compactMap({ kind -> RunID? in
            if case .runStarted(let run, .verifier) = kind { return run }
            return nil
        }).first {
            let state = await ledger.workingState()
            let current = node.flatMap { state.nodes[$0] }
            if current?.spec.kind == .leaf || benchmarkPerson != nil {
                let pin = node.flatMap { state.lineage(of: $0).last?.requirementWorkflowPin }
                checkConfiguration = try agentConfiguration(verifier, role: .verifier, settings: nil, node: current,
                    effective: current.map { effectivePolicy(for: $0.id, in: state) },
                    pinnedWorkflowFingerprint: pin?.fingerprint)
            }
        }
        let events = (kinds + checkConfiguration).map { LedgerEvent(node: node, by: who, kind: $0, at: at) }
        let expecting = node.flatMap { id in version.map { [id: $0] } } ?? [:]
        let starting = kinds.compactMap { kind -> RunID? in
            if case .runStarted(let run, _) = kind { return run }
            return nil
        }.first
        let isPreviewStart = kinds.contains { if case .previewStarted = $0 { return true }; return false }
        let budget = !continuingRun && (starting != nil || isPreviewStart) ? runBudget : nil
        if let node, let starting, !continuingRun { ownedRuns[node] = starting }
        do {
            if let job {
                try await ledger.appendIssuingJob(events, job: job.job, claim: job.claim, expecting: expecting,
                                                 runBudget: budget)
            } else {
                try await ledger.append(events, expecting: expecting, runBudget: budget)
            }
        } catch {
            if let node, starting != nil, !continuingRun { ownedRuns[node] = nil }
            throw error
        }
        if let node { await projectStatus(of: node) }
    }
}
