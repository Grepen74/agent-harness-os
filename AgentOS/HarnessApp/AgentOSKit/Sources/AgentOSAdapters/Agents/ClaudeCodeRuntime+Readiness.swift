import Foundation

extension ClaudeCodeRuntime {
    static func readinessStatus(in directory: URL) async -> RepositorySnapshot.ClaudeCodeStatus {
        guard let executable = locate() else { return .missing }
        return await readinessStatus(executable: executable, in: directory)
    }

    static func readinessStatus(executable: String, in directory: URL) async -> RepositorySnapshot.ClaudeCodeStatus {
        async let version = readinessVersion(executable: executable, in: directory)
        async let signedIn = signInStatus(executable: executable, in: directory)
        return await .installed(version: version, signedIn: signedIn)
    }

    private static func readinessVersion(executable: String, in directory: URL) async -> String? {
        do {
            let probe = try await ProcessRunner.run(executable, ["--version"], in: directory, timeout: .seconds(10))
            if let version = version(from: probe) { return version }
            NSLog("Could not determine the Claude Code version (exit %d); recording unknown.", probe.status)
        } catch is CancellationError {
            return nil
        } catch {
            NSLog("Could not read the Claude Code version; recording unknown: %@", error.localizedDescription)
        }
        return nil
    }

    private static func signInStatus(executable: String, in directory: URL) async -> Bool? {
        struct AuthStatus: Decodable {
            let loggedIn: Bool
        }
        do {
            let probe = try await ProcessRunner.run(executable, ["auth", "status"], in: directory, timeout: .seconds(10))
            // `auth status` can exit 1 for signed-out users. Require JSON to distinguish that from a command failure.
            if probe.status == 0 || probe.status == 1 {
                return try JSONDecoder().decode(AuthStatus.self, from: Data(probe.output.utf8)).loggedIn
            }
            NSLog("Could not determine Claude Code sign-in status (exit %d); recording unknown.", probe.status)
        } catch is CancellationError {
            return nil
        } catch {
            NSLog("Could not read Claude Code sign-in status; recording unknown.")
        }
        return nil
    }
}
