import Foundation

extension Reconciler {
    private static let workflowPinFailurePrefix = "Couldn't pin the requirement workflow:"

    public func effectivePolicy(for id: NodeID) async -> Policy {
        effectivePolicy(for: id, in: await ledger.workingState())
    }

    func effectivePolicy(for id: NodeID, in state: WorkingState) -> Policy {
        state.lineage(of: id).last?.workflowPolicy(over: policy) ?? policy
    }

    func tightenRunningWorkflows(_ report: inout RoundReport) async throws {
        let state = await ledger.workingState()
        for root in state.roots {
            var candidate = root
            while candidate.hasRunningWorkflow, let pin = candidate.requirementWorkflowPin {
                let applied = candidate.workflowPolicy(over: policy)
                let events = pin.settings.tightenings(applying: policy, over: applied)
                guard !events.isEmpty else { break }
                do {
                    try await write(candidate.id, by: .reconciler, events, expecting: candidate.version)
                    report.actions += events.map { "\(candidate.displayName): \($0.summary)" }
                    break
                } catch LedgerError.conflict {
                    guard let latest = await ledger.workingState().nodes[candidate.id] else { break }
                    candidate = latest
                }
            }
        }
    }

    /// Write the initial gate and pin atomically, including when the same signal adopts the root.
    func writeOpeningGates(_ spec: NodeSpec, by author: Participant, _ kinds: [EventKind],
                           in state: WorkingState) async throws {
        let root = state.nodes[spec.id]
        guard spec.parent == nil, root?.requirementWorkflowPin == nil else {
            try await write(spec.id, by: author, kinds)
            return
        }
        let pin = try await workflowPin(for: spec.id)
        try await write(spec.id, by: author, kinds + [pin], expecting: root?.version ?? -1)
    }

    func pinStartedRequirements(_ report: inout RoundReport) async throws {
        let state = await ledger.workingState()
        for root in state.roots where root.needsWorkflowBackfill {
            let pin: EventKind
            do {
                pin = try await workflowPin(for: root.id)
            } catch {
                try Task.checkCancellation()
                let reason = "\(Self.workflowPinFailurePrefix) \(error)"
                let current = await ledger.workingState().nodes[root.id]
                guard let current, current.needsWorkflowBackfill else { continue }
                if current.flags[.escalated] == nil {
                    do {
                        try await write(root.id, by: .reconciler, [.flagSet(.escalated, reason: reason)], expecting: current.version)
                    } catch LedgerError.conflict {
                        continue
                    }
                    await tracker.comment(on: root.ticket,
                        "\(reason) Check the workspace and review instructions, then run another round.")
                    report.actions.append("\(root.displayName): \(reason)")
                }
                continue
            }
            guard let current = await ledger.workingState().nodes[root.id],
                  current.needsWorkflowBackfill else { continue }
            var events = [pin]
            if current.flags[.escalated]?.hasPrefix(Self.workflowPinFailurePrefix) == true {
                events.append(.flagCleared(.escalated))
            }
            do {
                try await write(root.id, by: .reconciler, events, expecting: current.version)
            } catch LedgerError.conflict {
                continue
            }
        }
    }

    func repinWorkflow(on ticket: String, by author: Participant, in state: WorkingState) async throws -> String {
        let (root, _) = try repinnableRequirement(for: ticket, in: state)
        let pin: EventKind
        do {
            pin = try await workflowPin(for: root.id)
        } catch {
            try Task.checkCancellation()
            throw Rejection(reason: "\(Self.workflowPinFailurePrefix) \(error) " +
                "Check the workspace and review instructions, then add harness:repin again.")
        }

        let reply = "Pinned the current workflow settings for future steps. Existing gates, approvals and landed work are unchanged."
        let at = now()
        let events = [pin, .signalAccepted(ticket: ticket, command: .repin, reply: reply)].map {
            LedgerEvent(node: root.id, by: author, kind: $0, at: at)
        }
        // Reading the committed instructions can suspend; recheck the subtree before committing the pin.
        let (current, subtree) = try repinnableRequirement(for: ticket, in: await ledger.workingState())
        guard current.id == root.id else {
            throw Rejection(reason: "The requirement changed. Check the root ticket, then add harness:repin again.")
        }
        try Task.checkCancellation()
        do {
            try await ledger.append(events, expecting: Dictionary(uniqueKeysWithValues: subtree.map { ($0.id, $0.version) }))
        } catch LedgerError.conflict {
            _ = try repinnableRequirement(for: ticket, in: await ledger.workingState())
            throw Rejection(reason: "The requirement changed. Check the root ticket, then add harness:repin again.")
        }
        return reply
    }

