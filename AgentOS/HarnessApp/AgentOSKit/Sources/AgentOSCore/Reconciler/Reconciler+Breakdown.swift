import Foundation

extension Reconciler {
    /// `harness:replan`: the ticket changed (criteria, a forgotten "Blocked by", a breakdown that missed the point).
    /// Only before anything below it is built: replanning then costs no work that can't simply be redone. The node
    /// takes the ticket as it is now and starts over as just adopted, without gates, so people choose again how
    /// far it goes (preview, breakdown or go). The children wait for that breakdown, which keeps the unchanged ones.
    func replan(_ node: NodeState?, ticket: Ticket, by person: String) async throws -> String {
        let state = await ledger.workingState()
        guard let node else {
            throw Rejection(reason: "Not adopted yet, so there's no plan to redo. Edit the ticket and preview it again.")
        }
        if let parent = node.spec.parent.flatMap({ state.nodes[$0] }) {
            throw Rejection(reason: "\(ticket.key) is part of \(parent.displayName)'s breakdown. Replan \(parent.displayName) instead, " +
                "or comment here and add \(HarnessCommand.retry.label) when it's waiting for you.")
        }
        let subtree = state.subtree(of: node.id)
        if let started = subtree.first(where: Self.hasStartedBuilding) {
            throw Rejection(reason: "Building has started on \(started.ticket) (\(started.phase.rawValue)), so replanning " +
                "would throw away built work. Changing a spec once building has started isn't supported yet.")
        }
        let problems = policy.readinessProblems(ticket)
        guard problems.isEmpty else { throw Rejection(reason: "Not ready yet. Missing: \(problems.joined(separator: ", ")).") }

        let spec = Planner.rootSpec(for: ticket)
        if node.spec.kind == .leaf { try? await workspace.removeWorktree(for: node.id) }
        try await write(node.id, by: .human(person), [.replanned(spec: spec)])
        let children = node.children.compactMap { state.nodes[$0]?.ticket }
        let closed = children.isEmpty ? "" : "\nIts child tickets (\(children.joined(separator: ", "))) are paused. The next " +
            "breakdown keeps those it still contains unchanged, with their tests and approvals, and closes the others."
        let replanned = await ledger.workingState()
        let missing = replanned.nodes[node.id].map { unresolvedDependencies(of: $0, in: replanned) } ?? spec.dependsOn
        let waits = missing.isEmpty ? "" : "\nWaits for: \(missing.joined(separator: ", "))."
        return "replanned from the ticket as it is now; nothing is approved yet.\(closed)\(waits)\n" +
            "Next: \(HarnessCommand.preview.label) to see the new breakdown first, \(HarnessCommand.breakdown.label) " +
            "to break it down, or \(HarnessCommand.go.label) to break it down and build it."
    }

    /// Past the point where replanning is free: an agent working on it, or code written, checked or landed.
    static func hasStartedBuilding(_ node: NodeState) -> Bool {
        node.activeRun != nil || node.lastSubmission != nil || node.landedCommit != nil
            || [.building, .checking, .landing, .proven].contains(node.phase)
    }

