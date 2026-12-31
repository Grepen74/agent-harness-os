// Expected API: HarnessSettings and EffectivePolicy expose networkAccess(for: String) -> AgentNetworkAccess
// (.none or .hosts), whose allows(_:) checks a URL without connecting. EffectivePolicy.resolve uses the
// existing settings rows and config.policy findings. The app's Settings window hosts AgentNetworkFields
// bound to HarnessSettings; submit(_:for:) is the action each role's field calls on Return. Both the
// effective row and Settings field are labeled "\(role.job) network", e.g. "Implementation network".
// The app target's inclusion of those fields is checked in review; the package exercises the fields and save data.

import AgentOSCore
import AgentOSTestSupport
import AgentOSUI
import Foundation
import SwiftUI
import Testing

@Suite struct GH_308Tests {
    @Test
    func freshAndOlderSettingsDenyNetworkForEveryRole() throws {
        let older = try Self.harness(from: #"{"maxAttempts":7}"#)
        for harness in [HarnessSettings(), older] {
            let effective = Self.resolve(harness)
            for name in AgentRole.allCases.map(\.rawValue) + ["scorer", "futureRole"] {
                #expect(harness.networkAccess(for: name) == .none, "\(name)")
                #expect(effective.networkAccess(for: name) == .none, "\(name)")
            }
        }
    }

    @Test
    func harnessJSONSetsNetworkAccessByRoleWithoutGivingOtherRolesAccess() throws {
        let harness = try Self.harness(from: """
            {"agents":{"network":{"implementer":["*.Example.com","build.example.net"],"reviewer":"none",
                                  "diagnoser":["diagnosis.example.net"]}}}
            """)
        let effective = Self.resolve(harness)
        for lookup in [harness.networkAccess(for:), effective.networkAccess(for:)] {
            Self.expectHosts(lookup("implementer"), ["*.example.com", "build.example.net"])
            Self.expectHosts(lookup("diagnoser"), ["diagnosis.example.net"])
            #expect(lookup("reviewer") == .none)
            #expect(lookup("owner") == .none)
            #expect(lookup("scorer") == .none)
            #expect(lookup("futureRole") == .none)
        }
    }

    @Test(arguments: [
        ("https://api.example.com", true),
        ("https://a.b.example.com", true),
        ("http://person@API.EXAMPLE.COM:8443/path?other=elsewhere.example.net", true),
        ("ftp://person@BUILD.EXAMPLE.NET:1234/path", true),
        ("https://example.com", false),
        ("https://notexample.com", false),
        ("https://api.example.com.other.test", false),
        ("https://sub.build.example.net", false),
        ("https://api.example.com@other.test/path", false),
        ("https://other.test/api.example.com", false),
    ])
    func networkMatchingUsesTheActualHostAndWildcardsExcludeTheApex(example: (String, Bool)) throws {
        let access = AgentNetworkAccess.hosts(["*.Example.com", "build.example.net"])
        let url = try #require(URL(string: example.0))
        #expect(access.allows(url) == example.1, "\(example.0)")
        #expect(!AgentNetworkAccess.none.allows(url), "\(example.0)")
    }

    @Test
    func repoCanRemoveHostsKeepAnExactHostAndChooseSubdomainsOrNone() throws {
        let harness = try Self.networkHarness("""
            {"implementer":["*.example.com","build.example.net","unused.example.net"],
             "reviewer":["review.example.net"],"diagnoser":["diagnosis.example.net"]}
            """)
        let effective = try Self.resolve(harness, repoNetwork: """
            {"implementer":["a.b.example.com","build.example.net"],"reviewer":"none"}
            """)

        #expect(!effective.problems.contains { $0.check == "config.policy" })
        let implementer = effective.networkAccess(for: "implementer")
        Self.expectHosts(implementer, ["a.b.example.com", "build.example.net"])
        #expect(try !implementer.allows(#require(URL(string: "https://other.example.com"))))
        #expect(effective.networkAccess(for: "reviewer") == .none)
        Self.expectHosts(effective.networkAccess(for: "diagnoser"), ["diagnosis.example.net"])
    }

    @Test
    func repoCanKeepTheSameWildcardWhileRemovingOtherHosts() throws {
        let harness = try Self.networkHarness(#"{"implementer":["*.example.com","unused.example.net"]}"#)
        let effective = try Self.resolve(harness, repoNetwork: #"{"implementer":["*.example.com"]}"#)

        #expect(!effective.problems.contains { $0.check == "config.policy" })
        Self.expectHosts(effective.networkAccess(for: "implementer"), ["*.example.com"])
    }

    @Test(arguments: [
        ("implementer", #"["api.example.com","outside.example.net"]"#, "outside.example.net"),
        ("implementer", #"["example.com"]"#, "example.com"),
        ("implementer", #"["*.example.net"]"#, "*.example.net"),
        ("implementer", #""allow-everywhere""#, "allow-everywhere"),
        ("implementer", #"["api.example.com",37]"#, "37"),
        ("implementer", #"["api.*.example.com"]"#, "api.*.example.com"),
        ("reviewer", #"["build.example.net"]"#, "build.example.net"),
        ("unknownNetworkRole", #"["unknown.example.test"]"#, "unknown.example.test"),
    ])
    func invalidRepoEntriesNameTheRoleAndValueAndOnlyRefuseThatRole(example: (String, String, String)) throws {
        let (role, requested, refused) = example
        let harness = try Self.networkHarness("""
            {"implementer":["*.example.com","build.example.net"],"reviewer":"none",
             "diagnoser":["diagnosis.example.net"]}
            """)
        let effective = try Self.resolve(harness, repoNetwork: """
            {"\(role)":\(requested),"diagnoser":"none"}
            """)

        #expect(effective.problems.contains { finding in
            guard finding.check == "config.policy" else { return false }
            let message = "\(finding.title) \(finding.detail) \(finding.suggestion ?? "")".lowercased()
            let roleNamed = message.contains(role.lowercased())
                || AgentRole(rawValue: role).map { message.contains($0.job.lowercased()) } == true
            return roleNamed && message.contains(refused.lowercased())
        }, "Expected a config.policy finding naming \(role) and \(refused): \(effective.problems)")
        #expect(effective.networkAccess(for: role) == harness.networkAccess(for: role))
        #expect(effective.networkAccess(for: "diagnoser") == .none, "A valid override for another role still applies.")
    }

    @MainActor @Test
    func policyPaneShowsOneNetworkRowPerAgentRoleWithSourceAndRefusedValue() throws {
        let effective = try Self.resolve(Self.networkHarness("""
            {"implementer":["build.example.net","cache.example.net"],"reviewer":["review.example.net"],
             "diagnoser":["diagnosis.example.net","unused.example.net"]}
            """), repoNetwork: """
            {"implementer":["outside.example.net"],"reviewer":"none","diagnoser":["diagnosis.example.net"]}
            """)

        for role in Self.agentRoles {
            let row = try Self.networkRow(for: role, in: effective)
            #expect(row.source == (role == .reviewer || role == .diagnoser ? .repo : .harness))
            switch role {
            case .implementer:
                #expect(Set(row.value.split { $0 == "," || $0.isWhitespace }.map(String.init))
                        == ["build.example.net", "cache.example.net"])
                #expect(row.note?.contains("outside.example.net") == true)
                try Self.expectVisible(row, in: effective, values: ["build.example.net", "cache.example.net",
                                                                   "outside.example.net"])
            case .diagnoser:
                #expect(row.value == "diagnosis.example.net")
                try Self.expectVisible(row, in: effective, values: ["diagnosis.example.net"])
            default:
                #expect(row.value.lowercased() == "none")
                if role == .reviewer {
                    try Self.expectVisible(row, in: effective, values: ["none"])
                }
            }
        }
    }

    @MainActor @Test
    func policyPaneExplainsWhatItCannotRestrictAndWhereToLimitEgress() throws {
        var effective = Self.resolve(try Self.networkHarness(#"{"implementer":["build.example.net"]}"#))
        // Keep the network content in the viewport without relying on the order of unrelated settings.
        effective.settings = effective.settings.filter { $0.name.localizedCaseInsensitiveContains("network") }
        let text = try Self.policyText(effective, size: CGSize(width: 1000, height: 760))

        #expect(RenderedUI.shows("agent", in: text) && RenderedUI.shows("tool", in: text)
                && Self.showsAny(["only", "solely", "applies to", "covers", "limited to"], in: text),
                "Missing the agent-tool scope:\n\(text)")
        #expect(Self.showsAny(["program", "process", "command", "executable", "build", "test"], in: text)
                && Self.showsAny(["not", "n't", "still", "unrestricted", "unaffected", "outside", "free"], in: text),
                "Missing the exception for programs the agent runs:\n\(text)")
        #expect(RenderedUI.shows("runner", in: text)
                && Self.showsAny(["machine", "system", "host", "OS level", "firewall"], in: text)
                && Self.showsAny(["egress", "outbound", "outgoing", "firewall"], in: text),
                "Missing the runner's machine-level egress responsibility:\n\(text)")
    }

    @MainActor @Test
    func settingsFieldsReadSavedHostsAndSaveEditsAndEmptyFieldsToTheHarness() throws {
        let entries = Self.agentRoles.map { "\"\($0.rawValue)\":[\"\($0.rawValue.lowercased()).example.net\"]" }
        var settings = try Self.networkHarness("{\(entries.joined(separator: ","))}")
        let fields = AgentNetworkFields(settings: Binding(get: { settings }, set: { settings = $0 }))
        let text = try Self.settingsText(fields)
        for role in Self.agentRoles {
            #expect(RenderedUI.shows(Self.networkLabel(for: role), in: text), "Missing \(role) field:\n\(text)")
            #expect(RenderedUI.shows("\(role.rawValue.lowercased()).example.net", in: text),
                    "Missing saved value for \(role):\n\(text)")
        }

        fields.submit("api.example.net, *.build.example.net", for: .implementer)
        fields.submit("", for: .reviewer)
        let saved = try JSONEncoder().encode(settings)
        let reloaded = try JSONDecoder().decode(HarnessSettings.self, from: saved)

        Self.expectHosts(reloaded.networkAccess(for: "implementer"), ["api.example.net", "*.build.example.net"])
        #expect(reloaded.networkAccess(for: "reviewer") == .none)
        Self.expectHosts(reloaded.networkAccess(for: "diagnoser"), ["diagnoser.example.net"])
        let effective = Self.resolve(reloaded)
        Self.expectHosts(effective.networkAccess(for: "implementer"), ["api.example.net", "*.build.example.net"])
        #expect(effective.networkAccess(for: "reviewer") == .none)
    }

    private static var agentRoles: [AgentRole] { AgentRole.allCases.filter { $0 != .verifier } }

    private static func harness(from json: String) throws -> HarnessSettings {
        try JSONDecoder().decode(HarnessSettings.self, from: Data(json.utf8))
    }

    private static func networkHarness(_ json: String) throws -> HarnessSettings {
        try Self.harness(from: #"{"agents":{"network":\#(json)}}"#)
    }

    private static func resolve(_ harness: HarnessSettings) -> EffectivePolicy {
        EffectivePolicy.resolve(harness: harness, repo: nil, defaultBranch: "main")
    }

    private static func resolve(_ harness: HarnessSettings, repoNetwork json: String) throws -> EffectivePolicy {
        let repo = try RepoConfig.parse(#"{"test":{"command":"swift test"},"agents":{"network":\#(json)}}"#).config
        return EffectivePolicy.resolve(harness: harness, repo: repo, defaultBranch: "main")
    }

    private static func expectHosts(_ value: AgentNetworkAccess, _ expected: Set<String>,
                                    at source: Testing.SourceLocation = #_sourceLocation) {
        guard case let .hosts(hosts) = value else {
            Issue.record("Expected \(expected), got \(value)", sourceLocation: source)
            return
        }
        #expect(Set(hosts.map { $0.lowercased() }) == expected, sourceLocation: source)
    }

    private static func networkLabel(for role: AgentRole) -> String { "\(role.job) network" }

    private static func networkRow(for role: AgentRole, in effective: EffectivePolicy) throws -> EffectiveSetting {
        let matching = effective.settings.filter { $0.name.caseInsensitiveCompare(Self.networkLabel(for: role)) == .orderedSame }
        return try #require(matching.count == 1 ? matching.first : nil, "Expected one network setting for \(role).")
    }

    @MainActor
    private static func policyText(_ effective: EffectivePolicy, size: CGSize) throws -> String {
        let model = HarnessViewModel()
        model.policy = effective
        return try RenderedUI.text(of: PolicyPane(showsRepoConfig: false).environment(model), size: size)
    }

    @MainActor
    private static func settingsText(_ fields: some View) throws -> String {
        try RenderedUI.text(of: Form { fields }.formStyle(.grouped), size: CGSize(width: 840, height: 520))
    }

    @MainActor
    private static func expectVisible(_ row: EffectiveSetting, in effective: EffectivePolicy, values: [String]) throws {
        var isolated = effective
        isolated.settings = [row]
        let text = try Self.policyText(isolated, size: CGSize(width: 900, height: 420))
        #expect(RenderedUI.shows(row.name, in: text), "\(text)")
        for value in values { #expect(RenderedUI.shows(value, in: text), "Missing \(value):\n\(text)") }
        let source = row.source.rawValue
        let standalone = text.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == source
        }
        #expect(standalone || RenderedUI.shows(row.name + source, in: text), "Missing \(source) badge:\n\(text)")
    }

    @MainActor
    private static func showsAny(_ alternatives: [String], in text: String) -> Bool {
        let normalized = text.replacingOccurrences(of: "\u{2019}", with: "'")
        return alternatives.contains { RenderedUI.shows($0, in: normalized) }
    }
}