    private func repinnableRequirement(for ticket: String, in state: WorkingState) throws
        -> (root: NodeState, subtree: [NodeState]) {
        guard let node = state.node(forTicket: ticket) else {
            throw Rejection(reason: "This ticket isn't adopted. Start the requirement with harness:breakdown or harness:go first.")
        }
        if node.spec.parent != nil {
            let root = state.lineage(of: node.id).last ?? node
            throw Rejection(reason: "Add harness:repin to the requirement's root ticket \(root.ticket) instead.")
        }
        guard !node.gates.isEmpty else {
            throw Rejection(reason: "This requirement hasn't started: no gate is open. Open its first gate with " +
                "harness:breakdown, harness:go or harness:build before adding harness:repin.")
        }
        let busy = busyNodes
        let subtree = state.subtree(of: node.id)
        if let running = subtree.first(where: { busy.contains($0.id) || $0.activeRun != nil || previewRuns[$0.ticket] != nil }) {
            throw Rejection(reason: "An agent is still running on \(workLink(running)). Wait for it to finish, then add harness:repin.")
        }
        return (node, subtree)
    }

    public func currentWorkflowSettings() async throws -> RequirementWorkflowSettings {
        try await workflowSnapshot().settings
    }

    private func workflowSnapshot() async throws -> (settings: RequirementWorkflowSettings, contents: Data?) {
        let document: (contents: Data, metadata: PinnedReviewInstructions)?
        if let path = policy.review.instructions {
            try Self.validateInstructionsPath(path)
            guard let committed = try await workspace.reviewInstructions(at: path) else {
                throw AgentFailure("Review instructions \(path) are not on the selected default branch. Commit the file there or change the configured path, then run again.")
            }
            document = (committed.contents, .init(path: path, blobID: committed.blobID,
                                         sha256: Hashing.sha256(committed.contents)))
        } else {
            document = nil
        }
        return (RequirementWorkflowSettings(policy: policy, team: team, reviewInstructions: document?.metadata),
                document?.contents)
    }

    private func workflowPin(for root: NodeID) async throws -> EventKind {
        let (settings, contents) = try await workflowSnapshot()
        let fingerprint = Hashing.sha256(Hashing.canonicalJSON(settings))
        let artifact: StoredArtifact?
        if let contents, let metadata = settings.reviewInstructions {
            let stored = try artifacts.put(named: Self.instructionsArtifactName(root, fingerprint),
                                           contents: contents)
            guard stored.sha256 == metadata.sha256 else {
                throw AgentFailure("The stored review instructions for \(root) did not match the committed file.")
            }
            artifact = stored
        } else {
            artifact = nil
        }
        return .requirementWorkflowPinned(settings: settings, fingerprint: fingerprint, reviewInstructionsArtifact: artifact)
    }

    func reviewInstructions(for node: NodeState, in state: WorkingState, worktree: URL) throws -> String {
        guard let root = state.lineage(of: node.id).last, let pin = root.requirementWorkflowPin else {
            guard let path = policy.review.instructions else { return "" }
            try Self.validateInstructionsPath(path)
            return try String(contentsOf: worktree.appending(path: path), encoding: .utf8)
        }
        guard let instructions = pin.settings.reviewInstructions else { return "" }
        let name = Self.instructionsArtifactName(root.id, pin.fingerprint)
        let contents: Data
        do {
            contents = try artifacts.read(named: name)
        } catch {
            throw AgentFailure("Could not read pinned review instructions for \(root.displayName): \(error). Restore the original artifact, then add harness:retry.")
        }
        guard pin.artifact?.sha256 == instructions.sha256,
              Hashing.sha256(contents) == instructions.sha256,
              let text = String(data: contents, encoding: .utf8) else {
            throw AgentFailure("Pinned review instructions for \(root.displayName) are corrupt or not UTF-8. Restore the original artifact, then add harness:retry.")
        }
        return text
    }

    private static func instructionsArtifactName(_ root: NodeID, _ fingerprint: String) -> String {
        // Resolve against the active store instead of the original absolute path after a harness move.
        "\(Hashing.sha256(root))-\(fingerprint)-review-instructions"
    }

    private static func validateInstructionsPath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
              !path.split(separator: "/").contains("..") else {
            throw AgentFailure("Review instructions must name a repository-relative file.")
        }
    }
}

extension NodeState {
    var hasRunningWorkflow: Bool {
        spec.parent == nil && !ticketClosed && phase != .proven
    }

    var needsWorkflowBackfill: Bool {
        hasRunningWorkflow && !gates.isEmpty && requirementWorkflowPin == nil
    }
}