    func breakDown(_ node: NodeState, in state: WorkingState) async throws -> String {
        let workflow = effectivePolicy(for: node.id, in: state)
        let proposed: [NodeSpec]
        let tierSignals: [LeafTierSignals]
        let author: Participant
        var assumptions: [String] = []
        // The suggested answers it went with are in their own comment, so they aren't listed again here.
        var shownAssumptions: [String] = []
        if let preview = state.previews[node.ticket], preview.specHash == node.spec.specHash {
            // What you saw is what you get: no regeneration (doc 05 §3).
            proposed = preview.proposal.map { spec in
                var child = spec
                child.parent = node.id
                return child
            }
            tierSignals = preview.tierSignals
            author = .reconciler
        } else {
            let run = Self.newRunID()
            author = .agent(run: run, role: .decomposer)
            let (job, codebase) = try await startDecomposerJob(run, spec: node.spec, node: node)
            let breakdown: Breakdown
            do {
                breakdown = try await propose(
                    node.spec, ticketKey: node.ticket, clarifications: state.clarifications(for: node.id),
                    log: agentLog(node, run), job: job, node: node, codebase: codebase, using: workflow
                ).result
                try Task.checkCancellation()
            } catch {
                try await write(node.id, by: author, [
                    .runFinished(run: run, outcome: "failed: \(error)"),
                    .flagSet(.escalated, reason: "Breakdown failed: \(error)")])
                await tracker.comment(on: node.ticket, "⚠️ Needs a human: breakdown failed (\(error)). Fix the ticket, then add harness:retry.")
                return "\(node.displayName) breakdown failed → escalated"
            }
            let questions = workflow.questions(in: breakdown.report, role: .decomposer)
            guard questions.isEmpty else {
                return try await raise(questions, on: node, by: author, run: run, role: .decomposer)
            }
            try await recordSuggestions(breakdown.report.questions, on: node, role: .decomposer, by: author)
            proposed = Planner.childSpecs(parent: node.spec, proposals: breakdown.children)
            tierSignals = Planner.leafTierSignals(
                for: proposed, from: breakdown.children, existingComponents: workspace.existingComponents())
            assumptions = workflow.assumptions(in: breakdown.report)
            shownAssumptions = workflow.ownAssumptions(in: breakdown.report)
            try await write(node.id, by: author, [.runFinished(run: run, outcome: "proposed \(proposed.count) children")]
                + (assumptions.isEmpty ? [] : [.assumptionsReported(role: .decomposer, assumptions: assumptions)]))
        }
        let note = Self.assumptionsNote("Assumptions the decomposer made", shownAssumptions)
        let (children, revision) = try await revise(node, proposed: proposed, in: state)
        let approver = await breakdownTestApprover(node, in: state)
        let testUpdates = try await breakdownTestUpdates(children, of: node, approvedBy: approver, in: state)
        let description = Planner.describe(children, under: node.spec.title,
                                           testApprovalNotes: testUpdates.mapValues(\.description))
        func tierRecord(at index: Int, paths: [String]) -> EventKind {
            let signals = tierSignals.indices.contains(index) ? tierSignals[index] : .unknown
            return policy.leafTierEvent(signals: signals, predictedPaths: paths)
        }

        // Leaf check (doc 02 §4): a "breakdown" into one piece is the node itself, so it becomes the leaf.
        // Production: the decomposer runs the full leaf check before proposing children at all.
        if children.count <= 1 {
            let touches = children.first?.touches ?? [ComponentName.from(node.spec.title, maxWords: 3)]
            let paths = children.first?.predictedPaths ?? []
            let needs = Set(node.spec.dependsOn + (children.first?.dependsOn ?? [])).sorted()
            try await write(node.id, by: author, [
                .becameLeaf(touches: touches, predictedPaths: paths.isEmpty ? nil : paths),
                tierRecord(at: 0, paths: paths)]
                + needs.map { .linkAdded(TypedLink(from: node.id, type: .dependsOn, to: $0)) })
            await postLeafTier(for: node.id)
            if let approver, let updates = children.first.flatMap({ testUpdates[$0.id] }), !updates.files.isEmpty {
                try await write(node.id, by: approver, [.testUpdatesApproved(files: updates.files)])
            }
            await tracker.comment(on: node.ticket, """
                🍃 No breakdown needed: small enough to build as it is (leaf check passed).
                \(description)\(note)\(revision)
                This ticket gets its own branch and acceptance tests next; then add harness:build.
                """)
            return "\(node.displayName) passed the leaf check: built as one leaf"
        }

        var orderedChildren: [NodeID] = []
        for (index, child) in children.enumerated() {
            var spec = child
            let updates = testUpdates[spec.id]
            // Revision matches existing children independently of their ticket-derived IDs.
            if await ledger.workingState().nodes[spec.id] != nil {
                orderedChildren.append(spec.id)
                if let approver, let updates, !updates.files.isEmpty {
                    try await write(spec.id, by: approver, [.testUpdatesApproved(files: updates.files)])
                }
                continue
            }
            let key: String
            do {
                key = try await tracker.createChildTicket(parent: node.ticket, spec: spec, by: author)
            } catch {
                try await write(node.id, by: .reconciler, [.flagSet(.escalated, reason: "Couldn't create a child ticket: \(error)")])
                return "\(node.displayName) breakdown stopped: couldn't create \"\(spec.title)\" → escalated"
            }
            if tracker.createsChildTickets {
                spec.id = "wn-\(key)"
            }
            let links = spec.dependsOn.map { TypedLink(from: spec.id, type: .dependsOn, to: $0) }
            try await write(spec.id, by: author, [
                .nodeCreated(spec: spec, ticket: key), tierRecord(at: index, paths: spec.predictedPaths)]
                + links.map { .linkAdded($0) })
            await postLeafTier(for: spec.id)
            orderedChildren.append(spec.id)
            if let approver, let updates, !updates.files.isEmpty {
                try await write(spec.id, by: approver, [.testUpdatesApproved(files: updates.files)])
            }
        }
        try await write(node.id, by: .reconciler, [
            .childOrderRecorded(children: orderedChildren), .phaseChanged(to: .split)
        ])
        await tracker.comment(on: node.ticket, """
            🌳 Broken down. Each leaf gets its own branch and acceptance tests next; then add harness:build.
            \(description)\(note)\(revision)
            """)
        return "\(node.displayName) broken down into \(children.count) leaves"
    }

