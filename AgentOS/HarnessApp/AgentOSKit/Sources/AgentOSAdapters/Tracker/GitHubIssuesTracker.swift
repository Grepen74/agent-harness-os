import AgentOSCore
import Foundation

/// GitHub's REST API, one request at a time. Paths are relative to the API root, e.g. `repos/o/r/issues`.
public protocol GitHubTransport: Sendable {
    /// The response body; throws for any HTTP error.
    func request(_ method: String, _ path: String, body: Data?) async throws -> Data
}

public struct GitHubError: Error, CustomStringConvertible {
    public let description: String
}

/// Talks to GitHub through the GitHub CLI (`gh api`), so it uses the login you already have. With an
/// `account`, that account's token is used for the harness's own requests only; agents never get it.
public struct GhCLITransport: GitHubTransport {
    public let executable: String
    public let account: String?
    private let token = TokenCache()

    public init(executable: String, account: String? = nil) {
        self.executable = executable
        self.account = account
    }

    public static func locate() -> String? {
        ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        var arguments = ["api", "--method", method, path, "-H", "Accept: application/vnd.github+json"]
        var input: URL?
        if let body {
            let file = FileManager.default.temporaryDirectory.appending(path: "agentos-gh-\(UUID().uuidString).json")
            try body.write(to: file)
            arguments += ["--input", file.path]
            input = file
        }
        defer { if let input { try? FileManager.default.removeItem(at: input) } }
        let result = try await ProcessRunner.run(executable, arguments, in: FileManager.default.temporaryDirectory,
                                                 timeout: .seconds(60), environment: try await environment())
        guard result.status == 0 else {
            throw GitHubError(description: "\(method) \(path) failed: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))")
        }
        return Data(result.output.utf8)
    }

    /// `GH_TOKEN` for `account` (looked up once), or nothing to use `gh`'s active login.
    func environment() async throws -> [String: String] {
        guard let account else { return [:] }
        if let cached = await token.value { return ["GH_TOKEN": cached] }
        let result = try await ProcessRunner.run(executable, ["auth", "token", "--user", account],
                                                 in: FileManager.default.temporaryDirectory, timeout: .seconds(30))
        let value = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, !value.isEmpty, !value.contains(" ") else {
            throw GitHubError(description: "No GitHub CLI login for \(account). Run `gh auth login` as \(account).")
        }
        await token.set(value)
        return ["GH_TOKEN": value]
    }

    private actor TokenCache {
        var value: String?
        func set(_ value: String) { self.value = value }
    }
}

