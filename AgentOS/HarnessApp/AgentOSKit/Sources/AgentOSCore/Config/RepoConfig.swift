import Foundation

/// A repo's own settings for the harness: `.agentos/config.json` on the default branch (doc 01, the manifest).
/// It declares how to build and test, and may only choose within the harness's limits or make them
/// stricter (doc 04 §8). JSON so it needs no extra parser; unknown keys are reported, not ignored.
public struct RepoConfig: Codable, Sendable, Equatable {
    public struct Review: Codable, Sendable, Equatable {
        public var level: String?
        public var areas: [String: String]?
        public var instructions: String?
        public var maxRounds: Int?
        public var model: String?

        public init(level: String? = nil, areas: [String: String]? = nil, instructions: String? = nil,
                    maxRounds: Int? = nil, model: String? = nil) {
            self.level = level
            self.areas = areas
            self.instructions = instructions
            self.maxRounds = maxRounds
            self.model = model
        }
    }

    public var review: Review?
    public struct Build: Codable, Sendable, Equatable {
        /// Run before building, e.g. `xcodegen generate`.
        public var prepare: String?
        public var command: String?

        public init(prepare: String? = nil, command: String? = nil) { self.prepare = prepare; self.command = command }
    }

    public struct Test: Codable, Sendable, Equatable {
        public var command: String
        /// Appended to `command` to run one leaf's suite; `{suite}` is replaced, e.g. `--filter {suite}`.
        public var only: String?

        public init(command: String, only: String? = nil) { self.command = command; self.only = only }
    }

    public struct NamedCheck: Codable, Sendable, Equatable {
        public var name: String
        public var command: String

        public init(name: String, command: String) { self.name = name; self.command = command }
    }

    public struct LeafTests: Codable, Sendable, Equatable {
        /// The existing test target leaves add their acceptance tests to.
        public var target: String
        public var folder: String
        public var layout: String?
        /// More folders holding other work's existing tests (say, other test targets), which the test author may
        /// update where a criterion deliberately changes what they check. `folder` always counts.
        public var updatable: [String]?

        public init(target: String, folder: String, updatable: [String]? = nil, layout: String? = nil) {
            self.target = target
            self.folder = folder
            self.updatable = updatable
            self.layout = layout
        }
    }

    public struct Landing: Codable, Sendable, Equatable {
        public var branch: String

        public init(branch: String) { self.branch = branch }
    }

    public struct Signals: Codable, Sendable, Equatable {
        /// Signals the repo switches off, e.g. `["go"]` to force a breakdown review.
        public var disable: [String]

        public init(disable: [String]) { self.disable = disable }
    }

    public struct Limits: Codable, Sendable, Equatable {
        public var maxAttempts: Int?
        public var maxReworks: Int?
        /// Test-author and implementer runs per ticket before a person must look.
        public var maxAgentRuns: Int?
        public var maxParallelAgents: Int?
        public var landingBatchSize: Int?
        public var avoidOverlappingWork: Bool?

        public init(maxAttempts: Int? = nil, maxReworks: Int? = nil, maxAgentRuns: Int? = nil,
                    maxParallelAgents: Int? = nil, avoidOverlappingWork: Bool? = nil, landingBatchSize: Int? = nil) {
            self.maxAttempts = maxAttempts
            self.maxReworks = maxReworks
            self.maxAgentRuns = maxAgentRuns
            self.maxParallelAgents = maxParallelAgents
            self.landingBatchSize = landingBatchSize
            self.avoidOverlappingWork = avoidOverlappingWork
        }
    }

    public struct Agents: Codable, Sendable, Equatable {
        public struct Environment: Codable, Sendable, Equatable {
            public var allow: [String]?
            public var remove: [String]?

            public init(allow: [String]? = nil, remove: [String]? = nil) {
                self.allow = allow
                self.remove = remove
            }
        }

        /// Runtime identifier requested by the repo; omission uses the harness default.
        public var runtime: String?
        /// Tools denied on top of the harness's list.
        public var deny: [String]?
        /// Models per role, chosen from the effective runtime's supported models.
        public var models: AgentModels?
        /// Reasoning effort per role (`none` … `max`), up to the harness's cap. Which levels a model supports
        /// depends on the model; an unsupported one runs with the CLI's default effort.
        public var efforts: AgentRoleValues<String>?
        /// How much agents may guess: `ask`, `assume-and-report` or `autonomous`, at most the harness's level.
        public var guesswork: String?
        /// A repo can require `relay` but cannot enable `single-owner` on its own.
        public var pipeline: String?
        /// A repo can select `off`, `warn`, or `enforce`, but cannot loosen the harness mode.
        public var `guard`: String?
        /// Tracked repository-relative paths or globs for design documents agents should read.
        public var context: [String]?
        /// Seconds an agent may run, per agent (`decomposer`, `testAuthor`, `implementer`, `reviewer`,
        /// `diagnoser`), up to 3600. Defaults: 1200, the diagnoser 600.
        public var timeouts: [String: Int]?
        public var environment: Environment?

        public init(deny: [String]? = nil, models: AgentModels? = nil, efforts: AgentRoleValues<String>? = nil,
                    guesswork: String? = nil, context: [String]? = nil, timeouts: [String: Int]? = nil,
                    pipeline: String? = nil, guard guardMode: String? = nil, runtime: String? = nil,
                    environment: Environment? = nil) {
            self.runtime = runtime
            self.deny = deny
            self.models = models
            self.efforts = efforts
            self.guesswork = guesswork
            self.pipeline = pipeline
            self.guard = guardMode
            self.context = context
            self.timeouts = timeouts
            self.environment = environment
        }

