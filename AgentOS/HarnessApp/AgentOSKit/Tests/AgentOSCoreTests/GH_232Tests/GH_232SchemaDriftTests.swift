// Expected API: RepoConfig's Decodable initializer reads the named properties published by
// docs/agentos-config.schema.json, except for retired properties and top-level "$schema" metadata.
import AgentOSCore
import CoreFoundation
import Foundation
import Testing

@Suite struct GH_232Tests {
    @Test func schemaAndDecoderAgreeOnActiveConfigPathsInBothDirections() throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../../docs/agentos-config.schema.json").standardizedFileURL
        try #require(FileManager.default.fileExists(atPath: url.path), "Missing repo config schema at \(url.path).")
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let schema = try SchemaPaths(root: root)
        let probe = DecodePaths(schema: schema.properties.keys)
        _ = try RepoConfig(from: PathDecoder(paths: probe))

        let metadata: Set<PropertyPath> = [["$schema"]]
        let missing = probe.read.subtracting(schema.properties.keys).subtracting(metadata)
        let active = Set(schema.properties.filter { !$0.value }.keys)
        let unread = active.subtracting(probe.read).subtracting(metadata)
        #expect(missing.isEmpty, "Read by RepoConfig but absent from the schema: \(Self.names(missing)).")
        #expect(unread.isEmpty, "In the schema but neither read by RepoConfig nor deprecated: \(Self.names(unread)).")
    }

    private static func names(_ paths: Set<PropertyPath>) -> [String] {
        paths.map { $0.joined(separator: ".").replacingOccurrences(of: ".[]", with: "[]") }.sorted()
    }
}

private typealias PropertyPath = [String]

private struct SchemaPaths {
    typealias Object = [String: Any]
    let root: Object
    var properties: [PropertyPath: Bool] = [:]

    init(root: Object) throws {
        self.root = root
        try visit(root, at: [], references: [])
    }

    private mutating func visit(_ node: Object, at path: PropertyPath, references: Set<String>) throws {
        if let reference = node["$ref"] as? String {
            try #require(reference.hasPrefix("#/") && !references.contains(reference),
                         "Expected an acyclic local schema reference, got \(reference).")
            var target: Any = root
            for part in reference.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false) {
                let key = part.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                target = try #require((target as? Object)?[key], "Missing schema reference target \(reference).")
            }
            try visit(#require(target as? Object), at: path, references: references.union([reference]))
        }
        if !path.isEmpty, let flag = node["deprecated"] as? NSNumber,
           CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue, properties[path] != nil {
            properties[path] = true
        }
        for (key, property) in node["properties"] as? Object ?? [:] {
            let child = path + [key]
            if properties[child] == nil { properties[child] = false }
            if let object = property as? Object { try visit(object, at: child, references: references) }
        }
        if let items = node["items"] as? Object { try visit(items, at: path + ["[]"], references: references) }
        for keyword in ["allOf", "anyOf", "oneOf"] {
            for branch in node[keyword] as? [Object] ?? [] { try visit(branch, at: path, references: references) }
        }
    }
}

private final class DecodePaths {
    var read: Set<PropertyPath> = []
    private var keysByParent: [PropertyPath: [String]] = [:]

    init(schema: some Sequence<PropertyPath>) {
        for path in schema {
            if let key = path.last { keysByParent[Array(path.dropLast()), default: []].append(key) }
        }
    }

    func suppliedKeys(at path: PropertyPath) -> [String] { keysByParent[path] ?? [] }
}

// Supply every requested field, including optionals, and visit one element per array. A map
// that enumerates its keys can read explicit schema entries, but gives us no fixed keys of its own.
private struct PathDecoder: Decoder, SingleValueDecodingContainer {
    let paths: DecodePaths
    var codingPath: [any CodingKey] = []
    var userInfo: [CodingUserInfoKey: Any] { [:] }
    var path: PropertyPath { codingPath.map { $0 is Index ? "[]" : $0.stringValue } }

    func child(_ key: any CodingKey) -> Self {
        let child = Self(paths: paths, codingPath: codingPath + [key])
        if !(key is Index) { paths.read.insert(child.path) }
        return child
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(Keyed<Key>(decoder: self))
    }

    func unkeyedContainer() -> any UnkeyedDecodingContainer { Unkeyed(decoder: self) }
    func singleValueContainer() -> any SingleValueDecodingContainer { self }
    func decodeNil() -> Bool { false }
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let literal = type == String.self ? #""sample""# : type == Bool.self ? "true" : "1"
        return try JSONDecoder().decode(type, from: Data(literal.utf8))
    }

    private enum Index: Int, CodingKey { case first }

    private struct Keyed<Key: CodingKey>: KeyedDecodingContainerProtocol {
        let decoder: PathDecoder
        var codingPath: [any CodingKey] { decoder.codingPath }
        var allKeys: [Key] { decoder.paths.suppliedKeys(at: decoder.path).compactMap(Key.init(stringValue:)) }

        func contains(_ key: Key) -> Bool {
            _ = decoder.child(key)
            return true
        }

        func decodeNil(forKey key: Key) -> Bool { decoder.child(key).decodeNil() }
        func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
            try T(from: decoder.child(key))
        }

        func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key)
            -> KeyedDecodingContainer<NestedKey> {
            decoder.child(key).container(keyedBy: type)
        }

        func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedDecodingContainer {
            decoder.child(key).unkeyedContainer()
        }

        func superDecoder() -> any Decoder { decoder }
        func superDecoder(forKey key: Key) -> any Decoder { decoder.child(key) }
    }

    private struct Unkeyed: UnkeyedDecodingContainer {
        let decoder: PathDecoder
        var codingPath: [any CodingKey] { decoder.codingPath }
        var count: Int? { 1 }
        var isAtEnd: Bool { currentIndex >= 1 }
        var currentIndex = 0

        private mutating func next() throws -> PathDecoder {
            guard !isAtEnd else {
                throw DecodingError.valueNotFound(Any.self, .init(codingPath: codingPath, debugDescription: "End of probe array"))
            }
            currentIndex += 1
            return decoder.child(Index.first)
        }

        mutating func decodeNil() -> Bool { false }
        mutating func decode<T: Decodable>(_ type: T.Type) throws -> T { try T(from: next()) }
        mutating func nestedContainer<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
            try next().container(keyedBy: type)
        }
        mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer { try next().unkeyedContainer() }
        mutating func superDecoder() throws -> any Decoder { try next() }
    }
}