/// GitHub Issues as the repo's tracker (doc 03). Issues are tickets keyed `GH-<number>`; pull requests are
/// left out. Labels are the signals, as in the local tracker: who set one comes from the issue's events.
///
/// The harness acts as your `gh` login, so its comments and issues carry a hidden marker (`<!-- agentos -->`)
/// and only comments from that login carrying the marker count as its own: anyone can type the marker.
/// Statuses are `agentos: <status>` labels. Acceptance criteria are the list
/// under an "Acceptance criteria" heading in the issue body; a `Blocked by:` line names what other systems
/// must deliver.
///
/// Requests are kept few: open issues are listed at most every `listInterval` (and after the harness's own
/// changes), comments and label events are fetched again only when the issue changed. What each issue needs is
/// read for `parallelReads` issues at a time (each request is a `gh` process), and kept in `cacheDirectory`, so a new
/// launch reads again only the issues that changed. Production: webhooks plus polling, with ETags and rate-limit
/// handling.
public actor GitHubIssuesTracker: TrackerAdapter, TicketBoard {
    public nonisolated let repo: String
    private let transport: any GitHubTransport
    private let listInterval: Duration
    private let commentPermissions: GitHubCommentPermissions
    private let descriptions: GitHubIssueDescriptions
    /// The board whose status field shows the harness's status, if the config names one.
    private let board: GitHubProjectBoard?

    private var openIssues: [Issue] = []
    private var listedAt: ContinuousClock.Instant?
    private var commentCache: [Int: (updatedAt: String, comments: [IssueComment])] = [:]
    private let commentDiskCache: GitHubDiskCache<[Int: CachedComments]>?
    private var commentCacheChanged = false
    /// The `gh` login doesn't change while the tracker is in use.
    private var knownHarnessLogin: String?
    private var labelSetters: [String: Participant] = [:]
    /// Statuses the harness set: the listed labels can be older.
    private var statuses: [Int: String] = [:]
    private var labelledPullRequestStatuses: [Int: String] = [:]
    /// Issues confirmed closed; see `isClosed`.
    private var closedIssues: Set<Int> = []
    private var labelsCreated = false
    private var problems: [String] = []

    public static let keyPrefix = "GH-"
    public static let marker = "<!-- agentos -->"
    public static let statusPrefix = "agentos: "
    static let parallelReads = 6

    public init(repo: String, transport: any GitHubTransport, ledger: Ledger? = nil, project: RepoConfig.Tracker.Project? = nil,
                listInterval: Duration = .seconds(10), permissionRefreshInterval: Duration = .seconds(300),
                cacheDirectory: URL? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.repo = repo
        self.transport = transport
        self.listInterval = listInterval
        commentPermissions = GitHubCommentPermissions(
            repo: repo, transport: transport, refreshInterval: permissionRefreshInterval, now: now)
        descriptions = GitHubIssueDescriptions(repo: repo, transport: transport, permissions: commentPermissions, ledger: ledger,
                                               cacheFile: cacheDirectory?.appending(path: "descriptions.json"))
        commentDiskCache = cacheDirectory.map { GitHubDiskCache(file: $0.appending(path: "comments.json")) }
        board = project.map { GitHubProjectBoard(config: $0, repo: repo, transport: transport) }
    }

    public nonisolated var name: String { "GitHub Issues: \(repo)" + (board.map { ", board \($0.name)" } ?? "") }
    public nonisolated var adapter: any TrackerAdapter { self }
    public nonisolated var contextRepository: String { repo }
    public func contextTickets() async -> [Ticket] { await tickets() }

    /// `owner/name` from a GitHub remote URL (`git@github.com:o/r.git`, `https://github.com/o/r`), else nil.
    public static func repo(fromRemote url: String) -> String? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: Substring
        if let range = trimmed.range(of: "github.com:") ?? trimmed.range(of: "github.com/") {
            path = trimmed[range.upperBound...]
        } else {
            return nil
        }
        let parts = path.split(separator: "/").map { String($0) }
        guard parts.count == 2 else { return nil }
        let name = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        return parts[0].isEmpty || name.isEmpty ? nil : "\(parts[0])/\(name)"
    }

    // MARK: TrackerAdapter

    public func pendingSignals() async -> [Signal] {
        await descriptions.beginRound()
        await createHarnessLabels()
        var signals: [Signal] = []
        let issues = await listOpenIssues()
        await warm(issues, comments: false)
        for issue in issues {
            var replanBy: String?
            if issue.labels.contains(where: { $0.name == HarnessCommand.replan.label }),
               case .human(let person) = await setter(of: HarnessCommand.replan.label, on: issue) {
                replanBy = person
            }
            guard await acceptedBody(of: issue, confirmingReplanBy: replanBy) != nil else { continue }
            for label in issue.labels {
                guard let command = HarnessCommand.allCases.first(where: { $0.label == label.name }) else { continue }
                signals.append(Signal(ticket: Self.key(issue.number), command: command, setBy: await setter(of: label.name, on: issue)))
            }
        }
        return signals
    }

    public func connectLedger(_ ledger: Ledger) async throws {
        try await descriptions.connectLedger(ledger)
    }

    public func ticket(_ key: String) async -> Ticket? {
        guard let number = Self.number(key) else { return nil }
        let listed = await listOpenIssues().first { $0.number == number }
        let found: Issue?
        if let listed { found = listed } else { found = await attempt("Reading \(key)") { try await self.get(Issue.self, "repos/\(self.repo)/issues/\(number)") } }
        guard let issue = found, issue.pullRequest == nil else { return nil }
        var permissions: [String: CommentWriteAccess] = [:]
        return await ticket(from: issue, permissions: &permissions)
    }

    public func consume(_ signal: Signal, reply: String) async {
        guard let number = Self.number(signal.ticket) else { return }
        await removeLabel(signal.command.label, from: number)
        await post(comment: reply, on: number, byHarness: true)
    }

    public func createChildTicket(parent: String, spec: NodeSpec, by who: Participant) async throws -> String {
        let body = Self.body(description: spec.intent, criteria: spec.acceptanceCriteria, blockedBy: spec.dependsOn,
                             parent: Self.number(parent), summary: spec.trackerSummary, byHarness: true)
        let created = try await send(Issue.self, "POST", "repos/\(repo)/issues", ["title": spec.title, "body": body])
        // GitHub's own parent link, where sub-issues are available; the body's "Parent:" line is what counts.
        if let parentNumber = Self.number(parent) {
            _ = try? await transport.request("POST", "repos/\(repo)/issues/\(parentNumber)/sub_issues",
                                             body: try JSONSerialization.data(withJSONObject: ["sub_issue_id": created.id]))
        }
        listedAt = nil
        return Self.key(created.number)
    }

    public func comment(on key: String, _ text: String) async {
        guard let number = Self.number(key) else { return }
        await post(comment: text, on: number, byHarness: true)
    }

    /// From the list of open issues: an issue missing from a list that just succeeded is read once to confirm
    /// it's closed (not deleted or unreadable), and stays closed until it's listed as open again.
    public func isClosed(_ key: String) async -> Bool {
        guard let number = Self.number(key) else { return false }
        let open = await listOpenIssues()
        guard listedAt != nil else { return false }
        if open.contains(where: { $0.number == number }) {
            closedIssues.remove(number)
            return false
        }
        if closedIssues.contains(number) { return true }
        guard let issue = await attempt("Reading \(key)", { try await self.get(Issue.self, "repos/\(self.repo)/issues/\(number)") }),
              issue.state == "closed" else { return false }
        closedIssues.insert(number)
        return true
    }

    /// Closed as "not planned", so it drops out of the open issues the harness reads.
    public func close(_ key: String, saying text: String) async {
        guard let number = Self.number(key) else { return }
        await post(comment: text, on: number, byHarness: true)
        _ = await attempt("Closing \(key)") {
            try await self.send(Issue.self, "PATCH", "repos/\(self.repo)/issues/\(number)",
                                ["state": "closed", "state_reason": "not_planned"])
        }
        statuses[number] = nil
        listedAt = nil
    }

    /// On the board when the config names one and it has an option for the status; otherwise an `agentos:`
    /// label. Written only when it changes (the reconciler sets every status each round).
    public func setStatus(of key: String, to status: String) async {
        await setStatus(of: key, to: status, includingLabel: false)
    }

    public func setPullRequestStatus(of key: String, to status: String) async {
        await setStatus(of: key, to: status, includingLabel: true)
    }

    private func setStatus(of key: String, to status: String, includingLabel: Bool) async {
        guard let number = Self.number(key),
              statuses[number] != status || (includingLabel && labelledPullRequestStatuses[number] != status) else { return }
        var labels = (await listOpenIssues()).first { $0.number == number }?.labels.map(\.name)
        if labels == nil {
            labels = await attempt("Reading \(key)") { try await self.get(Issue.self, "repos/\(self.repo)/issues/\(number)") }?
                .labels.map(\.name)
        }
        let statusLabels = (labels ?? []).filter { $0.hasPrefix(Self.statusPrefix) }
        if let board, await attempt("Reading the board \(board.name)", { try await board.shows(status) }) == true {
            guard await attempt("Moving \(key) to \(status) on the board", { try await board.set(issue: number, to: status) }) != nil
            else { return }
            if !includingLabel {
                for old in statusLabels { await removeLabel(old, from: number) }
                labelledPullRequestStatuses[number] = nil
                statuses[number] = status
                return
            }
        }
        let wanted = Self.statusPrefix + status
        for old in statusLabels where old != wanted { await removeLabel(old, from: number) }
        if !statusLabels.contains(wanted) {
            let added: Data? = await attempt("Setting the status of \(key)") {
                try await self.transport.request("POST", "repos/\(self.repo)/issues/\(number)/labels",
                                                  body: try JSONSerialization.data(withJSONObject: ["labels": [wanted]]))
            }
            guard added != nil else { return }
            listedAt = nil
        }
        statuses[number] = status
        if includingLabel { labelledPullRequestStatuses[number] = status }
    }

    // MARK: TicketBoard (what people do through the app)

    public func tickets() async -> [Ticket] {
        var result: [Ticket] = []
        var permissions: [String: CommentWriteAccess] = [:]
        let issues = await listOpenIssues()
        await warm(issues, comments: true)
        for issue in issues {
            if let ticket = await ticket(from: issue, permissions: &permissions) {
                result.append(ticket)
            }
        }
        return result
    }

    public func addLabel(_ name: String, to key: String, by who: Participant) async {
        guard let number = Self.number(key) else { return }
        _ = await attempt("Adding \(name) to \(key)") {
            try await self.transport.request("POST", "repos/\(self.repo)/issues/\(number)/labels",
                                             body: try JSONSerialization.data(withJSONObject: ["labels": [name]]))
        }
        listedAt = nil
    }

    public func removeLabel(_ name: String, from key: String) async {
        guard let number = Self.number(key) else { return }
        await removeLabel(name, from: number)
    }

    public func addComment(_ text: String, to key: String, by who: Participant) async {
        guard let number = Self.number(key) else { return }
        await post(comment: text, on: number, byHarness: !who.isHuman)
    }

    public func newTicket(title: String, description: String, acceptanceCriteria: [String], blockedBy: [String],
                          by author: Participant) async -> Ticket? {
        guard let issue = await attempt("Creating \"\(title)\"", {
            try await self.createTicket(title: title, description: description, acceptanceCriteria: acceptanceCriteria,
                                        blockedBy: blockedBy, byHarness: !author.isHuman)
        }) else { return nil }
        var permissions: [String: CommentWriteAccess] = [:]
        return await ticket(from: issue, permissions: &permissions)
    }

    func createTicket(title: String, description: String, acceptanceCriteria: [String], blockedBy: [String],
                      byHarness: Bool) async throws -> Issue {
        let body = Self.body(description: description, criteria: acceptanceCriteria, blockedBy: blockedBy, parent: nil,
                             summary: nil, byHarness: byHarness)
        let issue = try await send(Issue.self, "POST", "repos/\(repo)/issues", ["title": title, "body": body])
        listedAt = nil
        return issue
    }

    public func edit(_ key: String, title: String, description: String, acceptanceCriteria: [String], blockedBy: [String]) async {
        guard let number = Self.number(key), let current = await ticket(key) else { return }
        let parsed = Self.parse(body: openIssues.first { $0.number == number }?.body ?? "")
        let body = Self.body(description: description, criteria: acceptanceCriteria, blockedBy: blockedBy,
                             parent: current.parentKey.flatMap(Self.number), summary: parsed.summary, byHarness: parsed.byHarness)
        _ = await attempt("Editing \(key)") {
            try await self.send(Issue.self, "PATCH", "repos/\(self.repo)/issues/\(number)", ["title": title, "body": body])
        }
        listedAt = nil
    }

    public func takeProblems() -> [String] {
        defer { problems.removeAll() }
        return problems
    }

    // MARK: Issue bodies

    /// The issue body the harness writes: description, acceptance criteria as a task list, then the links.
    static func body(description: String, criteria: [String], blockedBy: [String], parent: Int?, summary: String?,
                     byHarness: Bool) -> String {
        var parts = [description.trimmingCharacters(in: .whitespacesAndNewlines)]
        if !criteria.isEmpty { parts.append("## Acceptance criteria\n" + criteria.map { "- [ ] \($0)" }.joined(separator: "\n")) }
        var links: [String] = []
        if !blockedBy.isEmpty { links.append("Blocked by: \(blockedBy.joined(separator: ", "))") }
        if let parent { links.append("Parent: #\(parent)") }
        if let summary { links.append(summary) }
        if !links.isEmpty { parts.append(links.joined(separator: "\n")) }
        if byHarness { parts.append(marker) }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    struct ParsedBody: Equatable {
        var description: String
        var criteria: [String]
        var blockedBy: [String]
        var parent: Int?
        /// The harness's "Work node: …" line on issues it created.
        var summary: String?
        var byHarness: Bool
    }

    /// Reads what `body(...)` writes, and what people write by hand: an "Acceptance criteria" heading (or a line
    /// "Acceptance criteria:") followed by a bulleted, numbered or task list. Also what the issue form in
    /// `.github/ISSUE_TEMPLATE/` produces: `### Description`, `### Acceptance criteria` and `### Blocked by`
    /// sections, with `_No response_` for fields left empty.
    static func parse(body: String) -> ParsedBody {
        var result = ParsedBody(description: "", criteria: [], blockedBy: [], parent: nil, summary: nil, byHarness: false)
        var kept: [String] = []
        var inCriteria = false
        var blockedByNext = false
        func blockers(_ list: Substring) -> [String] {
            // An entry may wrap the reference in words, e.g. "item #4".
            list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { item in
                if let match = item.firstMatch(of: /(?:^|[\s(\[])#(\d+)\b/), let number = Int(match.1) {
                    return key(number)
                }
                return item
            }
        }
        let lines = body.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let text = line.trimmingCharacters(in: .whitespaces)
            let lower = text.lowercased()
            if text == marker { result.byHarness = true; continue }
            if text == "_No response_" { continue }
            if text.hasPrefix("Work node: ") { result.summary = text; continue }
            let heading = lower.trimmingCharacters(in: CharacterSet(charactersIn: "#*_: "))
            let isMarkdownHeading = text.firstMatch(of: /^#{1,6}\s/) != nil
            if blockedByNext, !text.isEmpty {
                blockedByNext = false
                if !isMarkdownHeading {
                    result.blockedBy = blockers(Substring(text))
                    continue
                }
            }
            if isMarkdownHeading, heading == "description" { continue }
            if isMarkdownHeading, heading == "blocked by" {
                blockedByNext = true
                inCriteria = false
                continue
            }
            if lower.hasPrefix("blocked by:") {
                result.blockedBy = blockers(text.dropFirst("blocked by:".count))
                continue
            }
            if lower.hasPrefix("parent:"), let number = Int(text.dropFirst("parent:".count).trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "#"))) {
                result.parent = number
                continue
            }
            if heading == "acceptance criteria" && (text.hasPrefix("#") || text.hasSuffix(":") || text.hasPrefix("**")) {
                inCriteria = true
                continue
            }
            if inCriteria {
                if text.isEmpty { continue }
                if let item = listItem(text) {
                    result.criteria.append(item)
                    continue
                }
                if isGroupLabel(text, before: lines[(index + 1)...]) { continue }
                inCriteria = false
            }
            kept.append(String(line))
        }
        result.description = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n\n\n+", with: "\n\n", options: .regularExpression)
        return result
    }

    /// A short line grouping the criteria that follow it, e.g. "Configuration" or "#### Reviewing tests", rather
    /// than text after the list: the next non-empty line is another criterion.
    private static func isGroupLabel(_ text: String, before rest: ArraySlice<Substring>) -> Bool {
        guard text.count <= 80, !text.hasSuffix("."), !text.hasSuffix("!"), !text.hasSuffix("?") else { return false }
        guard let next = rest.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return false }
        return listItem(next.trimmingCharacters(in: .whitespaces)) != nil
    }

    /// The text of a list item (`- x`, `* x`, `1. x`, `- [ ] x`), or nil.
    private static func listItem(_ line: String) -> String? {
        guard let match = line.firstMatch(of: /^(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?(.+)$/) else { return nil }
        return String(match.output.1).trimmingCharacters(in: .whitespaces)
    }

    static func key(_ number: Int) -> String { "\(keyPrefix)\(number)" }

    static func number(_ key: String) -> Int? {
        key.hasPrefix(keyPrefix) ? Int(key.dropFirst(keyPrefix.count)) : nil
    }

    // MARK: Reading

    struct CachedComments: Codable {
        var updatedAt: String
        var comments: [IssueComment]
    }

    /// Reads what the issues need, `parallelReads` issues at a time, into the caches the reading below uses.
    private func warm(_ issues: [Issue], comments: Bool) async {
        if let stored = commentDiskCache?.loadOnce() {
            for (number, entry) in stored where commentCache[number] == nil {
                commentCache[number] = (entry.updatedAt, entry.comments)
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for (index, issue) in issues.enumerated() {
                if index >= Self.parallelReads { await group.next() }
                group.addTask { await self.warm(issue, comments: comments) }
            }
        }
        let open = Set(issues.map(\.number))
        await descriptions.saveCache(keeping: open)
        if let commentDiskCache, commentCacheChanged {
            commentCacheChanged = false
            var stored: [Int: CachedComments] = [:]
            for (number, entry) in commentCache where open.contains(number) {
                stored[number] = CachedComments(updatedAt: entry.updatedAt, comments: entry.comments)
            }
            commentDiskCache.save(stored)
        }
    }

    private func warm(_ issue: Issue, comments: Bool) async {
        await descriptions.warm(number: issue.number, revision: issue.updatedAt)
        guard comments, commentCache[issue.number]?.updatedAt != issue.updatedAt,
              let fetched = try? await all(IssueComment.self, "repos/\(repo)/issues/\(issue.number)/comments")
        else { return }
        commentCache[issue.number] = (issue.updatedAt, fetched)
        commentCacheChanged = true
    }

    private func listOpenIssues() async -> [Issue] {
        if let listedAt, ContinuousClock.now - listedAt < listInterval { return openIssues }
        if let issues = await attempt("Listing issues in \(repo)", { try await self.all(Issue.self, "repos/\(self.repo)/issues?state=open") }) {
            openIssues = issues.filter { $0.pullRequest == nil }
            listedAt = .now
        }
        return openIssues
    }

    private func ticket(from issue: Issue, permissions: inout [String: CommentWriteAccess]) async -> Ticket? {
        guard let body = await acceptedBody(of: issue) else { return nil }
        let parsed = Self.parse(body: body)
        var ticket = Ticket(
            key: Self.key(issue.number), title: issue.title, description: parsed.description,
            acceptanceCriteria: parsed.criteria, blockedBy: parsed.blockedBy, parentKey: parsed.parent.map(Self.key),
            createdBy: parsed.byHarness ? .reconciler : Self.participant(issue.user))
        var labels: [LabelMark] = []
        for label in issue.labels where !label.name.hasPrefix(Self.statusPrefix) {
            let isSignal = HarnessCommand.allCases.contains { $0.label == label.name }
            labels.append(LabelMark(name: label.name, setBy: isSignal ? await setter(of: label.name, on: issue) : .adapter("GitHub")))
        }
        ticket.labels = labels
        ticket.status = statuses[issue.number]
            ?? issue.labels.first { $0.name.hasPrefix(Self.statusPrefix) }.map { String($0.name.dropFirst(Self.statusPrefix.count)) }
            ?? (issue.state == "closed" ? "Done" : "To Do")
        ticket.comments = await comments(of: issue, permissions: &permissions)
        return ticket
    }

    private func acceptedBody(of issue: Issue, confirmingReplanBy person: String? = nil) async -> String? {
        let result = await descriptions.body(number: issue.number, revision: issue.updatedAt, current: issue.body ?? "",
                                             confirmingReplanBy: person)
        problems += result.problems
        return result.body
    }

    private func comments(of issue: Issue, permissions: inout [String: CommentWriteAccess]) async -> [Comment] {
        let items: [IssueComment]
        if let cached = commentCache[issue.number], cached.updatedAt == issue.updatedAt {
            items = cached.comments
        } else if let fetched = await attempt("Reading comments on \(Self.key(issue.number))", {
            try await self.all(IssueComment.self, "repos/\(self.repo)/issues/\(issue.number)/comments")
        }) {
            commentCache[issue.number] = (issue.updatedAt, fetched)
            commentCacheChanged = true
            items = fetched
        } else {
            items = commentCache[issue.number]?.comments ?? []
        }
        let login: String?
        if items.contains(where: { ($0.body ?? "").contains(Self.marker) }) {
            login = await attempt("Reading the harness's GitHub login") { try await self.harnessLogin() }
        } else {
            login = nil
        }
        func isHarnessComment(_ item: IssueComment) -> Bool {
            (item.body ?? "").contains(Self.marker) && item.user.login.lowercased() == login?.lowercased()
        }
        // Failed lookups are shared within this read, but never cached for the next read.
        for item in items where Self.participant(item.user).isHuman && !isHarnessComment(item) {
            guard permissions[item.user.login] == nil else { continue }
            let decision = await commentPermissions.permission(for: item.user.login)
            permissions[item.user.login] = decision.problem != nil ? .unknown : (decision.allowed ? .allowed : .denied)
            if let problem = decision.problem { problems.append(problem) }
        }
        return items.map { item in
            let text = item.body ?? ""
            let byHarness = isHarnessComment(item)
            var comment = Comment(author: byHarness ? .reconciler : Self.participant(item.user),
                                  text: text.replacingOccurrences(of: Self.marker, with: "").trimmingCharacters(in: .whitespacesAndNewlines))
            if login == nil && text.contains(Self.marker) {
                comment.writeAccess = .unknown
            } else if !byHarness {
                comment.writeAccess = permissions[item.user.login] ?? .unknown
            }
            comment.id = Self.uuid(item.id)
            comment.at = Self.date(item.createdAt) ?? comment.at
            return comment
        }
    }

    /// Who added the label last, from the issue's events. Anyone not known as a person counts as a tool.
    private func setter(of label: String, on issue: Issue) async -> Participant {
        let cacheKey = "\(issue.number)|\(label)|\(issue.updatedAt)"
        if let known = labelSetters[cacheKey] { return known }
        guard let events = await attempt("Reading events of \(Self.key(issue.number))", {
            try await self.all(IssueEvent.self, "repos/\(self.repo)/issues/\(issue.number)/events")
        }) else { return .adapter("GitHub") }
        let actor = events.last { $0.event == "labeled" && $0.label?.name == label }?.actor
        let setter = actor.map(Self.participant) ?? .adapter("GitHub")
        labelSetters[cacheKey] = setter
        return setter
    }

    static func participant(_ user: User) -> Participant {
        user.type == "Bot" || user.login.hasSuffix("[bot]") ? .adapter(user.login) : .human(user.login)
    }

    // MARK: Writing

    private func post(comment text: String, on number: Int, byHarness: Bool) async {
        let body = byHarness ? text + "\n\n" + Self.marker : text
        _ = await attempt("Commenting on \(Self.key(number))") {
            try await self.transport.request("POST", "repos/\(self.repo)/issues/\(number)/comments",
                                             body: try JSONSerialization.data(withJSONObject: ["body": body]))
        }
        // Read again next time, even if GitHub's updated_at didn't move (same second).
        if commentCache.removeValue(forKey: number) != nil { commentCacheChanged = true }
        listedAt = nil
    }

    private func removeLabel(_ name: String, from number: Int) async {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? name
        _ = await attempt("Removing \(name) from \(Self.key(number))") {
            try await self.transport.request("DELETE", "repos/\(self.repo)/issues/\(number)/labels/\(encoded)", body: nil)
        }
        listedAt = nil
    }

    /// People can only add a label that exists in the repo: create the signals once (existing ones are kept).
    private func createHarnessLabels() async {
        guard !labelsCreated else { return }
        labelsCreated = true
        for command in HarnessCommand.allCases {
            let label: [String: String] = ["name": command.label, "color": "5319e7", "description": "AgentOS: ask the harness to \(command.rawValue)"]
            _ = try? await transport.request("POST", "repos/\(repo)/labels", body: try JSONSerialization.data(withJSONObject: label))
        }
    }

    // MARK: Requests

    private func harnessLogin() async throws -> String {
        if let knownHarnessLogin { return knownHarnessLogin }
        let user = try await get(User.self, "user")
        guard !user.login.isEmpty else { throw GitHubError(description: "GitHub returned an empty login.") }
        knownHarnessLogin = user.login
        return user.login
    }

    private func attempt<T>(_ what: String, _ operation: () async throws -> T) async -> T? {
        do { return try await operation() } catch {
            // Stopping isn't a tracker problem, and every later call would report it again.
            if !(error is CancellationError) { problems.append("\(what): \(error)") }
            return nil
        }
    }

    private func get<T: Decodable>(_ type: T.Type, _ path: String) async throws -> T {
        try Self.decoder.decode(T.self, from: try await transport.request("GET", path, body: nil))
    }

    private func send<T: Decodable>(_ type: T.Type, _ method: String, _ path: String, _ body: [String: Any]) async throws -> T {
        let data = try JSONSerialization.data(withJSONObject: body)
        return try Self.decoder.decode(T.self, from: try await transport.request(method, path, body: data))
    }

    /// Every page (`--paginate` would concatenate the JSON arrays).
    private func all<T: Decodable>(_ type: T.Type, _ path: String) async throws -> [T] {
        var result: [T] = []
        let separator = path.contains("?") ? "&" : "?"
        for page in 1...20 {
            let items = try await get([T].self, "\(path)\(separator)per_page=100&page=\(page)")
            result += items
            if items.count < 100 { break }
        }
        return result
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    private static func date(_ text: String) -> Date? { try? Date(text, strategy: .iso8601) }

    /// A stable id for a GitHub comment, so the app keeps track of it between reloads.
    private static func uuid(_ id: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012llX", UInt64(truncatingIfNeeded: id))) ?? UUID()
    }

    struct User: Codable, Sendable {
        let login: String
        let type: String?
    }

    struct Label: Decodable, Sendable {
        let name: String
    }

    struct PullRequestLink: Decodable, Sendable {}

    struct Issue: Decodable, Sendable {
        let id: Int
        let number: Int
        let htmlUrl: String?
        let title: String
        let body: String?
        let state: String
        let labels: [Label]
        let user: User
        let updatedAt: String
        let pullRequest: PullRequestLink?
    }

    struct IssueComment: Codable, Sendable {
        let id: Int
        let body: String?
        let user: User
        let createdAt: String
    }

    struct IssueEvent: Decodable, Sendable {
        let event: String
        let actor: User?
        let label: Label?
    }
}
