import AgentOSCore
import Foundation

enum BenchmarkConfigurationComparison {
    private typealias Parts = [[String]: String]

    static func markdown(baseline: [String: RunConfigurationParts]?,
                         candidate: [String: RunConfigurationParts]?) throws -> String {
        guard let baseline, let candidate else {
            return "Configuration differences are unavailable: at least one report lacks recorded configuration parts."
        }

        let before = try valuesByPart(baseline, side: "Baseline")
        let after = try valuesByPart(candidate, side: "Candidate")
        let keys = Set(before.keys).union(after.keys).sorted { $0.lexicographicallyPrecedes($1) }
        let rows = keys.compactMap { key -> [String]? in
            let left = before[key] ?? [nil]
            let right = after[key] ?? [nil]
            guard left != right else { return nil }
            return [key.joined(separator: "."), display(left), display(right)]
        }
        if baseline.isEmpty && candidate.isEmpty {
            return "The recorded configurations are the same: neither report recorded a run configuration."
        }
        return rows.isEmpty ? "The configurations are the same."
            : BenchmarkReport.table(["Configuration part", "Baseline", "Candidate"], rows)
    }

    private static func valuesByPart(_ configurations: [String: RunConfigurationParts],
                                     side: String) throws -> [[String]: Set<String?>] {
        let parts = try configurations.sorted { $0.key < $1.key }.map { fingerprint, configuration in
            let build = configuration.harnessBuild
            var fields: Parts = [
                ["Harness build"]: "\(build.commit ?? "unknown") (\(build.modified ? "modified" : "unmodified"))",
                ["Role"]: configuration.role.rawValue,
                ["Model"]: configuration.model,
                ["Effort"]: configuration.effort,
                ["Agent runtime name"]: configuration.agentRuntimeName,
                ["Agent runtime version"]: configuration.agentRuntimeVersion,
                ["Pipeline variant"]: configuration.pipelineVariant,
            ]
            do {
                let json = try JSONSerialization.jsonObject(with: Data(configuration.effectivePolicyJSON.utf8))
                guard let policy = json as? [String: Any] else {
                    throw BenchmarkInputError("Expected a JSON object.")
                }
                try addPolicyKeys(policy, prefix: ["Policy"], to: &fields)
            } catch {
                throw BenchmarkInputError("\(side) configuration '\(fingerprint)' has invalid policy JSON: \(error.localizedDescription)")
            }
            return fields
        }
        let keys = Set(parts.flatMap(\.keys))
        return Dictionary(uniqueKeysWithValues: keys.map { key in (key, Set(parts.map { $0[key] })) })
    }

    private static func addPolicyKeys(_ policy: [String: Any], prefix: [String], to fields: inout Parts) throws {
        for (key, value) in policy {
            let path = prefix + [key]
            if let nested = value as? [String: Any], !nested.isEmpty {
                try addPolicyKeys(nested, prefix: path, to: &fields)
            } else {
                let json = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
                fields[path] = String(decoding: json, as: UTF8.self)
            }
        }
    }

    private static func display(_ values: Set<String?>) -> String {
        var labels = values.compactMap { $0 }.sorted()
        if values.contains(nil) { labels.append("(not recorded)") }
        return labels.joined(separator: "; ")
    }
}
