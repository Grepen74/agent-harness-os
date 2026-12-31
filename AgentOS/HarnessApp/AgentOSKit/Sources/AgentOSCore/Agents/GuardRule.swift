import Foundation

public enum GuardRole: Sendable {
    case agent(AgentRole), reviewer
}

public struct AgentToolCall: Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case shell, write, create, move, delete, read, other
    }

    public let kind: Kind
    public let paths: [String]
    public let command: String?

    public init(kind: Kind, paths: [String] = [], command: String? = nil) {
        self.kind = kind
        self.paths = paths
        self.command = command
    }

    public var targetPaths: [String] { paths }
    public var shellCommand: String? { command }

    public init(kind: Kind, targetPaths: [String], shellCommand: String? = nil) {
        self.init(kind: kind, paths: targetPaths, command: shellCommand)
    }

    public init(kind: Kind, shellCommand: String?) { self.init(kind: kind, command: shellCommand) }
}

public typealias GuardToolCall = AgentToolCall

public struct GuardWriteScope: Sendable {
    public let directory: URL
    public let extraReadableDirectories: [URL]
    public let node: NodeState?
    public let testFolder: String?
    public let updatableTestAreas: [String]
    public let protectedPaths: [String]

    public init(directory: URL, extraReadableDirectories: [URL] = [], node: NodeState? = nil,
                testFolder: String? = nil, updatableTestAreas: [String] = [], protectedPaths: [String] = []) {
        self.directory = directory
        self.extraReadableDirectories = extraReadableDirectories
        self.node = node
        self.testFolder = testFolder
        self.updatableTestAreas = updatableTestAreas
        self.protectedPaths = protectedPaths
    }
}

public enum GuardDecision: Equatable, Sendable {
    case allow, warn(rule: String, reason: String), deny(rule: String, reason: String)
}

public enum GuardRule {
    public static func evaluate(role: GuardRole, scope: GuardWriteScope, call: GuardToolCall) -> GuardDecision {
        let tests = TestWriteScope(node: scope.node, testFolder: scope.testFolder, areas: scope.updatableTestAreas,
                                   protectedPaths: scope.protectedPaths)
        let predicted = scope.node.flatMap { $0.spec.kind == .leaf ? $0.spec.predictedPaths : nil }
        return evaluate(role: role, directory: scope.directory, extras: scope.extraReadableDirectories,
                        protectedPaths: scope.protectedPaths, tests: tests, predicted: predicted, call: call).decision
    }

    static func evaluate(role: GuardRole, directory: URL, extras: [URL], protectedPaths: [String],
                         tests: TestWriteScope, predicted: [String]?, call: AgentToolCall,
                         network: (role: AgentRole, access: AgentNetworkAccess)? = nil)
        -> (decision: GuardDecision, target: String?) {
        func mutation(_ call: AgentToolCall) -> (GuardDecision, String?) {
            evaluateMutation(role: role, directory: directory, extras: extras, protectedPaths: protectedPaths,
                             tests: tests, predicted: predicted, kind: call.kind, paths: call.paths)
        }
        switch call.kind {
        case .read, .other:
            return (.allow, nil)
        case .shell:
            guard let command = call.command else { return (.allow, nil) }
            let effects = GuardShellEffects(command, network: network?.access)
            if effects.destructiveGit {
                return (.deny(rule: "destructive-command",
                              reason: "The harness handles branches and pushing. Only commit your changes in your directory."),
                        command)
            }
            var result: (GuardDecision, String?) = (.allow, nil)
            for effect in effects.mutations {
                let ruling = mutation(effect)
                switch ruling.0 {
                case .allow: break
                case .warn: result = ruling
                case .deny: return ruling
                }
            }
            if let network, let host = effects.disallowedHost {
                let role = network.role.rawValue
                return (.deny(rule: "network-host",
                              reason: "Host \(host) is not allowed for \(role). To allow it, add it to agents.network.\(role) in harness settings."),
                        host)
            }
            return result
        case .write, .create, .move, .delete:
            return mutation(call)
        }
    }

    private static func evaluateMutation(role: GuardRole, directory root: URL, extras extraDirectories: [URL],
                                         protectedPaths: [String], tests: TestWriteScope, predicted: [String]?,
                                         kind: AgentToolCall.Kind, paths: [String]) -> (GuardDecision, String?) {
        let directory = components(of: root.path)
        let extras = extraDirectories.map { components(of: $0.path) }
        let targets = paths.map { path in
            let absolute = components(of: path.hasPrefix("/") ? path : root.path + "/" + path)
            let relative = path.hasPrefix("~") ? nil : relativePath(absolute, under: directory)
            let extra = path.hasPrefix("~") ? nil : extras.lazy.compactMap { relativePath(absolute, under: $0) }.first
            return (path: path, relative: relative, extra: extra, absolute: absolute.joined(separator: "/"))
        }
        for target in targets {
            let path = target.relative ?? target.extra ?? target.absolute
            if protectedPaths.contains(where: {
                Policy.matches(path, $0) || ($0.hasSuffix("/") && Policy.matches(path + "/_", $0))
            }) {
                return (.deny(rule: "protected-paths", reason: "The path \(target.path) is protected. Leave it unchanged."),
                        target.path)
            }
        }
        switch role {
        case .agent(.diagnoser), .agent(.reviewer), .reviewer:
            guard kind == .write, !targets.isEmpty,
                  targets.allSatisfy({ $0.relative == ".agentos-report.json" }) else {
                return (.deny(rule: "read-only", reason: "This role is read-only. Write findings to .agentos-report.json in your directory."),
                        targets.first { $0.relative != ".agentos-report.json" }?.path ?? targets.first?.path)
            }
        default: break
        }
        if let outside = targets.first(where: { $0.relative == nil && $0.extra == nil }) {
            return (.deny(rule: "outside-directory", reason: "The path \(outside.path) is outside the run's directories. Keep changes in your directory."),
                    outside.path)
        }
        if case .agent(.implementer) = role {
            if let locked = targets.first(where: { target in
                target.relative.map { tests.restriction(for: $0, preservingFingerprints: false) != nil } ?? false
            }) {
                return (.deny(rule: "locked-tests",
                              reason: "Acceptance tests are locked. If a test is wrong, report it as a broken test in .agentos-report.json."),
                        locked.path)
            }
            if let predicted, kind == .write || kind == .create {
                let predicted = PredictedPath.normalize(predicted)
                if let unplanned = targets.first(where: { target in
                    !predicted.contains { target.relative == $0 || target.relative?.hasPrefix($0 + "/") == true }
                }) {
                    return (.warn(rule: "predicted-paths", reason: "The path \(unplanned.path) is outside the leaf's predicted paths. Check that the change is needed for this work."),
                            unplanned.path)
                }
            }
        }
        return (.allow, nil)
    }

    // Lexical only: evaluating a tool call does not inspect the file system.
    private static func components(of path: String) -> [Substring] {
        path.split(separator: "/").reduce(into: []) { result, part in
            switch part {
            case ".": break
            case "..": if !result.isEmpty { result.removeLast() }
            default: result.append(part)
            }
        }
    }

    private static func relativePath(_ path: [Substring], under root: [Substring]) -> String? {
        guard path.starts(with: root) else { return nil }
        return path.dropFirst(root.count).joined(separator: "/")
    }
}
