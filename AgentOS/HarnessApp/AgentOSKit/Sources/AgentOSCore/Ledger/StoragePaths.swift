import Foundation

/// Where files the ledger names by absolute path (check logs, screenshots, baseline logs) are now. Records can't
/// change, so after the harness moved to another Mac they still name the old Mac's storage folder; the files moved
/// with the ledger, to the same place under the new folder.
public struct StoragePaths: Sendable, Equatable {
    /// Storage folders of earlier Macs, oldest first.
    public private(set) var formerRoots: [String] = []
    /// This Mac's storage folder, once the ledger moved here.
    public private(set) var currentRoot: String?
    private var sealedRoot: String?

    public init() {}

    mutating func sealed(at root: String) { sealedRoot = Self.normalized(root) }

    mutating func moved(to root: String) {
        let current = Self.normalized(root)
        if let sealedRoot, sealedRoot != current, !formerRoots.contains(sealedRoot) { formerRoots.append(sealedRoot) }
        formerRoots.removeAll { $0 == current }
        sealedRoot = nil
        currentRoot = current
    }

    /// `path` under this Mac's storage folder when it was recorded under an earlier Mac's; otherwise unchanged.
    public func resolve(_ path: String) -> String {
        guard let currentRoot else { return path }
        for root in formerRoots.reversed() where path.hasPrefix(root + "/") {
            let rest = path.dropFirst(root.count + 1)
            // Only within the folder: a recorded path can't climb out of it.
            guard !rest.split(separator: "/").contains("..") else { return path }
            return currentRoot + "/" + rest
        }
        return path
    }

    static func normalized(_ root: String) -> String {
        var root = URL(filePath: root).standardizedFileURL.path
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        return root
    }
}
