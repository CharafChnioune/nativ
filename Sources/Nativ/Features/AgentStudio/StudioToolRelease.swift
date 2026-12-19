import CryptoKit
import Foundation
import NativServerKit

enum StudioToolType: String, CaseIterable, Codable, Sendable {
    case string, boolean, number, object, array

    func accepts(_ value: MLXJSONValue) -> Bool {
        switch (self, value) {
        case (.string, .string), (.boolean, .bool), (.number, .number), (.object, .object), (.array, .array): true
        default: false
        }
    }

    var schema: MLXJSONValue {
        switch self {
        case .array: .object(["type": .string(rawValue), "items": .object([:])])
        default: .object(["type": .string(rawValue)])
        }
    }
}

struct StudioToolDraft: Codable, Equatable, Sendable {
    struct Example: Codable, Equatable, Sendable {
        let input: [String: MLXJSONValue]
        let expected: MLXJSONValue
    }

    let name: String
    let summary: String
    let parameters: [String: StudioToolType]
    let output: StudioToolType
    var source: String?
    var steps: [String]?
    let tests: [Example]
    var replaces: String?
    var toolName: String { "studio_" + name }

    func validate() throws {
        let validKey = { (value: String) in
            value.range(of: #"\A[a-z][a-z0-9_]{0,39}\z"#, options: .regularExpression) != nil
        }
        guard validKey(name), !["make_tool", "list_tools", "ticket", "download"].contains(name),
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              summary.utf8.count <= 384, (1...12).contains(parameters.count),
              parameters.keys.allSatisfy(validKey) else {
            throw StudioToolFailure.invalid("Kies een vrije naam en geef alle invoervelden en hun type op.")
        }
        switch (source, steps) {
        case (let body?, nil) where (1...StudioToolRequest.sourceLimit).contains(body.utf8.count): break
        case (nil, let steps?) where (2...6).contains(steps.count) && !steps.contains(toolName): break
        default: throw StudioToolFailure.invalid("Geef één functie of een reeks van twee tot zes bestaande functies.")
        }
        guard (2...8).contains(tests.count), tests.allSatisfy({ accepts($0.input) && output.accepts($0.expected) }),
              tests.dropFirst().contains(where: { $0.input != tests[0].input && $0.expected != tests[0].expected })
        else { throw StudioToolFailure.invalid("Geef minstens twee verschillende voorbeelden met een verschillend verwacht resultaat.") }
        guard try JSONEncoder().encode(self).count <= 32 * 1024 else {
            throw StudioToolFailure.invalid("Deze tool is te groot. Gebruik compacte fictieve testgegevens.")
        }
    }

    func accepts(_ input: [String: MLXJSONValue]) -> Bool {
        input.count == parameters.count && parameters.allSatisfy { key, kind in
            input[key].map(kind.accepts) == true
        }
    }
}

/// Immutable, content-addressed. Only previously verified releases can be
/// dependencies. The parent digest makes concurrent offline edits detectable.
struct StudioToolRelease: Codable, Identifiable, Equatable, Sendable {
    struct Manifest: Codable, Equatable, Sendable {
        let draft: StudioToolDraft
        let host: String
        let revision: Int
        let dependencies: [String: String]
        var restoredFrom: String?
    }

    let manifest: Manifest
    let id: String
    var name: String { manifest.draft.toolName }

    init(_ manifest: Manifest) throws {
        self.manifest = manifest
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        id = try SHA256.hash(data: encoder.encode(manifest)).map { String(format: "%02x", $0) }.joined()
    }

    func verifyDigest() throws {
        try manifest.draft.validate()
        guard UUID(uuidString: manifest.host) != nil, manifest.revision > 0,
              try Self(manifest).id == id else {
            throw StudioToolFailure.invalid("De ontvangen toolversie of herkomst kon niet worden gecontroleerd.")
        }
    }

    var definition: MLXChatToolDefinition {
        let draft = manifest.draft
        return MLXChatToolDefinition(function: .init(
            name: name,
            description: "\(draft.summary) Returns \(draft.output.rawValue). Pure data only. v\(manifest.revision) \(id.prefix(12))",
            parameters: .object([
                "type": .string("object"),
                "properties": .object(draft.parameters.mapValues(\.schema)),
                "required": .array(draft.parameters.keys.sorted().map(MLXJSONValue.string)),
                "additionalProperties": .bool(false)
            ])
        ))
    }
}

enum StudioToolSchema {
    static let make = "studio_make_tool"
    static let list = "studio_list_tools"
    static let inventory = MLXChatToolDefinition(function: .init(
        name: list, description: "Find existing tested Studio data tools and versions before creating a tool.",
        parameters: .object(["type": .string("object"), "properties": .object([:]), "additionalProperties": .bool(false)])
    ))

    static let builder: MLXChatToolDefinition = {
        let typeName: MLXJSONValue = .object([
            "type": .string("string"), "enum": .array(StudioToolType.allCases.map { .string($0.rawValue) })
        ])
        let checks: MLXJSONValue = .object([
            "type": .string("array"), "minItems": .number(2), "maxItems": .number(8),
            "items": .object([
                "type": .string("object"),
                "properties": .object(["input": .object(["type": .string("object")]), "expected": .object([:])]),
                "required": .array([.string("input"), .string("expected")])
            ])
        ])
        let string: MLXJSONValue = .object(["type": .string("string")])
        let properties: [String: MLXJSONValue] = [
            "name": .object(["type": .string("string"), "description": .string("lower_snake_case without studio_ prefix")]),
            "summary": string,
            "parameters": .object(["type": .string("object"), "additionalProperties": typeName]),
            "output": typeName, "tests": checks, "source": string, "replaces": string,
            "steps": .object(["type": .string("array"), "items": string])
        ]
        return MLXChatToolDefinition(function: .init(
            name: make,
            description: """
            Create a reusable pure JSON transformation only when needed. Use synthetic data only. All paired Macs get code and tests. \
            Give either source (JavaScript function body, e.g. return input.text.length; no host APIs) or steps (existing studio_ functions in order, output object feeds next input). \
            All parameters are required. Give 2-8 tests with different expected results. To update supply replaces with current digest.
            """,
            parameters: .object([
                "type": .string("object"), "properties": .object(properties),
                "required": .array(["name", "summary", "parameters", "output", "tests"].map(MLXJSONValue.string)),
                "additionalProperties": .bool(false)
            ])
        ))
    }()
}
