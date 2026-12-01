import Foundation

extension BenchmarkCommand {
    static func decodeSet(_ data: Data) throws -> BenchmarkSet {
        do {
            return try JSONDecoder().decode(BenchmarkSet.self, from: data)
        } catch let error as DecodingError {
            let path: [any CodingKey]
            let problem: String
            switch error {
            case .keyNotFound(let key, let context):
                path = context.codingPath + [key]
                problem = "required field is missing"
            case .valueNotFound(_, let context):
                path = context.codingPath
                problem = "required value is null"
            case .typeMismatch(_, let context), .dataCorrupted(let context):
                path = context.codingPath
                problem = context.debugDescription
            @unknown default:
                throw BenchmarkInputError("Invalid benchmark set: \(error)")
            }

            var label = "Benchmark set"
            var fieldPath = path[...]
            if path.count >= 2, path[0].stringValue == "entries", let index = path[1].intValue {
                // The raw entry can still name itself even if one of its required fields failed to decode.
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let entries = object?["entries"] as? [Any]
                let entry = entries.flatMap { $0.indices.contains(index) ? $0[index] as? [String: Any] : nil }
                let ticket = entry?["ticket"] as? [String: Any]
                label = BenchmarkSet.entryLabel(index: index, id: entry?["id"] as? String, title: ticket?["title"] as? String)
                fieldPath = path.dropFirst(2)
            }
            let field = fieldPath.map(\.stringValue).joined(separator: ".")
            throw BenchmarkInputError("\(label): \(field.isEmpty ? problem : "\(field): \(problem)").")
        }
    }
}
