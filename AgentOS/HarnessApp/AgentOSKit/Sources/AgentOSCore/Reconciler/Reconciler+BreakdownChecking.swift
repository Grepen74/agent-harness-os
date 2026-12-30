extension Reconciler {
    /// Only eligible proposals consume the check budget; questions still follow the usual intake path.
    func checkedBreakdown(_ initial: BreakdownRequest, job: AgentJobClaim, node: NodeState?, using workflow: Policy) async throws
        -> (result: Breakdown, fellBack: AgentRunSettings?) {
        var request = initial
        let ticket = initial.identity.ticketKey
        for attempt in 0...1 {
            try Task.checkCancellation()
            let decomposer = team.decomposer
            let current: AgentJobClaim
            if attempt == 0 {
                current = job
            } else {
                current = try await startAgentJob(Self.newRunID(), .decomposer, node: node, proposedSpec: initial.spec,
                                                  startingCommit: try await breakdownHead(in: request),
                                                  parentRun: job.job.run)
                request = BreakdownRequest(
                    spec: request.spec, existingComponents: request.existingComponents,
                    clarifications: request.clarifications, guesswork: request.guesswork,
                    log: try? artifacts.liveFile(named: AgentLog.fileName(node: request.spec.id, run: current.job.run)),
                    codebase: request.codebase, ticketKey: ticket, agentContext: request.agentContext,
                    checkerFeedback: request.checkerFeedback)
            }
            let invocation = request
            let result: (result: Breakdown, fellBack: AgentRunSettings?)
            do {
                result = try await recordingFallbackSettings(node?.id, run: current.job.run) {
                    try await current.execute(on: runner, ledger: ledger, in: invocation.codebase, log: invocation.log) {
                        try await decomposer.proposeChildren(invocation)
                    }
                }
            } catch {
                if attempt != 0 {
                    try await finishAuxiliaryAgent(current.job.run, node: node?.id,
                                                   outcome: Task.isCancelled ? "stopped" : "failed: \(error)")
                }
                throw error
            }
            if attempt != 0 { try await finishAuxiliaryAgent(current.job.run, node: node?.id, outcome: "proposal returned") }
            let breakdown = result.result
            try Task.checkCancellation()
            guard workflow.questions(in: breakdown.report, role: .decomposer).isEmpty else { return result }

            let check = BreakdownCheckFeedback(
                proposal: breakdown.children, findings: BreakdownChecker.check(breakdown.children))
            let node = await ledger.workingState().node(forTicket: ticket)?.id
            let retry = attempt == 0 && !check.findings.isEmpty
            var events: [EventKind] = [.breakdownChecked(ticket: ticket, check: check)]
            if retry { events.append(.breakdownRetryRequested(ticket: ticket, feedback: check)) }
            try await ledger.append(events.map { LedgerEvent(node: node, by: .reconciler, kind: $0) })

            let hasStructuralFindings = check.findings.contains { $0.severity == .blocker }
            if !retry && hasStructuralFindings {
                throw AgentFailure("Invalid integration structure after the decomposer retry:\n\n"
                    + check.findings.map(\.explanation).joined(separator: "\n\n"))
            }
            let outcome = check.findings.isEmpty ? "no findings." :
                "\(hasStructuralFindings ? "structural and quality" : "advisory") findings:\n\n"
                    + check.findings.map(\.explanation).joined(separator: "\n\n")
            let next: String
            if retry {
                next = "Retrying the decomposer once with this proposal and its structured findings."
            } else if !check.findings.isEmpty {
                let correction = node == nil
                    ? "Comment with corrections or edit the ticket, then add harness:preview."
                    : "Comment with corrections, then add harness:replan."
                next = "You can approve anyway despite these warnings with harness:go. " + correction
                    + " Warnings do not open or revoke gates and do not stop already-authorized work."
            } else {
                next = "The proposal can proceed under the existing approvals."
            }
            await tracker.comment(on: ticket,
                "\(attempt == 0 ? "Initial" : "Second") breakdown check: \(outcome)\n\n\(next)")
            guard retry else { return result }
            request = BreakdownRequest(
                spec: initial.spec, existingComponents: initial.existingComponents,
                clarifications: initial.clarifications, guesswork: initial.guesswork, log: initial.log,
                codebase: initial.codebase, ticketKey: ticket, agentContext: initial.agentContext,
                checkerFeedback: [check])
        }
        preconditionFailure("The second checked proposal always returns")
    }

    private func breakdownHead(in request: BreakdownRequest) async throws -> String? {
        guard let directory = request.codebase else { return nil }
        return try await workspace.agentCheckoutHead(in: directory)
    }
}
