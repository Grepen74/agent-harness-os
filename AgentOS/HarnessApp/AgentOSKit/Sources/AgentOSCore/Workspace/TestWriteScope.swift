struct TestWriteScope {
    enum Restriction: Equatable {
        case acceptanceTests, fingerprintedUpdate, otherTests
    }

    private let ownFolder: String
    private let areas: [String]
    private let recorded: Set<String>?
    private let fingerprinted: Set<String>
    let hasAcceptanceLock: Bool

    init(node: NodeState?, testFolder: String?, areas: [String], protectedPaths: [String]) {
        ownFolder = testFolder ?? ""
        self.areas = areas.filter { !$0.isEmpty }.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        recorded = node?.recordedTests.map { Set($0.files) }
        hasAcceptanceLock = node?.testsDigest != nil
        if let node, node.updatedOtherTestsDigest != nil {
            fingerprinted = Set(Self.allowedOtherUpdates(node.updatedOtherTests, recorded: recorded,
                                                         ownFolder: ownFolder, areas: self.areas,
                                                         protectedPaths: protectedPaths))
        } else {
            fingerprinted = []
        }
    }

    /// Proposed mutations break fingerprints; branch diffs may contain the test author's intact changes.
    func restriction(for path: String, preservingFingerprints: Bool) -> Restriction? {
        let inOwnFolder = !ownFolder.isEmpty && path.hasPrefix(ownFolder + "/")
        if recorded?.contains(path) ?? inOwnFolder {
            return hasAcceptanceLock && !preservingFingerprints ? .acceptanceTests : nil
        }
        if fingerprinted.contains(path) {
            return preservingFingerprints ? nil : .fingerprintedUpdate
        }
        if inOwnFolder { return .acceptanceTests }
        return areas.contains { path.hasPrefix($0) } ? .otherTests : nil
    }

    static func allowedOtherUpdates(_ files: [String], recorded: Set<String>?, ownFolder: String,
                                    areas: [String], protectedPaths: [String]) -> [String] {
        let candidates = Set(files.map { (file: String) -> String in
            var file = file
            while file.hasPrefix("./") { file.removeFirst(2) }
            while file.hasSuffix("/") { file.removeLast() }
            return file
        })
        return candidates.filter { file in
            // Never a whole area, the own folder or a folder holding it.
            areas.contains { !$0.isEmpty && file.hasPrefix($0) && file.count > $0.count }
                && file != ownFolder && !file.hasPrefix(ownFolder + "/") && !ownFolder.hasPrefix(file + "/")
                && !(recorded?.contains(file) ?? false)
                && !file.split(separator: "/").contains("..")
                && !protectedPaths.contains { Policy.matches(file, $0) }
        }.sorted()
    }
}
