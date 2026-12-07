import Foundation
import Testing
import AgentOSCore
import AgentOSAdapters

/// The harness's pushes to GitHub sign in through `gh` as the account its API calls use, not the Mac's keychain.
struct GitHubGitAuthenticationTests {
    static let token = "gho_secretTokenForPushTests"
    static let helperKey = "credential.https://github.com.helper"

    /// Records the git commands it is given; a push fails, printing the token, when asked to.
    actor RecordingGit {
        private(set) var pushes: [(arguments: [String], environment: [String: String])] = []
        let failWithToken: Bool
        init(failWithToken: Bool = false) { self.failWithToken = failWithToken }

        func run(_ arguments: [String], _ environment: [String: String]) throws -> String {
            pushes.append((arguments, environment))
            if failWithToken {
                let token = GitHubGitAuthenticationTests.token
                // Output cut short (as callers keep only its end) can start partway into the token.
                throw GH_91Tests.Failure(description: "\(token.dropFirst(5))@github.com: remote: denied for "
                                         + "https://x-access-token:\(token)@github.com")
            }
            return ""
        }
    }

    /// A `gh` that answers `auth token --user Grepen74` only.
    static func fakeGH() throws -> String {
        let directory = FileManager.default.temporaryDirectory.appending(path: "gh-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appending(path: "gh")
        try """
        #!/bin/sh
        if [ "$1 $2 $3 $4" = "auth token --user Grepen74" ]; then echo \(token); exit 0; fi
        echo "unexpected: $*" >&2; exit 1
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    static func publisher(_ fixture: GH_91Tests.Fixture, gh: String, account: String?,
                          git recording: RecordingGit) -> PullRequestPublicationCoordinator {
        let authentication = GitHubGitAuthentication(gh: GhCLITransport(executable: gh, account: account))
        return PullRequestPublicationCoordinator(
            ledger: fixture.ledger, tracker: fixture.tracker, repository: GH_91Tests.repository,
            policy: GH_91Tests.policy(enabled: true), transport: fixture.github,
            git: { [git = fixture.git] arguments in try await git.run(arguments) },
            remoteGit: { arguments in
                try await authentication.run(arguments) { try await recording.run($0, $1) }
            })
    }

    @Test func aRequirementPushUsesTheGitHubCLICredentialHelperWithTheConfiguredAccountsToken() async throws {
        let gh = try Self.fakeGH()
        let fixture = try await GH_91Tests.fixture()
        let recording = RecordingGit()
        _ = try await Self.publisher(fixture, gh: gh, account: "Grepen74", git: recording).push(branch: fixture.branch)

        let push = try #require(await recording.pushes.first)
        let options = Array(push.arguments.prefix { $0 != "push" })
        #expect(options == ["-c", "\(Self.helperKey)=", "-c", "\(Self.helperKey)=!'\(gh)' auth git-credential"])
        try GH_91Tests.expectSafePush(Array(push.arguments.drop { $0 != "push" }), branch: fixture.branch)
        #expect(push.environment["GH_TOKEN"] == Self.token)
        #expect(!push.arguments.contains { $0.contains(Self.token) })
    }

    @Test func withoutAnAccountAPushUsesTheGitHubCLIsActiveLogin() async throws {
        let gh = try Self.fakeGH()
        let fixture = try await GH_91Tests.fixture()
        let recording = RecordingGit()
        _ = try await Self.publisher(fixture, gh: gh, account: nil, git: recording).push(branch: fixture.branch)

        let push = try #require(await recording.pushes.first)
        #expect(push.arguments.contains("\(Self.helperKey)=!'\(gh)' auth git-credential"))
        #expect(push.environment["GH_TOKEN"] == nil)
    }

    @Test func aFailedPushNeverRecordsTheAccountsToken() async throws {
        let gh = try Self.fakeGH()
        let fixture = try await GH_91Tests.fixture()
        let recording = RecordingGit(failWithToken: true)
        try await Self.publisher(fixture, gh: gh, account: "Grepen74", git: recording).reconcile([fixture.request()])

        #expect(await recording.pushes.count == 1)
        #expect(try await GH_91Tests.hasEvent(in: fixture.ledger, node: fixture.root.id,
                                              containing: ["remote: denied", "harness:retry"]))
        let fragment = String(Self.token.suffix(10))
        let ledger = String(decoding: try JSONEncoder().encode(await fixture.ledger.allRecords()), as: UTF8.self)
        #expect(!ledger.contains(fragment))
        let comments = try #require(await fixture.tracker.local.ticket("GH-91")).comments
        #expect(comments.contains { $0.text.contains("remote: denied") })
        #expect(!comments.contains { $0.text.contains(fragment) })
    }
}
