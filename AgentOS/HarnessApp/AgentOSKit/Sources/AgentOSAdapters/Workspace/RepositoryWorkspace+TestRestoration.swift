import AgentOSCore
import Foundation

extension RepositoryWorkspace {
    public static func restoreTestFiles(
        recordedFiles: [String], earlierContents: [String: Data], in directory: URL
    ) throws -> TestFileRestoration {
        var restored: [String] = []
        var taken: [String] = []
        for path in Set(recordedFiles).sorted() {
            let components = try testPathComponents(path)
            let file = directory.appending(path: path)
            var parent = directory
            var blocked = false
            for component in components.dropLast() {
                parent = parent.appending(path: component)
                guard let type = try fileType(at: parent) else { break }
                if type != .typeDirectory {
                    blocked = true
                    break
                }
            }
            if blocked {
                taken.append(path)
            } else if let type = try fileType(at: file) {
                if type == .typeRegular, let earlier = earlierContents[path], try Data(contentsOf: file) == earlier {
                    restored.append(path)
                } else {
                    taken.append(path)
                }
            } else if let earlier = earlierContents[path] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try earlier.write(to: file)
                restored.append(path)
            }
        }
        return TestFileRestoration(directory: directory, restoredFiles: restored, takenPaths: taken)
    }

    func recordedTestContents(_ files: [String], at commit: String) async throws -> [String: Data] {
        guard !files.isEmpty else { return [:] }
        for path in files { _ = try Self.testPathComponents(path) }
        let wanted = Set(files)
        let entries = try await git(["--literal-pathspecs", "ls-tree", "-r", "-z", commit, "--"] + files, in: root)
        let regular = entries.split(separator: "\0").compactMap { entry -> String? in
            let fields = entry.split(separator: "\t", maxSplits: 1)
            guard fields.count == 2, fields[0].hasPrefix("100") else { return nil }
            let path = String(fields[1])
            return wanted.contains(path) ? path : nil
        }
        guard !regular.isEmpty else { return [:] }

        // Read the earlier version with checkout filters, without checking out unrelated paths.
        let staging = storage.appending(path: "test-restoration-\(UUID())")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let environment = ["GIT_INDEX_FILE": staging.appending(path: "index").path,
                           "GIT_WORK_TREE": staging.path]
        try await git(["read-tree", commit], in: root, environment: environment)
        try await git(["checkout-index", "--prefix=\(staging.path)/files/", "--"] + regular,
                      in: root, environment: environment)
        let checkout = staging.appending(path: "files")
        return try Dictionary(uniqueKeysWithValues: regular.map { ($0, try Data(contentsOf: checkout.appending(path: $0))) })
    }

    func restoreUpdatedTests(_ paths: [String], excluding recorded: Set<String>, from previous: String,
                             in directory: URL) async throws {
        for path in paths where !recorded.contains(where: {
            $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/")
        }) {
            if try await !git(["--literal-pathspecs", "ls-tree", "--name-only", previous, "--", path], in: root).isEmpty {
                _ = try await git(["--literal-pathspecs", "checkout", previous, "--", path], in: directory)
            }
        }
    }

    private static func testPathComponents(_ path: String) throws -> [Substring] {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, !path.contains("\0"), components.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git"
        }) else { throw WorkspaceProblem("Invalid recorded test path: \(path)") }
        return components
    }

    private static func fileType(at url: URL) throws -> FileAttributeType? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let type = attributes[.type] as? FileAttributeType else {
                throw WorkspaceProblem("Couldn't determine the file type at \(url.path)")
            }
            return type
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }
}
