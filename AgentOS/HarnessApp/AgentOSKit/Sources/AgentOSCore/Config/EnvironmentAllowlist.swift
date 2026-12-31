public struct EnvironmentAllowlist: Sendable, Equatable {
    static let builtIn = ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_*", "TERM", "DEVELOPER_DIR"]
    package static let standard = Self()

    var included = Self.builtIn
    var removed: [String] = []
    var excludedTokens: Set<String> = []

    public func allows(_ name: String) -> Bool {
        !excludedTokens.contains(name) && Self.matchesAny(included, name) && !Self.matchesAny(removed, name)
    }

    package var allowedEntries: [String] {
        Set(included).filter { allows($0) }.sorted()
    }

    // An exclusion can narrow a wildcard without removing the wildcard itself.
    package var patternExceptions: [String] {
        let patterns = allowedEntries.filter { $0.contains("*") }
        return Set(removed + excludedTokens).filter {
            $0.contains("*") ? !patterns.isEmpty : Self.matchesAny(patterns, $0)
        }.sorted()
    }

    package func includingSettings(_ settings: [String]) -> Self {
        var result = self
        result.included += settings
        return result
    }

    package static func matchesAny(_ patterns: [String], _ name: String) -> Bool {
        patterns.contains { matches($0, name) }
    }

    private static func matches(_ pattern: String, _ name: String) -> Bool {
        let pattern = pattern.utf8
        let name = name.utf8
        let star = UInt8(ascii: "*")
        var p = pattern.startIndex
        var n = name.startIndex
        var lastStar: String.UTF8View.Index?
        var starEnd = n

        while n < name.endIndex {
            if p < pattern.endIndex, pattern[p] == star {
                pattern.formIndex(after: &p)
                lastStar = p
                starEnd = n
            } else if p < pattern.endIndex, pattern[p] == name[n] {
                pattern.formIndex(after: &p)
                name.formIndex(after: &n)
            } else if let lastStar {
                // Retry the suffix with one more byte consumed by the most recent wildcard.
                p = lastStar
                name.formIndex(after: &starEnd)
                n = starEnd
            } else {
                return false
            }
        }
        return pattern[p...].allSatisfy { $0 == star }
    }
}

extension EffectivePolicy {
    mutating func resolveEnvironment(allow: [String], repo: RepoConfig.Agents.Environment?,
                                     settings: [String], tokens: [String]) {
        let included = EnvironmentAllowlist.builtIn + settings + allow
        let removed = repo?.remove ?? []
        let unapprovedTokens = tokens.filter { !EnvironmentAllowlist.matchesAny(allow, $0) }
        agentEnvironment = EnvironmentAllowlist(included: included, removed: removed, excludedTokens: Set(unapprovedTokens))
        checkEnvironment = EnvironmentAllowlist(included: included, removed: removed, excludedTokens: Set(tokens))

        let entries = agentEnvironment.allowedEntries
        let exceptions = agentEnvironment.patternExceptions
        var notes: [String] = []
        if !settings.isEmpty {
            notes.append("Runtime declares: \(Set(settings).sorted().joined(separator: ", ")).")
        }
        if !exceptions.isEmpty {
            notes.append("Wildcard exclusions: \(exceptions.joined(separator: ", ")).")
        }
        self.settings.append(EffectiveSetting(
            name: "Agent environment", value: entries.isEmpty ? "none" : entries.joined(separator: ", "),
            source: removed.isEmpty ? .harness : .repo, note: notes.isEmpty ? nil : notes.joined(separator: " ")))

        for entry in repo?.allow ?? [] {
            // With only '*' as a wildcard, matching a literal '*' in the entry requires the
            // corresponding harness wildcard to accept any expansion of that part of the entry.
            if !EnvironmentAllowlist.matchesAny(included, entry)
                || unapprovedTokens.contains(where: { EnvironmentAllowlist.matchesAny([entry], $0) }) {
                problems.append(Finding(
                    check: "config.policy", severity: .blocker,
                    title: "Repo config cannot allow environment entry: \(entry)",
                    detail: "agents.environment.allow in the repo cannot add to the harness environment allowlist.",
                    suggestion: "Remove \(entry) from agents.environment.allow in \(RepoConfig.path), then rescan."))
            }
        }
    }
}
