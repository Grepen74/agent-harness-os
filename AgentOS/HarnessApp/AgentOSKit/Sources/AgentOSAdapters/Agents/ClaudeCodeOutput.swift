import AgentOSCore
import Foundation

struct ClaudeCodeOutput {
    private struct Event: Decodable {
        struct ModelUsage: Decodable {}

        struct Tokens: Decodable {
            var inputTokens: Int?
            var outputTokens: Int?
        }

        let type: String
        var subtype: String?
        var isError: Bool?
        var result: String?
        var errors: [String]?
        var model: String?
        var totalCostUsd: Double?
        var usage: Tokens?
        var modelUsage: [String: ModelUsage]?

        var failed: Bool { isError == true || subtype?.hasPrefix("error") == true }
    }

    struct Usage {
        var cost: Double?
        var inputTokens: Int?
        var outputTokens: Int?

        var report: RunUsage? {
            guard cost != nil || inputTokens != nil || outputTokens != nil else { return nil }
            return RunUsage(costs: cost.map { [.usd: $0] } ?? [:], inputTokens: inputTokens, outputTokens: outputTokens)
        }

        mutating func add(_ attempt: Self) {
            if let amount = attempt.cost { cost = (cost ?? 0) + amount }
            if let input = attempt.inputTokens { inputTokens = (inputTokens ?? 0) + input }
            if let output = attempt.outputTokens { outputTokens = (outputTokens ?? 0) + output }
        }
    }

    private var final: Event?
    private var diagnostics: [String] = []
    private var initialModel: String?

    var model: String? {
        if let initialModel { return initialModel }
        guard let models = final?.modelUsage, models.count == 1 else { return nil }
        return models.keys.first
    }

    init(_ output: String) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        for line in output.utf8.split(separator: 0x0A) {
            if let event = try? decoder.decode(Event.self, from: Data(line)) {
                if event.type == "result" { final = event }
                if event.type == "system", event.subtype == "init" { initialModel = event.model }
            } else {
                // The process runner combines stderr and stdout; plain text is separate from the JSON events.
                diagnostics.append(String(decoding: line, as: UTF8.self))
            }
        }
    }

    var text: String { final?.result ?? "" }
    var usage: Usage {
        Usage(cost: final?.totalCostUsd, inputTokens: final?.usage?.inputTokens, outputTokens: final?.usage?.outputTokens)
    }

    func failure(exitStatus: Int32) -> String? {
        if final?.failed == true {
            if !text.isEmpty { return text }
            if let errors = final?.errors, !errors.isEmpty { return errors.joined(separator: "\n") }
        }
        if exitStatus != 0 || final?.failed == true {
            if !diagnostics.isEmpty { return diagnostics.joined(separator: "\n") }
            if !text.isEmpty { return text }
            if exitStatus != 0 { return "Claude Code exited with status \(exitStatus)." }
            return "Claude Code reported an error without diagnostic text."
        }
        if final?.result == nil { return "Claude Code finished without a JSON result." }
        return nil
    }

    static func reportsUnavailableModel(_ diagnostic: String) -> Bool {
        let message = diagnostic.lowercased()
        return message.contains("there's an issue with the selected model")
            || message.contains("there is an issue with the selected model")
            || message.contains("model_not_found")
            || message.range(of: #"\bmodel(?:[ \t]+["'`(]?[\w./:-]+["'`)]?)?[ \t]+(?:is not available|is unavailable|not found|does not exist|is not supported|is invalid)\b"#,
                             options: .regularExpression) != nil
    }
}
