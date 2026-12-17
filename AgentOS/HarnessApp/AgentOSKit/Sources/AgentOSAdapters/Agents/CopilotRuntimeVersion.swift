import Foundation
import Synchronization

enum CopilotRuntimeVersion {
    /// The harness supports per-run hook plugins on the 1.x CLI and later.
    static func lacksPreToolUse(_ version: String?) -> Bool {
        guard let version, let major = version.split(separator: ".").first.flatMap({ Int($0) }) else { return false }
        return major < 1
    }

    static func detect(executable: String, in directory: URL, environment: [String: String] = [:],
                       timeout: Duration = .seconds(10)) async -> String? {
        do {
            let result = try await ProcessRunner.run(executable, ["--version"], in: directory,
                                                     timeout: timeout, environment: environment)
            guard result.status == 0,
                  let range = result.output.range(
                    of: #"\b[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?\b"#,
                    options: .regularExpression)
            else {
                NSLog("Could not determine the Copilot CLI version (exit %d); recording unknown.", result.status)
                return nil
            }
            return String(result.output[range])
        } catch {
            NSLog("Could not read the Copilot CLI version; recording unknown: %@", error.localizedDescription)
            return nil
        }
    }

    /// Session construction is synchronous; keep the bounded process work off its calling executor.
    static func read(executable: String, in directory: URL, environment: [String: String] = [:]) -> String? {
        let version = Mutex<String?>(nil)
        let finished = DispatchSemaphore(value: 0)
        Task.detached {
            defer { finished.signal() }
            let detected = await detect(executable: executable, in: directory, environment: environment)
            version.withLock { $0 = detected }
        }
        finished.wait()
        return version.withLock { $0 }
    }
}
