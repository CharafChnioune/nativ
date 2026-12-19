import Foundation
import NativServerKit
import XCTest

@MainActor
final class StudioToolCatalogTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let equal = #"{"name":"pdf_check","summary":"Controleer zin","parameters":{"text":"string","sentence":"string"},"output":"boolean","source":"return input.text.includes(input.sentence);","tests":[{"input":{"text":"Zin A","sentence":"Zin A"},"expected":true},{"input":{"text":"","sentence":"Zin A"},"expected":false}]}"#
    private let sample = #"{"text":"Titel\nZin A","sentence":"Zin A"}"#

    private func catalog(_ suffix: String = "pro") -> StudioToolCatalog {
        StudioToolCatalog(url: folder.appendingPathComponent(suffix + ".json"), host: UUID().uuidString) { request in
            let values = try JSONDecoder().decode([String: String].self, from: Data(request.input.utf8))
            guard let text = values["text"], let sentence = values["sentence"] else { throw StudioToolFailure.failed }
            switch request.source {
            case "return input;": return Data(request.input.utf8)
            case "return true;": return Data("true".utf8)
            case "return input.text.includes(input.sentence);": return Data(String(text.contains(sentence)).utf8)
            default: throw StudioToolFailure.failed
            }
        }
    }

    private func fails(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await body(); XCTFail("De afwijzing ontbreekt", file: file, line: line) } catch {}
    }

    func testPeerRevalidatesContentAndKeepsLocalRestrictions() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let pro = catalog()
        let air = catalog("air")
        _ = try await pro.execute(StudioToolSchema.make, arguments: equal)
        let release = try XCTUnwrap(pro.publication.first)
        let bad = String(decoding: try JSONEncoder().encode(release), as: UTF8.self)
            .replacingOccurrences(of: "Controleer zin", with: "Ander doel")
        await air.receive([try JSONDecoder().decode(StudioToolRelease.self, from: Data(bad.utf8))])
        XCTAssertTrue(air.publication.isEmpty)
        await air.receive(pro.publication, host: pro.host)
        XCTAssertEqual(air.version("studio_pdf_check"), release.id)
        let result = try await air.execute(release.name, arguments: sample)
        XCTAssertEqual(result, "true")
        try air.block(release.name, true)
        await air.receive(pro.publication)
        XCTAssertFalse(air.definitions.contains { $0.function.name == release.name })
        await fails { _ = try await self.catalog("air").execute(release.name, arguments: self.sample) }
        XCTAssertFalse(pro.blocked(release.name))
    }

    func testRejectedUpdateDoesNotReplaceVersionAndRestoringKeepsHistory() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = catalog()
        _ = try await store.execute(StudioToolSchema.make, arguments: equal)
        let old = try XCTUnwrap(store.publication.first)
        let updated = equal.replacingOccurrences(of: #""name":"pdf_check""#, with: #""name":"pdf_check","replaces":"\#(old.id)""#)
            .replacingOccurrences(of: "Controleer zin", with: "Controleer export")
        let wrong = updated.replacingOccurrences(of: "return input.text.includes(input.sentence);", with: "return true;")
        await fails { _ = try await store.execute(StudioToolSchema.make, arguments: wrong) }
        XCTAssertEqual(store.rejected.count, 1)
        XCTAssertEqual(store.version(old.name), old.id)
        _ = try await store.execute(StudioToolSchema.make, arguments: updated)
        XCTAssertNotEqual(store.version(old.name), old.id)
        let pinned = try await store.execute(old.name, arguments: sample, version: old.id)
        XCTAssertEqual(pinned, "true")
        try await store.restore(old)
        let restored = catalog()
        XCTAssertEqual(restored.publication.count, 3)
        XCTAssertEqual(restored.current.first?.manifest.restoredFrom, old.id)
        XCTAssertEqual(restored.rejected.count, 1)
    }

    func testPipelinePinsChildrenAndChecksEveryDependency() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = catalog()
        let copy = #"{"name":"copy","summary":"Kopieer invoer","parameters":{"text":"string","sentence":"string"},"output":"object","source":"return input;","tests":[{"input":{"text":"abc","sentence":"x"},"expected":{"text":"abc","sentence":"x"}},{"input":{"text":"a","sentence":"x"},"expected":{"text":"a","sentence":"x"}}]}"#
        let combined = equal.replacingOccurrences(of: "pdf_check", with: "check_copy")
            .replacingOccurrences(of: #""source":"return input.text.includes(input.sentence);""#,
                                  with: #""steps":["studio_copy","studio_pdf_check"]"#)
        for draft in [copy, equal] { _ = try await store.execute(StudioToolSchema.make, arguments: draft) }
        await fails { _ = try await store.execute(StudioToolSchema.make, arguments: combined) }
        _ = try await store.execute(StudioToolSchema.make, arguments: combined, canUse: { _ in true })
        let name = "studio_check_copy"
        let result = try await store.execute(name, arguments: sample, canUse: { _ in true })
        XCTAssertEqual(result, "true")
        await fails { _ = try await store.execute(name, arguments: self.sample, canUse: { $0 != "studio_copy" }) }
        try store.block("studio_copy", true)
        await fails { _ = try await store.execute(name, arguments: self.sample, canUse: { _ in true }) }
        XCTAssertFalse(store.definitions.contains { $0.function.name == name })
    }

    func testInvalidInputNoPermissionsTimeoutAndCancellationCannotPublish() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = catalog()
        await fails { _ = try await store.execute(StudioToolSchema.make, arguments: self.equal, canUse: { _ in false }) }
        XCTAssertTrue(store.publication.isEmpty)
        _ = try await store.execute(StudioToolSchema.make, arguments: equal)
        await fails { _ = try await store.execute("studio_pdf_check", arguments: "{}") }
        await fails { _ = try await store.execute("studio_pdf_check", arguments: self.sample, version: "wrong") }
        await fails {
            _ = try await store.execute("studio_pdf_check", arguments: #"{"text":"a","sentence":"a","path":"outside"}"#)
        }
        let timeout = StudioToolCatalog(url: folder.appendingPathComponent("timeout.json"), host: UUID().uuidString) {
            _ in throw StudioToolFailure.expired
        }
        await fails { _ = try await timeout.execute(StudioToolSchema.make, arguments: self.equal) }
        XCTAssertEqual(timeout.publication.count, 0)
        let interrupted = StudioToolCatalog(url: folder.appendingPathComponent("cancelled.json"), host: UUID().uuidString) {
            _ in throw CancellationError()
        }
        await fails { _ = try await interrupted.execute(StudioToolSchema.make, arguments: self.equal) }
        XCTAssertTrue(interrupted.publication.isEmpty)
        XCTAssertTrue(interrupted.rejected.isEmpty)
    }
}
