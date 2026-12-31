import AgentOSCore
import Foundation

/// The readiness checks for a Swift / Xcode repo (design: docs/real-repo-mode.md, "Readiness scan").
/// Pure: everything they need is in the snapshot, so they never touch the repo.
/// Deliberately generous with findings: a gap found now is cheaper than one an agent finds halfway through a leaf.
public enum ReadinessRules {
    /// Everything the scan concludes about a repo.
    struct Assessment {
        var findings: [Finding]
        /// The repo's config, if it has a valid one.
        var config: RepoConfig?
        var policy: EffectivePolicy
        /// A suggested config when the repo has none.
        var draft: RepoConfig?
    }

    public static func findings(for repo: RepositorySnapshot, harness: HarnessSettings = HarnessSettings(),
                                baseline: Baseline? = nil) -> [Finding] {
        assess(repo, harness: harness, baseline: baseline).findings
    }

    static func assess(_ repo: RepositorySnapshot, harness: HarnessSettings, baseline: Baseline?,
                       benchmark: Bool = false) -> Assessment {
        assess(repo, config: RepoConfigFile(repo), harness: harness, baseline: baseline, benchmark: benchmark)
    }

    static func assess(_ repo: RepositorySnapshot, config: RepoConfigFile, harness: HarnessSettings, baseline: Baseline?,
                       benchmark: Bool = false, benchmarkRuntime: BenchmarkRuntime? = nil) -> Assessment {
        var findings = [Finding(
            check: "repo.branch", severity: .info,
            title: "Works from \(repo.branch) at \(repo.commit.prefix(8))",
            detail: "\(repo.files.count) tracked files. The scan reads this branch only, never your working copy."
        )]
        if repo.legacyLandingCommitsAhead > 0 {
            findings.append(Finding(
                check: "repo.legacy-landing", severity: .warning, title: "Work remains only on agentos/main",
                detail: "\(repo.legacyLandingCommitsAhead) commits are not in main. The harness no longer uses this branch.",
                suggestion: "Merge agentos/main into main yourself to preserve that work in future requirements."))
        }
        if repo.branch.hasPrefix("origin/") {
            let local = String(repo.branch.dropFirst("origin/".count))
            let fetched = repo.lastFetched.map { "last fetched \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "fetch time unknown"
            findings.append(Finding(
                check: "repo.branch", severity: .info, title: "Reads the remote's \(local) as of your last fetch (\(fetched))",
                detail: "This clone has no local \(local), so the harness reads origin/\(local). It never fetches or creates "
                    + "branches of yours: newer work on the remote only shows up after you fetch.",
                suggestion: "Run `git fetch` for the latest, or `git branch \(local) origin/\(local)` to work from a local branch."))
        }
        let build = BuildSystems(repo)
        var resolvedConfig = config.config
        if benchmark {
            resolvedConfig?.tracker = nil
            resolvedConfig?.pullRequests = false
            if let benchmarkRuntime, var benchmarkConfig = resolvedConfig {
                var agents = benchmarkConfig.agents ?? RepoConfig.Agents()
                agents.runtime = benchmarkRuntime.rawValue
                benchmarkConfig.agents = agents
                resolvedConfig = benchmarkConfig
            }
        }
        let policy = EffectivePolicy.resolve(harness: harness, repo: resolvedConfig, defaultBranch: repo.branch)
        let draft = config.config == nil && repo.trialConfig == nil ? RepoConfigDraft.make(repo, build) : nil
        findings += build.findings
        findings += config.findings(repo, build, draft: draft)
        findings += policy.problems
        if policy.agentRuntime == "copilot", policy.policy.agentGuard != .off, let version = repo.copilotVersion,
           CopilotRuntimeVersion.lacksPreToolUse(version) {
            findings.append(Finding(
                check: "agents.guard", severity: .warning, title: "Agent runs are unguarded",
                detail: "Copilot CLI \(version) doesn't support the harness's preToolUse hooks. After-run checks still apply.",
                suggestion: "Update Copilot CLI to enable the guard."))
        }
        if policy.agentRuntime == "claude-code" {
            findings += claudeCodeFindings(repo.claudeCode, guardMode: policy.policy.agentGuard)
        }
        if let network = shellNetworkFinding(mode: policy.policy.agentGuard,
                                             unsupportedHooks: findings.first { $0.check == "agents.guard" }) {
            findings.append(network)
        }
        findings += agentContext(repo, config.config)
        findings += self.baseline(repo, config.config, baseline)
        findings += simulators(repo, config.config)
        findings += instructions(repo)
        findings += docs(repo)
        findings += hotspots(repo, build, config.config)
        findings += largeFiles(repo)
        findings += tests(repo, build)
        findings += codeowners(repo)
        findings += checkout(repo)
        return Assessment(findings: findings, config: resolvedConfig, policy: policy, draft: draft)
    }

    private static func shellNetworkFinding(mode: AgentGuardMode, unsupportedHooks: Finding?) -> Finding? {
        let detail: String
        let suggestion: String?
        switch mode {
        case .off, .warn:
            detail = "The agent guard is \(mode.rawValue)."
            suggestion = "Set agents.guard to enforce to apply shell network rules on a runtime with hook support."
        case .enforce:
            guard let unsupportedHooks else { return nil }
            detail = unsupportedHooks.detail
            suggestion = unsupportedHooks.suggestion
        }
        return Finding(check: "agents.network", severity: .warning, title: "Shell network rules are not enforced",
                       detail: detail, suggestion: suggestion)
    }

    private static func claudeCodeFindings(_ status: RepositorySnapshot.ClaudeCodeStatus?,
                                          guardMode: AgentGuardMode) -> [Finding] {
        switch status {
        case nil:
            return []
        case .missing:
            return [Finding(check: "agents.runtime", severity: .blocker, title: "Claude Code not found",
                            detail: "The selected agent runtime needs the `claude` executable.",
                            suggestion: "Install Claude Code with `brew install --cask claude-code`, then rescan.")]
        case .installed(let version, let signedIn):
            var findings: [Finding] = []
            if signedIn == false {
                findings.append(Finding(check: "agents.runtime", severity: .blocker, title: "Claude Code is signed out",
                                        detail: "The selected agent runtime needs a signed-in Claude Code account.",
                                        suggestion: "Run `claude auth login`, then rescan."))
            }
            if guardMode != .off, let version, ClaudeCodeRuntime.lacksPreToolUse(version) {
                findings.append(Finding(check: "agents.guard", severity: .warning, title: "Agent runs are unguarded",
                                        detail: "Claude Code \(version) doesn't support PreToolUse hooks. After-run checks still apply.",
                                        suggestion: "Update Claude Code to enable the guard."))
            }
            return findings
        }
    }

    static func agentContext(_ repo: RepositorySnapshot, _ config: RepoConfig?) -> [Finding] {
        guard let agents = config?.agents else { return [] }
        return agents.unmatchedContextEntries(in: repo.files).map { entry in
            Finding(
                check: "agents.context", severity: .warning,
                title: "Agent context does not match a tracked file: \(entry)",
                detail: "`\(entry)` in agents.context matches no tracked file on \(repo.branch).",
                suggestion: "Correct the path or glob, add the document, or remove this agents.context entry."
            )
        }
    }

    // MARK: Build and test

    /// The Swift packages and Xcode projects on the branch.
    struct BuildSystems {
        var packages: [(folder: String, hasTests: Bool)] = []
        /// Committed projects, plus projects that are only generated from a spec.
        var projects: [(name: String, folder: String, pbxproj: String?, spec: String?, hasTests: Bool)] = []
        var findings: [Finding] = []

        init(_ repo: RepositorySnapshot) {
            for path in repo.paths(named: "Package.swift") {
                let hasTests = repo.contents[path]?.contains(".testTarget(") == true
                packages.append((path.folder, hasTests))
                findings.append(Finding(check: "build.system", severity: .info,
                                        title: "Swift package in \(path.folder)",
                                        detail: hasTests ? "Has test targets: `swift test`." : "No test targets."))
            }

            var specs = Set(repo.paths(named: "project.yml") + repo.paths(named: "Project.swift"))
            for pbxproj in repo.contents.keys.filter({ $0.hasSuffix(".xcodeproj/project.pbxproj") }).sorted() {
                let project = pbxproj.folder
                let folder = project.folder
                let spec = ["project.yml", "Project.swift"].map { $0.inFolder(folder) }.first { specs.contains($0) }
                if let spec { specs.remove(spec) }
                let hasTests = Self.hasTestTarget(repo.contents[pbxproj]) || Self.hasTestTarget(spec.flatMap { repo.contents[$0] })
                projects.append(((project as NSString).lastPathComponent, folder, pbxproj, spec, hasTests))
                findings.append(Finding(check: "build.system", severity: .info,
                                        title: "Xcode project \(project)",
                                        detail: spec.map { "Generated from \($0) (\($0.hasSuffix(".yml") ? "XcodeGen" : "Tuist"))." }
                                            ?? "Maintained in Xcode."))
            }
            for spec in specs.sorted() {
                let hasTests = Self.hasTestTarget(repo.contents[spec])
                projects.append((spec, spec.folder, nil, spec, hasTests))
                findings.append(Finding(check: "build.system", severity: .info,
                                        title: "Generated Xcode project from \(spec)",
                                        detail: "The project file isn't committed: it's generated before each build."))
            }

            if packages.isEmpty && projects.isEmpty {
                findings.append(Finding(
                    check: "build.system", severity: .blocker, title: "No way to build found",
                    detail: "No Package.swift, Xcode project, XcodeGen or Tuist spec committed on \(repo.branch). "
                        + "The scan reads that branch, not the files in your folder.",
                    suggestion: "Name the build and test commands in \(RepoConfig.path)."))
            }
        }

        static func hasTestTarget(_ text: String?) -> Bool {
            guard let text else { return false }
            return ["com.apple.product-type.bundle.unit-test", "com.apple.product-type.bundle.ui-testing",
                    "bundle.unit-test", "bundle.ui-testing", ".unitTests", ".uiTests"].contains { text.contains($0) }
        }

        /// How tests could be run today, in words.
        var testEntryPoints: [String] {
            packages.filter(\.hasTests).map { "`swift test` in \($0.folder)" }
                + projects.filter(\.hasTests).map { "`xcodebuild test` for \($0.name)" }
        }
    }

    /// `.agentos/config.json` on the branch, parsed.
    struct RepoConfigFile {
        var config: RepoConfig?
        var error: String?
        var unknownKeys: [String] = []
        /// Other files that look like a config attempt, e.g. `.agentos/config.yml`.
        var unsupported: [String] = []

        init(_ repo: RepositorySnapshot) {
            unsupported = repo.contents.keys.filter {
                $0.hasPrefix(".agentos/config") && $0 != RepoConfig.path
            }.sorted()
            if case .failure(let error)? = repo.trialConfig?.contents {
                self.error = error.localizedDescription
                return
            }
            guard let text = repo.contents[RepoConfig.path] else { return }
            do {
                (config, unknownKeys) = try RepoConfig.parse(text)
            } catch {
                self.error = "\(error)"
            }
        }

        func findings(_ repo: RepositorySnapshot, _ build: BuildSystems, draft: RepoConfig?) -> [Finding] {
            var findings = unsupported.map { path in
                Finding(check: "config", severity: .warning, title: "Unsupported config file: \(path)",
                        detail: "The harness only reads \(RepoConfig.path) (JSON).",
                        suggestion: "Move the settings to \(RepoConfig.path).")
            }
            if let error {
                if let trial = repo.trialConfig {
                    findings.append(Finding(check: "config", severity: .blocker, title: "Trial config can't be read: \(trial.file.path)",
                                            detail: error, suggestion: "Fix the file or specify another file with --config."))
                } else {
                    findings.append(Finding(check: "config", severity: .blocker, title: "\(RepoConfig.path) can't be read",
                                            detail: "On \(repo.branch): \(error).", suggestion: "Fix the file and commit it."))
                }
                return findings
            }
            if let config {
                findings.append(Finding(check: "config", severity: .info, title: "Repo config found: \(RepoConfig.path)"))
                if config.leafTests == nil {
                    findings.append(Finding(
                        check: "config.leafTests", severity: .blocker, title: "No place for leaves' acceptance tests",
                        detail: "Each leaf adds its acceptance tests as a folder and suite of its own in an existing test target.",
                        suggestion: "Add \"leafTests\": {\"target\": …, \"folder\": …} to \(RepoConfig.path)."))
                }
                if config.test.only == nil {
                    findings.append(Finding(
                        check: "config.leafTests", severity: .warning, title: "No way to run one leaf's tests",
                        detail: "Without test.only, every pre-check on a leaf's branch runs all tests.",
                        suggestion: "Add \"only\" to test, e.g. \"--filter {suiteRegex}\" or \"-only-testing:AppTests/{suite}\"."))
                } else if let only = config.test.only, only.contains("--filter"), only.contains("{suite}") {
                    findings.append(Finding(
                        check: "config.leafTests", severity: .warning, title: "A leaf's test filter can select other suites",
                        detail: "SwiftPM's --filter is an unanchored regex. A bare {suite} can match other suite names too.",
                        suggestion: "Use \"--filter {suiteRegex}\" in test.only to select exactly the leaf's suite."))
                }
                if !unknownKeys.isEmpty {
                    findings.append(Finding(
                        check: "config", severity: .warning, title: "Unknown keys in \(RepoConfig.path): \(unknownKeys.joined(separator: ", "))",
                        detail: "They're ignored. Known keys: \(RepoConfig.knownKeys.sorted().joined(separator: ", ")).",
                        suggestion: "Check for typos."))
                }
                return findings
            }
            let entryPoints = build.testEntryPoints
            let found = switch entryPoints.count {
            case 0: "No test entry point was found either."
            case 1: "Found one test entry point: \(entryPoints[0])."
            default: "Found \(entryPoints.count) test entry points, so the harness can't pick one: "
                + entryPoints.joined(separator: ", ") + "."
            }
            findings.append(Finding(
                check: "config", severity: .blocker, title: "No repo config",
                detail: "The harness needs to know how to build and test before agents start. " + found,
                suggestion: draft == nil
                    ? "Add \(RepoConfig.path) on \(repo.branch) with the build and test commands."
                    : "Check the draft in the Policy pane, then commit it as \(RepoConfig.path) on \(repo.branch)."))
            return findings
        }
    }

    /// Tests must pass on the default branch before any work starts, or no leaf could ever land (doc 08).
    static func baseline(_ repo: RepositorySnapshot, _ config: RepoConfig?, _ baseline: Baseline?) -> [Finding] {
        if let trial = repo.trialConfig {
            return [Finding(check: "baseline", severity: .info, title: "Baseline not checked for a trial config",
                            suggestion: trial.baselineSuggestion)]
        }
        guard config != nil else {
            return [Finding(check: "baseline", severity: .info, title: "Baseline not checked",
                            detail: "Tests must pass on \(repo.branch) before any work starts, or no leaf could ever land. "
                                + "They're run once the test command is configured.")]
        }
        guard let baseline else {
            return [Finding(check: "baseline", severity: .blocker, title: "Baseline not checked",
                            detail: "Tests must pass on \(repo.branch) before any work starts, or no leaf could ever land.",
                            suggestion: "Run the baseline.")]
        }
        guard baseline.commit == repo.commit else {
            return [Finding(check: "baseline", severity: .blocker, title: "Baseline is out of date",
                            detail: "Last run at \(baseline.commit.prefix(8)) (\(baseline.passed ? "passed" : "failed")); "
                                + "\(repo.branch) is now at \(repo.commit.prefix(8)).",
                            suggestion: "Run the baseline again.")]
        }
        guard baseline.passed else {
            return [Finding(check: "baseline", severity: .blocker, title: "Baseline fails on \(repo.branch)",
                            detail: baseline.summary + (baseline.log.map { "\nLog: \($0.path)" } ?? ""),
                            suggestion: "Fix \(repo.branch) first, or correct the commands in \(RepoConfig.path).")]
        }
        return [Finding(check: "baseline", severity: .info, title: "Baseline passes on \(repo.branch)",
                        detail: "\(baseline.summary), in \(baseline.seconds)s.")]
    }

    /// Commands naming a simulator that isn't installed fail only when they run; say so now.
    static func simulators(_ repo: RepositorySnapshot, _ config: RepoConfig?) -> [Finding] {
        guard let config, let installed = repo.simulators else { return [] }
        return config.commands.compactMap { command -> Finding? in
            guard let wanted = SimulatorDestination(command) else { return nil }
            let found = installed.contains { runtime, names in
                names.contains(wanted.name) && (wanted.os.map { runtime.hasSuffix(" \($0)") } ?? true)
            }
            guard !found else { return nil }
            return Finding(check: "config.simulator", severity: .warning,
                           title: "Simulator not installed: \(wanted.name)\(wanted.os.map { ", \($0)" } ?? "")",
                           detail: "Named in: \(command)",
                           suggestion: "Install it in Xcode (Settings → Components), or name an installed one.")
        }
    }

    // MARK: Files that steer agents (doc 01)

    static func instructions(_ repo: RepositorySnapshot) -> [Finding] {
        let candidates = [repo.file(named: "AGENTS"), repo.contents[".github/copilot-instructions.md"] == nil ? nil : ".github/copilot-instructions.md"]
            .compactMap { $0 }
        guard !candidates.isEmpty else {
            return [Finding(check: "agents.instructions", severity: .warning, title: "No instructions for agents",
                            detail: "No AGENTS.md or .github/copilot-instructions.md. Agents will guess conventions, "
                                + "how to build and how to test.",
                            suggestion: "Add AGENTS.md with the build and test commands and the conventions agents must follow.")]
        }
        let text = candidates.compactMap { repo.contents[$0]?.lowercased() }.joined(separator: "\n")
        let missing = ["build", "test"].filter { !text.contains($0) }
        guard missing.isEmpty else {
            return [Finding(check: "agents.instructions", severity: .warning,
                            title: "Agent instructions don't say how to \(missing.joined(separator: " or "))",
                            detail: "Read: \(candidates.joined(separator: ", ")).",
                            suggestion: "Add the exact commands to \(candidates[0]).")]
        }
        return [Finding(check: "agents.instructions", severity: .info,
                        title: "Agent instructions found: \(candidates.joined(separator: ", "))")]
    }

    static func docs(_ repo: RepositorySnapshot) -> [Finding] {
        var findings: [Finding] = []
        if repo.file(named: "README") == nil {
            findings.append(Finding(check: "docs.readme", severity: .warning, title: "No README",
                                    detail: "Nothing explains what this repo is for, to humans or agents.",
                                    suggestion: "Add a README.md."))
        }
        if let contributing = repo.file(named: "CONTRIBUTING", in: ["", ".github", "docs"]) {
            if repo.contents[contributing]?.lowercased().contains("definition of done") != true {
                findings.append(Finding(check: "docs.contributing", severity: .warning,
                                        title: "\(contributing) has no Definition of Done",
                                        detail: "Without one, \"finished\" means whatever the agent thinks it means.",
                                        suggestion: "Add a \"Definition of Done\" section."))
            }
        } else {
            findings.append(Finding(check: "docs.contributing", severity: .warning, title: "No CONTRIBUTING",
                                    detail: "No shared rules for changes, and no Definition of Done.",
                                    suggestion: "Add CONTRIBUTING.md with the rules for changes and a Definition of Done."))
        }
        return findings
    }

    // MARK: Xcode

    /// A project file that every new source file changes is the biggest merge hotspot in an Xcode repo (doc 08 §8).
    static func hotspots(_ repo: RepositorySnapshot, _ build: BuildSystems, _ config: RepoConfig?) -> [Finding] {
        let regenerates = config?.build?.prepare.map { $0.contains("xcodegen") || $0.contains("tuist generate") } ?? false
        return build.projects.compactMap { project in
            guard let pbxproj = project.pbxproj else { return nil }
            if let spec = project.spec, regenerates {
                return Finding(check: "xcode.hotspot", severity: .info, title: "Generated project file is committed: \(pbxproj)",
                               detail: "The config's prepare step regenerates it from \(spec), so agents don't edit it "
                                   + "and conflicts on it are resolved by generating again.")
            }
            if let spec = project.spec {
                return Finding(
                    check: "xcode.hotspot", severity: .warning, title: "Generated project file is committed: \(pbxproj)",
                    detail: "It's generated from \(spec), but committed too, so adding a file changes it and "
                        + "parallel leaves conflict on it.",
                    suggestion: "Stop committing it, or name the generate command as the prepare step in \(RepoConfig.path) "
                        + "so the harness regenerates it instead of agents editing it.")
            }
            if repo.contents[pbxproj]?.contains("PBXFileSystemSynchronizedRootGroup") == true {
                return Finding(check: "xcode.hotspot", severity: .info, title: "\(project.name) uses synchronized folders",
                               detail: "New files don't change the project file.")
            }
            return Finding(
                check: "xcode.hotspot", severity: .warning, title: "Project file is a merge hotspot: \(pbxproj)",
                detail: "Every new file changes it, so leaves built in parallel will conflict on it.",
                suggestion: "Convert groups to folders (Xcode 16 or later), or generate the project with XcodeGen or Tuist.")
        }
    }

    // MARK: Large files

    static let largeFileLines = 1_000

    /// Large source files are where parallel leaves collide: most work changes them, and git can't merge edits
    /// close to each other.
    static func largeFiles(_ repo: RepositorySnapshot) -> [Finding] {
        let large = repo.sourceLines.filter { $0.value > largeFileLines }
            .sorted { ($0.value, $1.key) > ($1.value, $0.key) }
        guard !large.isEmpty else { return [] }
        let listed = large.prefix(5).map { "\($0.key) (\($0.value) lines)" }.joined(separator: ", ")
        let more = large.count > 5 ? ", and \(large.count - 5) more" : ""
        return [Finding(
            check: "code.largeFiles", severity: .warning,
            title: large.count == 1 ? "A large source file is a merge hotspot" : "\(large.count) large source files are merge hotspots",
            detail: "Over \(largeFileLines) lines: \(listed)\(more). Leaves built in parallel often change the same large "
                + "file and then conflict when they land, and agents read and change large files less reliably.",
            suggestion: "Split them by responsibility (for example into extensions or smaller types), and put new code in new files.")]
    }

    // MARK: Tests

    static func tests(_ repo: RepositorySnapshot, _ build: BuildSystems) -> [Finding] {
        var findings: [Finding] = []
        for package in build.packages where !package.hasTests {
            findings.append(Finding(check: "tests.target", severity: .warning,
                                    title: "Swift package in \(package.folder) has no test target",
                                    detail: "Leaves need an existing test target for their acceptance tests.",
                                    suggestion: "Add a test target."))
        }
        for project in build.projects where !project.hasTests {
            findings.append(Finding(check: "tests.target", severity: .warning, title: "\(project.name) has no test target",
                                    detail: "Leaves need an existing test target for their acceptance tests.",
                                    suggestion: "Add a unit test target to \(project.spec ?? project.name)."))
        }

        let frameworks = [("Swift Testing", repo.swiftTestingFiles), ("XCTest", repo.xctestFiles)].filter { $0.1 > 0 }
        if frameworks.isEmpty {
            if build.packages.contains(where: \.hasTests) || build.projects.contains(where: \.hasTests) {
                findings.append(Finding(check: "tests.framework", severity: .warning, title: "Test framework unknown",
                                        detail: "There are test targets, but no file imports Testing or XCTest.",
                                        suggestion: "Say in AGENTS.md which framework new tests use."))
            }
        } else {
            findings.append(Finding(check: "tests.framework", severity: .info,
                                    title: "Tests use " + frameworks.map(\.0).joined(separator: " and "),
                                    detail: frameworks.map { "\($0.0): \($0.1) files" }.joined(separator: ", ") + "."))
        }
        return findings
    }

    // MARK: Approvals and your checkout

    static func codeowners(_ repo: RepositorySnapshot) -> [Finding] {
        let steering = ["AGENTS.md", "CONTRIBUTING", ".agentos"]
        guard let path = repo.file(named: "CODEOWNERS", in: ["", ".github", "docs"]), let text = repo.contents[path] else {
            return [Finding(check: "codeowners", severity: .info, title: "No CODEOWNERS",
                            detail: "Changes to the files that steer agents (\(steering.joined(separator: ", "))) "
                                + "need no particular reviewer.",
                            suggestion: "Add CODEOWNERS entries for them.")]
        }
        let patterns = text.split(separator: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
            return trimmed.split(separator: " ").first.map(String.init)
        }
        if patterns.contains(where: { $0 == "*" || $0 == "/*" || $0 == "/" }) {
            return [Finding(check: "codeowners", severity: .info, title: "\(path) covers every file")]
        }
        let uncovered = steering.filter { name in !patterns.contains { $0.contains(name) } }
        guard !uncovered.isEmpty else {
            return [Finding(check: "codeowners", severity: .info, title: "\(path) covers the files that steer agents")]
        }
        return [Finding(check: "codeowners", severity: .info, title: "\(path) doesn't cover \(uncovered.joined(separator: ", "))",
                        suggestion: "Add entries for them, so changes to agent instructions need an owner's approval.")]
    }

    static func checkout(_ repo: RepositorySnapshot) -> [Finding] {
        var findings: [Finding] = []
        if let local = repo.checkoutConfig, local != repo.contents[RepoConfig.path] {
            findings.append(Finding(check: "checkout.config", severity: .warning,
                                    title: "\(RepoConfig.path) in your checkout isn't the one on \(repo.branch)",
                                    detail: "The harness reads the config only from \(repo.branch), so your changes don't apply yet.",
                                    suggestion: "Commit it on \(repo.branch), then rescan (⌘R)."))
        }
        if let current = repo.checkoutBranch, current != repo.branch {
            findings.append(Finding(check: "checkout", severity: .info, title: "Your checkout is on \(current)",
                                    detail: "The harness works from \(repo.branch), not from your current branch."))
        }
        if repo.uncommittedChanges > 0 {
            findings.append(Finding(check: "checkout", severity: .info,
                                    title: "\(repo.uncommittedChanges) uncommitted change\(repo.uncommittedChanges == 1 ? "" : "s") in your checkout",
                                    detail: "The harness works from \(repo.branch) and won't include them."))
        }
        return findings
    }
}
