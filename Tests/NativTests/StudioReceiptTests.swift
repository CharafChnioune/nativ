import CryptoKit
import AppKit
import XCTest

final class StudioReceiptTests: XCTestCase {
    func testPeerGetsResultWithoutLocalApprovalOrDraftCall() throws {
        let team = StudioTemplate.software.make(host: "work")
        let node = try XCTUnwrap(team.graph.nodes.first { $0.kind == .tool })
        var run = StudioRun(team: team.id, version: .init(graph: team.graph, reason: "Release"),
                            input: "Exporteer", host: "work", chat: UUID(), simulated: false)
        run.steps[node.id] = StudioStep(phase: .done, input: "private step context", output: "verified",
            arguments: #"{"path":"/private/test"}"#, dispatched: true, reviewRevision: team.revision,
            reviewScope: "/private/test", access: .automatic)
        let local = StudioLibrary(teams: [team], runs: [run])
        let received = try XCTUnwrap(local.publication.runs.first)
        let result = try XCTUnwrap(received.steps[node.id])
        XCTAssertNil(received.chat)
        XCTAssertNil(result.arguments)
        XCTAssertNil(result.reviewScope)
        XCTAssertNil(result.reviewRevision)
        XCTAssertNil(result.access)
        XCTAssertEqual(result.input, "")
        XCTAssertEqual(result.executedArgumentsDigest?.count, 64)
        XCTAssertEqual(result.sharedReceipt, result)
        var changed = try XCTUnwrap(run.steps[node.id])
        changed.arguments = "{}"
        XCTAssertNotEqual(changed.sharedReceipt, result)
        XCTAssertTrue(result.dispatched)
        XCTAssertEqual(result.output, "verified")
        XCTAssertEqual(local.runs.first, run)
    }

    @MainActor
    func testChatDocumentsUseFixedSystemViewers() {
        XCTAssertEqual(StudioChatFileButton.viewer(for: "Bronnen.MD")?.lastPathComponent, "TextEdit.app")
        XCTAssertEqual(StudioChatFileButton.viewer(for: "Proef.pdf")?.lastPathComponent, "Preview.app")
        XCTAssertNil(StudioChatFileButton.viewer(for: "proef.pdf.command"))
        XCTAssertNil(StudioChatFileButton.viewer(for: "proef.app"))
    }

    func testDeliveryAndDownloadRespectUnderlyingPermissions() {
        for (tool, underlying) in [("studio_deliver", "read_file"), ("studio_download", "write_file")] {
            let node = StudioNode(kind: .tool, title: tool, x: 0, y: 0, tool: tool, target: "mac")
            var policy = StudioPolicy()
            policy.tools[tool] = .init(access: .automatic)
            for access in StudioAccess.allCases {
                policy.tools[underlying] = .init(access: access)
                XCTAssertEqual(policy.access(node: node, agents: [], host: "mac", arguments: "{}"), access)
            }
        }
    }

