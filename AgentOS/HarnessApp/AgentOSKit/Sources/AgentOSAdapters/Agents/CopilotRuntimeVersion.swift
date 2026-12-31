import AgentOSCore
import Foundation

enum CopilotRuntimeVersion {
    /// The harness supports per-run hook plugins on the 1.x CLI and later.
    static func lacksPreToolUse(_ version: String?) -> Bool {
        guard let version, let major = version.split(separator: ".").first.flatMap({ Int($0) }) else { return false }
        return major < 1
    }

    static func detect(executable: String, in directory: URL, environmentPolicy: ProcessRunner.EnvironmentPolicy,
                       environment: [String: String] = [:],
                       timeout: Duration = .seconds(10)) async -> String? {
        do {
            let result = try await ProcessRunner.run(executable, ["--version"], in: directory,
                                                     timeout: timeout, environmentPolicy: environmentPolicy, environment: environment)
            return parse(result)
        } catch {
            NSLog("Could not read the Copilot CLI version; recording unknown: %@", error.localizedDescription)
            return nil
        }
    }

    static func read(executable: String, in directory: URL,
                     allowlist: EnvironmentAllowlist = .standard.includingSettings(CopilotRuntime.environmentSettings),
                     environment: [String: String] = [:]) -> String? {
        do {
            let result = try ProcessRunner.runSynchronously(executable, ["--version"], in: directory,
                                                           timeout: .seconds(10), environmentPolicy: .agent(allowlist),
                                                           environment: environment)
            return parse(result)
        } catch {
            NSLog("Could not read the Copilot CLI version; recording unknown: %@", error.localizedDescription)
            return nil
        }
    }

    private static func parse(_ result: ProcessRunner.Result) -> String? {
        guard result.status == 0,
              let range = result.output.range(of: #"\b[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?\b"#,
                                              options: .regularExpression) else {
            NSLog("Could not determine the Copilot CLI version (exit %d); recording unknown.", result.status)
            return nil
        }
        return String(result.output[range])
    }
}
