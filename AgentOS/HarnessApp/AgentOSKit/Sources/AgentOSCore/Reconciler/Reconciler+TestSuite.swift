import Foundation

extension Reconciler {
    func featureTestStructure(
        in files: [String], directory: URL, ticket: String
    ) throws -> (suite: String, diagnostics: [CompilerDiagnostic]) {
        var suites: [(name: String, file: String, source: String)] = []
        for file in files where file.hasSuffix(".swift") {
            let source = try String(contentsOf: directory.appending(path: file), encoding: .utf8)
            suites += SuiteTicketMarkers.declaredSuites(in: source).map { ($0, file, source) }
        }
        var diagnostics: [CompilerDiagnostic] = []
        func finding(_ message: String, in file: String) {
            diagnostics.append(CompilerDiagnostic(
                file: file, line: 1, message: message, classification: .testAuthorMistake))
        }
        if suites.count != 1 {
            finding("Acceptance tests must declare exactly one suite; found \(suites.count).",
                    in: files.first ?? workspace.testArea)
        }

        let names = Set(suites.map(\.name))
        let duplicates = try duplicateFeatureSuites(named: names, excluding: Set(files), in: directory)
        for suite in suites {
            if !suite.name.hasSuffix("Tests") {
                finding("Suite \(suite.name) must end in Tests.", in: suite.file)
            }
            if URL(fileURLWithPath: suite.file).lastPathComponent != "\(suite.name).swift" {
                finding("Suite \(suite.name) must be declared in \(suite.name).swift.", in: suite.file)
            }
            let markers = SuiteTicketMarkers.markers(for: suite.name, in: suite.source)
            if markers != [ticket] {
                finding("Suite \(suite.name) must carry exactly one ticket marker naming \(ticket) exactly; "
                        + "found \(markers.count): \(markers.joined(separator: ", ")).", in: suite.file)
            }
            if let otherFiles = duplicates[suite.name] {
                finding("Suite \(suite.name) must be unique; another suite with that name is declared in "
                        + otherFiles.joined(separator: ", ") + ".", in: suite.file)
            }
        }
        // An invalid candidate still records its files so the author can fix them in place.
        return (suites.count == 1 ? suites[0].name : "", diagnostics)
    }

    private func duplicateFeatureSuites(
        named names: Set<String>, excluding own: Set<String>, in directory: URL
    ) throws -> [String: [String]] {
        guard !names.isEmpty else { return [:] }
        let area = workspace.testArea.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var duplicates: [String: [String]] = [:]
        for file in try committedTestFiles(in: directory, folder: area)
            where file.hasSuffix(".swift") && !own.contains(file) {
            let source = try String(contentsOf: directory.appending(path: file), encoding: .utf8)
            guard names.contains(where: source.contains) else { continue }
            for name in names.intersection(SuiteTicketMarkers.declaredSuites(in: source)) {
                duplicates[name, default: []].append(file)
            }
        }
        return duplicates
    }
}
