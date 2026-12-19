import CryptoKit
import Foundation
import XCTest

@MainActor
final class StudioDownloadTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let link = "https://example.org/attachment.txt"

    private func request(path: String = "spullen/bijlage.txt", checksum: String? = nil, address: String? = nil) throws -> String {
        var fields = ["url": address ?? link, "path": path]
        fields["sha256"] = checksum
        return String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
    }

    private func transfer(_ data: Data, final: String? = nil, mime: String = "text/plain") -> StudioDownload.Fetch {
        { url in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: final.flatMap(URL.init(string:)) ?? url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": mime]))
            return (data, response)
        }
    }

    func testRealFileReceiptAndRecoveryWithKnownDigestAfterLostAcknowledgement() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = Data("Afspraak \(UUID().uuidString)".utf8)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let input = try request(checksum: hash)
        var dispatches = 0
        let first = try await StudioDownload.execute(arguments: input, root: folder.path, fetch: transfer(bytes)) {
            dispatches += 1
        }
        let file = try XCTUnwrap(first.files.first)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(first.content.contains(hash))
        XCTAssertEqual(dispatches, 1)
        let second = try await StudioDownload.execute(arguments: input, root: folder.path, fetch: { _ in
            XCTFail("De bevestiging moet zonder tweede download kunnen herstellen.")
            throw CancellationError()
        }, markDispatch: {})
        XCTAssertEqual(second.files, first.files)
        XCTAssertTrue(second.content.contains(#""reused":true"#))
        do {
            _ = try await StudioDownload.execute(arguments: request(), root: folder.path,
                                                  fetch: transfer(Data("vervanging".utf8)), markDispatch: {})
            XCTFail("Een ander bestand is overschreven.")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testInvalidRequestsAndRedirectsNeverWrite() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = Data("Proef".utf8)
        let valid = try request()
        let attempts: [(String, StudioDownload.Fetch)] = try [
            (request(path: "../buiten.txt"), transfer(bytes)),
            (request(path: "AGENTS.md"), transfer(bytes)),
            (request(path: "install.command"), transfer(bytes)),
            (request(address: "http://localhost/bijlage.txt"), transfer(bytes)),
            (request(address: "https://example.org/a?token=redacted"), transfer(bytes)),
            (request(checksum: String(repeating: "0", count: 64)), transfer(bytes)),
            (request(path: "anders.pdf"), transfer(bytes)),
            (valid, transfer(bytes, final: "http://127.0.0.1/bijlage.txt")),
            (valid, transfer(bytes, mime: "text/html")),
            (valid, transfer(Data())),
            (valid, transfer(Data(repeating: 1, count: KnowledgeWebFetcher.maximumBytes + 1)))
        ]
        for (request, fetch) in attempts {
            do {
                _ = try await StudioDownload.execute(arguments: request, root: folder.path, fetch: fetch) {
                    XCTFail("Er mag geen schrijfactie zijn.")
                }
                XCTFail("Ongeldige aanvraag geaccepteerd")
            } catch {}
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testRevocationAtDispatchPreservesDiskAndDisabledRootHasNoFetch() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            _ = try await StudioDownload.execute(arguments: request(), root: nil, fetch: { _ in
                XCTFail("Geen download zonder map")
                throw CancellationError()
            }, markDispatch: {})
            XCTFail("Map ontbreekt")
        } catch {}
        do {
            _ = try await StudioDownload.execute(arguments: request(), root: folder.path,
                                                  fetch: transfer(Data("proef".utf8))) {
                throw CancellationError()
            }
            XCTFail("De schrijfactie moest stoppen")
        } catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }
}
