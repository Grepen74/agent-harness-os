import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite("Copilot hook adapter")
struct CopilotHookAdapterTests {
    @Test(arguments: PatchEncoding.allCases)
    func acceptanceTestPatchIsCheckedInEachEncoding(encoding: PatchEncoding) throws {
        let patch = """
            *** Begin Patch
            *** Add File: Tests/Ticket/Acceptance.swift
            +import Testing
            *** End Patch
            """
        let call = try CopilotHookAdapter().toolCall(from: encoding.input(patch))
        #expect(call == AgentToolCall(kind: .write, paths: ["Tests/Ticket/Acceptance.swift"]))
        #expect(AgentGuardRule.evaluate(role: .testAuthor, scope: Self.scope, call: call).decision == .allow)
    }

    @Test func rawPatchThatAlsoTouchesAProtectedFileIsDenied() throws {
        let patch = """
            *** Begin Patch
            *** Add File: Tests/Ticket/Acceptance.swift
            +import Testing
            *** Delete File: AGENTS.md
            *** End Patch
            """
        let call = try CopilotHookAdapter().toolCall(from: PatchEncoding.raw.input(patch))
        let ruling = AgentGuardRule.evaluate(role: .testAuthor, scope: Self.scope, call: call)
        #expect(ruling.decision == .deny)
        #expect(ruling.target == "AGENTS.md")
    }

    @Test func rawPatchWithoutFileOperationsIsRejected() throws {
        let input = try PatchEncoding.raw.input("*** Begin Patch\n*** End Patch")
        #expect(throws: AgentFailure.self) {
            try CopilotHookAdapter().toolCall(from: input)
        }
    }

    private static let scope = AgentWriteScope(
        directory: URL(filePath: "/worktrees/ticket", directoryHint: .isDirectory), predictedPaths: [],
        testArea: "Tests", testFolder: "Tests/Ticket", recordedTestFiles: [], testsLocked: false,
        protectedPaths: ["AGENTS.md"])

    enum PatchEncoding: CaseIterable {
        case raw, object, encodedObject

        func input(_ patch: String) throws -> Data {
            let args: Any = switch self {
            case .raw: patch
            case .object: ["patch": patch]
            case .encodedObject: String(decoding: try JSONEncoder().encode(["input": patch]), as: UTF8.self)
            }
            return try JSONSerialization.data(withJSONObject: ["toolName": "apply_patch", "toolArgs": args])
        }
    }
}