    @MainActor
    func testDeliveryVerifiesPDFTextDigestAndScope() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = root.appendingPathComponent("App")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = project.appendingPathComponent("note.pdf")
        let foreign = root.appendingPathComponent("foreign.pdf")
        let field = NSTextField(labelWithString: "Amsi proef 67")
        field.frame = NSRect(x: 0, y: 0, width: 250, height: 45)
        let data = field.dataWithPDF(inside: field.bounds)
        try data.write(to: note)
        try data.write(to: foreign)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        func arguments(_ url: URL, _ hash: String, _ text: String?) throws -> String {
            var fields = ["path": url.path, "sha256": hash]
            fields["pdf_text"] = text
            return String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
        }
        let text = "Amsi proef 67"
        let snapshot = try await StudioFileDelivery.check(arguments(note, digest, text), root: project.path)
        XCTAssertEqual(snapshot.pages, 1)
        XCTAssertEqual(snapshot.data, data)
        XCTAssertEqual(snapshot.fingerprint, digest)
        for invalid in try [arguments(foreign, digest, text), arguments(note, digest, nil),
                            arguments(note, digest, "Andere zin"), arguments(note, String(repeating: "0", count: 64), text)] {
            do {
                _ = try await StudioFileDelivery.check(invalid, root: project.path)
                XCTFail("Unverified PDF was accepted")
            } catch {}
        }
    }

    func testRetryOnlyExplicitMemoryAdmissionConflicts() {
        let response = #"{"detail":{"code":"insufficient_memory","retryable":true}}"#
        XCTAssertTrue(StudioStore.memoryAdmissionRejected(.httpStatus(409, response)))
        let busy = response.replacingOccurrences(of: "insufficient_memory", with: "compute_busy")
        XCTAssertTrue(StudioStore.memoryAdmissionRejected(.httpStatus(409, busy)))
        XCTAssertFalse(StudioStore.memoryAdmissionRejected(.httpStatus(409, busy.replacingOccurrences(of: "true", with: "false"))))
        XCTAssertFalse(StudioStore.memoryAdmissionRejected(.httpStatus(409, busy.replacingOccurrences(of: "compute_busy", with: "job_submitted"))))
        XCTAssertFalse(StudioStore.memoryAdmissionRejected(.httpStatus(400, response)))
        XCTAssertFalse(StudioStore.memoryAdmissionRejected(.httpStatus(409, response.replacingOccurrences(of: "true", with: "false"))))
        XCTAssertFalse(StudioStore.memoryAdmissionRejected(.serverError("409: conflicting action")))
    }

    func testExitCodesAndUncertainInterruptionsCannotBeReportedAsSuccess() throws {
        func terminal(_ response: String) throws -> StudioToolReceipt {
            try StudioToolReceipt(.init(content: response, attachments: []), name: "terminal", root: nil)
        }
        let failure = #"{"ok":false,"stderr":"compile error","exit_code":1,"timed_out":false}"#
        XCTAssertThrowsError(try terminal(failure)) { error in
            XCTAssertEqual((error as? StudioConfirmedFailure)?.output, failure)
        }
        XCTAssertThrowsError(try terminal(#"{"ok":true,"timed_out":true,"exit_code":0}"#)) {
            XCTAssertFalse($0 is StudioConfirmedFailure)
        }
        XCTAssertNoThrow(try terminal(#"{"ok":true,"timed_out":false,"exit_code":0}"#))
    }

    func testWriterOnlyOffersBytesVerifiedInTheAuthorizedProject() throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = root.appendingPathComponent("App")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = Data("Note".utf8)
        let note = project.appendingPathComponent("note.txt")
        let foreign = root.appendingPathComponent("foreign.txt")
        let link = project.appendingPathComponent("outside.txt")
        try text.write(to: note)
        try text.write(to: foreign)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: foreign)
        let digest = SHA256.hash(data: text).map { String(format: "%02x", $0) }.joined()
        func verify(_ path: String) throws -> URL {
            try StudioActionCheck.verifiedFile(["verified": true, "resolved_path": path, "sha256": digest], root: project.path)
        }
        XCTAssertEqual(try verify(note.path), note.resolvingSymlinksInPath())
        XCTAssertThrowsError(try verify(link.path))
        XCTAssertThrowsError(try verify(foreign.path))
        try Data("updated".utf8).write(to: note)
        XCTAssertThrowsError(try verify(note.path))
    }

    func testPausedGenerationKeepsJobForPollingAndNeverResubmits() throws {
        let team = StudioTemplate.production.make(host: "host")
        let node = try XCTUnwrap(team.graph.nodes.first { $0.tool == "generate_video" })
        var run = StudioRun(team: team.id, version: .init(graph: team.graph, reason: "Test"),
                            input: "Film", host: "host", simulated: false)
        let ref = GenerationChatJobReference(storeID: "store", jobID: "job", sessionID: "s", modality: .video)
        let content = String(decoding: try JSONEncoder().encode(ref), as: UTF8.self)
        run.steps[node.id] = StudioStep(phase: .running, output: content, dispatched: true, pendingMedia: ref)
        run.phase = .running
        run.interrupted()
        let recovered = try JSONDecoder().decode(StudioRun.self, from: JSONEncoder().encode(run))
        XCTAssertEqual(recovered.phase, .paused)
        XCTAssertEqual(recovered.steps[node.id]?.pendingMedia, ref)
        XCTAssertEqual(recovered.steps[node.id]?.phase, .queued)
        XCTAssertThrowsError(try StudioToolReceipt(.init(content: "Done.", attachments: []), name: node.tool, root: nil))
    }
}