        /// Tracked files selected by the configured repository-relative paths and globs.
        public func contextFiles(in trackedFiles: [String]) -> [String] {
            guard let context else { return ["README.md", "AGENTS.md"] }
            return Array(Set(context.flatMap { pattern in
                trackedFiles.filter { fnmatch(pattern, $0, FNM_PATHNAME) == 0 }
            })).sorted()
        }

        public func unmatchedContextEntries(in trackedFiles: [String]) -> [String] {
            guard let context else { return [] }
            return context.filter { pattern in
                !trackedFiles.contains { fnmatch(pattern, $0, FNM_PATHNAME) == 0 }
            }
        }
    }

    /// Where the repo's tickets live. Without one, the app's local tracker.
    public struct Tracker: Codable, Sendable, Equatable {
        public static let githubIssues = "github-issues"
        public static let local = "local"

        /// `github-issues` or `local`.
        public var type: String
        /// For GitHub Issues, `owner/name`; without it, the repo's `origin` remote.
        public var repo: String?
        /// For GitHub Issues: a Projects board whose status field shows the harness's status. Opt-in: without
        /// one, the status is an `agentos:` label on the issue.
        public var project: Project?

        /// A GitHub Projects board, e.g. `github.com/users/<owner>/projects/<number>`.
        public struct Project: Codable, Sendable, Equatable {
            /// The user or organization that owns the board.
            public var owner: String
            public var number: Int
            /// A single-select field; default "Status".
            public var statusField: String?
            /// Harness status → the field's option, e.g. `"Landing": "In review"`; "" leaves the board alone for that
            /// status. Statuses not named use the defaults (Backlog, Ready, In progress, In review, Done).
            public var statusMap: [String: String]?

            public init(owner: String, number: Int, statusField: String? = nil, statusMap: [String: String]? = nil) {
                self.owner = owner
                self.number = number
                self.statusField = statusField
                self.statusMap = statusMap
            }
        }

        public init(type: String, repo: String? = nil, project: Project? = nil) {
            self.type = type
            self.repo = repo
            self.project = project
        }
    }

    public struct Tiers: Codable, Sendable, Equatable {
        /// Repository-relative path globs and their minimum leaf tier.
        public var floors: [String: String]?
        public var pipeline: [String: String]?

        public init(floors: [String: String]? = nil, pipeline: [String: String]? = nil) {
            self.floors = floors
            self.pipeline = pipeline
        }
    }

    public var build: Build?
    public var test: Test
    /// More required checks after the tests, e.g. lint.
    public var checks: [NamedCheck]?
    public var leafTests: LeafTests?
    public var components: [String]?
    public var landing: Landing?
    public var signals: Signals?
    public var limits: Limits?
    public var agents: Agents?
    public var protectedPaths: [String]?
    public var tracker: Tracker?
    public var pullRequests: Bool?
    public var tiers: Tiers?

    public static let path = ".agentos/config.json"
    public static let knownKeys: Set<String> = ["$schema", "build", "test", "checks", "leafTests", "components", "landing",
                                                "signals", "limits", "agents", "protectedPaths", "tracker", "review",
                                                "pullRequests", "tiers"]

    /// Every command line the config runs, in order.
    public var commands: [String] {
        [build?.prepare, build?.command, test.command].compactMap { $0 } + (checks ?? []).map(\.command)
    }

    public init(build: Build? = nil, test: Test, checks: [NamedCheck]? = nil, leafTests: LeafTests? = nil,
                components: [String]? = nil, landing: Landing? = nil, signals: Signals? = nil, limits: Limits? = nil,
                agents: Agents? = nil, protectedPaths: [String]? = nil, tracker: Tracker? = nil, review: Review? = nil,
                pullRequests: Bool? = nil, tiers: Tiers? = nil) {
        self.build = build
        self.test = test
        self.checks = checks
        self.leafTests = leafTests
        self.components = components
        self.landing = landing
        self.signals = signals
        self.limits = limits
        self.agents = agents
        self.protectedPaths = protectedPaths
        self.tracker = tracker
        self.review = review
        self.pullRequests = pullRequests
        self.tiers = tiers
    }

    public struct ParseError: Error, CustomStringConvertible {
        public let description: String
    }

    /// Parses the file. Returns the config plus top-level keys it doesn't know (likely typos).
    public static func parse(_ text: String) throws -> (config: RepoConfig, unknownKeys: [String]) {
        let data = Data(text.utf8)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError(description: "not a JSON object")
        }
        do {
            let config = try JSONDecoder().decode(RepoConfig.self, from: data)
            return (config, object.keys.filter { !knownKeys.contains($0) }.sorted())
        } catch let DecodingError.keyNotFound(key, context) {
            throw ParseError(description: "missing \((context.codingPath + [key]).map(\.stringValue).joined(separator: "."))")
        } catch let DecodingError.typeMismatch(_, context), let DecodingError.valueNotFound(_, context) {
            throw ParseError(description: "wrong type at \(context.codingPath.map(\.stringValue).joined(separator: "."))")
        } catch {
            throw ParseError(description: "\(error)")
        }
    }

    /// Pretty, stable JSON, e.g. for a draft.
    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(self)) ?? Data(), as: UTF8.self)
    }
}
