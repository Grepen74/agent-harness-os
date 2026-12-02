import Foundation

public enum GuardRole: Sendable {
    case agent(AgentRole), reviewer
}

public struct GuardToolCall: Sendable {
    public enum Kind: Sendable {
        case shell, write, create, move, delete, read, other
    }

    public let kind: Kind
    public let targetPaths: [String]
    public let shellCommand: String?

    public init(kind: Kind, targetPaths: [String] = [], shellCommand: String? = nil) {
        self.kind = kind
        self.targetPaths = targetPaths
        self.shellCommand = shellCommand
    }
}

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

public enum AgentGuardDecision: Equatable, Sendable {
    case allow, warn(rule: String, reason: String), deny(rule: String, reason: String)
}

public typealias GuardDecision = AgentGuardDecision

public enum GuardRule {
    public static func evaluate(role: GuardRole, scope: GuardWriteScope, call: GuardToolCall) -> AgentGuardDecision {
        switch call.kind {
        case .read, .other:
            return .allow
        case .shell:
            guard let command = call.shellCommand else { return .allow }
            let effects = GuardShellEffects(command)
            if effects.destructiveGit {
                return .deny(rule: "destructive-command",
                             reason: "The harness handles branches and pushing. Only commit your changes in your directory.")
            }
            var decision = AgentGuardDecision.allow
            for mutation in effects.mutations {
                switch evaluateMutation(role: role, scope: scope, kind: mutation.kind, paths: mutation.targetPaths) {
                case .allow: break
                case .warn(let rule, let reason): decision = .warn(rule: rule, reason: reason)
                case .deny(let rule, let reason): return .deny(rule: rule, reason: reason)
                }
            }
            return decision
        case .write, .create, .move, .delete:
            return evaluateMutation(role: role, scope: scope, kind: call.kind, paths: call.targetPaths)
        }
    }

    private static func evaluateMutation(role: GuardRole, scope: GuardWriteScope,
                                         kind: GuardToolCall.Kind, paths: [String]) -> AgentGuardDecision {
        let directory = components(of: scope.directory.path)
        let extras = scope.extraReadableDirectories.map { components(of: $0.path) }
        let targets = paths.map { path in
            let absolute = components(of: path.hasPrefix("/") ? path : scope.directory.path + "/" + path)
            let relative = path.hasPrefix("~") ? nil : relativePath(absolute, under: directory)
            let extra = path.hasPrefix("~") ? nil : extras.lazy.compactMap { relativePath(absolute, under: $0) }.first
            return (path: path, relative: relative, extra: extra, absolute: absolute.joined(separator: "/"))
        }
        for target in targets {
            let path = target.relative ?? target.extra ?? target.absolute
            if scope.protectedPaths.contains(where: {
                Policy.matches(path, $0) || ($0.hasSuffix("/") && Policy.matches(path + "/_", $0))
            }) {
                return .deny(rule: "protected-paths", reason: "The path \(target.path) is protected. Leave it unchanged.")
            }
        }
        switch role {
        case .agent(.diagnoser), .reviewer:
            guard kind == .write, !targets.isEmpty,
                  targets.allSatisfy({ $0.relative == ".agentos-report.json" }) else {
                return .deny(rule: "read-only", reason: "This role is read-only. Write findings to .agentos-report.json in your directory.")
            }
        default: break
        }
        if let outside = targets.first(where: { $0.relative == nil && $0.extra == nil }) {
            return .deny(rule: "outside-directory", reason: "The path \(outside.path) is outside the run's directories. Keep changes in your directory.")
        }
        if case .agent(.implementer) = role {
            let tests = TestWriteScope(node: scope.node, testFolder: scope.testFolder, areas: scope.updatableTestAreas,
                                       protectedPaths: scope.protectedPaths)
            if targets.compactMap(\.relative).contains(where: { tests.restriction(for: $0, preservingFingerprints: false) != nil }) {
                return .deny(rule: "locked-tests",
                             reason: "Acceptance tests are locked. If a test is wrong, report it as a broken test in .agentos-report.json.")
            }
            if let node = scope.node, node.spec.kind == .leaf, kind == .write || kind == .create {
                let predicted = PredictedPath.normalize(node.spec.predictedPaths)
                if let unplanned = targets.first(where: { target in
                    !predicted.contains { target.relative == $0 || target.relative?.hasPrefix($0 + "/") == true }
                }) {
                    return .warn(rule: "predicted-paths", reason: "The path \(unplanned.path) is outside the leaf's predicted paths. Check that the change is needed for this work.")
                }
            }
        }
        return .allow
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
