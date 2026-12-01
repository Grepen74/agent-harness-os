extension NodeState {
    public var testFiles: [String]? { recordedTests?.files }
    public var testSuite: String? { recordedTests?.suite }
}
