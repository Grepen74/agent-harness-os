import AgentOSAdapters
import AgentOSTestSupport
import Darwin
import Foundation
import Testing

extension GH_295Tests {
    struct WorkFixture {
        private let root: URL
        private let identity: String
        private let executable: URL
        private var repo: URL { root.appending(path: "repo") }
        private var home: URL { root.appending(path: "home") }
        private var storageRoot: URL { home.appending(path: "Library/Application Support/AgentOS/repos") }
        private var ready: URL { root.appending(path: "ready") }
        var storage: URL { RepositoryStorage.directory(for: identity, in: storageRoot) }

        static func scratch() throws -> URL {
            let parent = ProcessInfo.processInfo.environment["AGENTOS_GH295_SCRATCH"].map { URL(filePath: $0) }
                ?? FileManager.default.temporaryDirectory
            let directory = parent.resolvingSymlinksInPath().appending(path: "GH-295-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }

        static func make() async throws -> Self {
            let root = try scratch()
            do {
                let bundle = Bundle(for: BundleMarker.self)
                let executable = bundle.bundleURL.deletingLastPathComponent().appending(path: "agentos")
                try #require(FileManager.default.isExecutableFile(atPath: executable.path),
                             "Expected SwiftPM's agentos executable next to the test bundle")
                let repo = root.appending(path: "repo")
                try Self.writeGitFixture(to: repo)
                guard case let .repo(location) = await ReadinessScanner().locate(repo) else {
                    Issue.record("The fixture's local repo could not be located")
                    throw CocoaError(.fileReadCorruptFile)
                }
                let fixture = Self(root: root, identity: location.identity, executable: executable)
                try fixture.installRuntimeProbe()
                return fixture
            } catch {
                remove(root)
                throw error
            }
        }

        func openAsApp(now: () -> Date = { .now }) throws -> StorageLock {
            try RepositoryStorage.lock(for: identity, in: storageRoot, kind: .app, now: now)
        }

        func runWork() async throws -> ProcessRunner.Result {
            try await ProcessRunner.run(executable.path, ["work", repo.path], in: repo, timeout: HangGuard.timeout,
                                        log: root.appending(path: "refused.log"), environment: environment)
        }

        func withHoldingWork(_ body: (WorkChild) async throws -> Void) async throws {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["work", repo.path]
            process.currentDirectoryURL = repo
            process.environment = environment.merging(["GH_295_STOP_MARKER": ready.path,
                                                        "GH_295_TEST_PID": String(getpid())]) { _, new in new }
            let log = root.appending(path: "holder.log")
            try Data().write(to: log)
            let output = try FileHandle(forWritingTo: log)
            process.standardOutput = output
            process.standardError = output
            let ended = TestGate()
            process.terminationHandler = { _ in ended.open() }
            try process.run()
            defer { try? output.close() }
            let child = WorkChild(process: process, ended: ended)
            do {
                let marker = "\(child.pid)\n"
                func readyForContention() -> Bool {
                    (try? String(contentsOf: ready, encoding: .utf8)) == marker
                }
                try await eventually("agentos work reached its runtime probe while holding the lock") {
                    ended.isOpen || readyForContention()
                }
                try #require(readyForContention() && !ended.isOpen,
                             "agentos work did not stop at its runtime probe: \((try? String(contentsOf: log, encoding: .utf8)) ?? "")")
                try await body(child)
            } catch {
                try await child.killAndWait()
                throw error
            }
            try await child.killAndWait()
        }

        func remove() { Self.remove(root) }

        static func remove(_ directory: URL) {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Couldn't remove GH-295 scratch directory: \(error)") }
        }

        private var environment: [String: String] {
            var environment = ProcessInfo.processInfo.environment
            environment.merge([
                "HOME": home.path,
                "CFFIXED_USER_HOME": home.path,
                "TMPDIR": root.path,
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_ALLOW_PROTOCOL": "file",
            ]) { _, new in new }
            return environment
        }

        private func installRuntimeProbe() throws {
            let bin = home.appending(path: ".local/bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let probe = bin.appending(path: "claude")
            // Stop only the agentos child started by this test, after startup has acquired its storage lock.
            let script = #"""
                #!/bin/sh
                set -eu
                if [ "$1" = "--version" ]; then
                    if [ -n "${GH_295_STOP_MARKER:-}" ]; then
                        parent=$(/bin/ps -p "$PPID" -o ppid= | /usr/bin/tr -d ' ')
                        [ "$parent" = "$GH_295_TEST_PID" ] || exit 2
                        /bin/kill -STOP "$PPID"
                        printf '%s\n' "$PPID" > "$GH_295_STOP_MARKER"
                    fi
                    printf '2.1.50 (Claude Code)\n'
                else
                    printf '{"loggedIn":false}\n'
                fi
                """#
            try Data((script + "\n").utf8).write(to: probe)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: probe.path)
        }

        private static func writeGitFixture(to repo: URL) throws {
            // A single main commit with {"agents":{"runtime":"claude-code"},"test":{"command":"true"}}
            // in .agentos/config.json. Loose Git objects let both entry points read history without Git writes.
            let commit = "587dffd49fa5be858fca44798365964c66df894c"
            let objects = [
                ("59556cda05b2d82fabf6f2a9db8570f0e67cf0c6",
                 "eJxLyslPUjAzZqhWSkxPzSspVrKqVioqzSvJzE1VslJKzkksTUnVTc5PSVWq1VEqSS0uASlIzs/NTcxLASooKSoFytRyAQBW7xfi"),
                ("1095b3c0ab522ec89721ab47a2df43d12348d5c8",
                 "eJwrKUpNVTC2ZDA0MDAzMVFIzs9Ly0zXyyrOz2OIDM25xbrphv7qb59W3m4t+PCs5sMxAIDaFLA="),
                ("b17285dea9394ef840bfc484811991ef55b362ab",
                 "eJwrKUpNVTA2ZTAxAAIFvcT01LyS/GIGgambD6wO0jsxXXG1+6L7zheVPa6eAAA0QRC+"),
                (commit, "eJyVjUEOwiAQRV1zitk3MUwLCIkxrrryEkCHSCzF4NT0+Br1Av7VW7yXH2spmQGN2XEjgoCH3uqJvBucomSVDCkqqyyic0hJ6zCY3gfhV77WBmPeeG0Ex/SFM22+3Gfa5+Xp5zydQEIn3xPx88T0TyMuNd6A6cHwc8ULiuU5mA=="),
            ]
            let git = repo.appending(path: ".git")
            let refs = git.appending(path: "refs/heads")
            try FileManager.default.createDirectory(at: refs, withIntermediateDirectories: true)
            for (id, encoded) in objects {
                let directory = git.appending(path: "objects/\(id.prefix(2))")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let bytes = try #require(Data(base64Encoded: encoded))
                try bytes.write(to: directory.appending(path: String(id.dropFirst(2))))
            }
            try Data("ref: refs/heads/main\n".utf8).write(to: git.appending(path: "HEAD"))
            try Data((commit + "\n").utf8).write(to: refs.appending(path: "main"))
        }

        private final class BundleMarker {}
    }

    struct WorkChild {
        let process: Process
        let ended: TestGate
        var pid: Int32 { process.processIdentifier }

        func killAndWait() async throws {
            if process.isRunning && Darwin.kill(pid, SIGKILL) == -1 && errno != ESRCH {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try await ended.wait(for: "the agentos work child to exit")
        }
    }
}