    /// After a replan the node still has its old children. Those the new breakdown contains unchanged (same spec
    /// fingerprint) are kept, with their tickets, tests and approvals, under their own ids; the others are dropped
    /// and their tickets closed as superseded. New children get ids no kept child uses.
    /// Returns the children to create (kept ones are skipped as already present) and a note for the ticket.
    private func revise(_ node: NodeState, proposed: [NodeSpec], in state: WorkingState) async throws -> ([NodeSpec], String) {
        let old = node.children.compactMap { state.nodes[$0] }
        guard !old.isEmpty else { return (proposed, "") }
        var unmatched = old
        var specs: [NodeSpec] = []
        var kept: [NodeSpec] = []
        var newIndices: [Int] = []
        for spec in proposed {
            if proposed.count > 1, let match = unmatched.firstIndex(where: { $0.spec.specHash == spec.specHash }) {
                var revised = spec
                revised.id = unmatched[match].id
                kept.append(revised)
                specs.append(revised)
                unmatched.remove(at: match)
            } else {
                newIndices.append(specs.count)
                specs.append(spec)
            }
        }
        // A dropped node's ledger history still belongs to it, including its chosen test layout.
        var used = Set(await ledger.allRecords().flatMap { record -> [String] in
            guard case .nodeCreated(let spec, let ticket) = record.event.kind else { return [] }
            return [spec.id, ticket]
        })
        var next = proposed.count + old.count
        for index in newIndices {
            while used.contains(specs[index].id) {
                next += 1
                specs[index].id = "\(node.id).\(next)"
            }
            used.insert(specs[index].id)
        }
        for gone in unmatched { try? await workspace.removeWorktree(for: gone.id) }
        try await write(node.id, by: .reconciler, [.breakdownRevised(kept: kept, dropped: unmatched.map(\.id))])
        for gone in unmatched {
            await tracker.close(gone.ticket, saying: "🗑 Superseded: \(node.displayName) was replanned and its new breakdown doesn't contain this.")
        }
        let keptTickets = kept.compactMap { state.nodes[$0.id]?.ticket }
        var lines: [String] = []
        if !keptTickets.isEmpty { lines.append("Kept from the old breakdown, with their tests: \(keptTickets.joined(separator: ", ")).") }
        if !unmatched.isEmpty { lines.append("Closed as superseded: \(unmatched.map(\.ticket).joined(separator: ", ")).") }
        return (specs, "\n" + lines.joined(separator: "\n"))
    }

    /// The decomposer looks at a snapshot of the latest code when the workspace can make one.
    func startDecomposerJob(_ run: RunID, spec: NodeSpec, node: NodeState?, before: [EventKind] = []) async throws
        -> (AgentJobClaim, URL?) {
        let codebase = try? await workspace.createSnapshot()
        let head: String?
        do {
            head = if let codebase { try await workspace.agentCheckoutHead(in: codebase) } else { nil }
        } catch {
            if let codebase { await workspace.removeSnapshot(codebase) }
            if let node { try await startFailedAgentSetup(run, .decomposer, node: node) }
            throw error
        }
        do {
            let job = try await startAgentJob(run, .decomposer, node: node, proposedSpec: spec,
                                              startingCommit: head, before: before)
            return (job, codebase)
        } catch {
            if let codebase { await workspace.removeSnapshot(codebase) }
            throw error
        }
    }

    func propose(_ spec: NodeSpec, ticketKey: String, clarifications: [Clarification], log: URL?) async throws -> Breakdown {
        let run = Self.newRunID()
        let (job, codebase) = try await startDecomposerJob(run, spec: spec, node: nil)
        let result: Breakdown
        do {
            result = try await propose(spec, ticketKey: ticketKey, clarifications: clarifications,
                                       log: log, job: job, node: nil, codebase: codebase, using: policy).result
        } catch {
            try await finishAuxiliaryAgent(run, node: nil, outcome: Task.isCancelled ? "stopped" : "failed: \(error)")
            throw error
        }
        try await finishAuxiliaryAgent(run, node: nil, outcome: "proposal returned")
        return result
    }

    func propose(
        _ spec: NodeSpec, ticketKey: String, clarifications: [Clarification], log: URL?,
        job: AgentJobClaim, node: NodeState?, codebase: URL?, using workflow: Policy
    ) async throws -> (result: Breakdown, fellBack: AgentRunSettings?) {
        let request = BreakdownRequest(
            spec: spec, existingComponents: workspace.existingComponents(), clarifications: clarifications,
            guesswork: workflow.guesswork, log: log, codebase: codebase, ticketKey: ticketKey,
            agentContext: await makeAgentContext(ticketKey))
        do {
            let breakdown = try await checkedBreakdown(request, job: job, node: node, using: workflow)
            if let codebase { await workspace.removeSnapshot(codebase) }
            return breakdown
        } catch {
            if let codebase { await workspace.removeSnapshot(codebase) }
            throw error
        }
    }
}
