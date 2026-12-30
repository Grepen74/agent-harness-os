import AgentOSCore
import Foundation

public struct BenchmarkCommandResult: Sendable {
    public let status: Int32
    public let output: String
}

public enum BenchmarkCommand {
    public static let usage = "usage: agentos bench <set.json> --out <folder> [--runtime copilot|claude-code] [--variant <name>] [--runs <n>] [--allow-modified]"
    private static let defaultVariant = AgentPipeline.relay.rawValue
    private static let knownVariants = AgentPipeline.allCases.map(\.rawValue)

    /// Validates the whole invocation before handing off to the runner, which owns all writes.
    public static func run(
        arguments: [String], workingDirectory: URL, harnessBuild: HarnessBuild,
        start: @escaping @Sendable (BenchmarkPlan) async throws -> Void
    ) async -> BenchmarkCommandResult {
        do {
            let plan = try plan(arguments: arguments, workingDirectory: workingDirectory, harnessBuild: harnessBuild)
            try await start(plan)
            return BenchmarkCommandResult(status: 0, output: "")
        } catch let error as UsageError {
            return BenchmarkCommandResult(status: 2, output: "\(error.message)\n\(usage)")
        } catch let error as BenchmarkInputError {
            return BenchmarkCommandResult(status: 1, output: error.message)
        } catch {
            return BenchmarkCommandResult(status: 1, output: "Benchmark failed: \(error.localizedDescription)")
        }
    }

    static func plan(arguments: [String], workingDirectory: URL, harnessBuild: HarnessBuild) throws -> BenchmarkPlan {
        let options = try Options(arguments)
        let setURL = fileURL(options.setPath, in: workingDirectory)
        let set = try decodeSet(readSet(at: setURL))
        try set.validate()

        guard options.allowModified || (harnessBuild.commit != nil && !harnessBuild.modified) else {
            throw BenchmarkInputError("Harness build \(harnessBuild.summary). Use --allow-modified to run it anyway.")
        }
        let output = fileURL(options.outputPath, in: workingDirectory)
        try validateOutput(output)
        return BenchmarkPlan(set: set, outputDirectory: output, variant: options.variant, runs: options.runs,
                             runtime: options.runtime, harnessBuild: harnessBuild, allowModified: options.allowModified)
    }

    static func fileURL(_ path: String, in directory: URL) -> URL {
        let url = path.hasPrefix("/") ? URL(filePath: path, directoryHint: .checkFileSystem)
            : directory.appending(path: path, directoryHint: .checkFileSystem)
        return url.absoluteURL.standardizedFileURL
    }

    private static func readSet(at url: URL) throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            throw UsageError("Benchmark set file not found: '\(url.path)'.")
        } catch {
            throw BenchmarkInputError("Could not read benchmark set '\(url.path)': \(error.localizedDescription)")
        }
    }

    private static func validateOutput(_ url: URL) throws {
        let files = FileManager.default
        do {
            _ = try files.attributesOfItem(atPath: url.path)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            throw outputError(url, detail: error.localizedDescription)
        }

        let contents: [String]
        do {
            contents = try files.contentsOfDirectory(atPath: url.path)
        } catch {
            throw outputError(url, detail: error.localizedDescription)
        }
        guard contents.isEmpty else { throw outputError(url, detail: "The folder is not empty.") }
    }

    private static func outputError(_ url: URL, detail: String) -> BenchmarkInputError {
        BenchmarkInputError("--out '\(url.path)': \(detail) Choose a new or empty output folder.")
    }

    private struct UsageError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private struct Options {
        let setPath: String
        let outputPath: String
        var variant = defaultVariant
        var runs = 1
        var runtime = BenchmarkRuntime.copilot
        var allowModified = false

        init(_ arguments: [String]) throws {
            guard arguments.first == "bench" else { throw UsageError("Expected the bench command.") }
            var set: String?
            var values: [String: String] = [:]
            var args = arguments.dropFirst().makeIterator()
            while let argument = args.next() {
                switch argument {
                case "--out", "--variant", "--runs", "--runtime":
                    guard values[argument] == nil else { throw UsageError("Give \(argument) only once.") }
                    guard let value = args.next(), !value.hasPrefix("--"), argument != "--out" || !value.isEmpty else {
                        if argument == "--runs" { throw UsageError("--runs requires a positive whole number.") }
                        throw UsageError("Give a value for \(argument).")
                    }
                    values[argument] = value
                case "--allow-modified":
                    allowModified = true
                default:
                    guard set == nil, !argument.isEmpty, !argument.hasPrefix("-") else {
                        throw UsageError("Unexpected argument '\(argument)'.")
                    }
                    set = argument
                }
            }
            guard let set, let output = values["--out"] else {
                throw UsageError("Give a benchmark set file and an --out folder.")
            }
            setPath = set
            outputPath = output
            if let value = values["--runtime"] {
                guard let runtime = BenchmarkRuntime(rawValue: value) else {
                    throw UsageError("Unknown benchmark runtime '\(value)'.")
                }
                self.runtime = runtime
            }
            if let name = values["--variant"] {
                guard knownVariants.contains(name) else {
                    throw BenchmarkInputError("Unknown variant '\(name)'. Known variants: \(knownVariants.joined(separator: ", ")).")
                }
                variant = name
            }
            if let value = values["--runs"] {
                guard let count = Int(value), count > 0 else {
                    throw BenchmarkInputError("--runs must be a positive whole number (got '\(value)').")
                }
                runs = count
            }
        }
    }
}
