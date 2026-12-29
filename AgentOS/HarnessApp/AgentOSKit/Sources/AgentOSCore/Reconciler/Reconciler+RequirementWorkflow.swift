import Foundation

extension Reconciler {
    private static let workflowPinFailurePrefix = "Couldn't pin the requirement workflow:"

    public func effectivePolicy(for id: NodeID) async -> Policy {
        effectivePolicy(for: id, in: await ledger.workingState())
    }

    func effectivePolicy(for id: NodeID, in state: WorkingState) -> Policy {
        guard let root = state.lineage(of: id).last, let pin = root.requirementWorkflowPin else { return policy }
        return pin.settings.overlay(on: policy, tightenings: root.workflowTightenings)
    }

    func tightenRunningWorkflows(_ report: inout RoundReport) async throws {
        let state = await ledger.workingState()
        for root in state.roots {
            var candidate = root
            while candidate.hasRunningWorkflow, let pin = candidate.requirementWorkflowPin {
                let applied = pin.settings.overlay(on: policy, tightenings: candidate.workflowTightenings)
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

    private func workflowPin(for root: NodeID) async throws -> EventKind {
        let document: (contents: Data, metadata: RequirementWorkflowSettings.ReviewInstructions)?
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
        let runs = Dictionary(uniqueKeysWithValues: AgentRole.allCases.compactMap { role in
            team.runSettings?(role).map { (role.rawValue, $0) }
        })
        let settings = RequirementWorkflowSettings(policy: policy, agentRuns: runs, reviewInstructions: document?.metadata)
        let fingerprint = Hashing.sha256(Hashing.canonicalJSON(settings))
        let artifact: StoredArtifact?
        if let document {
            let stored = try artifacts.put(named: Self.instructionsArtifactName(root, fingerprint),
                                           contents: document.contents)
            guard stored.sha256 == document.metadata.sha256 else {
                throw AgentFailure("The stored review instructions for \(root) did not match the committed file.")
            }
            artifact = stored
        } else {
            artifact = nil
        }
        return .requirementWorkflowPinned(settings: settings, fingerprint: fingerprint, artifact: artifact)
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
