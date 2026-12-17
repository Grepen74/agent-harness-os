import AgentOSCore

/// A runtime that records every request and returns one scripted result per call.
public actor FakeAgentRuntime: AgentRuntime {
    public private(set) var requests: [AgentRuntimeRequest] = []
    private var results: ArraySlice<AgentRuntimeResult>

    public init(results: [AgentRuntimeResult]) {
        self.results = results[...]
    }

    public func run(_ request: AgentRuntimeRequest) async -> AgentRuntimeResult {
        requests.append(request)
        return results.popFirst() ?? AgentRuntimeResult(
            outcome: .failed("No scripted result for request \(requests.count)."),
            output: "FakeAgentRuntime has no scripted result for request \(requests.count).",
            usage: nil, model: nil, effort: nil, runtimeName: "fake", runtimeVersion: "unknown")
    }
}
