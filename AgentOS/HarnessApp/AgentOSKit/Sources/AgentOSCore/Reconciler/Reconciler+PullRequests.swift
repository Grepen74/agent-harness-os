extension Reconciler {
    func observeRequirementPullRequests(_ report: inout RoundReport) async throws {
        guard let pullRequests, !isObservingPullRequests else { return }
        isObservingPullRequests = true
        defer { isObservingPullRequests = false }
        let state = await ledger.workingState()
        let legacy = Set(state.roots.filter {
            $0.pullRequestState == .merged && $0.pullRequestMergeCommit == nil
        }.map(\.id))
        let needed = legacy.isEmpty ? [] : dependencyRequirements(in: state, among: legacy)
        for root in state.roots {
            guard let number = root.pullRequestNumber else { continue }
            if root.pullRequestState == .merged {
                // An unavailable historical PR must not stop unrelated work.
                guard needed.contains(root.id),
                      let pr = try? await pullRequests.pullRequest(number: number),
                      pr.number == number, let commit = pr.mergeCommit, !commit.isEmpty else { continue }
                try await write(root.id, by: .adapter("Pull requests"),
                                [.requirementPullRequestMergeCommitRecorded(number: number, commit: commit)])
                continue
            }
            let pr = try await pullRequests.pullRequest(number: number)
            guard pr.number == number else {
                throw AgentFailure("Expected pull request #\(number), received #\(pr.number).")
            }
            guard pr.state != root.pullRequestState else { continue }
            let event: EventKind
            let message: String
            switch pr.state {
            case .open:
                event = .requirementPullRequestReopened(number: pr.number, url: pr.url)
                message = "In review: pull request \(pr.url) is open for a person to review and merge."
            case .merged:
                event = .requirementPullRequestMerged(number: pr.number, url: pr.url)
                message = "Done: pull request \(pr.url) was merged. Open a follow-up ticket for further work."
            case .closed:
                event = .requirementPullRequestClosed(number: pr.number, url: pr.url)
                message = "Needs input: pull request \(pr.url) was closed without merging. Add harness:retry to push the branch again and reopen the same pull request."
            }
            var events = [event]
            if let commit = pr.mergeCommit, !commit.isEmpty {
                events.append(.requirementPullRequestMergeCommitRecorded(number: number, commit: commit))
            }
            try await write(root.id, by: .adapter("Pull requests"), events)
            await tracker.comment(on: root.ticket, message)
            report.actions.append("\(root.displayName): \(message)")
        }
    }
}
