// API: AgentRuntimeRequest.network is an AgentNetworkAccess, independent of guardRules.
// RepositorySession.agentTeam(policy:guardStorage:runtime:locate:) substitutes only the runtime
// in the selected backend's normal role configuration, without changing role policy resolution.
// Copilot may use -p's default denial for unapproved URLs, including with .none, but existing
// approvals and automatic approval must not widen the run's list. Claude uses per-run --settings.
// Diff review (AC4): verify that the setting, host list and matching rule contain no vendor-specific code.

import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite struct GH_309Tests {
    @Test(arguments: Backend.allCases, AgentGuardMode.allCases)
    private func eachRoleSendsItsEffectiveNetworkPolicyToAFakeRuntime(
        _ backend: Backend, _ mode: AgentGuardMode
    ) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let fake = AgentOSTestSupport.FakeAgentRuntime(
            results: RoleRun.allCases.map { AgentRuntimeResult(output: $0.answer) })
        var harness = HarnessSettings()
        harness.agentGuard = mode
        harness.pipeline = .singleOwner
        harness.agents.network = [
            "decomposer": .hosts(["breakdown.example"]),
            "testAuthor": .hosts(["tests.example"]),
            "implementer": .hosts(["docs.example", "*.packages.example", "removed.example"]),
            "reviewer": .hosts(["review.example"]),
            "owner": .hosts(["owner.example"]),
        ]
        let repo = try JSONDecoder().decode(RepoConfig.self, from: Data("""
            {"test":{"command":"true"},"agents":{"runtime":"\(backend.rawValue)","network":{
                "testAuthor":"none","implementer":["docs.example","*.packages.example"]
            }}}
            """.utf8))
        let policy = EffectivePolicy.resolve(harness: harness, repo: repo, defaultBranch: "main")
        let team = try #require(RepositorySession.agentTeam(policy: policy, guardStorage: fixture.storage,
            runtime: fake, locate: { $0 == backend.executable ? fixture.tool.path : nil }))
        for role in RoleRun.allCases {
            let previousCount = await fake.requests.count
            try await withHangGuard("\(backend.rawValue) \(role) run") {
                try await role.launch(team, in: fixture.worktree)
            }
            let requests = await fake.requests.dropFirst(previousCount)
            try #require(!requests.isEmpty, "No runtime request for \(role)")
            for request in requests {
                #expect(request.guardRules.mode == mode)
                Self.expectNetwork(request.network, for: role.expectedNetwork, role: role)
            }
        }
    }

    @Test
    func hostMatchingUsesWholeNamesAndSubdomainBoundaries() throws {
        let network = AgentNetworkAccess.hosts(["docs.example", "*.packages.example"])
        for host in ["docs.example", "swift.packages.example"] {
            let url = try #require(URL(string: "https://\(host)/"))
            #expect(network.allows(url))
            #expect(!AgentNetworkAccess.none.allows(url))
        }
        for host in ["sub.docs.example", "packages.example", "notpackages.example",
                     "swiftnotpackages.example", "docs.example.unlisted.example"] {
            let url = try #require(URL(string: "https://\(host)/"))
            #expect(!network.allows(url))
        }
    }

    @Test(arguments: GuardScenario.allCases)
    private func copilotUsesOnlyTheRunHostsForNonInteractiveURLAccess(_ scenario: GuardScenario) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let approvedURL = "https://previously-approved.example"
        try fixture.seedCopilotApproval(approvedURL)
        let environment = fixture.environment(scenario).merging([
            "COPILOT_ALLOW_ALL": "true", "COPILOT_ASSISTED_APPROVAL": "true",
        ]) { _, seeded in seeded }
        let runtime = AgentOSAdapters.CopilotRuntime(executable: fixture.tool.path, environment: environment,
            guardStorage: fixture.storage, guardCommand: fixture.tool, now: { .now })

        for (setting, hosts) in Self.networkCases {
            let launch = try await fixture.launch(runtime, network: setting, scenario: scenario)
            #expect(launch.flagCount("-p") + launch.flagCount("--prompt") == 1,
                    "Outside the role's allowlist, Copilot must deny rather than prompt.")
            for flag in ["--allow-all-urls", "--allow-all", "--yolo", "--assisted-approval", "--resume", "--continue"] {
                #expect(launch.flagCount(flag) == 0, "\(flag) can bypass the role's URL allowlist.")
            }
            for value in try fixture.capturedCopilotApprovalSwitches() {
                let disabled = ["", "false", "0", "no", "off", "n"]
                #expect(disabled.contains(value.trimmingCharacters(in: .whitespaces).lowercased()),
                        "Inherited automatic approval must not approve URLs outside the role.")
            }
            #expect(launch.flagCount("--allow-url") == hosts.count)
            #expect(launch.values(for: "--allow-url", variadic: true).sorted() == hosts.sorted())
            let denied = Set(launch.values(for: "--deny-url", variadic: true))
            let deniedTools = Set(launch.values(for: "--deny-tool", variadic: true))
            let blanketDenial = deniedTools.contains("url")
            // Copilot's -p mode denies requests that would prompt. Check every URL approval
            // supplied by this launch, including approvals not supplied through --allow-url.
            let toolGrants = launch.values(for: "--allow-tool", variadic: true)
            let blanketGrant = toolGrants.contains("url")
            let urlGrants = toolGrants.compactMap { rule -> String? in
                guard rule.hasPrefix("url("), rule.hasSuffix(")") else { return nil }
                return String(rule.dropFirst(4).dropLast())
            }
            #expect(!blanketGrant || (hosts.isEmpty && deniedTools.contains("url")))
            for approval in try fixture.capturedCopilotApprovals() + urlGrants {
                let host = approval.hasPrefix("https://") ? String(approval.dropFirst("https://".count)) : approval
                let explicitlyDenied = !denied.isDisjoint(with: [host, approval])
                    || (!host.contains("://") && !denied.isDisjoint(with: ["*", "https://*"]))
                    || !deniedTools.isDisjoint(with: ["url(\(host))", "url(\(approval))"])
                #expect(hosts.contains(host) || explicitlyDenied || (hosts.isEmpty && blanketDenial),
                        "Copilot must deny \(approval) even if the launch has a pre-existing approval.")
            }
            if !hosts.isEmpty {
                #expect(!blanketDenial && !deniedTools.contains("web_fetch"))
                #expect(denied.isDisjoint(with: ["*", "https://*"]))
                #expect(denied.isDisjoint(with: Set(hosts)))
                for host in hosts {
                    #expect(!denied.contains("https://\(host)"))
                    #expect(deniedTools.isDisjoint(with: ["url(\(host))", "url(https://\(host))"]))
                }
            }
        }
    }

    @Test(arguments: GuardScenario.allCases)
    private func claudeNetworkAllowlistKeepsRepositorySettingsAndApprovedTools(_ scenario: GuardScenario) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let bash = "Bash(printf *)"
        let edit = "Edit(./fixture.txt)"
        let otherFetch = "WebFetch(domain:previously-approved.example)"
        try fixture.seedClaudeProjectSettings(JSONSerialization.data(withJSONObject: [
            "permissions": ["allow": [bash, edit, otherFetch]],
            "env": ["GH309_PROJECT_SETTING": "from-repository"],
        ]))
        let runtime = AgentOSAdapters.ClaudeCodeRuntime(executable: fixture.tool.path, environment: fixture.environment(scenario),
            guardStorage: fixture.storage, guardCommand: fixture.tool, now: { .now })
        let launch = try await fixture.launch(runtime, network: .hosts(["docs.example"]), scenario: scenario)

        let decoder = JSONDecoder()
        let project = try decoder.decode(ClaudeSettings.self, from: fixture.capturedClaudeProjectSettings())
        let runSettings = try launch.values(for: "--settings").isEmpty ? nil
            : decoder.decode(ClaudeSettings.self, from: fixture.capturedSettings())
        let sources = launch.values(for: "--setting-sources").last
        let loadsProject = sources.map { $0.split(separator: ",").contains("project") } ?? true
        let marker = runSettings?.env?["GH309_PROJECT_SETTING"]
            ?? (loadsProject ? project.env?["GH309_PROJECT_SETTING"] : nil)
        #expect(marker == "from-repository", "Restricting WebFetch must not drop unrelated repository settings.")
        let projectPermissions = loadsProject ? project.permissions : nil
        let runPermissions = runSettings?.permissions
        let allows = Set((projectPermissions?.allow ?? []) + (runPermissions?.allow ?? [])
            + launch.values(for: "--allowedTools", variadic: true) + launch.values(for: "--allowed-tools", variadic: true))
        let denies = Set((projectPermissions?.deny ?? []) + (runPermissions?.deny ?? [])
            + launch.values(for: "--disallowedTools", variadic: true) + launch.values(for: "--disallowed-tools", variadic: true))
        let asks = Set((projectPermissions?.ask ?? []) + (runPermissions?.ask ?? []))
        for (tool, rule) in [("Bash", bash), ("Edit", edit)] {
            #expect(!allows.isDisjoint(with: [tool, "\(tool)(*)", rule]), "The run lost repository approval for \(rule).")
            #expect(denies.union(asks).isDisjoint(with: [tool, "\(tool)(*)", rule]),
                    "The existing repository approval for \(rule) must still work unattended.")
            if launch.flagCount("--tools") > 0 {
                let tools = launch.values(for: "--tools", variadic: true)
                #expect(tools.contains(tool) || tools.contains("default"), "The run must still offer \(tool).")
            }
        }
        #expect(!allows.contains(otherFetch) || denies.contains(otherFetch),
                "Repository approvals cannot extend the role's WebFetch allowlist.")
    }

    @Test(arguments: GuardScenario.allCases)
    private func claudeSettingsAllowOnlyTheRunHostsEvenWithoutGuardHooks(_ scenario: GuardScenario) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runtime = AgentOSAdapters.ClaudeCodeRuntime(executable: fixture.tool.path, environment: fixture.environment(scenario),
            guardStorage: fixture.storage, guardCommand: fixture.tool, now: { .now })
        var settingsPaths: Set<String> = []
        for (setting, hosts) in Self.networkCases {
            let launch = try await fixture.launch(runtime, network: setting, scenario: scenario)
            let paths = launch.values(for: "--settings")
            try #require(paths.count == 1, "Each Claude run must receive a settings file, even without guard hooks.")
            let path = try #require(paths.first)
            #expect(settingsPaths.insert(path).inserted, "Independent runs must not share a settings file.")
            let settings = try JSONDecoder().decode(ClaudeSettings.self, from: fixture.capturedSettings())
            let permissions = try #require(settings.permissions, "The per-run file must specify WebFetch permissions.")
            let allowed = permissions.allow ?? []
            #expect(allowed.filter { $0 == "WebFetch" || $0.hasPrefix("WebFetch(") }.sorted()
                    == hosts.map { "WebFetch(domain:\($0))" }.sorted())
            #expect(!launch.arguments.contains("--dangerously-skip-permissions"))
            let mode = launch.values(for: "--permission-mode").last ?? permissions.defaultMode
            let denied = Set(permissions.deny ?? [])
            let denyAllFetches = !denied.isDisjoint(with: ["WebFetch", "WebFetch(*)"])
            if hosts.isEmpty {
                #expect(denyAllFetches || mode == "dontAsk", "No WebFetch may be approved with network set to none.")
            } else {
                #expect(mode == "dontAsk", "Unapproved WebFetch requests must be denied, not left to approval.")
                #expect(!denyAllFetches, "Claude deny rules must not mask allowed hosts.")
                #expect(denied.isDisjoint(with: Set(hosts.map { "WebFetch(domain:\($0))" })))
                let asked = Set(permissions.ask ?? [])
                #expect(asked.isDisjoint(with: Set(allowed + ["WebFetch", "WebFetch(*)"])))
            }
        }
    }

    private static let networkCases: [(AgentNetworkAccess, [String])] = [
        (.hosts(["docs.example", "*.packages.example"]), ["docs.example", "*.packages.example"]),
        (.none, []),
    ]

    private static func expectNetwork(_ actual: AgentNetworkAccess, for expected: AgentNetworkAccess, role: RoleRun) {
        switch (actual, expected) {
        case (.hosts(let actual), .hosts(let expected)):
            #expect(actual.sorted() == expected.sorted(), "Wrong effective hosts for \(role)")
        default:
            #expect(actual == expected, "Wrong effective network setting for \(role)")
        }
    }
}
