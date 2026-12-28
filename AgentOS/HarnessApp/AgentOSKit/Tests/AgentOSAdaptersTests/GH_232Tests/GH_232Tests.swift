// Expected API: HarnessApp/docs/agentos-config.schema.json is the editor schema for RepoConfig.path.
// RepoConfig.parse(_:) and ReadinessRules.findings(for:harness:baseline:) ignore top-level "$schema" metadata.
// Criterion 5 is covered by the GH_232Tests suite in AgentOSCoreTests.
// Diff review: description wording matches the Repo config reference (1); the reference and README
// show schema setup and editor use (6).
import AgentOSAdapters
import AgentOSCore
import CoreFoundation
import Foundation
import Testing

@Suite struct GH_232Tests {
    @Test func schemaDescribesTheSupportedConfigPathsAndTheirTypes() throws {
        let schema = try ConfigSchema.load()
        #expect(try Self.types(in: schema.resolve(schema.root)) == ["object"])
        for (type, paths) in Self.documentedPaths {
            for path in paths {
                let property = try schema.property(at: path)
                #expect(Self.types(in: property).subtracting(["null"]) == [type],
                        "\(path) must describe a JSON \(type).")
                let description = property["description"] as? String
                #expect(description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                        "\(path) needs a description for editor hovers.")
            }
        }
    }

    @Test func schemaConstrainsClosedChoicesAndRejectsNonpositiveLimits() throws {
        let schema = try ConfigSchema.load()
        let efforts = ReasoningEffort.allCases.map(\.rawValue)
        let choices = [
            "tracker.type": [RepoConfig.Tracker.local, RepoConfig.Tracker.githubIssues],
            "leafTests.layout": ["ticket", "feature"],
            "agents.guesswork": ["ask", "assume-and-report", "autonomous"],
            "agents.pipeline": ["relay", "single-owner"],
            "agents.guard": ["off", "warn", "enforce"],
            "agents.efforts.decomposer": efforts,
            "agents.efforts.testAuthor": efforts,
            "agents.efforts.implementer": efforts,
            "review.level": ["none", "agent", "agent+human"],
        ]
        for (path, values) in choices {
            let property = try schema.property(at: path)
            for value in values {
                #expect(try schema.accepts(value, in: property), "\(path) must accept \(value).")
            }
            #expect(try !schema.accepts("not-a-supported-value", in: property),
                    "\(path) must reject unknown choices.")
            for value in (property["enum"] as? [Any] ?? []).compactMap({ $0 as? String }) where !values.contains(value) {
                #expect(try !schema.accepts(value, in: property), "\(path) must not advertise \(value).")
            }
        }
        for path in Self.positiveIntegers {
            let property = try schema.property(at: path)
            #expect(try schema.accepts(1, in: property), "\(path) must accept 1.")
            #expect(try !schema.accepts(0, in: property), "\(path) must reject zero.")
            #expect(try !schema.accepts(-1, in: property), "\(path) must reject negative values.")
        }
    }

    @Test func schemaChecksValuesInsideArraysAndPolicyMaps() throws {
        let schema = try ConfigSchema.load()
        let checks = try schema.property(at: "checks[]")
        #expect(Self.types(in: checks) == ["object"])
        for path in Self.documentedPaths["array", default: []] where path != "checks" {
            let item = try schema.property(at: path + "[]")
            #expect(Self.types(in: item) == ["string"], "\(path) must contain strings.")
        }
        let signals = try schema.property(at: "signals.disable[]")
        for token in RepoOverrideDefinitions.knownSignalTokens {
            #expect(try schema.accepts(token, in: signals))
            #expect(try schema.accepts("harness:\(token)", in: signals))
        }
        #expect(try !schema.accepts("not-a-signal", in: signals))

        let area = try schema.mapValue(for: "Sources/App", at: "review.areas")
        for level in ["none", "agent", "agent+human"] {
            #expect(try schema.accepts(level, in: area))
        }
        #expect(try !schema.accepts("not-a-review-level", in: area))

        let status = try schema.mapValue(for: "Landing", at: "tracker.project.statusMap")
        #expect(try schema.accepts("", in: status), "An empty option leaves the board unchanged.")
        #expect(try schema.accepts("Custom board option", in: status))
        #expect(try !schema.accepts(17, in: status), "Board options are strings.")

        let range = EffectivePolicy.timeoutRange
        for role in EffectivePolicy.defaultAgentTimeouts.keys {
            let seconds = try schema.mapValue(for: role, at: "agents.timeouts")
            #expect(try schema.accepts(range.lowerBound, in: seconds), "\(role) must accept the shortest timeout.")
            #expect(try schema.accepts(range.upperBound, in: seconds), "\(role) must allow a raised harness cap.")
            #expect(try !schema.accepts(range.lowerBound - 1, in: seconds))
            #expect(try !schema.accepts(range.upperBound + 1, in: seconds))
            #expect(try !schema.accepts("1200", in: seconds), "Timeouts are integer seconds.")
        }
        let unknownRole = try schema.mapValue(for: "not-an-agent-role", at: "agents.timeouts")
        #expect(try !schema.accepts(1200, in: unknownRole))
    }

    @Test func retiredLandingPathsAreStillDescribedAndMarkedDeprecated() throws {
        let schema = try ConfigSchema.load()
        for path in ["landing", "landing.branch"] {
            let property = try schema.property(at: path)
            let flag = property["deprecated"] as? NSNumber
            #expect(flag.map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } == true,
                    "\(path) must have the JSON boolean deprecated: true.")
        }
    }

    @Test func schemaAllowsAnOptionalTopLevelSchemaReferenceString() throws {
        let schema = try ConfigSchema.load()
        let property = try schema.property(at: "$schema")
        #expect(Self.types(in: property) == ["string"])
        #expect(try schema.accepts(Self.schemaReference, in: property))
        #expect(try schema.accepts("https://example.com/agentos-config.schema.json", in: property))
        let root = try schema.resolve(schema.root)
        #expect((root["required"] as? [String] ?? []).contains("$schema") == false)
    }

    @Test func parserIgnoresSchemaReferenceWithoutChangingConfigOrHidingTypos() throws {
        let original = try RepoConfig.parse(Self.config())
        let annotated = try RepoConfig.parse(Self.config(extras: ["$schema": Self.schemaReference]))
        #expect(annotated.config == original.config)
        #expect(annotated.unknownKeys.isEmpty)

        let mistyped = try RepoConfig.parse(Self.config(extras: ["$schema": Self.schemaReference, "limts": [:]]))
        #expect(mistyped.config == original.config)
        #expect(mistyped.unknownKeys == ["limts"])
    }

    @Test func readinessDoesNotWarnAboutSchemaReferenceButStillWarnsAboutTypos() throws {
        let annotated = Self.findings(try Self.config(extras: ["$schema": Self.schemaReference]))
        #expect(annotated.contains { $0.severity == .info && $0.title.hasPrefix("Repo config found:") })
        #expect(!annotated.contains { $0.severity == .warning && $0.title.hasPrefix("Unknown keys") })

        let mistyped = Self.findings(try Self.config(extras: ["$schema": Self.schemaReference, "limts": [:]]))
        let warning = try #require(mistyped.first { $0.severity == .warning && $0.title.hasPrefix("Unknown keys") })
        #expect(warning.title.contains("limts"))
        #expect(!warning.title.contains("$schema"))
    }

    private static let schemaReference = "../AgentOS/HarnessApp/docs/agentos-config.schema.json"

    private static let positiveIntegers = [
        "limits.maxAttempts", "limits.maxReworks", "limits.maxAgentRuns", "limits.maxParallelAgents",
        "limits.landingBatchSize", "review.maxRounds",
    ]

    private static let documentedPaths = [
        "object": [
            "build", "test", "leafTests", "landing", "signals", "limits", "agents", "agents.models",
            "agents.efforts", "agents.timeouts", "tracker", "tracker.project", "tracker.project.statusMap",
            "review", "review.areas",
        ],
        "array": [
            "checks", "leafTests.updatable", "components", "signals.disable", "agents.deny", "agents.context",
            "protectedPaths",
        ],
        "boolean": ["pullRequests", "limits.avoidOverlappingWork"],
        "integer": positiveIntegers + ["tracker.project.number"],
        "string": [
            "build.prepare", "build.command", "test.command", "test.only", "checks[].name", "checks[].command",
            "leafTests.target", "leafTests.folder", "leafTests.layout", "landing.branch",
            "agents.models.decomposer", "agents.models.testAuthor", "agents.models.implementer",
            "agents.efforts.decomposer", "agents.efforts.testAuthor", "agents.efforts.implementer",
            "agents.guesswork", "agents.pipeline", "agents.guard", "tracker.type", "tracker.repo",
            "tracker.project.owner", "tracker.project.statusField", "review.level", "review.instructions", "review.model",
        ],
    ]

    private static func types(in schema: [String: Any]) -> Set<String> {
        if let type = schema["type"] as? String { return [type] }
        return Set(schema["type"] as? [String] ?? [])
    }

    private static func config(extras: [String: Any] = [:]) throws -> String {
        let config: [String: Any] = [
            "test": ["command": "swift test", "only": "--filter {suiteRegex}"],
            "leafTests": ["target": "AppTests", "folder": "Tests/AppTests"],
            "tracker": ["type": "local"],
        ]
        let data = try JSONSerialization.data(withJSONObject: config.merging(extras) { _, value in value })
        return String(decoding: data, as: UTF8.self)
    }

    private static func findings(_ config: String) -> [Finding] {
        let contents = [
            RepoConfig.path: config,
            "Package.swift": #"targets: [.testTarget(name: "AppTests")]"#,
        ]
        let snapshot = RepositorySnapshot(branch: "main", commit: "abc12345",
                                          files: contents.keys.sorted(), contents: contents)
        return ReadinessRules.findings(for: snapshot)
    }

    private struct ConfigSchema {
        typealias Object = [String: Any]
        let root: Object

        static func load() throws -> Self {
            var directory = URL(filePath: #filePath).deletingLastPathComponent()
            let files = FileManager.default
            while !files.fileExists(atPath: directory.appending(path: "Package.swift").path), directory.path != "/" {
                directory.deleteLastPathComponent()
            }
            let url = directory.deletingLastPathComponent().appending(path: "docs/agentos-config.schema.json")
            try #require(files.fileExists(atPath: url.path), "Publish the repo config JSON Schema at \(url.path).")
            let data = try Data(contentsOf: url)
            let root = try #require(JSONSerialization.jsonObject(with: data) as? Object,
                                    "The repo config schema must be a JSON object.")
            return Self(root: root)
        }

        func property(at path: String) throws -> Object {
            var node = try resolve(root)
            for part in path.split(separator: ".") {
                let isArray = part.hasSuffix("[]")
                let key = String(isArray ? part.dropLast(2) : part)
                let properties = node["properties"] as? Object
                node = try resolve(#require(properties?[key] as? Object, "Missing schema property for \(path)."))
                if isArray {
                    node = try resolve(#require(node["items"] as? Object, "Missing array item schema for \(path)."))
                }
            }
            return node
        }

        func mapValue(for key: String, at path: String) throws -> Any {
            let map = try property(at: path)
            if let names = map["propertyNames"], try !accepts(key, in: names) { return false }
            var rules: [Any] = []
            if let property = (map["properties"] as? Object)?[key] { rules.append(property) }
            for (pattern, rule) in map["patternProperties"] as? Object ?? [:] where try matches(key, pattern: pattern) {
                rules.append(rule)
            }
            return rules.isEmpty ? (map["additionalProperties"] ?? true) : ["allOf": rules]
        }

        // Interpret the scalar keywords used for RepoConfig restrictions, not a general schema validator.
        func accepts(_ value: AnyHashable, in schema: Any) throws -> Bool {
            if let flag = schema as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() { return flag.boolValue }
            let node = try resolve(#require(schema as? Object, "A subschema must be an object or boolean."))
            if let type = node["type"] {
                let types = GH_232Tests.types(in: node)
                try #require(!types.isEmpty, "Invalid JSON Schema type: \(type).")
                if value.base is String && !types.contains("string") { return false }
                if value.base is Int && types.isDisjoint(with: ["integer", "number"]) { return false }
            }
            if let enumeration = node["enum"] {
                let values = try #require(enumeration as? [Any], "JSON Schema enum must be an array.")
                if !values.contains(where: { ($0 as? AnyHashable) == value }) { return false }
            }
            if let constant = node["const"], constant as? AnyHashable != value { return false }
            if let text = value.base as? String, let pattern = node["pattern"] {
                let expression = try #require(pattern as? String, "JSON Schema pattern must be a string.")
                if try !matches(text, pattern: expression) { return false }
            }
            if let integer = value.base as? Int {
                for (keyword, includesBound, lower) in [("minimum", true, true), ("exclusiveMinimum", false, true),
                                                       ("maximum", true, false), ("exclusiveMaximum", false, false)] {
                    guard let raw = node[keyword] else { continue }
                    let bound = try #require(raw as? NSNumber, "\(keyword) must be a JSON number.")
                    try #require(CFGetTypeID(bound) != CFBooleanGetTypeID(), "\(keyword) must not be a boolean.")
                    let number = Double(integer)
                    if (number == bound.doubleValue && !includesBound)
                        || (lower ? number < bound.doubleValue : number > bound.doubleValue) { return false }
                }
            }
            if let excluded = node["not"], try accepts(value, in: excluded) { return false }
            for keyword in ["allOf", "anyOf", "oneOf"] {
                guard let raw = node[keyword] else { continue }
                let branches = try #require(raw as? [Any], "JSON Schema \(keyword) must be an array.")
                try #require(!branches.isEmpty, "JSON Schema \(keyword) must not be empty.")
                let matching = try branches.filter { try accepts(value, in: $0) }.count
                switch keyword {
                case "allOf" where matching != branches.count, "anyOf" where matching == 0, "oneOf" where matching != 1:
                    return false
                default: break
                }
            }
            return true
        }

        private func matches(_ text: String, pattern: String) throws -> Bool {
            let regex = try NSRegularExpression(pattern: pattern)
            return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }

        func resolve(_ schema: Object, seen: Set<String> = []) throws -> Object {
            guard let reference = schema["$ref"] as? String else { return schema }
            try #require(reference.hasPrefix("#/") && !seen.contains(reference), "Unresolvable schema reference \(reference).")
            var target: Any = root
            for part in reference.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false) {
                let key = part.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                target = try #require((target as? Object)?[key], "Missing schema reference target \(reference).")
            }
            var siblings = schema
            siblings.removeValue(forKey: "$ref")
            return try resolve(#require(target as? Object), seen: seen.union([reference])).merging(siblings) { _, value in value }
        }
    }
}
