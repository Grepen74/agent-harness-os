import AgentOSCore
import Foundation

/// One harness runs a repo at a time: two Macs with the same repo open would both read the same GitHub tickets,
/// each with its own ledger. The harness that runs holds a lease on the repo's remote: the ref
/// `refs/agentos/lease`, a commit naming the harness and when it last renewed it. Pushes with `--force-with-lease`
/// make taking, renewing and giving it back compare-and-swap, so two harnesses can't both hold it.
///
/// The lease is taken at the first round, renewed in the background while held, and given back once the harness
/// is idle (Run off and its agents done) or closes. One another harness hasn't renewed for `expiry` (its Mac was
/// switched off, say) may be taken; a person can also take it over at once.
public actor RepositoryLease {
    public struct Holder: Sendable, Hashable {
        public let id: String
        public let machine: String

        public init(id: String, machine: String) {
            self.id = id
            self.machine = machine
        }
    }

    public enum Hold: Sendable, Equatable {
        case held
        /// Another harness holds it; it last renewed the lease then.
        case heldElsewhere(Holder, renewed: Date)
        /// The remote couldn't be read or written.
        case unknown(String)
    }

    public typealias Git = @Sendable (_ arguments: [String], _ environment: [String: String]) async throws -> String

    public static let ref = "refs/agentos/lease"
    /// Where the lease last read from the remote is kept locally (a harness ref, not the person's git state).
    static let seenRef = "refs/agentos/lease-seen"

    private let remote: String
    private let holder: Holder
    private let expiry: TimeInterval
    private let renewEvery: Duration?
    private let now: @Sendable () -> Date
    private let git: Git
    /// The lease commit this harness pushed last, while it holds the lease, and when.
    private var heldCommit: String?
    private var renewedAt: Date?
    private var renewal: Task<Void, Never>?
    private var lastOperation: Task<Void, Never>?
    public private(set) var lastHolderElsewhere: Holder?

    public init(remote: String = "origin", holder: Holder, expiry: Duration = .seconds(15 * 60),
                renewEvery: Duration? = .seconds(3 * 60), now: @escaping @Sendable () -> Date = { Date() },
                git: @escaping Git) {
        self.remote = remote
        self.holder = holder
        self.expiry = Double(expiry.components.seconds)
        self.renewEvery = renewEvery
        self.now = now
        self.git = git
    }

    deinit { renewal?.cancel() }

    /// Takes the lease if nobody else holds it, or keeps it; called before every round.
    public func hold() async -> Hold {
        await serially { await $0.holdNow() }
    }

    /// A person takes the lease from another harness at once, e.g. because its Mac is off. That harness stops at
    /// its next renewal.
    public func takeOver() async throws {
        try await serially { await $0.takeOverNow() }.get()
    }

    /// Renews the lease this harness holds (the background renewal does this every `renewEvery`). If another
    /// harness took it over, this one no longer holds it.
    public func renew() async {
        await serially { await $0.renewNow() }
    }

    /// Gives the lease back, once nothing runs here any more.
    public func release() async {
        await serially { await $0.releaseNow() }
    }

    /// Lease operations run one at a time. Each awaits git, and one running into another (a renewal landing while
    /// a release deletes the ref) would leave the remote and `heldCommit` telling different stories.
    private func serially<T: Sendable>(_ operation: @escaping @Sendable (isolated RepositoryLease) async -> T) async -> T {
        let previous = lastOperation
        let task = Task { () -> T in
            await previous?.value
            return await operation(self)
        }
        lastOperation = Task { _ = await task.value }
        return await task.value
    }

    private func holdNow() async -> Hold {
        if heldCommit != nil, let renewedAt, now() < renewedAt.addingTimeInterval(expiry) { return .held }
        heldCommit = nil
        // Another harness may take it between reading and pushing: then read again.
        for _ in 0..<2 {
            let current: Lease?
            do { current = try await read() } catch { return .unknown(Self.reason(error)) }
            if let current, current.holder.id != holder.id,
               now() < current.renewed.addingTimeInterval(expiry) {
                lastHolderElsewhere = current.holder
                return .heldElsewhere(current.holder, renewed: current.renewed)
            }
            switch await push(replacing: current?.commit) {
            case .pushed: return .held
            case .rejected: continue
            case .failed(let reason): return .unknown(reason)
            }
        }
        return .unknown("the lease kept changing on \(remote)")
    }

    private func takeOverNow() async -> Result<Void, any Error> {
        for _ in 0..<2 {
            let current: Lease?
            do { current = try await read() } catch { return .failure(error) }
            switch await push(replacing: current?.commit) {
            case .pushed: return .success(())
            case .rejected: continue
            case .failed(let reason): return .failure(AgentFailure("Couldn't take over the lease on \(remote): \(reason)"))
            }
        }
        return .failure(AgentFailure("The lease on \(remote) kept changing; try again."))
    }

    private func renewNow() async {
        guard let commit = heldCommit else { return }
        switch await push(replacing: commit) {
        case .pushed: return
        case .failed: return   // Held until it expires; the next round finds out.
        case .rejected: break
        }
        // A push that timed out may still have landed: the lease is then this harness's own newer commit.
        guard let current = try? await read(), current.holder.id == holder.id else {
            stopHolding()
            lastHolderElsewhere = (try? await read())?.holder
            return
        }
        if case .pushed = await push(replacing: current.commit) { return }
        stopHolding()
    }

    private func releaseNow() async {
        guard let commit = heldCommit else { return }
        stopHolding()
        if (try? await delete(expecting: commit)) != nil { return }
        // As in renewing: a push that seemed to fail may have replaced the commit this harness knows.
        if let current = try? await read(), current.holder.id == holder.id {
            _ = try? await delete(expecting: current.commit)
        }
    }

    private func delete(expecting commit: String) async throws {
        _ = try await git(["push", "--quiet", "--no-verify", "--force-with-lease=\(Self.ref):\(commit)", remote,
                           ":\(Self.ref)"], [:])
    }

    public var isHeld: Bool { heldCommit != nil }

    // MARK: Reading and writing the ref

    struct Lease {
        let commit: String
        let holder: Holder
        let renewed: Date
    }

    private enum PushResult { case pushed, rejected, failed(String) }

    private func read() async throws -> Lease? {
        let listed = try await git(["ls-remote", remote, Self.ref], [:])
        guard let commit = Self.objectID(in: listed, ref: Self.ref) else { return nil }
        _ = try await git(["fetch", "--quiet", "--no-write-fetch-head", "--no-tags", remote,
                           "+\(Self.ref):\(Self.seenRef)"], [:])
        let message = try await git(["log", "-1", "--format=%B", commit], [:])
        // One the harness can't read counts as long expired.
        return Self.parse(message, commit: commit) ?? Lease(commit: commit, holder: Holder(id: "", machine: "unknown"),
                                                            renewed: .distantPast)
    }

    private func push(replacing expected: String?) async -> PushResult {
        let commit: String
        do {
            let emptyTree = try Self.objectID(in: await git(["hash-object", "-t", "tree", "-w", "/dev/null"], [:]))
            let identity = ["GIT_AUTHOR_NAME": "AgentOS harness", "GIT_AUTHOR_EMAIL": "agentos@localhost",
                            "GIT_COMMITTER_NAME": "AgentOS harness", "GIT_COMMITTER_EMAIL": "agentos@localhost"]
            commit = try Self.objectID(in: await git(["commit-tree", emptyTree, "-m", Self.message(for: holder, at: now())],
                                                     identity))
        } catch {
            return .failed(Self.reason(error))
        }
        do {
            _ = try await git(["push", "--quiet", "--no-verify", "--force-with-lease=\(Self.ref):\(expected ?? "")",
                               remote, "\(commit):\(Self.ref)"], [:])
        } catch {
            let reason = Self.reason(error)
            return reason.contains("stale info") || reason.contains("rejected") ? .rejected : .failed(reason)
        }
        heldCommit = commit
        renewedAt = now()
        startRenewing()
        return .pushed
    }

    private func startRenewing() {
        guard renewal == nil, let renewEvery else { return }
        renewal = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: renewEvery)
                guard !Task.isCancelled, let self else { return }
                await self.renew()
            }
        }
    }

    private func stopHolding() {
        heldCommit = nil
        renewedAt = nil
        renewal?.cancel()
        renewal = nil
    }

    /// The object ID git printed, among any warnings it wrote too (output and errors arrive together).
    static func objectID(in output: String) throws -> String {
        guard let id = output.split(whereSeparator: \.isNewline).reversed()
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: isObjectID) else {
            throw AgentFailure("git printed no object ID: \(output.suffix(300))")
        }
        return id
    }

    /// The commit `ls-remote` listed for `ref`; nil when the remote has no such ref.
    static func objectID(in listing: String, ref: String) -> String? {
        listing.split(whereSeparator: \.isNewline).lazy
            .map { $0.split(separator: "\t", maxSplits: 1).map(String.init) }
            .first { $0.count == 2 && $0[1] == ref && isObjectID($0[0]) }?[0]
    }

    private static func isObjectID(_ text: String) -> Bool {
        (text.count == 40 || text.count == 64) && text.allSatisfy(\.isHexDigit)
    }

    static func message(for holder: Holder, at date: Date) -> String {
        "AgentOS harness lease\n\nholder: \(holder.id)\nmachine: \(holder.machine)\nrenewed: " +
            date.formatted(.iso8601)
    }

    static func parse(_ message: String, commit: String) -> Lease? {
        var fields: [String: String] = [:]
        for line in message.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let id = fields["holder"], !id.isEmpty, let renewed = fields["renewed"],
              let date = try? Date(renewed, strategy: .iso8601) else { return nil }
        return Lease(commit: commit, holder: Holder(id: id, machine: fields["machine"] ?? "another Mac"), renewed: date)
    }

    private static func reason(_ error: Error) -> String {
        String(describing: error).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension RepositoryLease {
    /// The lease for the repo checked out at `root`, held by this Mac's harness; nil when the repo has no `remote`
    /// another Mac could share. It reaches GitHub as `githubAccount` (nil: `gh`'s active login), like the tracker.
    public static func forRepository(at root: URL, storage: URL, remote: String = "origin",
                                     githubAccount: String? = nil) async -> RepositoryLease? {
        let authentication = GitHubGitAuthentication(account: githubAccount)
        let local: Git = { arguments, environment in
            let result = try await ProcessRunner.run("/usr/bin/env", ["git"] + arguments, in: root,
                                                     timeout: .seconds(60), environmentPolicy: .harness, environment: environment)
            guard result.status == 0 else {
                let subcommand = arguments.first { !$0.hasPrefix("-") && !$0.contains("=") } ?? ""
                throw AgentFailure("git \(subcommand) failed: \(result.output.suffix(300))")
            }
            return result.output
        }
        let git: Git = { arguments, environment in
            try await authentication.run(arguments, environment: environment, git: local)
        }
        // Read without signing in: a missing login must show up as a lease problem, not as nothing to share.
        guard (try? await local(["remote", "get-url", remote], [:])) != nil else { return nil }
        return RepositoryLease(remote: remote, holder: .stored(in: storage), git: git)
    }
}

extension RepositoryLease.Holder {
    /// This Mac's harness for the repo whose storage is `storage`: an id kept in `<storage>/harness-id`, and the
    /// Mac's name.
    public static func stored(in storage: URL) -> Self {
        let file = storage.appending(path: "harness-id")
        let id: String
        if let kept = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !kept.isEmpty {
            id = kept
        } else {
            id = UUID().uuidString.lowercased()
            try? FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
            try? id.write(to: file, atomically: true, encoding: .utf8)
        }
        return Self(id: id, machine: Host.current().localizedName ?? ProcessInfo.processInfo.hostName)
    }
}
